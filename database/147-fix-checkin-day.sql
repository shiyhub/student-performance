-- ============================================================
-- 147-fix-checkin-day.sql
-- 修复界面报错：column g.item_name does not exist（错误码 42703）
--
-- 原因：140 号脚本里 get_checkin_day 的内层子查询把
--       max(l.item_name) 起了别名 name，外层却写成 g.item_name，
--       Postgres 找不到该列 → 每次调用必报错。
--       前端表现：教师端「班级打卡」的“当日记录”始终显示
--       “这一天还没有打卡记录”，学生端打卡页也拿不到当日汇总。
--
-- 影响范围：只重建一个只读函数，不动任何表、不动任何数据。
-- 执行顺序：直接单独执行本文件即可（需先执行过 140）。
-- 幂等：可重复执行。
-- ============================================================

create or replace function public.get_checkin_day(p_class text, p_date date default null)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class,''));
  v_date  date := coalesce(p_date, (now() at time zone 'Asia/Shanghai')::date);
  v_items jsonb;
begin
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_class');
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', g.item_id, 'name', g.name, 'dim', g.dim, 'xp', g.xp,
           'names', g.names, 'students', g.students, 'cnt', g.cnt
         ) order by g.name), '[]'::jsonb)
    into v_items
    from (
      select l.item_id,
             max(l.item_name) as name,          -- 打卡项名称的当时快照
             max(l.dim) as dim,
             max(l.xp) as xp,
             jsonb_agg(l.student_name order by l.student_name) as names,
             jsonb_agg(jsonb_build_object('id', l.id, 'name', l.student_name)
                       order by l.student_name) as students,
             count(*)::int as cnt
        from public.checkin_log l
       where l.class = v_class and l.record_date = v_date
       group by l.item_id
    ) g;

  return jsonb_build_object(
    'ok', true, 'class', v_class, 'date', v_date,
    'total', (select count(*)::int from public.checkin_log
               where class = v_class and record_date = v_date),
    'items', v_items
  );
end;
$$;

-- 授权保持不变（create or replace 不会清掉原有授权，这里再显式写一次以防万一）
revoke execute on function public.get_checkin_day(text, date) from public;
grant  execute on function public.get_checkin_day(text, date) to anon, authenticated;

-- ------------------------------------------------------------
-- 自检：拿最近一天有打卡记录的班级真调一次函数
--   期望：调用成功 = true，打卡项数 ≥ 1
--   若 checkin_log 还没有数据，会返回一条提示，属正常
-- ------------------------------------------------------------
select coalesce(
  (select jsonb_build_object(
            '调用成功', true,
            '班级', t.class,
            '日期', t.d,
            '打卡项数', jsonb_array_length(public.get_checkin_day(t.class, t.d) -> 'items'),
            '记录条数', (public.get_checkin_day(t.class, t.d) ->> 'total')::int)
     from (select class, max(record_date) as d
             from public.checkin_log
            group by class
            order by max(record_date) desc
            limit 1) t),
  jsonb_build_object('调用成功', true, '提示', 'checkin_log 还没有打卡记录，函数已修好，等有打卡后再看')
) as "自检";
