-- ============================================================
-- 89-fix-submit-double-xp.sql  修复「学生当天首次提交经验双计」
--
-- 问题：submit_today 的「当天无记录 → 新插入」分支中
--   1) INSERT daily_record 触发 AFTER INSERT 触发器
--      trg_apply_record_xp_ins → apply_record_xp() 已按 items 自动累加经验（含五维、等级）；
--   2) 函数体随后又手动 update student_info set xp = xp + v_new_xp → 又加一次。
--   两次叠加 = 双倍经验（界面提示 +2，实际 +4）。
--   删除记录时 DELETE 触发器只回退一份，导致删除后经验仍多一份。
--
-- 修复：新插入路径只保留触发器一条加分链路，删除函数体手动加分；
--       合并补充路径（UPDATE）不触发 INSERT 触发器，保留原函数体手动增量（v_delta），
--       两处行为统一为「按记录 items 真实经验值加减」。
--
-- 适用前提：数据库存在触发器 trg_apply_record_xp_ins / trg_apply_record_xp_del
--   （由 01-schema-rls.sql 与 09-xp-tuning.sql 创建）。执行前请确认：
--     select tgname from pg_trigger where tgname in ('trg_apply_record_xp_ins','trg_apply_record_xp_del');
--
-- 修复后历史虚高经验校准：执行 86-recalc-all-xp-full.sql 的一键重算
--   （select public.recalc_all_xp();），按历史记录 items 真实值重放全部经验。
--
-- 本脚本可重复执行。
-- ============================================================

