-- ============================================================
-- 145-challenge-recalc.sql
-- 星光挑战：历史成绩按新规则重算，纠正并收回重复发放的星光值
--
-- 背景
--   144 号把发奖规则改成「档位基础分 + 速度评级」：
--     用时 ≤ 50% 基准时间 → 强者    +1
--     用时 ≤ 40% 基准时间 → 优秀    +3
--     用时 ≤ 30% 基准时间 → 驾轻就熟 +5
--     同时满足多档只取最高档，最终 = 基础分 + 加成（不叠加）
--   但 143 上线初期是「每完成一次就发一次基础分」，历史记录里
--   同一学生同一档位可能被重复加了好几次星光值。
--
-- 本脚本做四件事
--   1. 按新规则重算每条挑战记录的应得：score = 基础分 + 速度加成
--   2. 同一学生同一档位只结算一次：取该档历史最高应得，
--      星光值集中记在成绩最好的那条记录上，其余记录 reward 归零
--   3. 与历史已发合计比对，差额（正补 / 负扣）修正到 student_info.xp，
--      并同步钱包累计、班级经验、xp_log 流水，让「星光值 = 流水合计」继续成立
--   4. 全过程写审计日志（challenge_recalc_log），可查、可回滚；
--      每次执行另记一行运行记录（challenge_recalc_run），
--      表尾那份「重算摘要」只认最新一次，重跑不会显示上一次的统计
--
-- 口径说明（重要）
--   · 基准时间 = 该档位配置的限时 seconds，基础分 = 该档位配置的 reward
--   · 只对「全部答对 + 用时在合法区间」的完成记录计分，未完成 / 超时一律 0
--   · 同一档位按历史最快成绩结算：跑得更快只会补差额，绝不重复累加
--   · 达标线按整数毫秒比较，与 submit_challenge 完全一致
--
-- 执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- 前置：143-starchallenge 与 144-star-once-and-xplog（修订版）已执行
-- 可以重复执行：第二次跑差额为 0，不会再动任何数据
-- 已用本地 PostgreSQL 真实建库跑通：含空库、预览模式、重复执行、回滚语句
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查：本脚本依赖修订版 144 号里的两个函数
-- ------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'challenge_speed_tier') then
    raise exception '缺少 public.challenge_speed_tier()，请先执行修订版 144-star-once-and-xplog.sql';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'xplog_ref_uuid') then
    raise exception '缺少 public.xplog_ref_uuid()，请先执行修订版 144-star-once-and-xplog.sql';
  end if;
end $$;

-- ------------------------------------------------------------
-- 0.1 审计表（每次重算按学生一行，记录 before / after，可回滚）
-- ------------------------------------------------------------
create table if not exists public.challenge_recalc_log (
  id           bigserial primary key,
  run_id       uuid not null,
  class        text not null,
  student_name text not null,
  xp_before    int  not null default 0,
  xp_after     int  not null default 0,
  delta        int  not null default 0,
  detail       jsonb not null default '[]'::jsonb,   -- 每个档位的 before / after
  applied      boolean not null default true,
  created_at   timestamptz not null default now()
);
create index if not exists idx_recalc_log_run on public.challenge_recalc_log(run_id, class, student_name);

alter table public.challenge_recalc_log enable row level security;
drop policy if exists "recalc log teacher all" on public.challenge_recalc_log;
create policy "recalc log teacher all" on public.challenge_recalc_log
  for all to authenticated using (true) with check (true);

-- 0.2 运行记录：每次执行一行，报告只认最新这一次
--     没有这张表的话，重跑一次（差异已为 0、不写学生行）会看到上一次的统计，
--     容易误以为「又改了一次」。
-- ------------------------------------------------------------
create table if not exists public.challenge_recalc_run (
  run_id     uuid primary key,
  run_at     timestamptz not null default now(),
  changed    int not null default 0,   -- 有差异的挑战记录条数
  students   int not null default 0,   -- 涉及学生数
  up_cnt     int not null default 0,
  down_cnt   int not null default 0,
  delta_xp   int not null default 0,
  reclaimed  int not null default 0,
  granted    int not null default 0
);

alter table public.challenge_recalc_run enable row level security;
drop policy if exists "recalc run teacher all" on public.challenge_recalc_run;
create policy "recalc run teacher all" on public.challenge_recalc_run
  for all to authenticated using (true) with check (true);

