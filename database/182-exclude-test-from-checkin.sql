-- ============================================================
-- 182 · 测试学生不进学生端：班级打卡 / 名单接口剔除 is_test
-- ------------------------------------------------------------
-- 背景：测试学生（student_info.is_test = true）用于老师自测；
--       学生端不该出现他 —— 但他的 seat_grid 座位、打卡记录仍会混进学生端打卡点名
--       与「今日 N 人」统计，也会出现在教师端打卡管理记录里。
--
-- 本脚本（纯函数重定义，不动表、不动数据）：
--   1) get_checkin_day：打卡当日记录 / 人数剔除测试学生（学生端「今日 N 人」「已记」、
--      教师端「打卡管理 · 当天记录」共用此函数，改这里两端一起生效）
--   2) submit_checkin：提交打卡时跳过测试学生（计入 missing，不加分不写记录）
--   3) get_class_roster：姓名选择器/值日认领的后备名单剔除测试学生
--
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run（单事务）
-- 幂等：全部 create or replace，可重复执行。
-- 先后：需已执行过 55 / 140 / 147 / 156。
-- ============================================================

-- ------------------------------------------------------------
-- 1. 打卡当日记录：剔除测试学生
-- ------------------------------------------------------------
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
         -- v182：测试学生的打卡记录不计入当日名单与人数
         and not exists (
               select 1 from public.student_info si
                where btrim(si.class) = v_class
                  and btrim(si.student_name) = btrim(l.student_name)
                  and coalesce(si.is_test, false) = true)
       group by l.item_id
    ) g;

  return jsonb_build_object(
    'ok', true, 'class', v_class, 'date', v_date,
    'total', (select count(*)::int from public.checkin_log l
               where l.class = v_class and l.record_date = v_date
                 and not exists (
                       select 1 from public.student_info si
                        where btrim(si.class) = v_class
                          and btrim(si.student_name) = btrim(l.student_name)
                          and coalesce(si.is_test, false) = true)),
    'items', v_items
  );
end;
$$;

revoke execute on function public.get_checkin_day(text, date) from public;
grant  execute on function public.get_checkin_day(text, date) to anon, authenticated;

-- ------------------------------------------------------------
-- 2. 提交打卡：跳过测试学生（逐字沿用 156，只加 is_test 判定）
-- ------------------------------------------------------------
drop function if exists public.submit_checkin(text, uuid, text[], date);
create or replace function public.submit_checkin(
  p_class text,
  p_item_id uuid,
  p_students text[],
  p_date date default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class,''));
  v_claims text := current_setting('request.jwt.claims', true);
  v_role   text := 'anon';
  v_operator text := '';
  v_client text := coalesce(
    nullif(current_setting('request.headers', true), '')::jsonb ->> 'user-agent', '');
  v_today date := public.xp_today();
  v_date  date;
  v_item  public.checkin_item%rowtype;
  v_name  text;
  v_added int := 0;
  v_skip  int := 0;
  v_miss  int := 0;
  v_zero  int := 0;
  v_miss_names text[] := '{}';
  v_old_xp int;
  v_is_test boolean := false;
  v_ins uuid;
