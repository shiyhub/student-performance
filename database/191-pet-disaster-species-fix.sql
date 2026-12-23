-- ============================================================================
-- 191 · 修正非隐藏天灾物种与指定蛋（P1-2）
-- ----------------------------------------------------------------------------
-- 线上同时存在两套天灾物种：
--   · 164 脚本定义的 hundun / qiongqi2 / taowu / taotie / xiangliu / fei（被改成 is_hidden=false）
--   · 另一套隐藏款 dis-hundun … dis-fei（is_hidden=true，盲盒隐藏池实际产出）
-- 结果：前 6 只出现在领养页、图鉴直接显示名字、可买指定蛋（pet_shop_catalog 里
--       有 egg:hundun 等 6 个商品），违背 164「天灾级全部为隐藏物种」的设计。
--
-- 本脚本只做数据修正、不删任何已拥有的宠物：
--   1. 把 6 只非隐藏天灾 species 置为 is_hidden=true（已拥有的保留，图鉴恢复 ???）；
--   2. 下架对应的 6 个指定蛋商品（shop_item.enabled=false）；
--   3. 已购买但还在背包等待的指定蛋改为盲盒蛋（6 小时后可开），避免变成死蛋。
-- 幂等：可重复执行。
-- ============================================================================

do $$
begin
  if to_regclass('public.pet_species') is null or to_regclass('public.shop_item') is null then
    raise exception '缺少 pet_species / shop_item，请先确认 158 / 164 已执行';
  end if;
end $$;

-- 1. 天灾物种一律隐藏
update public.pet_species
   set is_hidden = true
 where tier = 'disaster'
   and is_hidden = false
   and pet_key in ('hundun', 'qiongqi2', 'taowu', 'taotie', 'xiangliu', 'fei');

-- 2. 下架对应的指定蛋商品
update public.shop_item
   set enabled = false
 where item_type = 'pet_egg'
   and item_key in ('egg:hundun', 'egg:qiongqi2', 'egg:taowu', 'egg:taotie', 'egg:xiangliu', 'egg:fei');

-- 3. 背包里等待中的指定蛋改成盲盒蛋（保留实付 cost，可正常孵化/回收）
update public.pet_egg_item
   set egg_key  = 'egg:blind',
       is_blind = true,
       hatch_at = coalesce(hatch_at, now() + interval '6 hours')
 where status = 'waiting'
   and egg_key in ('egg:hundun', 'egg:qiongqi2', 'egg:taowu', 'egg:taotie', 'egg:xiangliu', 'egg:fei');

-- 自检（只读）：
-- select pet_key, name, tier, is_hidden, enabled from public.pet_species
--  where tier = 'disaster' order by sort_order, pet_key;
--   -- 期望所有 tier='disaster' 的行 is_hidden 均为 true
-- select item_key, enabled from public.shop_item
--  where item_key in ('egg:hundun','egg:qiongqi2','egg:taowu','egg:taotie','egg:xiangliu','egg:fei');
--   -- 期望 enabled 均为 false

notify pgrst, 'reload schema';