-- ------------------------------------------------------------
-- 1. 重算函数
--    p_apply = false：只算不改，返回将要发生的变化（预览）
--    p_apply = true ：真正修正记录、星光值、班级经验与流水
-- ------------------------------------------------------------
create or replace function public.challenge_recalc(p_apply boolean default false)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_apply     boolean := coalesce(p_apply, false);
  v_run       uuid := gen_random_uuid();
  v_changed   int := 0;      -- 发奖额有差异的挑战记录条数
  v_preview   int := 0;      -- 预览明细条数
  v_students  int := 0;      -- 受影响学生数
  v_up        int := 0;      -- 补发人数
  v_down      int := 0;      -- 扣减人数
  v_delta     int := 0;      -- 星光值净变化
  v_reclaimed int := 0;      -- 收回的重复发放合计
  v_granted   int := 0;      -- 补发的加成合计
  v_rec       record;
  v_xp_before int;
  v_xp_after  int;
  v_real      int;
  v_rate      int := 1;      -- 星光值兑换班级经验的倍率（与 109 触发器同口径）
  v_detail    jsonb;
begin
  -- 1.1 逐条记录算新应得（只进临时表，不动业务表）
  create temp table if not exists _ch_recalc (
    id           uuid primary key,
    class        text,
    student_name text,
    game_key     text,
    level_key    text,
    level_name   text,
    seconds      int,
    base_reward  int,
    done         boolean,
    used_ms      int,
    total        int,
    old_reward   int,
    old_score    int,
    new_score    int,
    new_bonus    int,
    new_tier     text,
    keep         boolean,
    new_reward   int
  ) on commit drop;
  truncate _ch_recalc;

  insert into _ch_recalc (
    id, class, student_name, game_key, level_key, level_name,
    seconds, base_reward, done, used_ms, total,
    old_reward, old_score, new_score, new_bonus, new_tier, keep, new_reward
  )
  select a.id, a.class, a.student_name, a.game_key, a.level_key, a.level_name,
         coalesce(l.seconds, 0), coalesce(l.reward, 0),
         a.done, a.used_ms, a.total,
         coalesce(a.reward, 0), coalesce(a.score, 0),
         case when x.ok then coalesce(l.reward, 0) + b.bonus else 0 end,
         case when x.ok then b.bonus else 0 end,
         case when x.ok then b.tier  else '' end,
         false, 0
    from public.challenge_attempt a
    left join public.challenge_level l
           on l.game_key = a.game_key and l.level_key = a.level_key
    cross join lateral (
      select (a.done
              and coalesce(a.total, 0) > 0
              and coalesce(a.correct, 0) >= a.total
              and a.used_ms >= greatest(2000, a.total * 700)
              and a.used_ms <= coalesce(l.seconds, 0) * 1000 + 2000) as ok,
             public.challenge_speed_tier(coalesce(l.seconds, 0), a.used_ms) as j
    ) x
    cross join lateral (
      select coalesce((x.j ->> 'bonus')::int, 0) as bonus,
             coalesce(x.j ->> 'tier', '')        as tier
    ) b;

  -- 1.2 同一学生同一档位只结算一次：最高应得记在成绩最好的那条记录上
  with r as (
    select c.id,
           max(c.new_score) over (
             partition by c.class, c.student_name, c.game_key, c.level_key
           ) as best,
           row_number() over (
             partition by c.class, c.student_name, c.game_key, c.level_key
             order by c.new_score desc, c.used_ms asc, c.id
           ) as rn
      from _ch_recalc c
  )
  update _ch_recalc c
     set new_reward = case when r.rn = 1 and r.best > 0 then r.best else 0 end,
         keep       = (r.rn = 1 and r.best > 0)
    from r
   where r.id = c.id;

  -- 1.3 汇总影响面
  select count(*)::int,
         coalesce(sum(c.new_reward - c.old_reward), 0)::int,
         coalesce(sum(greatest(0, c.old_reward - c.new_reward)), 0)::int,
         coalesce(sum(greatest(0, c.new_reward - c.old_reward)), 0)::int
    into v_changed, v_delta, v_reclaimed, v_granted
    from _ch_recalc c
   where c.new_reward <> c.old_reward;

  -- ----------------------------------------------------------
  -- 预览：只汇报，不改任何数据
  -- ----------------------------------------------------------
  if not v_apply then
    select count(*)::int,
           coalesce(jsonb_agg(jsonb_build_object(
             'class',        t.class,
             'student_name', t.student_name,
             'level_key',    t.level_key,
             'level_name',   t.level_name,
             'old_reward',   t.old_reward,
             'new_reward',   t.new_reward,
             'new_score',    t.new_score,
             'bonus',        t.new_bonus,
             'tier',         t.new_tier,
             'used_ms',      t.used_ms
           ) order by t.delta asc, t.student_name), '[]'::jsonb)
      into v_preview, v_detail
      from (
        select c.class, c.student_name, c.level_key, c.level_name,
               c.old_reward, c.new_reward, c.new_score, c.new_bonus, c.new_tier,
               c.used_ms, (c.new_reward - c.old_reward) as delta
          from _ch_recalc c
         where c.new_reward <> c.old_reward
         order by (c.new_reward - c.old_reward) asc, c.student_name
         limit 300
      ) t;

    return jsonb_build_object(
      'ok', true, 'applied', false, 'run_id', v_run,
      'changed_rows', v_changed, 'preview_rows', v_preview,
      'delta_xp', v_delta, 'reclaim', v_reclaimed, 'grant', v_granted,
      'detail', v_detail,
      'hint', '这是预览，没有改任何数据。确认无误后执行 select public.challenge_recalc(true);'
    );
  end if;

  -- ----------------------------------------------------------
  -- 执行：记录 → 星光值 → 班级经验 → 流水
  -- ----------------------------------------------------------
  -- 2.1 挑战记录：score / bonus / tier / reward 落到新口径
  update public.challenge_attempt a
     set score  = c.new_score,
         bonus  = c.new_bonus,
         tier   = c.new_tier,
         reward = c.new_reward
    from _ch_recalc c
   where c.id = a.id
     and (a.score  is distinct from c.new_score
       or a.bonus  is distinct from c.new_bonus
       or a.tier   is distinct from c.new_tier
       or a.reward is distinct from c.new_reward);

  -- 2.2 按学生修正星光值
  for v_rec in
    select c.class, c.student_name,
           sum(c.new_reward - c.old_reward)::int as delta,
           jsonb_agg(jsonb_build_object(
             'level_key',  c.level_key,
             'level_name', c.level_name,
             'used_ms',    c.used_ms,
             'tier',       c.new_tier,
             'bonus',      c.new_bonus,
             'new_score',  c.new_score,
             'old_reward', c.old_reward,
             'new_reward', c.new_reward
           ) order by c.level_key) as detail
      from _ch_recalc c
     group by c.class, c.student_name
    having sum(c.new_reward - c.old_reward) <> 0
  loop
    select coalesce(xp, 0) into v_xp_before
      from public.student_info
     where class = v_rec.class and student_name = v_rec.student_name
     for update;

    if not found then
      continue;                     -- 学生已不在名单里，跳过（记录仍按新口径修正）
    end if;

    v_xp_after := greatest(0, v_xp_before + v_rec.delta);
    v_real     := v_xp_after - v_xp_before;   -- 实际生效的变化（可能被 0 下限截断）

    -- 只改 xp：trg_star_sync_wallet 会同步钱包余额、累计获得、流水
    -- 以及（正差额时）班级经验；负差额的部分下面手工对称补
    update public.student_info
       set xp = v_xp_after,
           level = public.level_from_xp(v_xp_after)
     where class = v_rec.class and student_name = v_rec.student_name;

    if v_real < 0 then
      -- 累计获得同步扣减（避免「累计获得」比「当前星光值」还虚高）
      update public.student_wallet
         set total_earned = greatest(0, total_earned + v_real),
             updated_at   = now()
       where class = v_rec.class and student_name = v_rec.student_name;

      -- 班级经验对称回退（倍率与触发器一致），等级按新经验重算；已发的抽奖机会不回退
      select coalesce(value, 1)::int into v_rate
        from public.star_config where key = 'star_to_class_xp';
      if coalesce(v_rate, 0) > 0 then
        perform public.class_add_xp(v_rec.class, v_real * v_rate);
      end if;
      update public.class_progress
         set level = public.class_level_of(xp),
             updated_at = now()
       where class = v_rec.class;
    end if;

    insert into public.challenge_recalc_log(
      run_id, class, student_name, xp_before, xp_after, delta, detail, applied
    ) values (
      v_run, v_rec.class, v_rec.student_name,
      v_xp_before, v_xp_after, v_real, v_rec.detail, true
    );

    v_students := v_students + 1;
    if v_real > 0 then v_up := v_up + 1;
    elsif v_real < 0 then v_down := v_down + 1;
    end if;
  end loop;

  -- 2.3 重建「星光挑战」流水：一条实发记录一行，label 与实时触发器完全一致
  delete from public.xp_log where source = 'star_game';
  insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
  select a.class, a.student_name, 'star_game',
         public.xplog_ref_uuid('star_game', a.id::text),
         coalesce(g.name, '星光挑战') || '·' ||
         public.challenge_star_label(a.level_name, a.level_key, a.bonus, a.tier),
         null, a.reward, (a.created_at at time zone 'Asia/Shanghai')::date
    from public.challenge_attempt a
    left join public.challenge_game g on g.key = a.game_key
   where coalesce(a.reward, 0) > 0;

  -- 2.4 记一行运行记录：报告据此认定「本次」
  insert into public.challenge_recalc_run(
    run_id, changed, students, up_cnt, down_cnt, delta_xp, reclaimed, granted
  ) values (
    v_run, v_changed, v_students, v_up, v_down, v_delta, v_reclaimed, v_granted
  );

  return jsonb_build_object(
    'ok', true, 'applied', true, 'run_id', v_run,
    'changed_rows', v_changed, 'students', v_students,
    'up', v_up, 'down', v_down,
    'delta_xp', v_delta, 'reclaim', v_reclaimed, 'grant', v_granted,
    'hint', '已按新规则重算；同一学生同一档位只保留一次发奖。回滚见脚本末尾说明。'
  );
