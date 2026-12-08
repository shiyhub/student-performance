-- ============================================================
-- 154 · 教师端删除单条挑战记录（误记容错）
-- ------------------------------------------------------------
-- 场景：同学在挑战页误点了别人的名字（或两个人用同一台设备），
--       成绩记到错误的学生名下。老师需要「只删这一条」，
--       并且把这条记录发出去的星光值收回来、让真正该玩的人可以重来。
--
-- 本脚本做四件事：
--   1. 删除指定的一条 challenge_attempt（流水触发器会自动删掉它的 xp_log）
--   2. 回退这条记录实发的星光值：student_info.xp 减、钱包 total_earned 减、
--      班级经验按 star_to_class_xp 倍率减（109 触发器对负数只扣余额，必须手工补齐）
--   3. 按游戏收拾后续状态
--      · 圆周率：按「该档历史最好应得」重算应发额，与剩下的已发合计比对，
--        差额补发 / 回收，并落到该档最新一条记录上（保证流水合计 = 已发）
--      · 消消乐：删掉 english_match_scored 里对应的「已领」登记（可以重打）
--      · 单词默写：删掉 english_dict_scored 里当天的「已领」登记（当天可以重来）
--      · 删除该学生这个游戏的冷却行（可以立刻重玩）
--   4. 写一条 challenge_attempt_delete_log 审计记录（谁删的、删了哪条、退了多少）
--
-- 幂等：记录删掉后再删同一条会返回 not_found，不会二次扣分。
-- 执行位置：Supabase Dashboard → SQL Editor → 整段粘贴 → Run
-- ============================================================

-- ------------------------------------------------------------
-- 1. 审计表
-- ------------------------------------------------------------
create table if not exists public.challenge_attempt_delete_log (
  id           bigserial primary key,
  attempt_id   uuid not null,
  class        text not null,
  student_name text not null,
  game_key     text not null,
  level_key    text not null,
  level_name   text not null default '',
  reward       int  not null default 0,   -- 原记录上记的实发额
  refund       int  not null default 0,   -- 本次真正扣回的星光值
  delta        int  not null default 0,   -- 圆周率档位重算的补(+) / 收(-)
  detail       jsonb not null default '{}'::jsonb,
  operator     uuid,
  created_at   timestamptz not null default now()
);

create index if not exists challenge_attempt_delete_log_stu_idx
  on public.challenge_attempt_delete_log (class, student_name, created_at desc);

alter table public.challenge_attempt_delete_log enable row level security;
revoke all on public.challenge_attempt_delete_log from anon, authenticated;

-- ------------------------------------------------------------
-- 2. 内部工具：按差额调整学生星光值（正负都走这里）
--    正差额：109 触发器会自动同步钱包累计获得与班级经验，这里只改 xp
--    负差额：触发器只扣可消费余额，累计获得 / 班级经验必须在这里补齐
--    返回「真正生效的差额」（xp 不会被扣成负数）
-- ------------------------------------------------------------
create or replace function public.challenge_adjust_xp(
  p_class text, p_student text, p_delta int
) returns int
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_xp   int;
  v_after int;
  v_real int;
  v_rate int;
begin
  if coalesce(p_delta, 0) = 0 then return 0; end if;

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = p_class and student_name = p_student
   for update;

  if not found then return 0; end if;

  v_after := greatest(0, v_xp + p_delta);
  v_real  := v_after - v_xp;
  if v_real = 0 then return 0; end if;

  update public.student_info
     set xp = v_after,
         level = public.level_from_xp(v_after)
   where class = p_class and student_name = p_student;

  if v_real < 0 then
    update public.student_wallet
       set total_earned = greatest(0, total_earned + v_real),
           updated_at   = now()
     where class = p_class and student_name = p_student;

    select coalesce(value, 1)::int into v_rate
      from public.star_config where key = 'star_to_class_xp';
    if coalesce(v_rate, 0) > 0 then
      perform public.class_add_xp(p_class, v_real * v_rate);
    end if;

    update public.class_progress
       set level = public.class_level_of(xp),
           updated_at = now()
     where class = p_class;
  end if;

  return v_real;
end;
$$;

