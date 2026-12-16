-- ============================================================
-- 177-mythic-dragon-phoenix.sql
-- 神话宠物重制（龙 / 凤凰）：接入四阶段立绘 + 第四外观「完全体」
-- ------------------------------------------------------------
-- 配套：素材已覆盖 assets/pets/ 下 dragon/phoenix 的 -adult / -skin，
--       新增 -ultimate（512 主图 + 256 缩略图）与 7 套 4 帧整图精灵
--       （assets/pets/smile/mythic/）；前端改动见同一提交。
-- 本脚本做三件事：
--   1) 放开 pet_owned.form 到 1..4（158 建表时是 1..3；164 只放开了
--      pet_form_rule，没放开这里，写第 4 外观会被 check 拦下）
--   2) 补 mythic 档外观规则（1 幼体 Lv1 / 2 成年体 Lv3 / 3 成熟体 Lv5 /
--      4 完全体 Lv5）——神话档原本共用 normal 的 1..3 规则；
--      只有带 stages.ultimate 立绘的物种（龙 / 凤凰）前端才会显示第 4 档，
--      其余神话（麒麟 / 狻猊 / 穷奇）不受影响
--   3) 给龙 / 凤凰写入四阶段图片映射 stages（baby / adult / skin / ultimate）
-- 可重复执行。执行位置：Supabase Dashboard → SQL Editor（整段 Run，单事务）。
-- 顺序：先把新版前端/素材发布上线（新前端会先按 stages 判断，不依赖本脚本），再执行本脚本；
--       旧前端缓存未刷新前可能多出重复外观按钮，刷新一次即可。
-- ============================================================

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

-- 1. 允许 pet_owned.form = 4（先删旧的 1..3 检查，再建 1..4）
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

-- 2. 神话档四阶段外观规则（upsert，旧 1..3 保持原解锁等级）
insert into public.pet_form_rule(tier, form, unlock_level, stage, label) values
  ('mythic', 1, 1, 'baby',     '幼体'),
  ('mythic', 2, 3, 'adult',    '成年体'),
  ('mythic', 3, 5, 'skin',     '成熟体'),
  ('mythic', 4, 5, 'ultimate', '完全体')
on conflict (tier, form) do update
  set unlock_level = excluded.unlock_level,
      stage        = excluded.stage,
      label        = excluded.label;

-- 3. 龙 / 凤凰四阶段图片映射
update public.pet_species
   set stages = '{"baby":"assets/pets/dragon-baby.webp","adult":"assets/pets/dragon-adult.webp","skin":"assets/pets/dragon-skin.webp","ultimate":"assets/pets/dragon-ultimate.webp"}'::jsonb
 where pet_key = 'dragon';

update public.pet_species
   set stages = '{"baby":"assets/pets/phoenix-baby.webp","adult":"assets/pets/phoenix-adult.webp","skin":"assets/pets/phoenix-skin.webp","ultimate":"assets/pets/phoenix-ultimate.webp"}'::jsonb
 where pet_key = 'phoenix';

-- ============================================================
-- 4. 验证（取消注释后执行）
-- ============================================================
-- ① 神话档外观规则（应有 4 行：1/3/5/5，stage = baby/adult/skin/ultimate）
-- select tier, form, unlock_level, stage, label from public.pet_form_rule
--  where tier = 'mythic' order by form;
-- ② 龙 / 凤凰 stages 四键齐全；麒麟仍为 null（不显示第 4 档）
-- select pet_key, name, tier, stages from public.pet_species
--  where pet_key in ('dragon', 'phoenix', 'qilin') order by pet_key;
-- ③ pet_owned.form 约束已是 1..4
-- select conname, pg_get_constraintdef(oid) from pg_constraint
--  where conrelid = 'public.pet_owned'::regclass and contype = 'c' and conname = 'pet_owned_form_check';
-- ④ 学生端验收：
--   乐园里点龙 / 凤凰：二阶段、三阶段、四阶段都会播整图 4 帧动作（龙四阶段每次点击在振翅/咆哮间轮换）；
--   喂到 Lv.5 解锁「完全体」外观按钮；点外观按钮切到第 4 档后，主图应变为龙/凤凰 ultimate。
