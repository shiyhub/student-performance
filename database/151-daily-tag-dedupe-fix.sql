-- ============================================================
-- 151-daily-tag-dedupe-fix.sql
-- 修复日常表现「历史唯一标签」判定失效 + 同一天可能出现两条记录
--
-- 一、历史唯一标签判定失效（重复得分）
--   submit_today 里判「这个标签是否历史打过」用的是
--       di ->> 'value' = (it ->> 'value')
--   没有二级选项的标签（value 为空）两边都是 SQL NULL，NULL = NULL 结果是 NULL
--   （既不是 true 也不是 false），exists 永远不成立 →
--   后端认为「没打过」，历史唯一标签第二天还能再拿一次分。
--   线上「第六单元单词默写」（10 星、无选项、history_unique=true）正是这种。
--   前端会把已打过的标签置灰，但页面停在旧状态 / 离线重放 / 直接调 RPC 时，
--   只有后端这层能兜住，而它没兜住。
--   修法：两边统一 coalesce(value, '')，空值也能正确比较。
--
-- 二、同一天可能出现两条记录（整条双计）
--   submit_today 靠「先查有没有、有就合并」保证一人一天一条，但没有唯一约束；
--   教师端「帮学生记录一条」不检查当天是否已有记录，直接 INSERT 时就会插出
--   第二条，apply_record_xp 按整条记录再加一遍分（实测 +6，流水也多一条）。
--   修法：daily_record 加唯一索引 (class, student_name, record_date)。
--   已确认线上没有同日重复（63 条记录、0 组重复），可直接建。
--   教师端同步改为「同日已有记录 → 合并保存」，见 js/teacher.js。
--
-- 不改动：分值规则、五维、等级、流水口径、历史数据。
-- 执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- 可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.daily_record') is null then
    raise exception '缺少 public.daily_record';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'submit_today') then
    raise exception '缺少 public.submit_today()，请先执行 137-exam-star-reconcile.sql';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. submit_today：历史唯一判定改为 coalesce 比较（其余逐字保持 137 版）
