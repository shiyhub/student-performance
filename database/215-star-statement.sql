-- ============================================================
-- 215-star-statement.sql
-- 学生端「我的星光账单」：一次取回 余额 / 累计获得 / 累计消费 / 统一流水
-- ------------------------------------------------------------
-- 口径：
--   1) 加分、扣分：来自 xp_log（每条都有老师可读的说明 label、五维 dim、日期）
--      —— 含 表现/任务/挑战/考试/夸夸/打卡/值日/教师调整等，正负都在内；
--   2) 消费、退回、抽奖：来自 star_ledger 中非镜像的流水
--      （source not in ('earn','adjust')：earn/adjust 是 xp 变动在钱包侧的镜像，
--        展示时统一用 xp_log 的详细说明，避免同一笔加/扣分出现两次）；
--   3) 余额：每一行给出「这笔之后的可用余额 balance_after」，
--      按当前钱包余额从最新一笔往回推算，最后显示的数字与钱包一致；
--   4) 只返回最近 p_limit 笔（默认 300，最多 1000），total_n 告知总笔数。
-- 幂等：可重复执行；执行后通知 PostgREST 刷新 schema 缓存。
-- ============================================================

create or replace function public.get_student_star_statement(
  p_class text,
  p_student text,
  p_limit integer default 300
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_xp     int := 0;
  v_bal    int := 0;
  v_earned int := 0;
  v_spent  int := 0;
  v_limit  int := greatest(1, least(coalesce(p_limit, 300), 1000));
  v_rows   jsonb := '[]'::jsonb;
  v_total  int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'bad_args');
  end if;

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = v_class and student_name = v_name
   limit 1;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select coalesce(balance, 0), coalesce(total_earned, 0), coalesce(total_spent, 0)
    into v_bal, v_earned, v_spent
    from public.student_wallet
   where class = v_class and student_name = v_name;
  if not found then
    v_bal := 0; v_earned := 0; v_spent := 0;   -- 钱包行还没建档：按 0 处理，避免 NULL 覆盖默认值
  end if;

  with ev_raw as (
    -- ① xp_log：加分 / 扣分（说明最完整）
    select l.created_at as at,
           to_char((l.created_at at time zone 'Asia/Shanghai')::date, 'YYYY-MM-DD') as date,
           l.source::text as src,
           nullif(btrim(coalesce(l.label, '')), '') as title,
           l.note::text as note,
           nullif(btrim(coalesce(l.dim, '')), '') as dim,
           l.xp::int as amount,
           'xp'::text as origin
      from public.xp_log l
     where l.class = v_class
       and l.student_name = v_name
       and coalesce(l.xp, 0) <> 0
    union all
    -- ② star_ledger：消费 / 退回 / 抽奖 / 其它余额变动（排除 xp 镜像的 earn、adjust）
    select s.created_at,
           to_char((s.created_at at time zone 'Asia/Shanghai')::date, 'YYYY-MM-DD'),
           s.source::text,
           nullif(btrim(coalesce(s.reason, '')), ''),
           s.note::text,
           null::text,
           s.amount::int,
           'ledger'::text
      from public.star_ledger s
     where s.class = v_class
       and s.student_name = v_name
       and coalesce(s.amount, 0) <> 0
       and coalesce(s.source, '') not in ('earn', 'adjust')
  ),
  ev as (
    select e.*,
           case
             when e.origin = 'xp' and e.amount > 0 then 'plus'
             when e.origin = 'xp' and e.amount < 0 then 'minus'
             when e.origin = 'ledger' and e.amount >= 0 then 'plus'
             when e.origin = 'ledger' and e.src in ('spend', 'exchange') then 'spend'
             else 'minus'
           end as grp,
           case
             when e.origin = 'xp' and e.amount > 0 then 'earn'
             when e.origin = 'xp' and e.amount < 0 then 'deduct'
             when e.origin = 'ledger' and e.src = 'draw' then 'draw'
             when e.origin = 'ledger' and e.src = 'refund' then 'refund'
             when e.origin = 'ledger' and e.amount >= 0 then 'earn'
             when e.origin = 'ledger' and e.src in ('spend', 'exchange') then 'spend'
             else 'deduct'
           end as kind
      from ev_raw e
  ),
  numbered as (
    select ev.*,
           row_number() over (order by ev.at desc, ev.origin desc, ev.amount desc, coalesce(ev.title, '')) as rn,
           count(*) over () as total_n
      from ev
  ),
  limited as (
    select * from numbered where rn <= v_limit
  ),
  running as (
    select l.*,
           v_bal - coalesce(
             sum(l.amount) over (order by l.rn rows between unbounded preceding and 1 preceding), 0
           ) as bal_after
      from limited l
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'at', r.at,
           'date', r.date,
           'group', r.grp,
           'kind', r.kind,
           'source', r.src,
           'title', coalesce(r.title, '星光变动'),
           'note', r.note,
           'dim', r.dim,
           'amount', r.amount,
           'balance_after', r.bal_after
         ) order by r.rn), '[]'::jsonb),
         coalesce(max(r.total_n), 0)
    into v_rows, v_total
    from running r;

  return jsonb_build_object(
    'ok', true,
    'class', v_class,
    'student', v_name,
    'balance', v_bal,
    'total_earned', v_earned,
    'total_spent', v_spent,
    'xp', v_xp,
    'row_total', v_total,
    'truncated', v_total > v_limit,
    'rows', v_rows
  );
end;
$$;

comment on function public.get_student_star_statement(text, text, integer) is
  '学生端星光账单：余额/累计获得/累计消费 + 加分、扣分、消费、抽奖、退回统一流水（含每笔后余额）';

revoke execute on function public.get_student_star_statement(text, text, integer) from anon;
grant execute on function public.get_student_star_statement(text, text, integer) to anon, authenticated;

notify pgrst, 'reload schema';
