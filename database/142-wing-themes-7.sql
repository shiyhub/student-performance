-- ============================================================================
-- 142-wing-themes-7.sql
--   上架 7 套「机影」卡片主题（wing1 ~ wing7），统一定价 36 星光值。
--
--   配套文件（须一起上传才生效）：
--     · assets/themes/wing1..7.webp     每张 960×904（2 倍超分，卡片口径 480×452）
--     · js/student.js   CARD_THEMES 已加 7 项
--     · css/student.css v209 区块：7 条背景图 + 7 组配色 + wing 前缀的层级规则
--     · sw.js           缓存版本 v112，预缓存已加 7 个文件
--
--   取景口径：头像圆（x 131~349 / y 48~266）会压断机身，所以每张都把主体压到
--     卡片下半带（内容顶边 y ≥ 238），上方用同一张照片的天空续接、羽化过渡；
--     主体完整不裁，圆的整个面积落在天空里。
--
--   编号说明：141 已被线上 11-26 手动上传的 141-exclude-test-from-rank.sql 占用
--     （140 同样被 140-checkin-and-dim-norm.sql 占用），本补丁让位排到 142。
--
--   说明：set_student_card_theme 只校验「商品存在 + 学生已拥有」，不写死主题名单，
--         插完商品行即可佩戴，无需改函数。可重复执行（幂等）。
-- ============================================================================

-- ------------------------------------------------------------
-- 1. 7 套机影主题（sort_order 4280 起，接在合影主题 4240-4270 之后）
-- ------------------------------------------------------------
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
values
  ('wing1', 'theme', '长翼掠沙', 36, '机影主题', 4280, true),
  ('wing2', 'theme', '暮色长翼', 36, '机影主题', 4290, true),
  ('wing3', 'theme', '尾焰追云', 36, '机影主题', 4300, true),
  ('wing4', 'theme', '赤焰穿云', 36, '机影主题', 4310, true),
  ('wing5', 'theme', '垂天铁翼', 36, '机影主题', 4320, true),
  ('wing6', 'theme', '碧空掠影', 36, '机影主题', 4330, true),
  ('wing7', 'theme', '葵海铁犁', 36, '机影主题', 4340, true)
on conflict (item_key) do update
  set item_type  = excluded.item_type,
      name       = excluded.name,
      price      = excluded.price,
      group_name = excluded.group_name,
      sort_order = excluded.sort_order,
      enabled    = excluded.enabled,
      updated_at = now();

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 2. 自检：应返回 7 行，price 全部 36，group_name = 机影主题
-- ------------------------------------------------------------
select item_key, name, price, group_name, sort_order, enabled
  from public.shop_item
 where item_key like 'wing%'
 order by sort_order;
