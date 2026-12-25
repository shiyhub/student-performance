-- ============================================================
-- 86-recalc-all-xp-full.sql
-- v152.6：一键重算改为「全渠道重算」
-- 修复内容：原 recalc_all_xp 只按日常表现(daily_record)重算，
--   会把每日任务/个人任务/挑战的加分清零且不恢复。
--   本版本按四大渠道全量重放：
--     ① 日常表现提交  daily_record        → items × behavior_tags.xp_value，按标签 dim 分五维
--     ② 每日任务      task_submission     → xp_awarded（净值），只加总经验不进五维（与原逻辑一致）
--     ③ 个人任务      personal_task(done) → xp_value，按任务 dim 分五维
--     ④ 挑战任务      challenge_submission(status='active') → xp，按记录 dim 分五维
--   手动分配任务：其确认函数(confirm_manual_task)若已把记录写入 daily_record，
--   则已含在①中，不再单独处理，避免重复加分（当前表无记录，不受影响）。
-- 用法：Supabase SQL Editor 执行本文件（可重复执行）。
-- 预期：全班经验=日常+任务+个人+挑战 的真实累计值；
--       若此前存在「挑战删除未回退/历史虚增」，重算后经验会回落（即修复）。
-- ============================================================

create or replace function public.recalc_all_xp()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_stu  record;
  v_rec  record;
  v_item record;
  v_tag_xp int;
  v_dim  text;
  v_xp int;
  v_de int; v_zhi int; v_ti int; v_mei int; v_lao int;
  v_tmp int;
  v_cnt int := 0;
begin
  -- 暂停头像/成就兜底触发器：避免重算时按等级变化重置学生头像（v152.8 修复）
  alter table public.student_info disable trigger trg_student_unlock_guard;
  begin
  -- 全班清零（总经验 + 五维 + 等级）；where true 满足 Supabase「禁止无 WHERE 更新」安全设置
  update public.student_info
     set xp = 0, level = 1,
         xp_de = 0, xp_zhi = 0, xp_ti = 0, xp_mei = 0, xp_lao = 0
   where true;

  for v_stu in select id, class, student_name from public.student_info loop
    v_xp := 0; v_de := 0; v_zhi := 0; v_ti := 0; v_mei := 0; v_lao := 0;

    -- ① 日常表现提交（含自动任务/手动任务已写入 daily_record 的记录）
    for v_rec in
      select behavior from public.daily_record
       where class = v_stu.class and student_name = v_stu.student_name
    loop
      for v_item in
        select e ->> 'id' as tag_id, e ->> 'category' as category
          from jsonb_array_elements(
                 case when jsonb_typeof(v_rec.behavior) = 'object'
                       and jsonb_typeof(v_rec.behavior -> 'items') = 'array'
                      then v_rec.behavior -> 'items'
                      else '[]'::jsonb end
               ) as e
      loop
        select t.xp_value, coalesce(nullif(t.dim, ''), 'zhi')
          into v_tag_xp, v_dim
          from public.behavior_tags t
         where t.id::text = v_item.tag_id;
        if v_tag_xp is null then
          v_tag_xp := case when v_item.category = 'negative' then 0 else 2 end;
        end if;
        v_xp := v_xp + v_tag_xp;
        case v_dim
          when 'de'  then v_de  := v_de  + v_tag_xp;
          when 'ti'  then v_ti  := v_ti  + v_tag_xp;
          when 'mei' then v_mei := v_mei + v_tag_xp;
          when 'lao' then v_lao := v_lao + v_tag_xp;
          else            v_zhi := v_zhi + v_tag_xp;
        end case;
        v_cnt := v_cnt + 1;
      end loop;
    end loop;

    -- ② 每日任务：xp_awarded 净值（改评后同步），只加总经验，不进五维（与原逻辑一致）
    for v_rec in
      select xp_awarded from public.task_submission
       where class = v_stu.class and student_name = v_stu.student_name
    loop
      v_xp := v_xp + coalesce(v_rec.xp_awarded, 0);
      v_cnt := v_cnt + 1;
    end loop;

    -- ③ 个人任务：status=done（含教师代填），按任务 dim 分五维
    for v_rec in
      select xp_value, dim from public.personal_task
       where class = v_stu.class and student_name = v_stu.student_name
         and status = 'done'
    loop
      v_tmp := coalesce(v_rec.xp_value, 0);
      v_xp := v_xp + v_tmp;
      case coalesce(v_rec.dim, 'zhi')
        when 'de'  then v_de  := v_de  + v_tmp;
        when 'ti'  then v_ti  := v_ti  + v_tmp;
        when 'mei' then v_mei := v_mei + v_tmp;
        when 'lao' then v_lao := v_lao + v_tmp;
        else            v_zhi := v_zhi + v_tmp;
      end case;
      v_cnt := v_cnt + 1;
    end loop;

    -- ④ 挑战任务：challenge_submission status='active'（已取消的不算）
    for v_rec in
      select xp, dim from public.challenge_submission
       where class = v_stu.class and student_name = v_stu.student_name
         and status = 'active'
    loop
      v_tmp := coalesce(v_rec.xp, 0);
      v_xp := v_xp + v_tmp;
      case coalesce(v_rec.dim, 'zhi')
        when 'de'  then v_de  := v_de  + v_tmp;
        when 'ti'  then v_ti  := v_ti  + v_tmp;
        when 'mei' then v_mei := v_mei + v_tmp;
        when 'lao' then v_lao := v_lao + v_tmp;
        else            v_zhi := v_zhi + v_tmp;
      end case;
      v_cnt := v_cnt + 1;
    end loop;

    -- ⑤ 手动分配任务：不单独处理（confirm_manual_task 若写 daily_record 已含于①）

    update public.student_info
       set xp = v_xp,
           level = public.level_from_xp(v_xp),
           xp_de = v_de, xp_zhi = v_zhi,
           xp_ti = v_ti, xp_mei = v_mei, xp_lao = v_lao
     where id = v_stu.id;
  end loop;

  exception when others then
    alter table public.student_info enable trigger trg_student_unlock_guard;
    raise;
  end;
  -- 重算完成：用最终经验/等级统一校验头像与头像框（匹配保留、不匹配回退）
  -- 避免清零中间态（level=1）造成误回退
  for v_stu in select id from public.student_info loop
    perform public.enforce_student_unlocks(v_stu.id);
  end loop;
  alter table public.student_info enable trigger trg_student_unlock_guard;
  return jsonb_build_object('ok', true, 'records_replayed', v_cnt);
end;
$$;

revoke execute on function public.recalc_all_xp() from anon;
grant  execute on function public.recalc_all_xp() to authenticated;