-- ------------------------------------------------------------
create or replace function public.submit_today(p_class text, p_student text, p_mood text, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_today date := public.xp_today();
  v_sem text := case
    when to_char(v_today, 'MM-DD') >= '09-01' then to_char(v_today, 'YYYY') || '秋'
    when to_char(v_today, 'MM-DD') >= '01-08' then to_char(v_today, 'YYYY') || '春'
    else to_char(v_today - interval '1 year', 'YYYY') || '秋'
  end;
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
  v_it jsonb; v_tag_xp int; v_dim2 text; v_lbl text;
  v_unique boolean;
  v_rec_id uuid;
begin
  -- 事务级锁：同一学生同一天串行（行锁在"还没记录"时锁不住，必须用 advisory lock）
  perform pg_advisory_xact_lock(hashtext('submit_today:' || btrim(p_class) || ':' || btrim(p_student)));

  select id, xp into v_sid, v_xp
    from public.student_info
   where btrim(class) = btrim(p_class) and btrim(student_name) = btrim(p_student)
   limit 1 for update;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 清洗：去 null / 丢未知标签 / 同标签只留最后一次
  v_clean := public.record_items_clean(p_items, btrim(p_class), btrim(p_student), v_today, 'daily');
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
                       -- v228：无二级选项的标签 value 为空，NULL = NULL 恒为 NULL，
                       -- 原写法永远匹配不上 → 历史唯一形同失效（线上「第六单元单词默写」即此型）
                       and coalesce(di ->> 'value', '') = coalesce(it ->> 'value', '')
                  )
         );

  if coalesce(jsonb_array_length(v_items), 0) = 0 then
    -- 原本有可提交项、全被历史唯一规则筛掉 → 单独给一个原因，前端提示更准确
    return jsonb_build_object('ok', false,
      'reason', case when v_in_cnt > 0 then 'duplicated' else 'empty_items' end,
      'dropped', v_dropped);
  end if;

  -- 标签体检（区间/维度/已删除）：两条路径都记，便于事后追查
  perform public.log_item_anomalies(btrim(p_class), btrim(p_student), v_today, 'daily', v_items);

  select * into v_old
    from public.daily_record
   where btrim(class) = btrim(p_class) and btrim(student_name) = btrim(p_student)
     and record_date = v_today;

  if v_old.id is not null then
    v_old_items := case when jsonb_typeof(v_old.behavior -> 'items') = 'array'
                        then v_old.behavior -> 'items' else '[]'::jsonb end;

    -- 合并口径：同一标签以本次提交为准（替换），不同标签追加。
    -- 原来的 distinct 只去"完全相同的对象"，同标签不同取值会并存 → 重复加分。
    select coalesce(jsonb_agg(it), '[]'::jsonb) into v_merged
      from (
        select it from jsonb_array_elements(v_old_items) it
         where it is distinct from 'null'::jsonb
           and coalesce(it ->> 'id', '') not in (
                 select coalesce(n ->> 'id', '') from jsonb_array_elements(v_items) n)
        union all
        select it from jsonb_array_elements(v_items) it
      ) x;

    v_old_agg := public.record_items_agg(v_old_items);
    v_new_agg := public.record_items_agg(v_merged);
    v_delta := coalesce((v_new_agg ->> 'xp')::int, 0) - coalesce((v_old_agg ->> 'xp')::int, 0);

    perform set_config('app.skip_record_xp', 'on', true);
    update public.daily_record
       set behavior = jsonb_build_object('mood', p_mood, 'items', v_merged),
           semester = coalesce(v_old.semester, v_sem),
           create_at = now()
     where id = v_old.id
    returning id into v_rec_id;
    perform set_config('app.skip_record_xp', 'off', true);

    if v_delta <> 0 then
      update public.student_info
         set xp     = greatest(0, coalesce(xp, 0) + v_delta),
             xp_de  = greatest(0, coalesce(xp_de, 0)  + (coalesce((v_new_agg ->> 'de')::int, 0)  - coalesce((v_old_agg ->> 'de')::int, 0))),
             xp_zhi = greatest(0, coalesce(xp_zhi, 0) + (coalesce((v_new_agg ->> 'zhi')::int, 0) - coalesce((v_old_agg ->> 'zhi')::int, 0))),
             xp_ti  = greatest(0, coalesce(xp_ti, 0)  + (coalesce((v_new_agg ->> 'ti')::int, 0)  - coalesce((v_old_agg ->> 'ti')::int, 0))),
             xp_mei = greatest(0, coalesce(xp_mei, 0) + (coalesce((v_new_agg ->> 'mei')::int, 0) - coalesce((v_old_agg ->> 'mei')::int, 0))),
             xp_lao = greatest(0, coalesce(xp_lao, 0) + (coalesce((v_new_agg ->> 'lao')::int, 0) - coalesce((v_old_agg ->> 'lao')::int, 0))),
             level  = public.level_from_xp(greatest(0, coalesce(xp, 0) + v_delta))
       where id = v_sid
      returning xp into v_xp;
    end if;

    -- 重建当天流水：先清后写（旧写法只 upsert，删掉的标签会留孤儿流水 → 长期"偏少"误报）
    delete from public.xp_log where source = 'daily' and ref_id = v_rec_id;
    for v_it in select e from jsonb_array_elements(v_merged) e where e is distinct from 'null'::jsonb loop
      v_tag_xp := null; v_dim2 := 'zhi'; v_lbl := v_it ->> 'id';
      select t.xp_value, coalesce(nullif(t.dim, ''), 'zhi'), t.label
        into v_tag_xp, v_dim2, v_lbl
        from public.behavior_tags t where t.id::text = (v_it ->> 'id');
      if v_tag_xp is null then
        v_tag_xp := case when (v_it ->> 'category') = 'negative' then 0 else 2 end;
        v_dim2 := 'zhi';
      end if;
      if coalesce(v_tag_xp, 0) > 0 then
        insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
        values (btrim(p_class), btrim(p_student), 'daily', v_rec_id,
                v_lbl || case when coalesce(v_it ->> 'value', '') <> '' then '：' || (v_it ->> 'value') else '' end,
                v_dim2, v_tag_xp, v_today)
        on conflict (source, ref_id, label) do update set xp = excluded.xp, dim = excluded.dim;
      end if;
    end loop;

    return jsonb_build_object('ok', true, 'merged', true, 'xp_delta', v_delta,
                              'xp', v_xp, 'level', public.level_from_xp(v_xp),
                              'dropped', v_dropped);
  end if;

  -- 新增路径：INSERT 触发器按同口径加分，这里只做增量校验 + 写流水
  v_new_agg := public.record_items_agg(v_items);
  v_xp_before := v_xp;

  insert into public.daily_record (class, student_name, record_date, semester, self_evaluation, behavior)
  values (btrim(p_class), btrim(p_student), v_today, v_sem, null,
          jsonb_build_object('mood', p_mood, 'items', v_items))
  returning id into v_rec_id;

  select xp into v_xp from public.student_info where id = v_sid;

  if (v_xp - v_xp_before) <> coalesce((v_new_agg ->> 'xp')::int, 0) then
    perform public.log_xp_anomaly(btrim(p_class), btrim(p_student), v_today, 'daily', 'xp_mismatch',
      '提交后星光值增量与表现项应得不符（疑似加分链路异常：双计或漏计）',
      jsonb_build_object('expected', coalesce((v_new_agg ->> 'xp')::int, 0),
                         'actual', v_xp - v_xp_before, 'record_id', v_rec_id));
  end if;

  for v_it in select e from jsonb_array_elements(v_items) e where e is distinct from 'null'::jsonb loop
    v_tag_xp := null; v_dim2 := 'zhi'; v_lbl := v_it ->> 'id';
    select t.xp_value, coalesce(nullif(t.dim, ''), 'zhi'), t.label
      into v_tag_xp, v_dim2, v_lbl
      from public.behavior_tags t where t.id::text = (v_it ->> 'id');
    if v_tag_xp is null then
      v_tag_xp := case when (v_it ->> 'category') = 'negative' then 0 else 2 end;
      v_dim2 := 'zhi';
    end if;
    if coalesce(v_tag_xp, 0) > 0 then
      insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
      values (btrim(p_class), btrim(p_student), 'daily', v_rec_id,
              v_lbl || case when coalesce(v_it ->> 'value', '') <> '' then '：' || (v_it ->> 'value') else '' end,
              v_dim2, v_tag_xp, v_today)
      on conflict (source, ref_id, label) do update set xp = excluded.xp, dim = excluded.dim;
    end if;
  end loop;

  return jsonb_build_object('ok', true, 'merged', false,
                            'xp_delta', coalesce((v_new_agg ->> 'xp')::int, 0),
                            'xp', v_xp, 'level', public.level_from_xp(v_xp),
                            'dropped', v_dropped);