revoke execute on function public.challenge_adjust_xp(text, text, int) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 3. 教师端：删除一条挑战记录
-- ------------------------------------------------------------
create or replace function public.teacher_delete_challenge_attempt(
  p_attempt_id uuid
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g      jsonb := public.shop_admin_guard();
  a        public.challenge_attempt%rowtype;
  v_refund int := 0;
  v_delta  int := 0;
  v_real   int := 0;
  v_owed   int := 0;
  v_paid   int := 0;
  v_scored int := 0;
  v_unit   text;
  v_levelk text;
  v_log    int := 0;
  v_xp     int := 0;
  v_bal    int := 0;
  v_take   int;
  rec      record;
begin
  if not coalesce((v_g ->> 'ok')::boolean, false) then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into a
    from public.challenge_attempt
   where id = p_attempt_id
   for update;

  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;

  -- 与提交串行化，避免老师删除和学生正在提交撞车
  perform pg_advisory_xact_lock(hashtext(a.class || '|' || a.student_name || '|' || a.game_key));

  -- 3.1 先收回这条记录实发的星光值（负数记录不回收）
  v_refund := greatest(0, coalesce(a.reward, 0));
  if v_refund > 0 then
    v_real := abs(public.challenge_adjust_xp(a.class, a.student_name, -v_refund));
    v_refund := v_real;          -- xp 不够扣时按实际扣回记
    v_log := v_log + 1;
  end if;

  -- 3.2 删记录（删除触发器会一并删掉这条的星光流水）
  delete from public.challenge_attempt where id = a.id;

  -- 3.3 英语游戏：撤销「已领」登记，允许重打
  if v_refund > 0 then
    if a.game_key = 'en_match' then
      v_unit   := split_part(a.level_key, ':', 1);
      v_levelk := split_part(a.level_key, ':', 2);
      delete from public.english_match_scored
       where class = a.class and student_name = a.student_name
         and unit = v_unit and level = v_levelk;
      get diagnostics v_scored = row_count;
    elsif a.game_key = 'en_dict' then
      delete from public.english_dict_scored
       where class = a.class and student_name = a.student_name
         and day = (a.created_at at time zone 'Asia/Shanghai')::date;
      get diagnostics v_scored = row_count;
    end if;
  end if;

  -- 3.4 圆周率：该档「历史最好应得」与「剩下已发合计」重算差额
  if a.game_key = 'pi' then
    select coalesce(max(score), 0) into v_owed
      from public.challenge_attempt
     where class = a.class and student_name = a.student_name
       and game_key = 'pi' and level_key = a.level_key;

    select coalesce(sum(reward), 0) into v_paid
      from public.challenge_attempt
     where class = a.class and student_name = a.student_name
       and game_key = 'pi' and level_key = a.level_key;

    v_delta := v_owed - v_paid;

    if v_delta <> 0 then
      v_real := public.challenge_adjust_xp(a.class, a.student_name, v_delta);
      v_delta := v_real;
    end if;

    if v_delta > 0 then
      -- 补发额落到该档最新一条记录上：流水合计 = 已发合计
      update public.challenge_attempt
         set reward = reward + v_delta
       where id = (
         select id from public.challenge_attempt
          where class = a.class and student_name = a.student_name
            and game_key = 'pi' and level_key = a.level_key
          order by created_at desc, id desc
          limit 1
       );
    elsif v_delta < 0 then
      -- 理论上不会出现（已发不会超过应发），仍按「从新到旧」回收，避免负余额
      for rec in
        select id, reward from public.challenge_attempt
         where class = a.class and student_name = a.student_name
           and game_key = 'pi' and level_key = a.level_key
           and reward > 0
         order by created_at desc, id desc
      loop
        exit when v_delta >= 0;
        v_take := least(rec.reward, -v_delta);
        update public.challenge_attempt set reward = reward - v_take where id = rec.id;
        v_delta := v_delta + v_take;
      end loop;
    end if;
  end if;

  -- 3.5 清掉这个学生该游戏的冷却，让他可以马上重玩
  delete from public.challenge_cooldown
   where class = a.class and student_name = a.student_name and game_key = a.game_key;

  -- 3.6 审计
  insert into public.challenge_attempt_delete_log(
    attempt_id, class, student_name, game_key, level_key, level_name,
    reward, refund, delta, detail, operator
  ) values (
    a.id, a.class, a.student_name, a.game_key, a.level_key, a.level_name,
    coalesce(a.reward, 0), v_refund, v_delta,
    jsonb_build_object(
      'done', a.done, 'total', a.total, 'correct', a.correct, 'wrong', a.wrong,
      'used_ms', a.used_ms, 'score', a.score, 'tier', a.tier, 'created_at', a.created_at,
      'scored_removed', v_scored
    ),
    nullif(v_g ->> 'uid', '')::uuid
  );

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = a.class and student_name = a.student_name;
  select coalesce(balance, 0) into v_bal
    from public.student_wallet
   where class = a.class and student_name = a.student_name;

  return jsonb_build_object(
    'ok', true,
    'attempt_id', a.id,
    'student_name', a.student_name,
    'game_key', a.game_key,
    'level_key', a.level_key,
    'refund', v_refund,
    'delta', v_delta,
    'scored_removed', v_scored,
    'xp', coalesce(v_xp, 0),
    'balance', coalesce(v_bal, 0)
  );
end;
$$;

revoke execute on function public.teacher_delete_challenge_attempt(uuid) from public, anon;
grant execute on function public.teacher_delete_challenge_attempt(uuid) to authenticated;

-- ------------------------------------------------------------
-- 4. 自检（整段执行会把下面两个结果依次打印，最后一个最常看）
-- ------------------------------------------------------------
select count(*) as 删除日志条数,
       coalesce(sum(refund), 0) as 累计回退星光,
       coalesce(sum(delta), 0) as 圆周率重算净额
  from public.challenge_attempt_delete_log;

select count(*) as 有奖励但缺流水的记录
  from public.challenge_attempt a
 where coalesce(a.reward, 0) <> 0
   and not exists (
     select 1 from public.xp_log x
      where x.source = 'star_game'
        and x.ref_id = public.xplog_ref_uuid('star_game', a.id::text)
   );
