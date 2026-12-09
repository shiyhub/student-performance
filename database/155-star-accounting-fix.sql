-- ============================================================
-- 155 · 星光值「账目正确性」修复
-- ------------------------------------------------------------
-- 对应审计报告 A1/A2/A3/A4/A5/A6/A7/A8/A9/A10/A11/A13/A14
--   1. 统一回退入口 star_adjust_xp（负差额同时回退累计获得与班级经验）
--   2. 表现项分值快照（xp/dim 写进 daily_record.behavior.items）
--   3. 同一标签的多个二级选项按「标签 + 选项」分别计分
--   4. 一键重算改为「算目标值 → 只写净差额」，并重建日常/考试流水
--   5. 试卷保存幂等、考试加减分同步等级、手动任务退款按当初实发
--   6. 标签被删除时按 0 计（不再凭空给 2 分）
--   7. 默写断网兜底按进度结算；日常唯一索引失败直接报错
--
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run（单事务，失败全回滚）
-- 可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.daily_record') is null then
    raise exception '缺少 public.daily_record，请先执行基础脚本';
  end if;
  if to_regprocedure('public.xp_today()') is null then
    raise exception '缺少 public.xp_today()，请先执行 137-exam-star-reconcile.sql';
  end if;
  if to_regprocedure('public.level_from_xp(integer)') is null then
    raise exception '缺少 public.level_from_xp(int)，请先执行 08-level-exam.sql';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 统一的星光值调整入口（正负都走这里）
--    正差额：109 触发器同步钱包累计获得与班级经验，这里只改 xp
--    负差额：触发器只扣可消费余额，累计获得 / 班级经验必须在这里补齐
--    返回「真正生效的差额」（xp 不会被扣成负数）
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

  v_after := greatest(0, v_xp + p_delta);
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

-- 154 的 challenge_adjust_xp 改为同一实现，保持既有调用方不变
create or replace function public.challenge_adjust_xp(
  p_class text, p_student text, p_delta int
) returns int
language sql
security definer
set search_path to 'public'
as $$
  select public.star_adjust_xp(p_class, p_student, p_delta);
$$;

revoke execute on function public.challenge_adjust_xp(text, text, int) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 2. 表现项取值：优先用写入时的快照（xp / dim 字段）
--    标签已被删除且没有快照 → 0（旧口径会凭空给 2 分）
-- ------------------------------------------------------------
create or replace function public.record_item_xp(p_it jsonb)
returns int
language plpgsql
stable
as $$
declare
  v int;
begin
  if p_it is null or jsonb_typeof(p_it) <> 'object' then return 0; end if;
  if (p_it ? 'xp') and coalesce(p_it ->> 'xp', '') ~ '^-?[0-9]+$' then
    return greatest(0, (p_it ->> 'xp')::int);
  end if;
  select t.xp_value into v
    from public.behavior_tags t
   where t.id::text = (p_it ->> 'id');
  return greatest(0, coalesce(v, 0));
end;
$$;

create or replace function public.record_item_dim(p_it jsonb)
returns text
language plpgsql
stable
as $$
declare
  v text;
begin
  if p_it is null or jsonb_typeof(p_it) <> 'object' then return 'zhi'; end if;
  if coalesce(p_it ->> 'dim', '') in ('de', 'zhi', 'ti', 'mei', 'lao') then
    return p_it ->> 'dim';
  end if;
  select t.dim into v from public.behavior_tags t where t.id::text = (p_it ->> 'id');
  if coalesce(v, '') in ('de', 'zhi', 'ti', 'mei', 'lao') then return v; end if;
  return 'zhi';
end;
$$;

