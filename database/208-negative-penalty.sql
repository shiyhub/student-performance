-- ============================================================================
-- 208-negative-penalty.sql
--   负分机制：学生星光值允许被扣成负数（不封底）+ 教师「乱点扣分」入口
--
-- 背景：学生端可自行勾选表现提交（submit_today）；若有学生乱点，教师回退原记录
--       只是拿回本来就不该给的分，没有代价。本脚本提供：
--   1) 解除 student_info.xp >= 0 的约束（chk_student_xp），允许负分，不设下限；
--   2) star_adjust_xp 去掉 greatest(0, …) 截断：负差额可以真正扣成负分；
--   3) set_student_xp 允许教师手动设成负数（原来下限 0），便于纠正/兜底；
--   4) 新增 teacher_penalty_apply(班级, 学生, 扣分, 原因)：仅登录教师可调用，
--      额外扣分（可扣成负分），走 star_adjust_xp 统一入口：
--        · 星光值 / 累计获得 / 班级经验 / 宠物能量 同步回退；
--        · 写 xp_log（source = 'adjust'，负向流水，教师端「星光流水·教师调整」可见）；
--        · 写 xp_adjust_audit 审计记录；
--      recalc_all_xp 会把 source='adjust' 的流水（含负数）计入目标值，重算不会抹掉处罚。
--
--   前端约定：教师在各回退入口选「乱点回退/乱点扣分」，手动填额外扣分值（默认 5，
--   1~200 整数），先执行原有回退 RPC，再调用 teacher_penalty_apply。
--
--   前置：155（star_adjust_xp / set_student_xp）、137（xp_adjust_audit）、93（xp_log）
--   可重复执行（幂等）。执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- ============================================================================

-- ------------------------------------------------------------
-- 1. 解除星光值下限约束（允许负分，不设下限）
-- ------------------------------------------------------------
alter table public.student_info drop constraint if exists chk_student_xp;

-- ------------------------------------------------------------
-- 2. star_adjust_xp：允许把 xp 扣成负数（不再 greatest(0, …)）
--    其余逻辑与 155 完全一致：负差额同步回退累计获得与班级经验
-- ------------------------------------------------------------
create or replace function public.star_adjust_xp(
  p_class text, p_student text, p_delta int
) returns int
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_xp    int;
  v_after int;
  v_real  int;
  v_rate  int;
begin
  if coalesce(p_delta, 0) = 0 then return 0; end if;

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = p_class and student_name = p_student
   for update;

  if not found then return 0; end if;

  -- v208：不再截断为 0，允许扣成负分（不设下限）
  v_after := v_xp + p_delta;
  v_real  := v_after - v_xp;
  if v_real = 0 then return 0; end if;

  update public.student_info
     set xp = v_after,
         level = public.level_from_xp(v_after)
   where class = p_class and student_name = p_student;

  if v_real < 0 then
    update public.student_wallet
       set total_earned = greatest(0, coalesce(total_earned, 0) + v_real),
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

revoke execute on function public.star_adjust_xp(text, text, int) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 3. set_student_xp：教师手动调分允许负数（原下限 0 → 不设下限）
-- ------------------------------------------------------------
create or replace function public.set_student_xp(
  p_class text, p_student text, p_xp int, p_reason text default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_old int;
  v_new int;
  v_delta int;
  v_level int;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'reason', 'teacher_only');
  end if;

  select coalesce(xp, 0) into v_old
    from public.student_info
   where btrim(class) = btrim(coalesce(p_class, ''))
     and btrim(student_name) = btrim(coalesce(p_student, ''))
   for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- v208：允许负数（不再 greatest(0, …)）；上限仍 99999
  v_new   := least(99999, coalesce(p_xp, 0));
  v_delta := v_new - v_old;

  if v_delta <> 0 then
    perform public.star_adjust_xp(btrim(p_class), btrim(p_student), v_delta);

    insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
    values (btrim(p_class), btrim(p_student), 'adjust', gen_random_uuid(),
            '教师手动调整' ||
            case when nullif(btrim(coalesce(p_reason, '')), '') is null then ''
                 else '：' || btrim(p_reason) end ||
            '（' || v_old || '→' || v_new || '）',
            null, v_delta, public.xp_today());

    insert into public.xp_adjust_audit
      (class, student_name, xp_before, xp_after, delta, reason, operator_uid)
    values (btrim(p_class), btrim(p_student), v_old, v_new, v_delta,
            nullif(btrim(coalesce(p_reason, '')), ''), auth.uid());
  end if;

  select level into v_level from public.student_info
   where btrim(class) = btrim(p_class) and btrim(student_name) = btrim(p_student);

  return jsonb_build_object('ok', true, 'xp', v_new, 'level', v_level,
                            'delta', v_delta, 'xp_before', v_old);