end;
$function$;

revoke execute on function public.submit_today(text, text, text, jsonb) from public;
grant  execute on function public.submit_today(text, text, text, jsonb) to anon, authenticated;

-- ------------------------------------------------------------
-- 2. 一人一天只允许一条日常记录
-- ------------------------------------------------------------
do $$
begin
  begin
    create unique index if not exists uq_daily_record_day
      on public.daily_record (class, student_name, record_date);
  exception
    when unique_violation then
      raise notice '存在同一天多条日常记录，唯一索引未创建；请先合并这些记录（见文件末尾核对语句）';
    when others then
      raise notice '唯一索引创建失败：%', sqlerrm;
  end;
end $$;

-- ------------------------------------------------------------
-- 3. 自检（看最后这张表）
--    · 历史唯一标签重复得分风险 → 应为 0（无选项标签历史重复出现的情况）
--    · 同日多条记录组数 → 应为 0
--    · 唯一索引已建 → 应为 是
-- ------------------------------------------------------------
with dup_tag as (
  select dr.class, dr.student_name, di ->> 'id' as tag_id,
         coalesce(di ->> 'value', '') as val, count(*)::int as cnt
    from public.daily_record dr,
         lateral jsonb_array_elements(
           case when jsonb_typeof(dr.behavior -> 'items') = 'array'
                then dr.behavior -> 'items' else '[]'::jsonb end) di
   where di is distinct from 'null'::jsonb
     and exists (select 1 from public.behavior_tags bt
                  where bt.id::text = (di ->> 'id') and bt.history_unique is not false)
   group by 1, 2, 3, 4
  having count(*) > 1
), dup_day as (
  select class, student_name, record_date, count(*)::int as cnt
    from public.daily_record group by 1, 2, 3 having count(*) > 1
)
select
  (select count(*) from dup_tag)                                        as "历史唯一标签重复组数",
  (select coalesce(sum(cnt - 1), 0) from dup_tag)                       as "重复多算项数",
  (select count(*) from dup_day)                                        as "同日多条记录组数",
  (select count(*) from pg_indexes
    where schemaname = 'public' and indexname = 'uq_daily_record_day')  as "唯一索引已建",
  (select count(*)::int from public.daily_record)                       as "日常记录总数";
