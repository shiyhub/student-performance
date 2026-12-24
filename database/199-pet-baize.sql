-- ============================================================================
-- 199 · 新增神话宠物「月华白泽」（baize）：盲盒开出的第 6 只神话 · 四阶段 · 进图鉴
-- ----------------------------------------------------------------------------
-- 配套：素材已放入 assets/pets/ 与 assets/pets/smile/mythic/
--   · 主图（512 + 256 缩略）：baize-{baby,adult,skin,ultimate}[-s].webp
--     （四阶段均带残月/满月月层：前三阶残月，完全体满月 + 弱光环）
--   · 整图精灵（2048×512 四帧，7 步回放 150ms/步）：
--     smile/mythic/baize-{baby-hop,adult-prance,skin-flap,ultimate-howl}[-s].webp
--   前端同步：js/pet.js（MYTHIC_STAGES 兜底）、js/pet-smile-data.js（PET_SMILE_FULL 四条）、
--   sw.js（预缓存清单 + sp-cache-v194）。
--
-- 本脚本只做一件事：向 public.pet_species 写入 baize 一行（幂等 upsert）。
--   · is_hidden = true  → 不进商店、不能被基因克隆；只由「盲盒蛋」在神话池里开出
--     （pet_open_egg 盲盒分支：enabled and is_hidden and tier = 'mythic' 且未拥有 → 随机）
--   · tier = 'mythic'   → 神话档喂食规则（160/180 神话档）；盲盒神话/天灾均重置保底（198）
--   · stages 四键齐全   → 外观栏 4 档（1 幼体 / 2 成年体 / 3 成熟体 / 4 完全体）
--   · 图鉴（pet_get_codex）按 pet_species 全量生成：自动多出这张神话卡，未拥有显示 ？？？、
--     开出后由 trg_pet_codex_unlock 触发永久解锁存档（179），无需改 SQL 函数。
--   · 不建 shop_item（隐藏款不单卖）。
--
-- 幂等：可重复执行。依赖：158（基础表）、164（tier / stages 列）；177/178 已执行时第 1、2 步为空操作。
-- 执行位置：Supabase Dashboard → SQL Editor（整段 Run，单事务）。
-- ============================================================================

-- 0. 前置检查
do $$
begin
  if to_regclass('public.pet_species') is null or to_regclass('public.pet_form_rule') is null
     or to_regclass('public.pet_owned') is null then
    raise exception '缺少宠物表，请先执行 158-pet-module.sql';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pet_form_rule' and column_name = 'tier') then
    raise exception 'pet_form_rule 缺少 tier 列，请先执行 164-disaster-pets.sql';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pet_species' and column_name = 'stages') then
    raise exception 'pet_species 缺少 stages 列，请先执行 164-disaster-pets.sql';
  end if;
end $$;

-- 1. 允许 pet_owned.form = 4（幂等兜底；177/178 已执行时为空操作）
do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.pet_owned'::regclass
       and contype = 'c'
       and pg_get_constraintdef(oid) like '%form%'
  loop
    execute format('alter table public.pet_owned drop constraint %I', c.conname);
  end loop;
  alter table public.pet_owned
    add constraint pet_owned_form_check check (form between 1 and 4);
end $$;

-- 2. 神话档四阶段外观规则（幂等 upsert；177/178 已写入时保持 1/3/5/5）
insert into public.pet_form_rule(tier, form, unlock_level, stage, label) values
  ('mythic', 1, 1, 'baby',     '幼体'),
  ('mythic', 2, 3, 'adult',    '成年体'),
  ('mythic', 3, 5, 'skin',     '成熟体'),
  ('mythic', 4, 5, 'ultimate', '完全体')
on conflict (tier, form) do update
  set unlock_level = excluded.unlock_level,
      stage        = excluded.stage,
      label        = excluded.label;

-- 3. 白泽：神话隐藏款（只从盲盒蛋开出），四阶段图片映射
--    颜色取冰蓝白毛配色：主色 #C9DDF2（冷银蓝） / 辅色 #FAFCFF（月白）
insert into public.pet_species(
  pet_key, name, trait, copy, baby_img, adult_img, skin_img,
  has_skin, color, color_alt, is_hidden, tier, sort_order, stages, enabled
) values (
  'baize', '月华白泽', '神兽·白泽',
  '通晓万物的小神兽，踏着满月清辉来陪你解难题。',
  'assets/pets/baize-baby.webp',
  'assets/pets/baize-adult.webp',
  'assets/pets/baize-skin.webp',
  true, '#C9DDF2', '#FAFCFF', true, 'mythic', 950,
  '{"baby":"assets/pets/baize-baby.webp","adult":"assets/pets/baize-adult.webp","skin":"assets/pets/baize-skin.webp","ultimate":"assets/pets/baize-ultimate.webp"}'::jsonb,
  true
)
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
      stages     = excluded.stages,
      enabled    = true;

-- 4. 自检：写入结果必须满足「神话 / 隐藏 / 四阶段 / 可开」
do $$
declare
  v public.pet_species%rowtype;
begin
  select * into v from public.pet_species where pet_key = 'baize';
  if not found then
    raise exception '白泽写入失败：pet_species 无 baize 行';
  end if;
  if v.tier <> 'mythic' or not v.is_hidden or not v.enabled then
    raise exception '白泽档位异常：tier=% is_hidden=% enabled=%', v.tier, v.is_hidden, v.enabled;
  end if;
  if coalesce(v.stages->>'baby', '') = '' or coalesce(v.stages->>'adult', '') = ''
     or coalesce(v.stages->>'skin', '') = '' or coalesce(v.stages->>'ultimate', '') = '' then
    raise exception '白泽 stages 四键不齐：%', v.stages;
  end if;
  if v.baby_img <> 'assets/pets/baize-baby.webp' or v.skin_img <> 'assets/pets/baize-skin.webp' then
    raise exception '白泽主图字段异常：% / %', v.baby_img, v.skin_img;
  end if;
end $$;

-- ============================================================
-- 5. 验证（取消注释后执行）
-- ============================================================
-- ① 白泽物种行：tier=mythic / is_hidden=true / enabled=true / 四阶段键齐全
-- select pet_key, name, trait, tier, is_hidden, enabled, sort_order, stages
--   from public.pet_species where pet_key = 'baize';
-- ② 神话隐藏池：应为 6 只（dragon / qilin / phoenix / suanni / qiongqi / baize）
-- select pet_key, name, sort_order from public.pet_species
--  where enabled and is_hidden and tier = 'mythic' order by sort_order;
-- ③ 确认没有给白泽建单独售卖的蛋（应返回 0 行）
-- select * from public.shop_item where item_key = 'egg:baize';
-- ④ 学生端验收：
--    盲盒蛋（神话池）有机会开出「月华白泽」，弹窗显示神话隐藏伙伴；
--    图鉴 → 神话 多出「月华白泽」卡：未拥有显示 ？？？ / 盲盒里见，开出后永久「已激活」；
--    乐园里点白泽：幼体播「好奇小跳」、成体「振翼轻跃」、成熟体「振翼生风」、完全体「啸月」
--    （整图四帧回放）；喂到 Lv.5 解锁完全体外观，主图切到满月弱光环完全体。
