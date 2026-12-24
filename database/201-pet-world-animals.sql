-- ============================================================================
-- 201 · 新增 3 只普通档「国际明星动物」：羊驼 / 帝企鹅 / 长颈鹿
-- ----------------------------------------------------------------------------
-- 定位：tier = 'normal'、is_hidden = false → 与 163 / 200 号普通宠物完全同路：
--   · 商店「宠物蛋」可单买（egg:<key>，40 星光值，由本脚本第 2 步自动补）
--   · 盲盒蛋的普通池（enabled and not is_hidden）自动纳入，无需改 pet_open_egg
--   · 图鉴（pet_get_codex 全量生成）自动多 3 张卡
--   · 三阶段主图：baby Lv1 / adult Lv3 / skin Lv5（普通档规则沿用，不写 stages）
-- 素材（已放好）：
--   · 主图（512 + 256 缩略）：assets/pets/<key>-{baby,adult,skin}[-s].webp
--   · 微笑精灵（3 帧横排）：assets/pets/smile/<key>-{baby,adult,skin}.webp
--     alpaca / penguin / giraffe
-- 前端同步：js/pet-smile-data.js（PET_SMILE 9 条）、sw.js（预缓存清单 + sp-cache-v196）
--
-- 幂等：可重复执行。依赖：158（基础表）、164（tier / enabled 列）、181（skin2_img，可空）。
-- 执行位置：Supabase Dashboard → SQL Editor（整段 Run，单事务）。
-- ============================================================================

-- 0. 前置检查
do $$
begin
  if to_regclass('public.pet_species') is null or to_regclass('public.shop_item') is null then
    raise exception '缺少宠物表或商店表，请先执行 158-pet-module.sql';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pet_species' and column_name = 'tier') then
    raise exception 'pet_species 缺少 tier 列，请先执行 164-disaster-pets.sql';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pet_species' and column_name = 'enabled') then
    raise exception 'pet_species 缺少 enabled 列，请先执行 164-disaster-pets.sql';
  end if;
end $$;

-- 1. 三只国际动物（普通档 · 非隐藏 · 三阶段 · 可换装位留空）
--    配色取自各自主图：羊驼 奶油白 / 企鹅 冰蓝白 / 长颈鹿 暖金斑点
insert into public.pet_species(
  pet_key, name, trait, copy, baby_img, adult_img, skin_img,
  has_skin, color, color_alt, is_hidden, tier, sort_order, enabled
) values
  ('alpaca', '软绒羊驼', '治愈型',
   '来自南美洲安第斯山的羊驼，一身卷卷的绒毛像云朵一样软。',
   'assets/pets/alpaca-baby.webp',   'assets/pets/alpaca-adult.webp',   'assets/pets/alpaca-skin.webp',
   true, '#D9BFA5', '#F0E1D2', false, 'normal', 260, true),
  ('penguin', '摇摇企鹅', '团结型',
   '住在地球最南端的南极，穿着黑白小礼服，走路一摇一摆。',
   'assets/pets/penguin-baby.webp',  'assets/pets/penguin-adult.webp',  'assets/pets/penguin-skin.webp',
   true, '#C9D4E0', '#E6EDF4', false, 'normal', 270, true),
  ('giraffe', '高个长颈鹿', '好奇型',
   '来自非洲大草原的长颈鹿，长长的脖子能吃到最高处的树叶。',
   'assets/pets/giraffe-baby.webp',  'assets/pets/giraffe-adult.webp',  'assets/pets/giraffe-skin.webp',
   true, '#E0B278', '#F1D8B4', false, 'normal', 280, true)
on conflict (pet_key) do update
  set name       = excluded.name,
      trait      = excluded.trait,
      copy       = excluded.copy,
      baby_img   = excluded.baby_img,
      adult_img  = excluded.adult_img,
      skin_img   = excluded.skin_img,
      has_skin   = excluded.has_skin,
      color      = excluded.color,
      color_alt  = excluded.color_alt,
      is_hidden  = excluded.is_hidden,
      tier       = excluded.tier,
      sort_order = excluded.sort_order,
      enabled    = true,
      stages     = null;

