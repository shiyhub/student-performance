-- ============================================================================
-- 171 · 宠物道具文案精简（v160）
-- ----------------------------------------------------------------------------
-- 为什么要有这个脚本：
--   背包和商店各存一份道具说明，必须同步，否则学生看到两套说法。
--   · 背包文案在 js/pet.js 的 BAG_ITEMS（随代码一起发，不在本脚本内）
--   · 商店文案在 shop_item.note（就是本脚本要改的）
--
-- 只动 2 行：tool:timebox / tool:tweezers
--   原文两条一字不差（都是「让正在孵化的盲盒蛋提前 3 小时出壳」），
--   商店里根本分不出区别。改成「手段」不同：一个拨快时间，一个挑开蛋壳。
--   名称、价格、排序、上下架状态一律不动。
--   （decoder / incubator / dna_cloner / reset 是每人生成一件、不进商店，
--     没有 shop_item 行，它们只改了 js/pet.js，无需 SQL。）
--
-- 幂等：重复跑只覆盖这 2 行 note，结果一致。
-- ============================================================================

update public.shop_item as s
   set note = v.note
  from (values
          ('tool:timebox',  '拨快时间，孵化提前 3 小时'),
          ('tool:tweezers', '挑开蛋壳，孵化提前 3 小时')
       ) as v(item_key, note)
 where s.item_key = v.item_key
   and s.item_type = 'pet_tool';

-- ---------------------------------------------------------------------------
-- 自检（SQL Editor 只显示最后一条语句，所以只留这一条）
--   期望：正好 2 行，note 各不相同；name / price / sort_order 与改动前一致
--   若显示 0 行 → 说明 item_key 对不上，别继续，先查 select item_key from shop_item
-- ---------------------------------------------------------------------------
select item_key, name, price, note, sort_order, enabled
  from public.shop_item
 where item_type = 'pet_tool'
 order by sort_order;