end;
$$;

revoke execute on function public.challenge_recalc(boolean) from public, anon;
grant  execute on function public.challenge_recalc(boolean) to authenticated;

-- ------------------------------------------------------------
-- 2. 预览（可选）
--    Supabase 一次执行只显示最后一个结果，所以默认不跑预览。
--    想先只看不改：把第 3 步那一行注释掉，再把下面这行取消注释。
-- ------------------------------------------------------------
-- select public.challenge_recalc(false) as 预览;

-- ------------------------------------------------------------
-- 3. 正式修正
-- ------------------------------------------------------------
select public.challenge_recalc(true) as 修正结果;

-- ------------------------------------------------------------
-- 4. 审计明细（想逐人看时，单独选中这一段执行）
-- ------------------------------------------------------------
-- select l.student_name as 学生, l.class as 班级,
--        l.xp_before as 修正前星光, l.xp_after as 修正后星光, l.delta as 变化,
--        jsonb_pretty(l.detail) as 各档位明细
--   from public.challenge_recalc_log l
--   where l.run_id = (select run_id from public.challenge_recalc_run
--                      order by run_at desc limit 1)
--  order by l.delta asc, l.student_name;

-- ------------------------------------------------------------
-- 5. 结果摘要
--    单独做成函数，且自带异常保护：万一统计出错，也不会把
--    第 3 步已经改好的数据一起回滚掉。
-- ------------------------------------------------------------
create or replace function public.challenge_recalc_report()
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_out jsonb;
begin
  begin
    select jsonb_build_object(
      '本次重算', coalesce((
        select jsonb_build_object(
          'run_id',     r.run_id,
          '执行时间',   to_char(r.run_at at time zone 'Asia/Shanghai', 'YYYY-MM-DD HH24:MI:SS'),
          '改动记录数', r.changed,
          '涉及学生',   r.students,
          '扣减人数',   r.down_cnt,
          '补发人数',   r.up_cnt,
          '星光净变化', r.delta_xp,
          '收回合计',   r.reclaimed,
          '补发合计',   r.granted,
          '审计明细表', 'challenge_recalc_log',
          '备注',       case when r.students = 0
                             then '本次没有需要修正的差异，数据已经是新口径'
                             else '' end
        )
          from public.challenge_recalc_run r
         order by r.run_at desc, r.run_id desc
         limit 1
      ), jsonb_build_object('提示', '这一份库里还没有执行过修正')),
      '仍与应发不一致的档位', (
        select count(*)::int from (
          select 1 from public.challenge_attempt a
           group by a.class, a.student_name, a.game_key, a.level_key
          having max(a.score) <> sum(a.reward)
        ) t
      ),
      '同一档发过多次的档位', (
        select count(*)::int from (
          select 1 from public.challenge_attempt a
           where coalesce(a.reward, 0) > 0
           group by a.class, a.student_name, a.game_key, a.level_key
          having count(*) > 1
        ) t
      ),
      '星光值与流水差额Top5', (
        select coalesce(jsonb_agg(jsonb_build_object(
                 '班级', t.class, '学生', t.student_name,
                 '星光值', t.xp, '流水合计', t.logged, '差额', t.diff
               ) order by abs(t.diff) desc), '[]'::jsonb)
          from (
            select s.class, s.student_name, s.xp,
                   coalesce(sum(l.xp), 0)::int as logged,
                   (s.xp - coalesce(sum(l.xp), 0))::int as diff
              from public.student_info s
              left join public.xp_log l on l.class = s.class and l.student_name = s.student_name
             group by s.class, s.student_name, s.xp
             order by abs(s.xp - coalesce(sum(l.xp), 0)) desc
             limit 5
          ) t
      )
    ) into v_out;
  exception when others then
    return jsonb_build_object(
      'ok', false, 'error', sqlerrm,
      'hint', '星光值修正已完成，只是这份报告没算出来；可单独执行 select public.challenge_recalc_report();'
    );
  end;

  return coalesce(v_out, '{}'::jsonb);