-- 2. 指定宠物蛋上架（与 163 同口径：40 星光值，sort_order = 5200 + sort_order）
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note)
select 'egg:' || s.pet_key, 'pet_egg', s.name || '宠物蛋', 40, '宠物蛋', 5200 + s.sort_order, true,
       '孵出「' || s.name || '」；在背包里用小型孵蛋器直接打开'
  from public.pet_species s
 where s.pet_key in ('alpaca', 'penguin', 'giraffe')
   and s.enabled and not s.is_hidden
on conflict (item_key) do update
  set item_type  = excluded.item_type,
      name       = excluded.name,
      price      = excluded.price,
      group_name = excluded.group_name,
      sort_order = excluded.sort_order,
      enabled    = true,
      note       = excluded.note,
      updated_at = now();

-- 3. 自检：三只都要满足「普通 / 非隐藏 / 启用 / 三张主图齐全 / 蛋已上架」
do $$
declare
  k text;
  v public.pet_species%rowtype;
  n int;
begin
  foreach k in array array['alpaca', 'penguin', 'giraffe'] loop
    select * into v from public.pet_species where pet_key = k;
    if not found then
      raise exception '写入失败：pet_species 无 % 行', k;
    end if;
    if coalesce(v.tier, '') <> 'normal' or v.is_hidden or not v.enabled then
      raise exception '% 档位异常：tier=% is_hidden=% enabled=%', k, v.tier, v.is_hidden, v.enabled;
    end if;
    if v.baby_img <> 'assets/pets/' || k || '-baby.webp'
       or v.adult_img <> 'assets/pets/' || k || '-adult.webp'
       or v.skin_img <> 'assets/pets/' || k || '-skin.webp' then
      raise exception '% 主图字段异常：% / % / %', k, v.baby_img, v.adult_img, v.skin_img;
    end if;
    select count(*) into n from public.shop_item
     where item_key = 'egg:' || k and item_type = 'pet_egg' and price = 40 and enabled;
    if n <> 1 then
      raise exception '% 的宠物蛋未上架（egg:% 命中 % 行）', k, k, n;
    end if;
  end loop;
end $$;

-- ============================================================
-- 4. 验证（取消注释后执行）
-- ============================================================
-- ① 三只物种行：tier=normal / is_hidden=false / enabled=true / sort_order 260,270,280
-- select pet_key, name, trait, tier, is_hidden, enabled, sort_order, color, color_alt
--   from public.pet_species
--  where pet_key in ('alpaca', 'penguin', 'giraffe') order by sort_order;
-- ② 普通蛋已上架（3 行，price=40，sort_order 5460/5470/5480）
-- select item_key, name, price, sort_order, enabled from public.shop_item
--  where item_key in ('egg:alpaca', 'egg:penguin', 'egg:giraffe') order by sort_order;
-- ③ 盲盒普通池已自动纳入（含 3 只新宠）
-- select pet_key, name from public.pet_species
--  where enabled and not is_hidden and coalesce(tier, 'normal') = 'normal'
--    and pet_key in ('alpaca', 'penguin', 'giraffe');
-- ④ 学生端验收：
--    商店 → 宠物蛋 可买三只新宠的蛋；盲盒蛋（普通池）有机会开出；
--    图鉴 → 普通 多出 3 张卡（三阶段主图正常）；
--    乐园里点它们：幼体 / 成年体 / 成熟体 分别播「闭眼笑 / 脸红吐舌」三帧微笑精灵；
--    喂到 Lv.3 变成年体、Lv.5 变成熟体（羊驼成熟体戴安第斯花纹围巾、长颈鹿成熟体叼小绿叶）。