begin
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_class');
  end if;
  if p_students is null or array_length(p_students, 1) is null then
    return jsonb_build_object('ok', false, 'reason', 'no_students');
  end if;

  -- 调用者身份：anon = 学生页；authenticated = 教师/班委；空 = SQL 编辑器
  if coalesce(v_claims, '') <> '' then
    begin
      v_role := coalesce(v_claims::jsonb ->> 'role', 'anon');
      v_operator := case when v_role = 'anon' then 'anon'
                         else coalesce(v_claims::jsonb ->> 'sub', v_role) end;
    exception when others then
      v_role := 'anon'; v_operator := 'anon';
    end;
  else
    v_role := 'sql'; v_operator := 'sql';
  end if;

  -- 日期窗口：只有教师（authenticated）可以补录近 7 天，学生端永远是今天
  v_date := v_today;
  if p_date is not null and v_role <> 'anon' then
    if p_date between v_today - 7 and v_today then
      v_date := p_date;
    elsif p_date > v_today then
      return jsonb_build_object('ok', false, 'reason', 'date_locked',
        'message', '不能给未来日期打卡');
    else
      return jsonb_build_object('ok', false, 'reason', 'date_locked',
        'message', '只能补录最近 7 天');
    end if;
  end if;

  select * into v_item from public.checkin_item where id = p_item_id;
  if v_item.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_item');
  end if;
  if not v_item.enabled then
    return jsonb_build_object('ok', false, 'reason', 'item_disabled');
  end if;
  if coalesce(v_item.xp, 0) <= 0 then
    -- 0 分项只用于考勤统计，不许占用「今日已记」名额，也不写流水
    return jsonb_build_object('ok', false, 'reason', 'zero_xp',
      'message', '这项打卡没有设置星光值，不记入打卡');
  end if;

  for v_name in
    select distinct btrim(x) from unnest(p_students) x where btrim(coalesce(x,'')) <> ''
  loop
    v_is_test := false;
    v_old_xp := null;
    select coalesce(xp,0), coalesce(is_test, false) into v_old_xp, v_is_test
      from public.student_info
     where class = v_class and student_name = v_name
     limit 1;

    -- v182：不在名单 或 是测试学生 → 一律跳过（计入 missing）
    if v_old_xp is null or coalesce(v_is_test, false) then
      v_miss := v_miss + 1;
      v_miss_names := v_miss_names || v_name;
      continue;
    end if;

    v_ins := null;

    insert into public.checkin_log(class, record_date, item_id, item_name, dim, xp, student_name, operator, client)
    values (v_class, v_date, v_item.id, v_item.name, v_item.dim, v_item.xp, v_name, v_operator, v_client)
    on conflict (class, record_date, item_id, student_name) do nothing
    returning id into v_ins;

    if v_ins is null then
      v_skip := v_skip + 1;
      continue;
    end if;

    update public.student_info
       set xp     = greatest(0, coalesce(xp,0) + v_item.xp),
           xp_de  = greatest(0, coalesce(xp_de,0)  + case when v_item.dim = 'de'  then v_item.xp else 0 end),
           xp_zhi = greatest(0, coalesce(xp_zhi,0) + case when v_item.dim = 'zhi' then v_item.xp else 0 end),
           xp_ti  = greatest(0, coalesce(xp_ti,0)  + case when v_item.dim = 'ti'  then v_item.xp else 0 end),
           xp_mei = greatest(0, coalesce(xp_mei,0) + case when v_item.dim = 'mei' then v_item.xp else 0 end),
           xp_lao = greatest(0, coalesce(xp_lao,0) + case when v_item.dim = 'lao' then v_item.xp else 0 end),
           level  = public.level_from_xp(greatest(0, coalesce(xp,0) + v_item.xp))
     where class = v_class and student_name = v_name;

    v_added := v_added + 1;
    v_ins := null;
  end loop;

  return jsonb_build_object(
    'ok', true, 'date', v_date,
    'item', v_item.name, 'dim', v_item.dim, 'xp', v_item.xp,
    'added', v_added, 'skipped', v_skip, 'zero', v_zero,
    'missing', v_miss, 'missing_names', to_jsonb(v_miss_names),
    'as_role', v_role
  );
end;
$$;

revoke execute on function public.submit_checkin(text, uuid, text[], date) from public;
grant  execute on function public.submit_checkin(text, uuid, text[], date) to anon, authenticated;

-- ------------------------------------------------------------
-- 3. 班级名单（姓名选择器后备）：剔除测试学生
-- ------------------------------------------------------------
create or replace function public.get_class_roster(p_class text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_roster jsonb;
begin
  select coalesce(jsonb_agg(
           jsonb_build_object('student_name', i.student_name)
           order by i.student_name), '[]'::jsonb)
    into v_roster
    from public.student_info i
   where btrim(i.class) = btrim(p_class)
     and coalesce(i.is_test, false) = false;   -- v182：测试学生不进名单
  return v_roster;
end;
$$;

revoke execute on function public.get_class_roster(text) from public;
grant  execute on function public.get_class_roster(text) to anon, authenticated;

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 自检（只读）：近一次打卡日里，get_checkin_day 返回的名字仍含测试学生的项数，期望 0
-- ------------------------------------------------------------
select jsonb_build_object(
  'test_students', (select count(*)::int from public.student_info where coalesce(is_test, false)),
  'roster_has_test', (
    select exists (
      select 1 from jsonb_array_elements(public.get_class_roster(t.class)) r
        join public.student_info si on btrim(si.student_name) = (r ->> 'student_name')
       where btrim(si.class) = t.class and coalesce(si.is_test, false)
    )
    from (select btrim(class) as class from public.student_info group by btrim(class)
          order by count(*) desc limit 1) t),
  'day_test_leak_items', (
    select count(*)::int
      from (select l.class, max(l.record_date) as d from public.checkin_log l
             group by l.class order by max(l.record_date) desc limit 1) t,
           jsonb_array_elements(public.get_checkin_day(t.class, t.d) -> 'items') g
     where exists (
       select 1 from jsonb_array_elements_text(g -> 'names') nm
         join public.student_info si
           on btrim(si.student_name) = nm and btrim(si.class) = t.class
        where coalesce(si.is_test, false)))
) as self_check;