end;
$$;

revoke execute on function public.set_student_xp(text, text, int, text) from public;
grant  execute on function public.set_student_xp(text, text, int, text) to authenticated;

-- ------------------------------------------------------------
-- 4. 乱点扣分（仅登录教师；额外扣分，可扣成负分）
--    p_points：本次额外扣多少星光值（1~200 整数，由教师在回退弹窗填写）
--    p_reason：原因/来源说明（如「乱点回退（日常表现）」）
-- ------------------------------------------------------------
create or replace function public.teacher_penalty_apply(
  p_class  text,
  p_student text,
  p_points int,
  p_reason text default ''
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_cls    text := btrim(coalesce(p_class, ''));
  v_stu    text := btrim(coalesce(p_student, ''));
  v_points int  := coalesce(p_points, 0);
  v_reason text := nullif(btrim(coalesce(p_reason, '')), '');
  v_before int;
  v_after  int;
  v_real   int;
  v_lbl    text;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'reason', 'teacher_only');
  end if;
  if v_points < 1 or v_points > 200 then
    return jsonb_build_object('ok', false, 'reason', 'bad_points');
  end if;
  if v_cls = '' or v_stu = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select coalesce(xp, 0) into v_before
    from public.student_info
   where btrim(class) = v_cls and btrim(student_name) = v_stu
   for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 统一入口：扣星光值（可成负分）、累计获得、班级经验、宠物能量同步
  v_real := public.star_adjust_xp(v_cls, v_stu, -v_points);
  v_after := v_before + coalesce(v_real, 0);

  if coalesce(v_real, 0) <> 0 then
    -- 负向流水（source='adjust'：教师端星光流水可查；recalc_all_xp 会保留 adjust 合计）
    v_lbl := '乱点扣分' || case when v_reason is null then '' else '：' || v_reason end;
    insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
    values (v_cls, v_stu, 'adjust', gen_random_uuid(), v_lbl, null, v_real, public.xp_today());

    insert into public.xp_adjust_audit
      (class, student_name, xp_before, xp_after, delta, reason, operator_uid)
    values (v_cls, v_stu, v_before, v_after, v_real, v_lbl, auth.uid());
  end if;

  return jsonb_build_object(
    'ok', true,
    'xp', v_after,
    'xp_before', v_before,
    'delta', coalesce(v_real, 0),
    'points', v_points,
    'reason', v_reason
  );
end;
$$;

revoke execute on function public.teacher_penalty_apply(text, text, int, text) from public, anon;
grant  execute on function public.teacher_penalty_apply(text, text, int, text) to authenticated;

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 自检（本次执行显示的就是这一条）
-- ------------------------------------------------------------
select jsonb_pretty(jsonb_build_object(
  'chk_student_xp 约束已移除', not exists (
    select 1 from pg_constraint
     where conrelid = 'public.student_info'::regclass and conname = 'chk_student_xp'
  ),
  'star_adjust_xp 不再截断为 0', (
    select prosrc not like '%greatest(0, v_xp + p_delta)%'
      from pg_proc where proname = 'star_adjust_xp' limit 1
  ),
  'set_student_xp 不再截断为 0', (
    select prosrc not like '%greatest(0, least(99999%'
      from pg_proc where proname = 'set_student_xp' limit 1
  ),
  'teacher_penalty_apply 已创建', exists (
    select 1 from pg_proc where proname = 'teacher_penalty_apply'
  ),
  '乱点扣分仅登录教师可调用', (
    not has_function_privilege('anon', 'public.teacher_penalty_apply(text,text,integer,text)', 'execute')
    and has_function_privilege('authenticated', 'public.teacher_penalty_apply(text,text,integer,text)', 'execute')
  ),
  '负分学生数（当前为负的，执行前后可对比）', (
    select count(*)::int from public.student_info where coalesce(xp, 0) < 0
  )
)) as 检查结果;
