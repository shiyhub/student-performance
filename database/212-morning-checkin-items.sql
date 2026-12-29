-- ============================================================================
-- 212：早到三项打卡 · 打卡项就位（班务打卡 / 劳动打卡 / 作业打卡）
-- 背景：学生端 v212 每天早上 7:43 强制弹出「班务 / 劳动 / 作业」三项打卡，
--       前端按名称匹配打卡项；线上原本只有「劳动打卡」「完成作业打卡」两项，
--       本脚本新增「班务打卡」，并把「完成作业打卡」更名为「作业打卡」，
--       使三项名称与强制弹窗一致。
-- 幂等：可重复执行（同名判断）；不改动已有打卡记录（checkin_log 保留当时快照）。
-- ============================================================================
do $$
declare
  v_banwu uuid;
begin
  -- 1) 「完成作业打卡」更名为「作业打卡」（仅当旧名存在且新名不存在时）
  if exists (select 1 from public.checkin_item where lower(btrim(name)) = '完成作业打卡')
     and not exists (select 1 from public.checkin_item where lower(btrim(name)) = '作业打卡') then
    update public.checkin_item
       set name = '作业打卡', updated_at = now()
     where lower(btrim(name)) = '完成作业打卡';
  end if;

  -- 2) 新增「班务打卡」：德育 · 2 星光 · 排在第一项
  select id into v_banwu from public.checkin_item where lower(btrim(name)) = '班务打卡' limit 1;
  if v_banwu is null then
    insert into public.checkin_item(name, dim, xp, icon, note, enabled, sort_order)
    values ('班务打卡', 'de', 2, '📋', '到校后交作业、整理书包课桌，配合班务检查', true, 5);
  else
    update public.checkin_item
       set enabled = true, updated_at = now()
     where id = v_banwu and enabled = false;
  end if;

  -- 3) 三项都确保启用（劳动 / 作业若被停用则恢复；分值/维度保持老师原设置）
  update public.checkin_item
     set enabled = true, updated_at = now()
   where lower(btrim(name)) in ('劳动打卡', '作业打卡')
     and enabled = false;
end $$;

-- 执行结果自查：应显示 班务 / 劳动 / 作业 三项（启用中）
select name as 打卡项, dim as 维度, xp as 星光, enabled as 已启用, sort_order as 排序
  from public.checkin_item
 where lower(btrim(name)) in ('班务打卡', '劳动打卡', '作业打卡')
 order by sort_order;
