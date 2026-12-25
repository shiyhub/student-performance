-- ============================================================
-- 122-top3-revocable.sql
--
-- ⚠ 本文件已作废，请勿执行。
--   它把班级前三做成了「不达标即撤销」的当期荣誉，与后续确定的口径不符。
--   现口径见 123-reset-achievements-star-top3.sql：
--     星光值 > 20 的学生按星光值实时排名，前三名解锁，且永久保留。
--   仅作历史记录留存。
--
-- 班级前三成就「永久保留」导致的误判修复
--
-- 问题：
--   121 把成就改成「只增不减」，用于保证成长/累计类成就不会因为
--   数据波动而消失。但班级前三（top3）是**当期荣誉**——它取决于
--   实时排名和星光值余额，会变。旧规则（只看排名 ≤ 3）下解锁过的
--   学生，记录被永久保留；即便星光值不足 20、排名掉出去，成就墙
--   仍然亮着。
--
-- 修复：
--   1) 一次性清理：删掉「按新规则不该达成」的历史 top3 记录
--      新规则 = rank_in_class ≤ 3 且 星光值余额 > 20
--   2) 重建 sync_student_achievements：top3 单独处理为可撤销
--      其余 23 枚成就保持「只增不减」
--
-- 可重复执行。执行位置：Supabase Dashboard → SQL Editor
-- ============================================================

-- ------------------------------------------------------------
-- 0. 先看现状（只读，可单独执行这一段）
--    列出所有已解锁 top3 的学生及其当前排名/星光值，
--    qualified = false 的就是要清理的记录。
-- ------------------------------------------------------------
-- select si.class,
--        si.student_name,
--        coalesce(sw.balance, 0) as star_balance,
--        coalesce((public.student_metrics(si.class, si.student_name) ->> 'rank_in_class')::int, 999) as rank_in_class,
--        sa.unlocked_at,
--        (coalesce((public.student_metrics(si.class, si.student_name) ->> 'rank_in_class')::int, 999) <= 3
--         and coalesce(sw.balance, 0) > 20) as qualified
--   from public.student_achievements sa
--   join public.student_info si on si.id = sa.student_id
--   left join public.student_wallet sw
--          on sw.class = si.class and sw.student_name = si.student_name
--  where sa.a_key = 'top3'
--  order by si.class, rank_in_class;

-- ------------------------------------------------------------
-- 1. 一次性清理不达标的 top3 记录
--    只动 a_key = 'top3' 一行，其余成就完全不受影响
-- ------------------------------------------------------------
delete from public.student_achievements sa
 where sa.a_key = 'top3'
   and not exists (
     select 1
       from public.student_info si
       left join public.student_wallet sw
              on sw.class = si.class and sw.student_name = si.student_name
      where si.id = sa.student_id
        and coalesce((public.student_metrics(si.class, si.student_name) ->> 'rank_in_class')::int, 999) <= 3
        and coalesce(sw.balance, 0) > 20
   );

-- ------------------------------------------------------------
-- 2. 重建结算函数：top3 可撤销，其余只增不减
-- ------------------------------------------------------------
create or replace function public.sync_student_achievements(p_sid uuid)
returns jsonb language plpgsql security definer set search_path = public as $func$
declare
  v_class   text;
  v_name    text;
  v_level   int;
  v_de      int := 0;
  v_zhi     int := 0;
  v_ti      int := 0;
  v_mei     int := 0;
  v_lao     int := 0;
  v_min     int := 0;
  v_bal     int := 0;
  v_earned  int := 0;
  m         jsonb;
  v_should  text[] := '{}';
  v_new     int := 0;
  v_revoked int := 0;
  v_top3    int := 0;