-- 给每个条目盖上「这一刻的分值与维度」，之后改标签价不影响历史记录
create or replace function public.record_items_stamp(p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_out jsonb := '[]'::jsonb;
  v_it  jsonb;
  v_xp  int;
  v_dim text;
begin
  for v_it in
    select e from jsonb_array_elements(
             case when jsonb_typeof(p_items) = 'array' then p_items else '[]'::jsonb end) e
     where e is distinct from 'null'::jsonb
  loop
    -- 已经有快照的条目一律保留原值（改标签价 / 合并旧记录都不许追改历史）
    if (v_it ? 'xp') and coalesce(v_it ->> 'xp', '') ~ '^-?[0-9]+$' then
      v_out := v_out || jsonb_build_array(v_it);
      continue;
    end if;

    select t.xp_value, coalesce(nullif(t.dim, ''), 'zhi')
      into v_xp, v_dim
      from public.behavior_tags t
     where t.id::text = (coalesce(v_it ->> 'id', ''));

    if v_xp is null then
      -- 标签不存在：保留原样（算分时为 0），不要写虚假快照
      v_out := v_out || jsonb_build_array(v_it);
      continue;
    end if;

    if coalesce(v_dim, '') not in ('de', 'zhi', 'ti', 'mei', 'lao') then v_dim := 'zhi'; end if;
    v_out := v_out || jsonb_build_array(
      v_it || jsonb_build_object('xp', greatest(0, v_xp), 'dim', v_dim));
  end loop;
  return v_out;
end;
$$;

revoke execute on function public.record_items_stamp(jsonb) from public, anon, authenticated;

-- 任何写入 daily_record 的路径（学生提交 / 教师补录 / 合并）都自动盖快照
create or replace function public.daily_record_stamp()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if new.behavior is not null
     and jsonb_typeof(new.behavior) = 'object'
     and jsonb_typeof(new.behavior -> 'items') = 'array' then
    new.behavior := jsonb_set(new.behavior, '{items}',
                              public.record_items_stamp(new.behavior -> 'items'), true);
  end if;
  return new;
end;
$$;

drop trigger if exists trg_daily_record_stamp on public.daily_record;
create trigger trg_daily_record_stamp
  before insert or update of behavior on public.daily_record
  for each row execute function public.daily_record_stamp();

-- ------------------------------------------------------------
-- 3. 算分：沿用快照口径（全链路唯一入口）
-- ------------------------------------------------------------
create or replace function public.record_items_agg(p_items jsonb)
returns jsonb
language plpgsql
stable
as $$
declare
  v_it jsonb;
  v_xp int; v_dim text;
  v_sum int := 0;
  v_de int := 0; v_zhi int := 0; v_ti int := 0; v_mei int := 0; v_lao int := 0;
begin
  for v_it in
    select e from jsonb_array_elements(
             case when jsonb_typeof(p_items) = 'array' then p_items else '[]'::jsonb end) e
     where e is distinct from 'null'::jsonb
  loop
    v_xp  := public.record_item_xp(v_it);
    v_dim := public.record_item_dim(v_it);
    v_sum := v_sum + v_xp;
    case v_dim
      when 'de'  then v_de  := v_de  + v_xp;
      when 'ti'  then v_ti  := v_ti  + v_xp;
      when 'mei' then v_mei := v_mei + v_xp;
      when 'lao' then v_lao := v_lao + v_xp;
      else            v_zhi := v_zhi + v_xp;
    end case;
  end loop;
  return jsonb_build_object('xp', v_sum, 'de', v_de, 'zhi', v_zhi,
                            'ti', v_ti, 'mei', v_mei, 'lao', v_lao);
end;
$$;

comment on function public.record_items_agg(jsonb)
  is '一组表现项应得星光值（总+五维），优先用条目快照，全链路唯一算分口径';

-- ------------------------------------------------------------
-- 4. 清洗：同一标签的多个二级选项各自保留（A4/A5）
--    去重键从 id 改为 id + value；无选项标签（value 为空）行为不变
-- ------------------------------------------------------------
create or replace function public.record_items_clean(
  p_items jsonb, p_class text, p_student text, p_date date, p_source text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_it jsonb;
  v_tid text;
  v_key text;
  v_out jsonb := '[]'::jsonb;
  v_drop jsonb := '[]'::jsonb;
  v_seen text[] := '{}';
begin
  for v_it in
    select e from jsonb_array_elements(
             case when jsonb_typeof(p_items) = 'array' then p_items else '[]'::jsonb end)
                  with ordinality as t(e, ord)
     where e is distinct from 'null'::jsonb
     order by ord desc
  loop
    v_tid := nullif(btrim(coalesce(v_it ->> 'id', '')), '');
    if v_tid is null then
      v_drop := v_drop || jsonb_build_array(v_it);
      continue;
    end if;
    if not exists (select 1 from public.behavior_tags t where t.id::text = v_tid) then
      v_drop := v_drop || jsonb_build_array(v_it);
      perform public.log_xp_anomaly(p_class, p_student, p_date, p_source, 'missing_tag',
        '提交的记录引用了已不存在的表现标签（该项已忽略、未加分）',
        jsonb_build_object('tag_id', v_tid, 'label', v_it ->> 'label',
                           'category', v_it ->> 'category'));
      continue;
    end if;
    -- v234：多选二级选项 = 多条分值，去重键必须带上 value
    v_key := v_tid || chr(1) || coalesce(v_it ->> 'value', '');
    if v_key = any(v_seen) then
      v_drop := v_drop || jsonb_build_array(v_it);
      continue;
    end if;
    v_seen := v_seen || v_key;
    v_out := jsonb_build_array(v_it) || v_out;   -- 逆序读、正序出
  end loop;
  return jsonb_build_object('items', v_out, 'dropped', v_drop,
                            'dropped_count', jsonb_array_length(v_drop));
end;
$$;

revoke execute on function public.record_items_clean(jsonb, text, text, date, text) from public, anon;
grant  execute on function public.record_items_clean(jsonb, text, text, date, text) to authenticated;

-- ------------------------------------------------------------
-- 5. 日常表现写入触发器：算分用快照，回退走 star_adjust_xp
--    （保留 submit_today 合并路径的 app.skip_record_xp 开关）
-- ------------------------------------------------------------
create or replace function public.apply_record_xp()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_rec   jsonb;
  v_old   jsonb;
  v_new_a jsonb;
  v_old_a jsonb;
  v_delta int;
  v_d2 int; v_dz int; v_dt int; v_dm int; v_dl int;
  v_xp    int;
begin
  if tg_op = 'UPDATE' and current_setting('app.skip_record_xp', true) = 'on' then
    return new;
  end if;

  v_rec := case when tg_op = 'DELETE' then old.behavior else new.behavior end;
  v_new_a := public.record_items_agg(v_rec -> 'items');

  v_delta := coalesce((v_new_a ->> 'xp')::int, 0);
  v_d2 := coalesce((v_new_a ->> 'de')::int, 0);
  v_dz := coalesce((v_new_a ->> 'zhi')::int, 0);
  v_dt := coalesce((v_new_a ->> 'ti')::int, 0);
  v_dm := coalesce((v_new_a ->> 'mei')::int, 0);
  v_dl := coalesce((v_new_a ->> 'lao')::int, 0);

  if tg_op = 'UPDATE' then
    v_old := old.behavior;
    v_old_a := public.record_items_agg(v_old -> 'items');
    v_delta := v_delta - coalesce((v_old_a ->> 'xp')::int, 0);
    v_d2 := v_d2 - coalesce((v_old_a ->> 'de')::int, 0);
    v_dz := v_dz - coalesce((v_old_a ->> 'zhi')::int, 0);
    v_dt := v_dt - coalesce((v_old_a ->> 'ti')::int, 0);
    v_dm := v_dm - coalesce((v_old_a ->> 'mei')::int, 0);
    v_dl := v_dl - coalesce((v_old_a ->> 'lao')::int, 0);
  elsif tg_op = 'DELETE' then
    v_delta := -v_delta; v_d2 := -v_d2; v_dz := -v_dz;
    v_dt := -v_dt; v_dm := -v_dm; v_dl := -v_dl;
  end if;

  if tg_op = 'DELETE' then
    delete from public.xp_log where ref_id = old.id and source = 'daily';
  end if;

  if tg_op = 'UPDATE' then
    delete from public.xp_log where ref_id = new.id and source = 'daily';
  end if;

  if v_delta = 0 then
    return case when tg_op = 'DELETE' then old else new end;
  end if;

  -- 五维按差额单独平移；总经验走统一入口（负差额会同步回退累计获得与班级经验）
  update public.student_info
     set xp_de  = greatest(0, coalesce(xp_de, 0)  + v_d2),
         xp_zhi = greatest(0, coalesce(xp_zhi, 0) + v_dz),
         xp_ti  = greatest(0, coalesce(xp_ti, 0)  + v_dt),
         xp_mei = greatest(0, coalesce(xp_mei, 0) + v_dm),
         xp_lao = greatest(0, coalesce(xp_lao, 0) + v_dl)
   where class = (case when tg_op = 'DELETE' then old.class else new.class end)
     and student_name = (case when tg_op = 'DELETE' then old.student_name else new.student_name end);

  perform public.star_adjust_xp(
    case when tg_op = 'DELETE' then old.class else new.class end,
    case when tg_op = 'DELETE' then old.student_name else new.student_name end,
    v_delta);

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = (case when tg_op = 'DELETE' then old.class else new.class end)
     and student_name = (case when tg_op = 'DELETE' then old.student_name else new.student_name end);

  return case when tg_op = 'DELETE' then old else new end;
end;
$function$;

-- 确保日常记录的加分触发器只有一套（INS / DEL / UPD），与 102 号最终状态一致
drop trigger if exists trg_apply_record_xp     on public.daily_record;
drop trigger if exists trg_apply_record_xp_ins on public.daily_record;
drop trigger if exists trg_apply_record_xp_del on public.daily_record;
drop trigger if exists trg_apply_record_xp_upd on public.daily_record;

create trigger trg_apply_record_xp_ins after insert on public.daily_record
  for each row execute function public.apply_record_xp();
create trigger trg_apply_record_xp_del after delete on public.daily_record
  for each row execute function public.apply_record_xp();
create trigger trg_apply_record_xp_upd after update of behavior on public.daily_record
  for each row execute function public.apply_record_xp();

-- 流水触发器：同样用快照，缺标签记 0（不再按 2 分）
create or replace function public.daily_record_xp_log()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_items jsonb;
  v_it jsonb;
  v_xp int;
  v_dim text;
  v_lbl text;
begin
  if tg_op = 'DELETE' then
    delete from public.xp_log where source = 'daily' and ref_id = old.id;
    return old;
  end if;
  if tg_op = 'UPDATE' and current_setting('app.skip_record_xp', true) = 'on' then
    return new;
  end if;

  if tg_op = 'UPDATE' then
    delete from public.xp_log where source = 'daily' and ref_id = new.id;
  end if;

  v_items := case when jsonb_typeof(new.behavior -> 'items') = 'array'
                  then new.behavior -> 'items' else '[]'::jsonb end;

  for v_it in select e from jsonb_array_elements(v_items) e where e is distinct from 'null'::jsonb loop
    v_xp := public.record_item_xp(v_it);
    if v_xp <= 0 then continue; end if;
    v_dim := public.record_item_dim(v_it);
    v_lbl := coalesce((select t.label from public.behavior_tags t where t.id::text = (v_it ->> 'id')),
                      nullif(v_it ->> 'label', ''), '表现记录');
    insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
    values (new.class, new.student_name, 'daily', new.id,
            v_lbl || case when coalesce(v_it ->> 'value', '') <> '' then '：' || (v_it ->> 'value') else '' end,
            v_dim, v_xp, new.record_date)
    on conflict (source, ref_id, label) do update set xp = excluded.xp, dim = excluded.dim;
  end loop;
  return new;
end;
$$;

drop trigger if exists trg_daily_record_xp_log on public.daily_record;
create trigger trg_daily_record_xp_log
  after insert or update of behavior on public.daily_record
  for each row execute function public.daily_record_xp_log();

-- ------------------------------------------------------------
-- 6. submit_today：多选项按份计分 + 合并键改成 id+value + 支持补录日期
-- ------------------------------------------------------------
drop function if exists public.submit_today(text, text, text, jsonb);
create or replace function public.submit_today(
  p_class text, p_student text, p_mood text, p_items jsonb, p_date date default null)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_today date := public.xp_today();
  v_day   date;
  v_sem text;
  v_sid uuid;
  v_xp int; v_xp_before int;
  v_old public.daily_record%rowtype;
  v_old_items jsonb;
  v_clean jsonb; v_items jsonb;
  v_dropped int := 0;
  v_in_cnt int := 0;
  v_merged jsonb;
  v_old_agg jsonb; v_new_agg jsonb;
  v_delta int;
  v_d2 int; v_dz int; v_dt int; v_dm int; v_dl int;
  v_it jsonb; v_xp_one int; v_dim2 text; v_lbl text;
  v_rec_id uuid;
  v_late boolean := false;
begin
  perform pg_advisory_xact_lock(hashtext('submit_today:' || btrim(p_class) || ':' || btrim(p_student)));

  -- 补录日期：只允许最近 3 天（离线队列重放用），更早/未来一律按今天
  v_day := v_today;
  if p_date is not null then
    if p_date between v_today - 3 and v_today then
      v_day := p_date;
      v_late := (p_date <> v_today);
    end if;
  end if;

  v_sem := case
    when to_char(v_day, 'MM-DD') >= '09-01' then to_char(v_day, 'YYYY') || '秋'
    when to_char(v_day, 'MM-DD') >= '01-08' then to_char(v_day, 'YYYY') || '春'
    else to_char(v_day - interval '1 year', 'YYYY') || '秋'
  end;

  select id, xp into v_sid, v_xp
    from public.student_info
   where btrim(class) = btrim(p_class) and btrim(student_name) = btrim(p_student)
   limit 1 for update;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 清洗（去 null / 丢未知标签 / 同标签同取值只留最后一次）
  v_clean := public.record_items_clean(p_items, btrim(p_class), btrim(p_student), v_day, 'daily');
  v_items := v_clean -> 'items';
  v_dropped := coalesce((v_clean ->> 'dropped_count')::int, 0);

  -- 历史唯一标签：同标签同取值历史上打过就跳过
  v_in_cnt := coalesce(jsonb_array_length(v_items), 0);
  select coalesce(jsonb_agg(it), '[]'::jsonb) into v_items
    from jsonb_array_elements(v_items) it
   where not exists (
           select 1
             from public.behavior_tags bt
            where bt.id::text = (it ->> 'id')
              and bt.history_unique is not false
              and exists (
                    select 1 from public.daily_record dr,
                           lateral jsonb_array_elements(
                             case when jsonb_typeof(dr.behavior -> 'items') = 'array'
                                  then dr.behavior -> 'items' else '[]'::jsonb end) di
                     where btrim(dr.class) = btrim(p_class)
                       and btrim(dr.student_name) = btrim(p_student)
                       and di ->> 'id' = (it ->> 'id')
                       and coalesce(di ->> 'value', '') = coalesce(it ->> 'value', '')
                  )
         );

  if coalesce(jsonb_array_length(v_items), 0) = 0 then
    return jsonb_build_object('ok', false,
      'reason', case when v_in_cnt > 0 then 'duplicated' else 'empty_items' end,
      'dropped', v_dropped);
  end if;

  -- 盖分值快照（此后改标签价不影响这一条）
  v_items := public.record_items_stamp(v_items);

  perform public.log_item_anomalies(btrim(p_class), btrim(p_student), v_day, 'daily', v_items);

  select * into v_old
    from public.daily_record
   where btrim(class) = btrim(p_class) and btrim(student_name) = btrim(p_student)
     and record_date = v_day;

  if v_old.id is not null then
    v_old_items := case when jsonb_typeof(v_old.behavior -> 'items') = 'array'
                        then v_old.behavior -> 'items' else '[]'::jsonb end;

    -- 合并口径：同一「标签 + 取值」以本次提交为准，不同取值各自保留
    select coalesce(jsonb_agg(it), '[]'::jsonb) into v_merged
      from (
        select it from jsonb_array_elements(v_old_items) it
         where it is distinct from 'null'::jsonb
           and (coalesce(it ->> 'id', '') || chr(1) || coalesce(it ->> 'value', '')) not in (
                 select coalesce(n ->> 'id', '') || chr(1) || coalesce(n ->> 'value', '')
                   from jsonb_array_elements(v_items) n)
        union all
        select it from jsonb_array_elements(v_items) it
      ) x;

    v_old_agg := public.record_items_agg(v_old_items);
    v_new_agg := public.record_items_agg(v_merged);
    v_delta := coalesce((v_new_agg ->> 'xp')::int, 0) - coalesce((v_old_agg ->> 'xp')::int, 0);
    v_d2 := coalesce((v_new_agg ->> 'de')::int, 0)  - coalesce((v_old_agg ->> 'de')::int, 0);
    v_dz := coalesce((v_new_agg ->> 'zhi')::int, 0) - coalesce((v_old_agg ->> 'zhi')::int, 0);
    v_dt := coalesce((v_new_agg ->> 'ti')::int, 0)  - coalesce((v_old_agg ->> 'ti')::int, 0);
    v_dm := coalesce((v_new_agg ->> 'mei')::int, 0) - coalesce((v_old_agg ->> 'mei')::int, 0);
    v_dl := coalesce((v_new_agg ->> 'lao')::int, 0) - coalesce((v_old_agg ->> 'lao')::int, 0);

    perform set_config('app.skip_record_xp', 'on', true);
    update public.daily_record
       set behavior = jsonb_build_object('mood', p_mood, 'items', v_merged),
           semester = coalesce(v_old.semester, v_sem),
           create_at = now()
     where id = v_old.id
    returning id into v_rec_id;
    perform set_config('app.skip_record_xp', 'off', true);

    if v_delta <> 0 or v_d2 <> 0 or v_dz <> 0 or v_dt <> 0 or v_dm <> 0 or v_dl <> 0 then
      update public.student_info
         set xp_de  = greatest(0, coalesce(xp_de, 0)  + v_d2),
             xp_zhi = greatest(0, coalesce(xp_zhi, 0) + v_dz),
             xp_ti  = greatest(0, coalesce(xp_ti, 0)  + v_dt),
             xp_mei = greatest(0, coalesce(xp_mei, 0) + v_dm),
             xp_lao = greatest(0, coalesce(xp_lao, 0) + v_dl)
       where id = v_sid;
      if v_delta <> 0 then
        perform public.star_adjust_xp(btrim(p_class), btrim(p_student), v_delta);
      end if;
    end if;

    select coalesce(xp, 0) into v_xp from public.student_info where id = v_sid;

    -- 重建当天流水（用快照分值，保证 流水合计 = 本次记录应得）
    delete from public.xp_log where source = 'daily' and ref_id = v_rec_id;
    for v_it in select e from jsonb_array_elements(v_merged) e where e is distinct from 'null'::jsonb loop
      v_xp_one := public.record_item_xp(v_it);
      if v_xp_one <= 0 then continue; end if;
      v_dim2 := public.record_item_dim(v_it);
      v_lbl  := coalesce((select t.label from public.behavior_tags t where t.id::text = (v_it ->> 'id')),
                         nullif(v_it ->> 'label', ''), '表现记录');
      insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
      values (btrim(p_class), btrim(p_student), 'daily', v_rec_id,
              v_lbl || case when coalesce(v_it ->> 'value', '') <> '' then '：' || (v_it ->> 'value') else '' end,
              v_dim2, v_xp_one, v_day)
      on conflict (source, ref_id, label) do update set xp = excluded.xp, dim = excluded.dim;
    end loop;

    return jsonb_build_object('ok', true, 'merged', true, 'xp_delta', v_delta,
                              'xp', v_xp, 'level', public.level_from_xp(v_xp),
                              'dropped', v_dropped, 'date', v_day, 'late', v_late);
  end if;

  -- 新增路径：INSERT 触发器按同口径加分，这里只做增量校验 + 写流水
  v_new_agg := public.record_items_agg(v_items);
  v_xp_before := v_xp;

  insert into public.daily_record (class, student_name, record_date, semester, self_evaluation, behavior)
  values (btrim(p_class), btrim(p_student), v_day, v_sem, null,
          jsonb_build_object('mood', p_mood, 'items', v_items))
  returning id into v_rec_id;

  select xp into v_xp from public.student_info where id = v_sid;

  if (v_xp - v_xp_before) <> coalesce((v_new_agg ->> 'xp')::int, 0) then
    perform public.log_xp_anomaly(btrim(p_class), btrim(p_student), v_day, 'daily', 'xp_mismatch',
      '提交后星光值增量与表现项应得不符（疑似加分链路异常：双计或漏计）',
      jsonb_build_object('expected', coalesce((v_new_agg ->> 'xp')::int, 0),
                         'actual', v_xp - v_xp_before, 'record_id', v_rec_id));
  end if;

  for v_it in select e from jsonb_array_elements(v_items) e where e is distinct from 'null'::jsonb loop
    v_xp_one := public.record_item_xp(v_it);
    if v_xp_one <= 0 then continue; end if;
    v_dim2 := public.record_item_dim(v_it);
    v_lbl  := coalesce((select t.label from public.behavior_tags t where t.id::text = (v_it ->> 'id')),
                       nullif(v_it ->> 'label', ''), '表现记录');
    insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
    values (btrim(p_class), btrim(p_student), 'daily', v_rec_id,
            v_lbl || case when coalesce(v_it ->> 'value', '') <> '' then '：' || (v_it ->> 'value') else '' end,
            v_dim2, v_xp_one, v_day)
    on conflict (source, ref_id, label) do update set xp = excluded.xp, dim = excluded.dim;
  end loop;

  return jsonb_build_object('ok', true, 'merged', false,
                            'xp_delta', coalesce((v_new_agg ->> 'xp')::int, 0),
                            'xp', v_xp, 'level', public.level_from_xp(v_xp),
                            'dropped', v_dropped, 'date', v_day, 'late', v_late);
end;
$function$;

revoke execute on function public.submit_today(text, text, text, jsonb, date) from public;
grant  execute on function public.submit_today(text, text, text, jsonb, date) to anon, authenticated;

-- ------------------------------------------------------------
-- 7. 会回退星光值的路径统一走 star_adjust_xp
-- ------------------------------------------------------------
-- 7.1 撤销打卡
create or replace function public.cancel_checkin(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g    jsonb := public.shop_admin_guard();
  v_row  public.checkin_log%rowtype;
  v_new  int;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into v_row from public.checkin_log where id = p_id for update;
  if v_row.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_record');
  end if;

  delete from public.checkin_log where id = p_id;

  update public.student_info
     set xp_de  = greatest(0, coalesce(xp_de, 0)  - case when v_row.dim = 'de'  then v_row.xp else 0 end),
         xp_zhi = greatest(0, coalesce(xp_zhi, 0) - case when v_row.dim = 'zhi' then v_row.xp else 0 end),
         xp_ti  = greatest(0, coalesce(xp_ti, 0)  - case when v_row.dim = 'ti'  then v_row.xp else 0 end),
         xp_mei = greatest(0, coalesce(xp_mei, 0) - case when v_row.dim = 'mei' then v_row.xp else 0 end),
         xp_lao = greatest(0, coalesce(xp_lao, 0) - case when v_row.dim = 'lao' then v_row.xp else 0 end)
   where class = v_row.class and student_name = v_row.student_name;

  perform public.star_adjust_xp(v_row.class, v_row.student_name, -v_row.xp);

  select coalesce(xp, 0) into v_new
    from public.student_info where class = v_row.class and student_name = v_row.student_name;

  return jsonb_build_object('ok', true, 'student', v_row.student_name,
                            'item', v_row.item_name, 'xp', v_row.xp, 'xp_now', coalesce(v_new, 0));
end;
$$;

revoke execute on function public.cancel_checkin(uuid) from public, anon;
grant  execute on function public.cancel_checkin(uuid) to authenticated;

-- 7.2 教师手动调整：负差额同步回退累计获得与班级经验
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

  v_new   := greatest(0, least(99999, coalesce(p_xp, 0)));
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

-- 7.3 取消挑战填报（加行锁，回退走统一入口）
create or replace function public.cancel_challenge_submission(p_submission_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_s       public.challenge_submission%rowtype;
  v_t       public.challenge_task%rowtype;
  v_done    int[] := '{}';
  v_removed int[] := '{}';
  v_newdone int[] := '{}';
  v_gain    int := 0;
  v_lv      int;
  v_col     text;
  v_total   int;
  v_done_cnt int;
begin
  select * into v_s from public.challenge_submission
   where id = p_submission_id and status = 'active'
   for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '填报记录不存在或已取消');
  end if;

  select * into v_t from public.challenge_task where id = v_s.challenge_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '对应挑战不存在');
  end if;

  select coalesce(array_agg((e#>>'{}')::int), '{}')
    into v_removed
    from jsonb_array_elements(coalesce(v_s.levels, '[]'::jsonb)) e
   where (e#>>'{}') ~ '^-?[0-9]+$';

  select coalesce(array_agg((e#>>'{}')::int), '{}')
    into v_done
    from jsonb_array_elements(coalesce(v_t.done_levels, '[]'::jsonb)) e
   where (e#>>'{}') ~ '^-?[0-9]+$';
  v_newdone := array(
    select distinct x from unnest(v_done) x
     where not (x = any(v_removed))
     order by 1
  );
  v_done_cnt := cardinality(v_newdone);
  v_total := (select count(*)::int from jsonb_array_elements(coalesce(v_t.levels, '[]'::jsonb)));

  v_gain := coalesce(v_s.xp, 0);
  if v_gain > 0 then
    v_col := case v_s.dim
               when 'de'  then 'xp_de'
               when 'zhi' then 'xp_zhi'
               when 'ti'  then 'xp_ti'
               when 'mei' then 'xp_mei'
               when 'lao' then 'xp_lao'
               else 'xp_zhi'
             end;
    execute format('update public.student_info set %I = greatest(0, coalesce(%I, 0) - $1) where class = $2 and student_name = $3',
                   v_col, v_col) using v_gain, v_s.class, v_s.student_name;
    perform public.star_adjust_xp(v_s.class, v_s.student_name, -v_gain);
  end if;

  update public.challenge_task
     set done_levels = to_jsonb(v_newdone),
         max_level = coalesce((select max(x) from unnest(v_newdone) x), 0),
         status = case when v_done_cnt >= v_total and v_total > 0 then 'done'
                       else 'pending' end
   where id = v_t.id;

  update public.challenge_submission
     set status = 'cancelled'
   where id = p_submission_id;

  delete from public.xp_log where ref_id = p_submission_id and source = 'challenge';

  select level into v_lv from public.student_info
   where class = v_s.class and student_name = v_s.student_name;

  return jsonb_build_object(
    'ok', true, 'refund_xp', v_gain, 'level', v_lv,
    'removed_levels', to_jsonb(v_removed),
    'done_count', v_done_cnt, 'total_count', v_total,
    'status', case when v_done_cnt >= v_total and v_total > 0 then 'done' else 'pending' end
  );
end;
$$;

revoke execute on function public.cancel_challenge_submission(uuid) from public;
grant  execute on function public.cancel_challenge_submission(uuid) to anon, authenticated;

-- 7.4 删除个人任务
create or replace function public.delete_personal_task(p_task_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_t       public.personal_task%rowtype;
  v_refund  int := 0;
  v_lv      int;
  v_col     text;
begin
  select * into v_t from public.personal_task where id = p_task_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '任务不存在或已删除');
  end if;

  if v_t.status = 'done' then
    v_refund := coalesce(v_t.xp_value, 0);
    v_col := case v_t.dim
               when 'de'  then 'xp_de'
               when 'zhi' then 'xp_zhi'
               when 'ti'  then 'xp_ti'
               when 'mei' then 'xp_mei'
               when 'lao' then 'xp_lao'
               else 'xp_zhi'
             end;
    execute format('update public.student_info set %I = greatest(0, coalesce(%I, 0) - $1) where class = $2 and student_name = $3',
                   v_col, v_col) using v_refund, v_t.class, v_t.student_name;
    perform public.star_adjust_xp(v_t.class, v_t.student_name, -v_refund);
  end if;

  delete from public.personal_task where id = p_task_id;
  delete from public.xp_log where ref_id = p_task_id and source = 'personal';

  select level into v_lv from public.student_info
   where class = v_t.class and student_name = v_t.student_name;

  return jsonb_build_object('ok', true, 'refund_xp', v_refund, 'level', v_lv);
end;
$$;

revoke execute on function public.delete_personal_task(uuid) from public;
grant  execute on function public.delete_personal_task(uuid) to authenticated;

-- 7.5 删除挑战任务：按填报记录里实发的分退，不按当前档位方案重算
create or replace function public.delete_challenge_task(p_task_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_t      public.challenge_task%rowtype;
  v_gain   int := 0;
  v_lv     int;
begin
  select * into v_t from public.challenge_task where id = p_task_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '挑战不存在或已删除');
  end if;

  select coalesce(sum(cs.xp), 0) into v_gain
    from public.challenge_submission cs
   where cs.challenge_id = p_task_id and cs.status = 'active';

  if v_gain > 0 then
    perform public.star_adjust_xp(v_t.class, v_t.student_name, -v_gain);
  end if;

  delete from public.xp_log
   where source = 'challenge'
     and ref_id in (select id from public.challenge_submission where challenge_id = p_task_id);
  delete from public.challenge_task where id = p_task_id;

  select level into v_lv from public.student_info
   where class = v_t.class and student_name = v_t.student_name;

  return jsonb_build_object('ok', true, 'refund_xp', v_gain, 'level', v_lv);
end;
$$;

revoke execute on function public.delete_challenge_task(uuid) from public;
grant  execute on function public.delete_challenge_task(uuid) to authenticated;

-- ------------------------------------------------------------
-- 8. 手动任务：记录实发快照；只有教师能建/删；确认加行锁
-- ------------------------------------------------------------
alter table public.manual_task add column if not exists xp_awarded  int;
alter table public.manual_task add column if not exists awarded_dim text;

create or replace function public.create_manual_tasks(
  p_class text, p_tag_id uuid, p_date date, p_students jsonb default '[]'::jsonb)
returns jsonb
language plpgsql security definer set search_path = public
as $function$
declare
  v_g jsonb := public.shop_admin_guard();
  v_stu jsonb;
  v_name text;
  v_ex boolean;
  v_created int := 0;
  v_skipped int := 0;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;
  if p_class is null or p_tag_id is null or p_date is null then
    return jsonb_build_object('ok', false, 'reason', '参数不完整');
  end if;
  if not exists (select 1 from public.behavior_tags where id = p_tag_id) then
    return jsonb_build_object('ok', false, 'reason', '任务标签不存在');
  end if;
  for v_stu in select * from jsonb_array_elements(coalesce(p_students, '[]'::jsonb))
  loop
    v_name := v_stu ->> 'value';
    if v_name is null or btrim(v_name) = '' then continue; end if;
    -- 同一人 + 同一标签 + 同一天只允许一条（已完成的也算，避免重复建重复领）
    select exists(
      select 1 from public.manual_task
       where class = p_class and student_name = btrim(v_name)
         and tag_id = p_tag_id and task_date = p_date
    ) into v_ex;
    if v_ex then
      v_skipped := v_skipped + 1;
    else
      insert into public.manual_task (class, student_name, tag_id, task_date, status)
      values (p_class, btrim(v_name), p_tag_id, p_date, 'pending');
      v_created := v_created + 1;
    end if;
  end loop;
  return jsonb_build_object('ok', true, 'created', v_created, 'skipped', v_skipped);
end;
$function$;

create or replace function public.confirm_manual_task(p_task_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $function$
declare
  v_t   public.manual_task%rowtype;
  v_xp  int;
  v_lv  int;
  v_col text;
  v_tag_xp int;
  v_dim text;
begin
  select * into v_t from public.manual_task where id = p_task_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '任务不存在或已删除');
  end if;
  if v_t.status = 'done' then
    return jsonb_build_object('ok', false, 'reason', '该任务已完成');
  end if;

  select xp_value, coalesce(nullif(dim, ''), 'zhi')
    into v_tag_xp, v_dim from public.behavior_tags where id = v_t.tag_id;
  if v_tag_xp is null then
    v_tag_xp := 0; v_dim := 'zhi';
  end if;
  if v_dim not in ('de', 'zhi', 'ti', 'mei', 'lao') then v_dim := 'zhi'; end if;

  v_col := case v_dim
             when 'de'  then 'xp_de'
             when 'ti'  then 'xp_ti'
             when 'mei' then 'xp_mei'
             when 'lao' then 'xp_lao'
             else 'xp_zhi'
           end;
  if v_tag_xp > 0 then
    execute format('update public.student_info set %I = greatest(0, coalesce(%I,0) + $1) where class=$2 and student_name=$3',
                   v_col, v_col) using v_tag_xp, v_t.class, v_t.student_name;
    perform public.star_adjust_xp(v_t.class, v_t.student_name, v_tag_xp);
  end if;

  update public.manual_task
     set status = 'done', xp_awarded = v_tag_xp, awarded_dim = v_dim
   where id = p_task_id and status = 'pending';
  if not found then
    return jsonb_build_object('ok', false, 'reason', '该任务已完成');
  end if;

  select xp, level into v_xp, v_lv from public.student_info
   where class = v_t.class and student_name = v_t.student_name;

  return jsonb_build_object('ok', true, 'xp_delta', v_tag_xp, 'level', v_lv);
end;
$function$;

create or replace function public.delete_manual_task(p_task_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $function$
declare
  v_g   jsonb := public.shop_admin_guard();
  v_t   public.manual_task%rowtype;
  v_refund int := 0;
  v_dim text;
  v_col text;
  v_lv  int;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into v_t from public.manual_task where id = p_task_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '任务不存在或已删除');
  end if;

  if v_t.status = 'done' then
    -- 优先按当初实发快照退，老数据没有快照才回落到标签当前值
    if v_t.xp_awarded is not null then
      v_refund := greatest(0, v_t.xp_awarded);
      v_dim := coalesce(nullif(v_t.awarded_dim, ''), 'zhi');
    else
      select coalesce(xp_value, 0), coalesce(nullif(dim,''),'zhi')
        into v_refund, v_dim from public.behavior_tags where id = v_t.tag_id;
    end if;
    v_dim := coalesce(v_dim, 'zhi');
    v_col := case v_dim
               when 'de'  then 'xp_de'
               when 'ti'  then 'xp_ti'
               when 'mei' then 'xp_mei'
               when 'lao' then 'xp_lao'
               else 'xp_zhi'
             end;
    if v_refund > 0 then
      execute format('update public.student_info set %I = greatest(0, coalesce(%I, 0) - $1) where class = $2 and student_name = $3',
                     v_col, v_col) using v_refund, v_t.class, v_t.student_name;
      perform public.star_adjust_xp(v_t.class, v_t.student_name, -v_refund);
    end if;
  end if;

  delete from public.manual_task where id = p_task_id;

  select level into v_lv from public.student_info
   where class = v_t.class and student_name = v_t.student_name;

  return jsonb_build_object('ok', true, 'refund_xp', v_refund, 'level', v_lv);
end;
$function$;

revoke execute on function public.create_manual_tasks(text, uuid, date, jsonb) from public, anon;
grant  execute on function public.create_manual_tasks(text, uuid, date, jsonb) to authenticated;
revoke execute on function public.confirm_manual_task(uuid) from public;
grant  execute on function public.confirm_manual_task(uuid) to anon, authenticated;
revoke execute on function public.delete_manual_task(uuid) from public, anon;
grant  execute on function public.delete_manual_task(uuid) to authenticated;

-- ------------------------------------------------------------
-- 9. 考试：加减分同步等级；试卷保存幂等；批次默认日期用中国时区
-- ------------------------------------------------------------
create or replace function public.award_exam_stars(p_class text, p_student text, p_stars integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(p_stars, 0) <= 0 then return; end if;
  update public.student_info
     set xp     = coalesce(xp, 0)     + p_stars,
         xp_zhi = coalesce(xp_zhi, 0) + p_stars,
         level  = public.level_from_xp(coalesce(xp, 0) + p_stars)
   where class = p_class
     and student_name = p_student;
end;
$$;

create or replace function public.revoke_exam_stars(p_class text, p_student text, p_stars integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if coalesce(p_stars, 0) <= 0 then return; end if;
  update public.student_info
     set xp_zhi = greatest(0, coalesce(xp_zhi, 0) - p_stars)
   where class = p_class
     and student_name = p_student;
  perform public.star_adjust_xp(p_class, p_student, -p_stars);
end;
$$;

revoke execute on function public.award_exam_stars(text, text, integer) from public, anon, authenticated;
revoke execute on function public.revoke_exam_stars(text, text, integer) from public, anon, authenticated;

-- 单张试卷：同一「班级 + 学生 + 日期 + 科目」只保留一条，重复保存改差额
create or replace function public.exam_paper_save(
  p_student_id   uuid,
  p_class        text,
  p_student_name text,
  p_record_date  date,
  p_subject      text,
  p_score        numeric,
  p_score_text   text,
  p_note         text,
  p_image_url    text,
  p_multiplier   numeric,
  p_visible      boolean
)
returns jsonb
language plpgsql
security definer
set search_path to public
as $$
declare
  v_mult   numeric := coalesce(p_multiplier, 1);
  v_score  numeric := p_score;
  v_stars  int;
  v_id     uuid;
  v_sid    uuid := p_student_id;
  v_day    date := coalesce(p_record_date, public.xp_today());
  v_old    public.exam_paper%rowtype;
  v_diff   int;
begin
  if btrim(coalesce(p_class, '')) = '' or btrim(coalesce(p_student_name, '')) = '' then
    return jsonb_build_object('ok', false, 'code', 'student', 'message', '请先选择班级和学生');
  end if;
  if btrim(coalesce(p_image_url, '')) = '' then
    return jsonb_build_object('ok', false, 'code', 'image', 'message', '试卷图片上传失败，请重试');
  end if;
  if not public.is_valid_star_multiplier(v_mult) then
    return jsonb_build_object('ok', false, 'code', 'multiplier',
      'message', '星光加成倍数只能是 0.25 / 0.5 / 0.75 / 1 / 1.5 / 2');
  end if;
  if v_score is not null and (v_score < 0 or v_score > 150) then
    return jsonb_build_object('ok', false, 'code', 'score', 'message', '分数需在 0~150 之间');
  end if;

  if v_sid is null then
    select id into v_sid
      from public.student_info
     where class = btrim(p_class) and student_name = btrim(p_student_name)
     limit 1;
  end if;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'code', 'student', 'message', '找不到该学生，请刷新名单');
  end if;

  v_stars := public.star_from_score(v_score, v_mult);

  -- 幂等：同班同人同一天同一科目已录入 → 更新这条并只补差额
  select * into v_old
    from public.exam_paper
   where btrim(class) = btrim(p_class)
     and btrim(student_name) = btrim(p_student_name)
     and record_date = v_day
     and coalesce(btrim(subject), '') = coalesce(btrim(coalesce(p_subject, '')), '')
   order by id
   limit 1
   for update;

  if v_old.id is not null then
    v_diff := v_stars - coalesce(v_old.star_awarded, 0);
    update public.exam_paper
       set student_id = v_sid,
           score = v_score,
           score_text = nullif(btrim(coalesce(p_score_text, '')), ''),
           image_url = btrim(p_image_url),
           note = nullif(btrim(coalesce(p_note, '')), ''),
           star_multiplier = v_mult,
           visible_parent = coalesce(p_visible, true),
           star_awarded = v_stars
     where id = v_old.id;
    if v_diff > 0 then
      perform public.award_exam_stars(btrim(p_class), btrim(p_student_name), v_diff);
    elsif v_diff < 0 then
      perform public.revoke_exam_stars(btrim(p_class), btrim(p_student_name), -v_diff);
    end if;
    return jsonb_build_object('ok', true, 'id', v_old.id, 'awarded', v_stars,
                              'updated', true, 'diff', v_diff,
                              'multiplier', v_mult, 'visible_parent', coalesce(p_visible, true));
  end if;

  insert into public.exam_paper(student_id, class, student_name, record_date, subject,
                                score, score_text, image_url, note, star_multiplier, visible_parent)
  values (v_sid, btrim(p_class), btrim(p_student_name), v_day,
          nullif(btrim(coalesce(p_subject, '')), ''), v_score,
          nullif(btrim(coalesce(p_score_text, '')), ''),
          btrim(p_image_url),
          nullif(btrim(coalesce(p_note, '')), ''),
          v_mult, coalesce(p_visible, true))
  returning id into v_id;

  update public.exam_paper set star_awarded = v_stars where id = v_id;
  perform public.award_exam_stars(btrim(p_class), btrim(p_student_name), v_stars);

  return jsonb_build_object('ok', true, 'id', v_id, 'awarded', v_stars, 'updated', false,
                            'multiplier', v_mult, 'visible_parent', coalesce(p_visible, true));
end;
$$;

revoke execute on function public.exam_paper_save(uuid, text, text, date, text, numeric, text, text, text, numeric, boolean) from public;
grant  execute on function public.exam_paper_save(uuid, text, text, date, text, numeric, text, text, text, numeric, boolean) to authenticated;

-- 批次：默认日期用中国时区；同班同日同科目已有别的批次时拦下（改名会重复发分）
create or replace function public.exam_batch_guard()
returns trigger
language plpgsql
security definer
set search_path to public
as $$
begin
  if exists (
    select 1 from public.exam_batch b
     where btrim(b.class) = btrim(new.class)
       and b.exam_date = new.exam_date
       and coalesce(btrim(b.subject), '') = coalesce(btrim(new.subject), '')
       and btrim(b.exam_name) <> btrim(new.exam_name)
  ) then
    raise exception '该班这一天已有同科目的另一场考试（%），请直接编辑原批次，改名会被当作新考试重复加分',
      (select b.exam_name from public.exam_batch b
        where btrim(b.class) = btrim(new.class) and b.exam_date = new.exam_date
          and coalesce(btrim(b.subject), '') = coalesce(btrim(new.subject), '')
          and btrim(b.exam_name) <> btrim(new.exam_name)
        limit 1)
      using errcode = '23505';
  end if;
  return new;
end;
$$;

drop trigger if exists trg_exam_batch_guard on public.exam_batch;
create trigger trg_exam_batch_guard
  before insert on public.exam_batch
  for each row execute function public.exam_batch_guard();

-- ------------------------------------------------------------
-- 10. 一键重算：算目标值 → 只写净差额；重建日常与考试流水
-- ------------------------------------------------------------
create or replace function public.recalc_all_xp()
returns jsonb
language plpgsql
security definer
set search_path = 'public'
as $$
declare
  v_stu   record;
  v_it    record;
  v_item  jsonb;
  v_xp    int; v_de int; v_zhi int; v_ti int; v_mei int; v_lao int;
  v_cur   int;
  v_delta int;
  v_tmp_xp int;
  v_cnt   int := 0;
  v_stu_n int := 0;
  v_before bigint := 0;
  v_after  bigint := 0;
begin
  alter table public.student_info disable trigger trg_student_unlock_guard;
  begin
    select coalesce(sum(xp), 0) into v_before from public.student_info;

    for v_stu in select id, class, student_name, coalesce(xp, 0) as xp
                    from public.student_info for update
    loop
      v_xp := 0; v_de := 0; v_zhi := 0; v_ti := 0; v_mei := 0; v_lao := 0;

      -- ① 日常表现（用条目快照，改过标签价也按当初发的算）
      for v_it in
        select e from public.daily_record dr,
             lateral jsonb_array_elements(
               case when jsonb_typeof(dr.behavior -> 'items') = 'array'
                    then dr.behavior -> 'items' else '[]'::jsonb end) e
         where btrim(dr.class) = btrim(v_stu.class)
           and btrim(dr.student_name) = btrim(v_stu.student_name)
           and e is distinct from 'null'::jsonb
      loop
        v_item := v_it.e;
        v_xp := v_xp + public.record_item_xp(v_item);
        case public.record_item_dim(v_item)
          when 'de'  then v_de  := v_de  + public.record_item_xp(v_item);
          when 'ti'  then v_ti  := v_ti  + public.record_item_xp(v_item);
          when 'mei' then v_mei := v_mei + public.record_item_xp(v_item);
          when 'lao' then v_lao := v_lao + public.record_item_xp(v_item);
          else            v_zhi := v_zhi + public.record_item_xp(v_item);
        end case;
        v_cnt := v_cnt + 1;
      end loop;

      -- ② 每日任务
      for v_it in
        select coalesce(xp_awarded, 0) as x from public.task_submission
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
      loop
        v_xp := v_xp + v_it.x; v_cnt := v_cnt + 1;
      end loop;

      -- ③ 个人任务
      for v_it in
        select coalesce(xp_value, 0) as x, coalesce(nullif(dim, ''), 'zhi') as d
          from public.personal_task
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
           and status = 'done'
      loop
        v_xp := v_xp + v_it.x;
        case v_it.d
          when 'de'  then v_de  := v_de  + v_it.x;
          when 'ti'  then v_ti  := v_ti  + v_it.x;
          when 'mei' then v_mei := v_mei + v_it.x;
          when 'lao' then v_lao := v_lao + v_it.x;
          else            v_zhi := v_zhi + v_it.x;
        end case;
        v_cnt := v_cnt + 1;
      end loop;

      -- ④ 挑战任务填报
      for v_it in
        select coalesce(xp, 0) as x, coalesce(nullif(dim, ''), 'zhi') as d
          from public.challenge_submission
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
           and status = 'active'
      loop
        v_xp := v_xp + v_it.x;
        case v_it.d
          when 'de'  then v_de  := v_de  + v_it.x;
          when 'ti'  then v_ti  := v_ti  + v_it.x;
          when 'mei' then v_mei := v_mei + v_it.x;
          when 'lao' then v_lao := v_lao + v_it.x;
          else            v_zhi := v_zhi + v_it.x;
        end case;
        v_cnt := v_cnt + 1;
      end loop;

      -- ⑤ 成绩单
      for v_it in
        select coalesce(star_awarded, 0) as x from public.exam_score
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
      loop
        v_xp := v_xp + v_it.x; v_zhi := v_zhi + v_it.x;
        if v_it.x <> 0 then v_cnt := v_cnt + 1; end if;
      end loop;

      -- ⑥ 单张试卷
      for v_it in
        select coalesce(star_awarded, 0) as x from public.exam_paper
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
      loop
        v_xp := v_xp + v_it.x; v_zhi := v_zhi + v_it.x;
        if v_it.x <> 0 then v_cnt := v_cnt + 1; end if;
      end loop;

      -- ⑦ 班级打卡（原实现漏掉，重算会把这块分抹掉）
      for v_it in
        select coalesce(xp, 0) as x, coalesce(nullif(dim, ''), 'zhi') as d
          from public.checkin_log
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
      loop
        v_xp := v_xp + v_it.x;
        case v_it.d
          when 'de'  then v_de  := v_de  + v_it.x;
          when 'ti'  then v_ti  := v_ti  + v_it.x;
          when 'mei' then v_mei := v_mei + v_it.x;
          when 'lao' then v_lao := v_lao + v_it.x;
          else            v_zhi := v_zhi + v_it.x;
        end case;
        v_cnt := v_cnt + 1;
      end loop;

      -- ⑧ 星光挑战（记本次实发；游戏不加五维，与原实现一致）
      for v_it in
        select coalesce(reward, 0) as x from public.challenge_attempt
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
      loop
        v_xp := v_xp + v_it.x;
        if v_it.x <> 0 then v_cnt := v_cnt + 1; end if;
      end loop;

      -- ⑨ 自动奖励
      for v_it in
        select coalesce(xp_value, 0) as x, coalesce(nullif(dim, ''), 'zhi') as d
          from public.auto_bonus_log
         where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
      loop
        v_xp := v_xp + v_it.x;
        case v_it.d
          when 'de'  then v_de  := v_de  + v_it.x;
          when 'ti'  then v_ti  := v_ti  + v_it.x;
          when 'mei' then v_mei := v_mei + v_it.x;
          when 'lao' then v_lao := v_lao + v_it.x;
          else            v_zhi := v_zhi + v_it.x;
        end case;
        v_cnt := v_cnt + 1;
      end loop;

      -- ⑩ 手动分配任务（按完成时的快照）
      for v_it in
        select coalesce(nullif(xp_awarded, 0),
                        (select t.xp_value from public.behavior_tags t where t.id = mt.tag_id), 0) as x,
               coalesce(nullif(awarded_dim, ''),
                        (select coalesce(nullif(t.dim, ''), 'zhi') from public.behavior_tags t where t.id = mt.tag_id),
                        'zhi') as d
          from public.manual_task mt
         where btrim(mt.class) = btrim(v_stu.class) and btrim(mt.student_name) = btrim(v_stu.student_name)
           and mt.status = 'done'
      loop
        v_xp := v_xp + v_it.x;
        case v_it.d
          when 'de'  then v_de  := v_de  + v_it.x;
          when 'ti'  then v_ti  := v_ti  + v_it.x;
          when 'mei' then v_mei := v_mei + v_it.x;
          when 'lao' then v_lao := v_lao + v_it.x;
          else            v_zhi := v_zhi + v_it.x;
        end case;
        v_cnt := v_cnt + 1;
      end loop;

      -- ⑪ 教师手动调整（流水里的 adjust 合计）
      select coalesce(sum(xp), 0) into v_tmp_xp
        from public.xp_log
       where btrim(class) = btrim(v_stu.class) and btrim(student_name) = btrim(v_stu.student_name)
         and source = 'adjust';
      v_xp := v_xp + coalesce(v_tmp_xp, 0);

      -- 只写净差额：正差额由 109 触发器同步；负差额由 star_adjust_xp 补齐
      v_cur := v_stu.xp;
      v_delta := v_xp - v_cur;
      if v_delta <> 0 then
        perform public.star_adjust_xp(v_stu.class, v_stu.student_name, v_delta);
        -- star_adjust_xp 会把五维留在原值，这里统一落目标值
        update public.student_info
           set xp = v_xp,
               level = public.level_from_xp(v_xp)
         where id = v_stu.id;
      end if;

      update public.student_info
         set xp_de = v_de, xp_zhi = v_zhi,
             xp_ti = v_ti, xp_mei = v_mei, xp_lao = v_lao
       where id = v_stu.id;

      v_stu_n := v_stu_n + 1;
    end loop;

    -- 重建日常流水（按快照）
    delete from public.xp_log where source = 'daily';
    insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
    select dr.class, dr.student_name, 'daily', dr.id,
           coalesce((select t.label from public.behavior_tags t where t.id::text = (e ->> 'id')),
                    nullif(e ->> 'label', ''), '表现记录')
             || case when coalesce(e ->> 'value', '') <> '' then '：' || (e ->> 'value') else '' end,
           public.record_item_dim(e), public.record_item_xp(e), dr.record_date
      from public.daily_record dr,
           lateral jsonb_array_elements(
             case when jsonb_typeof(dr.behavior -> 'items') = 'array'
                  then dr.behavior -> 'items' else '[]'::jsonb end) e
     where e is distinct from 'null'::jsonb
       and public.record_item_xp(e) > 0
    on conflict (source, ref_id, label) do update set xp = excluded.xp, dim = excluded.dim;

    -- 考试流水补写（137 的函数，本身幂等）
    begin
      perform public.sync_exam_xp_log(null);
    exception when others then null;
    end;

    select coalesce(sum(xp), 0) into v_after from public.student_info;

  exception when others then
    alter table public.student_info enable trigger trg_student_unlock_guard;
    raise;
  end;

  for v_stu in select id from public.student_info loop
    perform public.enforce_student_unlocks(v_stu.id);
  end loop;
  alter table public.student_info enable trigger trg_student_unlock_guard;

  return jsonb_build_object('ok', true, 'students', v_stu_n, 'records_replayed', v_cnt,
                            'xp_before', v_before, 'xp_after', v_after);
end;
$$;

revoke execute on function public.recalc_all_xp() from public, anon;
grant  execute on function public.recalc_all_xp() to authenticated;

-- ------------------------------------------------------------
-- 11. 日常唯一索引：建不上就报错，不再静默放过（A13）
-- ------------------------------------------------------------
do $$
declare
  v_dup int;
begin
  select count(*)::int into v_dup
    from (select 1 from public.daily_record
           group by class, student_name, record_date having count(*) > 1) x;
  if v_dup > 0 then
    raise exception '有 % 组「同班同人同日」的重复日常记录，唯一索引无法创建。请先合并这些记录再执行本脚本', v_dup;
  end if;
  create unique index if not exists uq_daily_record_day
    on public.daily_record (class, student_name, record_date);
end $$;

-- ------------------------------------------------------------
-- 13. 自检（看最后这张表）
-- ------------------------------------------------------------
with chk as (
  select
    (select count(*) from pg_indexes
      where schemaname='public' and indexname='uq_daily_record_day')                as "唯一索引",
    (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where n.nspname='public' and p.proname='star_adjust_xp')                      as "统一回退函数",
    (select count(*) from pg_trigger
      where tgname='trg_daily_record_stamp' and not tgisinternal)                    as "快照触发器",
    (select count(*)::int from public.daily_record)                                  as "日常记录数",
    (select coalesce(sum(public.record_item_xp(e)), 0)::int
       from public.daily_record dr,
            lateral jsonb_array_elements(
              case when jsonb_typeof(dr.behavior -> 'items') = 'array'
                   then dr.behavior -> 'items' else '[]'::jsonb end) e
      where e is distinct from 'null'::jsonb)                                        as "日常应得合计",
    (select coalesce(sum(xp), 0)::int from public.xp_log where source='daily')        as "日常流水合计",
    (select count(*)::int from public.challenge_attempt a
      where coalesce(a.reward,0) > 0
        and not exists (select 1 from public.xp_log l
                         where l.source='star_game' and l.ref_id = a.id))             as "挑战有奖励缺流水"
)
select * from chk;

notify pgrst, 'reload schema';