end;
$$;

revoke execute on function public.challenge_recalc_report() from public, anon;
grant  execute on function public.challenge_recalc_report() to authenticated;

-- ------------------------------------------------------------
-- 5.1 结果摘要（本次执行显示的就是这一条，横排，不用点格子）
--     · 涉及学生 / 收回 / 补发：这次到底改了多少
--     · 仍不一致档位、同档多发档位：正常都应为 0
--     · 备注为空说明确有修正；写着「没有需要修正」说明已经是新口径
-- ------------------------------------------------------------
select
  t."执行时间", t."改动记录数", t."涉及学生", t."扣减人数", t."补发人数",
  t."星光净变化", t."收回合计", t."补发合计",
  (x.r ->> '仍与应发不一致的档位')::int as "仍不一致档位",
  (x.r ->> '同一档发过多次的档位')::int  as "同档多发档位",
  coalesce(t."备注",
           case when x.r ? 'error' then '报告没算出来：' || (x.r ->> 'error') end,
           '') as "备注"
  from (select public.challenge_recalc_report() as r) x
  cross join lateral jsonb_to_record(x.r -> '本次重算')
    as t("执行时间" text, "改动记录数" int, "涉及学生" int, "扣减人数" int,
         "补发人数" int, "星光净变化" int, "收回合计" int, "补发合计" int, "备注" text);