create or replace function public.submit_today(p_class text, p_student text, p_mood text, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_today date := (now() at time zone 'Asia/Shanghai')::date;
  v_sem text := case
    when to_char(v_today,'MM-DD') >= '09-01' then to_char(v_today,'YYYY') || '秋'
    when to_char(v_today,'MM-DD') >= '01-08' then to_char(v_today,'YYYY') || '春'
    else to_char(v_today - interval '1 year','YYYY') || '秋'
  end;
  v_sid uuid; v_xp int; v_old public.daily_record%rowtype;
  v_old_xp int := 0; v_new_xp int; v_delta int; v_merged jsonb; v_it jsonb; v_tag_xp int; v_dim text; v_rec_id uuid;
  v_items jsonb := '[]'::jsonb; v_unique boolean;
  v_old_de int := 0; v_old_zhi int := 0; v_old_ti int := 0; v_old_mei int := 0; v_old_lao int := 0;
  v_new_de int := 0; v_new_zhi int := 0; v_new_ti int := 0; v_new_mei int := 0; v_new_lao int := 0;
begin
  select id, xp into v_sid, v_xp from public.student_info
   where btrim(class)=btrim(p_class) and btrim(student_name)=btrim(p_student) limit 1;
  if v_sid is null then return jsonb_build_object('ok',false,'reason','no_student'); end if;
  p_items := coalesce(p_items,'[]'::jsonb);
  -- ① 跨天去重：历史唯一标签，历史任意日期已打过同 id+value → 跳过
  for v_it in select * from jsonb_array_elements(p_items) loop
    select bt.history_unique is not false into v_unique
      from public.behavior_tags bt where bt.id::text=(v_it->>'id');
    if coalesce(v_unique, false) then
      if exists (
        select 1 from public.daily_record dr,
             lateral jsonb_array_elements(coalesce(dr.behavior->'items','[]'::jsonb)) di
         where dr.class = btrim(p_class)
           and dr.student_name = btrim(p_student)
           and di->>'id' = (v_it->>'id')
           and di->>'value' = (v_it->>'value')
      ) then
        continue;
      end if;
    end if;
    v_items := v_items || jsonb_build_array(v_it);
  end loop;
  p_items := v_items;
  select * into v_old from public.daily_record
   where btrim(class)=btrim(p_class) and btrim(student_name)=btrim(p_student) and record_date=v_today;
  -- ② 当天已有记录：合并新增项（走 UPDATE，不触发 INSERT 触发器，函数体手动累加增量）
  if v_old.id is not null then
    for v_it in select * from jsonb_array_elements(coalesce(v_old.behavior->'items','[]'::jsonb)) loop
      select coalesce(xp_value, case when (v_it->>'category')='negative' then 0 else 2 end) into v_tag_xp
        from public.behavior_tags where id::text=(v_it->>'id');
      v_old_xp := v_old_xp + coalesce(v_tag_xp,0);
      select coalesce(nullif(dim,''),'zhi') into v_dim
        from public.behavior_tags where id::text=(v_it->>'id');
      if v_dim is null then v_dim := 'zhi'; end if;
      case v_dim
        when 'de'  then v_old_de  := v_old_de  + coalesce(v_tag_xp,0);
        when 'ti'  then v_old_ti  := v_old_ti  + coalesce(v_tag_xp,0);
        when 'mei' then v_old_mei := v_old_mei + coalesce(v_tag_xp,0);
        when 'lao' then v_old_lao := v_old_lao + coalesce(v_tag_xp,0);
        else            v_old_zhi := v_old_zhi + coalesce(v_tag_xp,0);
      end case;
    end loop;
    v_merged := coalesce(v_old.behavior->'items','[]'::jsonb) || p_items;
    select jsonb_agg(distinct it) into v_merged from (select it from jsonb_array_elements(v_merged) it) x;
    v_new_xp := 0;
    for v_it in select * from jsonb_array_elements(v_merged) loop
      select coalesce(xp_value, case when (v_it->>'category')='negative' then 0 else 2 end) into v_tag_xp
        from public.behavior_tags where id::text=(v_it->>'id');
      v_new_xp := v_new_xp + coalesce(v_tag_xp,0);
      select coalesce(nullif(dim,''),'zhi') into v_dim
        from public.behavior_tags where id::text=(v_it->>'id');
      if v_dim is null then v_dim := 'zhi'; end if;
      case v_dim
        when 'de'  then v_new_de  := v_new_de  + coalesce(v_tag_xp,0);
        when 'ti'  then v_new_ti  := v_new_ti  + coalesce(v_tag_xp,0);
        when 'mei' then v_new_mei := v_new_mei + coalesce(v_tag_xp,0);
        when 'lao' then v_new_lao := v_new_lao + coalesce(v_tag_xp,0);
        else            v_new_zhi := v_new_zhi + coalesce(v_tag_xp,0);
      end case;
    end loop;
    v_delta := v_new_xp - v_old_xp;
    update public.daily_record
       set behavior=jsonb_build_object('mood',p_mood,'items',v_merged),
           semester=coalesce(v_old.semester,v_sem), create_at=now()
     where id=v_old.id returning id into v_rec_id;
    if v_delta<>0 then
      update public.student_info
         set xp     = greatest(0,coalesce(xp,0)+v_delta),
             xp_de  = greatest(0,coalesce(xp_de,0) + (v_new_de  - v_old_de)),
             xp_zhi = greatest(0,coalesce(xp_zhi,0)+ (v_new_zhi - v_old_zhi)),
             xp_ti  = greatest(0,coalesce(xp_ti,0) + (v_new_ti  - v_old_ti)),
             xp_mei = greatest(0,coalesce(xp_mei,0)+ (v_new_mei - v_old_mei)),
             xp_lao = greatest(0,coalesce(xp_lao,0)+ (v_new_lao - v_old_lao)),
             level  = public.level_from_xp(greatest(0,coalesce(xp,0)+v_delta))
       where id=v_sid returning xp into v_xp;
    end if;
    return jsonb_build_object('ok',true,'merged',true,'xp_delta',v_delta,'xp',v_xp,'level',public.level_from_xp(v_xp));
  end if;
  -- ③ 当天无记录：新插入。经验由 AFTER INSERT 触发器 trg_apply_record_xp_ins 自动累加
  --    （含五维分量与等级），函数体不再手动加分 → 修复双计。
  insert into public.daily_record(class,student_name,record_date,semester,self_evaluation,behavior)
  values (btrim(p_class),btrim(p_student),v_today,v_sem,null,jsonb_build_object('mood',p_mood,'items',p_items))
  returning id into v_rec_id;
  -- 计算本次提交的标签经验（仅用于返回 xp_delta 提示，经验由触发器累加）
  v_new_xp := 0;
  for v_it in select * from jsonb_array_elements(p_items) loop
    select coalesce(xp_value, case when (v_it->>'category')='negative' then 0 else 2 end) into v_tag_xp
      from public.behavior_tags where id::text=(v_it->>'id');
    v_new_xp := v_new_xp + coalesce(v_tag_xp,0);
  end loop;
  select xp into v_xp from public.student_info where id = v_sid;
  return jsonb_build_object('ok',true,'merged',false,'xp_delta',v_new_xp,'xp',v_xp,'level',public.level_from_xp(v_xp));
end; $function$;

-- ============================================================
-- 自检（修复后手动执行）：
--   1) 确认触发器存在：
--        select tgname from pg_trigger where tgname in ('trg_apply_record_xp_ins','trg_apply_record_xp_del');
--   2) 在 SQL Editor 里用测试学生验证（把【学生A】【标签B】替换为真实值）：
--        select public.submit_today('【班级】','【学生A】','开心',
--          '[{"id":"【标签B的id】","category":"positive"}]');
--      然后对比该学生经验：应只增加一次 xp_value（例如 +2），不再翻倍。
--   3) 历史虚高经验校准（确认修复生效后，在维护窗口执行）：
--        select public.recalc_all_xp();
-- ============================================================