begin
  select class, student_name, level,
         coalesce(xp_de, 0), coalesce(xp_zhi, 0), coalesce(xp_ti, 0),
         coalesce(xp_mei, 0), coalesce(xp_lao, 0)
    into v_class, v_name, v_level, v_de, v_zhi, v_ti, v_mei, v_lao
    from public.student_info
   where id = p_sid;

  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  v_level := coalesce(v_level, 1);
  m := public.student_metrics(v_class, v_name);

  select coalesce(balance, 0), coalesce(total_earned, 0)
    into v_bal, v_earned
    from public.student_wallet
   where class = v_class and student_name = v_name;

  -- ── 启程 ──
  if coalesce((m->>'total_records')::int, 0) >= 1  then v_should := array_append(v_should, 'first_record'); end if;
  if coalesce((m->>'total_days')::int, 0)    >= 10 then v_should := array_append(v_should, 'days10'); end if;
  if coalesce((m->>'total_days')::int, 0)    >= 30 then v_should := array_append(v_should, 'days30'); end if;
  if coalesce((m->>'total_days')::int, 0)    >= 50 then v_should := array_append(v_should, 'days50'); end if;

  -- ── 学习 ──
  if coalesce((m->>'tasks_done')::int, 0)    >= 10 then v_should := array_append(v_should, 'tasks10'); end if;
  if coalesce((m->>'tasks_done')::int, 0)    >= 30 then v_should := array_append(v_should, 'tasks30'); end if;
  if coalesce((m->>'good_tasks')::int, 0)    >= 10 then v_should := array_append(v_should, 'good10'); end if;
  if coalesce((m->>'good_tasks')::int, 0)    >= 30 then v_should := array_append(v_should, 'good30'); end if;
  if coalesce((m->>'perfect_tasks')::int, 0) >= 5  then v_should := array_append(v_should, 'perfect5'); end if;
  if coalesce((m->>'perfect_tasks')::int, 0) >= 15 then v_should := array_append(v_should, 'perfect15'); end if;

  -- ── 五育 ──
  v_min := least(v_de, v_zhi, v_ti, v_mei, v_lao);
  if v_de  >= 100 then v_should := array_append(v_should, 'dim_de');  end if;
  if v_zhi >= 200 then v_should := array_append(v_should, 'dim_zhi'); end if;
  if v_ti  >= 100 then v_should := array_append(v_should, 'dim_ti');  end if;
  if v_mei >= 100 then v_should := array_append(v_should, 'dim_mei'); end if;
  if v_lao >= 100 then v_should := array_append(v_should, 'dim_lao'); end if;
  if v_min >= 50  then v_should := array_append(v_should, 'dim_all'); end if;

  -- ── 成长 ──
  if v_level >= 2 then v_should := array_append(v_should, 'level2'); end if;
  if v_level >= 3 then v_should := array_append(v_should, 'level3'); end if;
  if v_level >= 5 then v_should := array_append(v_should, 'level5'); end if;
  if v_level >= 7 then v_should := array_append(v_should, 'level7'); end if;

  -- ── 荣誉 ──
  if coalesce((m->>'active_records')::int, 0) >= 20 then v_should := array_append(v_should, 'active20'); end if;
  if coalesce(v_earned, 0) >= 100 then v_should := array_append(v_should, 'star100'); end if;
  if coalesce(v_earned, 0) >= 500 then v_should := array_append(v_should, 'star500'); end if;

  -- ── 班级前三：当期荣誉，达标保、不达标撤 ──
  --    与其余成就的「只增不减」区分：它取决于实时排名和余额，
  --    不撤会出现「掉出前三、星光值不足也永远亮着」的错误状态。
  if coalesce((m->>'rank_in_class')::int, 999) <= 3 and coalesce(v_bal, 0) > 20 then
    if not exists (
      select 1 from public.student_achievements
       where student_id = p_sid and a_key = 'top3'
    ) then
      insert into public.student_achievements(student_id, a_key)
      values (p_sid, 'top3')
      on conflict (student_id, a_key) do nothing;
      get diagnostics v_top3 = row_count;
    end if;
  else
    delete from public.student_achievements
     where student_id = p_sid
       and a_key = 'top3';
    get diagnostics v_revoked = row_count;
  end if;

  -- ── 其余成就：只增不减（一旦获得永久保留）──
  insert into public.student_achievements(student_id, a_key)
  select p_sid, k
    from unnest(v_should) as k
   where exists (select 1 from public.achievement_def d where d.key = k)
  on conflict (student_id, a_key) do nothing;
  get diagnostics v_new = row_count;

  return jsonb_build_object(
    'ok', true,
    'new_unlocked', v_new + v_top3,
    'revoked', v_revoked,
    'total_unlocked', (select count(*) from public.student_achievements where student_id = p_sid)
  );
end;
$func$;

revoke execute on function public.sync_student_achievements(uuid) from public;
grant  execute on function public.sync_student_achievements(uuid) to anon, authenticated;