-- ------------------------------------------------------------
-- 5.2 想逐人核对时，单独选中下面任意一段执行
-- ------------------------------------------------------------
-- 星光值与流水差额 Top5（谁对不上账）
-- select e.item ->> '班级' as 班级, e.item ->> '学生' as 学生,
--        (e.item ->> '星光值')::int as 星光值,
--        (e.item ->> '流水合计')::int as 流水合计,
--        (e.item ->> '差额')::int as 差额
--   from jsonb_array_elements(public.challenge_recalc_report() -> '星光值与流水差额Top5') as e(item);

-- 本次每名学生的前后对照
-- select l.student_name as 学生, l.xp_before as 修正前, l.xp_after as 修正后,
--        l.delta as 变化, jsonb_pretty(l.detail) as 各档明细
--   from public.challenge_recalc_log l
--  where l.run_id = (select run_id from public.challenge_recalc_run
--                     order by run_at desc limit 1)
--  order by l.delta asc, l.student_name;

-- 想看原始 JSON：select jsonb_pretty(public.challenge_recalc_report());

-- ------------------------------------------------------------
-- 6. 回滚说明（仅在需要撤销本次修正时使用）
--    把 <run_id> 换成第 3 步返回的 run_id，逐条把星光值写回修正前的值。
--    注意：钱包余额、班级经验、流水不会自动回到原样，
--    回滚后如仍有差异，请再跑一次 144 号的差额自检核对。
--
--    update public.student_info s
--       set xp = l.xp_before,
--           level = public.level_from_xp(l.xp_before)
--      from (select distinct on (class, student_name)
--                   class, student_name, xp_before
--              from public.challenge_recalc_log
--             where run_id = '<run_id>'
--             order by class, student_name, id) l
--     where s.class = l.class and s.student_name = l.student_name;
-- ------------------------------------------------------------
