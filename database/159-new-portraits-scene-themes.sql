-- ============================================================================
-- 159-new-portraits-scene-themes.sql
--   一次上架本批 7 件素材：
--     · 2 张插画头像 → 分类「插画头像」（现有分类）
--         portrait3 插画·草帽少女 / portrait4 插画·金发少女
--     · 5 套卡片主题 → 分类「场景主题」（现有分类）
--         旧报花墙 / 道口云涌 / 苔庭石阶 / 剑来江湖 / 白鸽花信
--
--   定价：7 件一律 40 星光值（首次半价 20，仍为整数）。
--
--   配套文件（须一起上传仓库才生效）：
--     · assets/avatars/portrait3.webp / portrait3-s.webp      512 / 128
--     · assets/avatars/portrait4.webp / portrait4-s.webp      512 / 128
--     · assets/themes/scene-newspaper.webp                    480×452
--     · assets/themes/scene-crossing.webp   / scene-courtyard.webp
--     · assets/themes/scene-sword.webp      / scene-dove.webp 480×452
--     · js/student.js  CARD_THEMES 已加 5 项；IMG_KEY_RE / isNewKey 已把
--                      portrait 段扩到 portrait20~29；AVATAR_SM_KEYS 已加 portrait3/4
--     · css/student.css  v235 区块：5 条背景图 + 5 组 --ct-* 配色变量
--     · sw.js            缓存 sp-cache-v147，预缓存 +9 个文件（5 主题 + 2 头像 ×2）
--
--   说明：set_student_avatar / set_student_card_theme 只校验「商品存在 + 学生已拥有」，
--         不写死头像/主题名单，所以插商品行即可佩戴，无需改函数。
--         student_inventory 的 item_type check 在 132 号已放开 theme。
--   可重复执行（幂等）。
-- ============================================================================

-- ------------------------------------------------------------
-- 1. 2 张插画头像（sort_order 1340 起，接在 portrait2 的 1330 之后）
-- ------------------------------------------------------------
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
values
  ('portrait3', 'avatar', '插画·草帽少女', 40, '插画头像', 1340, true),
  ('portrait4', 'avatar', '插画·金发少女', 40, '插画头像', 1350, true)
on conflict (item_key) do update
  set item_type  = excluded.item_type,
      name       = excluded.name,
      price      = excluded.price,
      group_name = excluded.group_name,
      sort_order = excluded.sort_order,
      enabled    = true,
      updated_at = now();

-- ------------------------------------------------------------
-- 2. 5 套场景主题（sort_order 4350 起，接在 wing7 的 4340 之后）
-- ------------------------------------------------------------
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
values
  ('scene-newspaper', 'theme', '旧报花墙', 40, '场景主题', 4350, true),
  ('scene-crossing',  'theme', '道口云涌', 40, '场景主题', 4360, true),
  ('scene-courtyard', 'theme', '苔庭石阶', 40, '场景主题', 4370, true),
  ('scene-sword',     'theme', '剑来江湖', 40, '场景主题', 4380, true),
  ('scene-dove',      'theme', '白鸽花信', 40, '场景主题', 4390, true)
on conflict (item_key) do update
  set item_type  = excluded.item_type,
      name       = excluded.name,
      price      = excluded.price,
      group_name = excluded.group_name,
      sort_order = excluded.sort_order,
      enabled    = true,
      updated_at = now();

-- ------------------------------------------------------------
-- 3. 兜底：本批 7 件一律 40（只约束本批，不动其余商品）
-- ------------------------------------------------------------
update public.shop_item set price = 40, updated_at = now()
 where item_key in ('portrait3','portrait4',
                    'scene-newspaper','scene-crossing','scene-courtyard',
                    'scene-sword','scene-dove')
   and price <> 40;

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 4. 自检 ①：本批 7 件，类型与价格（期望 avatar 2 件 / theme 5 件，全部 40）
-- ------------------------------------------------------------
select item_type as 类型, count(*) as 件数,
       min(price) as 最低价, max(price) as 最高价
  from public.shop_item
 where item_key in ('portrait3','portrait4',
                    'scene-newspaper','scene-crossing','scene-courtyard',
                    'scene-sword','scene-dove')
 group by item_type
 order by item_type;

-- ------------------------------------------------------------
-- 5. 自检 ②：逐件明细 + 是否都挂在现有分类下（期望 7 行、enabled 全 true、分类为插画头像/场景主题）
-- ------------------------------------------------------------
select item_key as 键名, item_type as 类型, name as 名称, price as 价格,
       group_name as 分类, sort_order as 排序, enabled as 已启用
  from public.shop_item
 where item_key in ('portrait3','portrait4',
                    'scene-newspaper','scene-crossing','scene-courtyard',
                    'scene-sword','scene-dove')
 order by sort_order;

-- ------------------------------------------------------------
-- 6. 自检 ③：价格不符件数（期望 0）
-- ------------------------------------------------------------
select count(*) as 本批不是40星的件数
  from public.shop_item
 where item_key in ('portrait3','portrait4',
                    'scene-newspaper','scene-crossing','scene-courtyard',
                    'scene-sword','scene-dove')
   and price <> 40;
