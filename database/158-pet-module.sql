-- ============================================================
-- 158 · 宠物养成奖励模块
-- ------------------------------------------------------------
-- 规则：
--   · 学生首次进入自选一只宠物（免费，只能领养一次）
--   · 每获得 1 点星光值同步获得 1 份宠物粮食（1:1，跟 student_info.xp 增量）
--   · 喂养粮食提升宠物等级，Lv1→Lv5，5 级成熟；每升一级体型长大
--   · **每 10 份粮食喂食一次**（一次喂食 = 10 粮）
--   · 普通宠物每升一级需喂 4 / 6 / 8 / 10 次（即 40 / 60 / 80 / 100 粮）
--   · 神话宠物（龙/麒麟/凤凰/狻猊/穷奇）每升一级需喂 6 / 8 / 10 / 12 次（60 / 80 / 100 / 120 粮）
--   · 每只宠物在乐园里占一个**固定位置**（pet_owned.slot），新伙伴自动排到下一个空位
--   · 升级解锁新外观，学生可保持当前形态，也可在已解锁外观间自由切换
--   · 粮食不足可在商店用星光值按 1:1 购买
--   · 点击宠物 = 抚摸（每天 5 次）；读取当天表现，表现良好时触发鼓励反馈
--   · **背包**：宠物、蛋、道具都在背包里；乐园只摆「已摆放」的宠物（pet_owned.placed）
--   · **买蛋不再当场开**：蛋先进背包
--       - 指定蛋（40 星光值）：在背包里用**小型孵蛋器**直接打开
--       - 盲盒蛋（20 星光值）：需孵化 **6 小时**；可用道具加速
--   · **道具**：小型孵蛋器（每人永久 1 个，不消耗、不售卖）
--             时空孵化箱 / 镊子（各 5 星光值，各加速 3 小时，可重复购买）
--   · **班级等级折扣**（商店通用，不只宠物类）：
--       班级 7 级 = 原价；之后每升一级再打一次九五折（折上折，原价 × 0.95 的 n 次方，n = 等级 − 7）
--       只有**原价高于 10 星光值**的商品参与；折后价四舍五入只取整数，最低 1 星光值
--       与「首次兑换半价」不叠加，两者取更低的一个
--
-- 边界（重要）：
--   · 本模块**不修改 student_info.xp**，不新增任何加分入口
--   · 买粮食 / 买蛋 / 买道具只消耗可消费星光值（star_spend），走 shop_order 留痕
--   · 新表全部开启 RLS 且不给 anon 任何 policy，只能经 security definer RPC 访问
--   · pet_open_egg 是内部函数，**不给 anon 授权**（否则可以绕过购买直接开蛋）
--
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run（单事务，失败全回滚）
-- 前置：109 / 117 / 135 / 152 / 155 已执行
-- 可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.student_info') is null then
    raise exception '缺少 public.student_info，请先执行基础脚本';
  end if;
  if to_regclass('public.student_wallet') is null then
    raise exception '缺少 public.student_wallet，请先执行 109-star-currency.sql';
  end if;
  if to_regprocedure('public.xp_today()') is null then
    raise exception '缺少 public.xp_today()，请先执行 137-exam-star-reconcile.sql';
  end if;
  if to_regprocedure('public.star_spend(text,text,integer,text,text)') is null then
    raise exception '缺少 public.star_spend()，请先执行 109-star-currency.sql';
  end if;
  if to_regclass('public.shop_order') is null then
    raise exception '缺少 public.shop_order，请先执行 135-shop-order-refund.sql';
  end if;
  if to_regclass('public.xp_log') is null then
    raise exception '缺少 public.xp_log，请先执行 93-xp-precision.sql';
  end if;
  if to_regclass('public.class_progress') is null then
    raise exception '缺少 public.class_progress，请先执行 109-star-currency.sql';
  end if;
  if to_regprocedure('public.record_item_xp(jsonb)') is null then
    raise exception '缺少 public.record_item_xp(jsonb)，请先执行 155-star-accounting-fix.sql';
  end if;
end $$;

-- 152 加的说明列（幂等兜底，避免旧库没有这一列导致种子插入失败）
alter table public.shop_item add column if not exists note text;

-- ------------------------------------------------------------
-- 0b. 班级等级折扣（商店通用：宠物蛋 / 道具 / 头像 / 头像框 / 主题 / 日常卡都算）
--     · 班级 7 级 = 原价；之后每升一级再打一次九五折（折上折：原价 × 0.95^n，n = 等级 − 7）
--     · 只有**原价高于 10 星光值**的商品参与打折
--     · 折后价四舍五入只取整数，最低 1 星光值（不会出现免费商品）
--     · 与「首次兑换半价」不叠加，两者取更低的一个（见 buy_shop_item / get_shop_catalog）
--     · 打折口径只在这三个函数里改，别处不要再算一遍价
-- ------------------------------------------------------------
create or replace function public.shop_class_level(p_class text)
returns integer
language sql
stable
security definer
set search_path to 'public'
as $$
  select greatest(1, coalesce(
           (select level from public.class_progress where class = btrim(coalesce(p_class, ''))), 1));
$$;

create or replace function public.shop_discount_rate(p_class text)
returns numeric
language sql
stable
security definer
set search_path to 'public'
as $$
  select power(0.95::numeric, greatest(0, public.shop_class_level(p_class) - 7));
$$;

create or replace function public.shop_price_of(p_class text, p_price integer)
returns integer
language sql
stable
security definer
set search_path to 'public'
as $$
  select case
           when coalesce(p_price, 0) <= 10 then coalesce(p_price, 0)
           else greatest(1, round(coalesce(p_price, 0) * public.shop_discount_rate(p_class))::int)
         end;
$$;

revoke execute on function public.shop_class_level(text)  from public, anon, authenticated;
revoke execute on function public.shop_discount_rate(text) from public, anon, authenticated;
revoke execute on function public.shop_price_of(text, integer) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 1. 图鉴：物种 / 隐藏宠物
--    素材统一放在 assets/pets/<pet_key>-<stage>.webp（512 主图 + 256 缩略图）
-- ------------------------------------------------------------
create table if not exists public.pet_species (
  pet_key    text primary key,
  name       text not null,
  trait      text not null default '',
  copy       text not null default '',
  baby_img   text not null default '',
  adult_img  text not null default '',
  skin_img   text not null default '',          -- 空串 = 该物种没有专属皮肤
  has_skin   boolean not null default false,
  color      text not null default '#DCCAB2',
  color_alt  text not null default '#EBE6D6',
  is_hidden  boolean not null default false,    -- 隐藏宠物：只能由盲盒蛋开出
  tier       text not null default 'normal',    -- normal 普通 / mythic 神话（喂食次数更多）
  enabled    boolean not null default true,
  sort_order int  not null default 100,
  created_at timestamptz not null default now()
);

alter table public.pet_species add column if not exists tier text not null default 'normal';

do $$
begin
  if not exists (select 1 from pg_constraint
                   where conrelid = 'public.pet_species'::regclass
                     and conname = 'pet_species_tier_check') then
    alter table public.pet_species
      add constraint pet_species_tier_check check (tier in ('normal', 'mythic'));
  end if;
end $$;

create index if not exists idx_pet_species_sort on public.pet_species(sort_order, pet_key);

-- ------------------------------------------------------------
-- 2. 等级规则（Lv1→Lv5，need_food = 升到下一级所需粮食；Lv5 为满级）
--    · 每 10 份粮食喂食一次，所以 need_food 都是 10 的倍数
--    · 普通：4/6/8/10 次 → 40/60/80/100 粮
--    · 神话：6/8/10/12 次 → 60/80/100/120 粮
--    scale = 该等级下的体型系数（每升一级都会长大）
-- ------------------------------------------------------------
create table if not exists public.pet_level_rule (
  tier      text not null default 'normal' check (tier in ('normal', 'mythic')),
  level     int  not null check (level between 1 and 5),
  need_food int  not null default 0 check (need_food >= 0),
  scale     numeric(4,2) not null default 1,
  primary key (tier, level)
);

-- 旧版本（只有 level 主键）升级：加 tier 列并换主键
alter table public.pet_level_rule add column if not exists tier text not null default 'normal';

do $$
begin
  if exists (select 1 from pg_constraint c
               where c.conrelid = 'public.pet_level_rule'::regclass
                 and c.contype = 'p'
                 and pg_get_constraintdef(c.oid) = 'PRIMARY KEY (level)') then
    alter table public.pet_level_rule drop constraint pet_level_rule_pkey;
    alter table public.pet_level_rule add primary key (tier, level);
  end if;
  if not exists (select 1 from pg_constraint
                   where conrelid = 'public.pet_level_rule'::regclass
                     and conname = 'pet_level_rule_tier_check') then
    alter table public.pet_level_rule
      add constraint pet_level_rule_tier_check check (tier in ('normal', 'mythic'));
  end if;
end $$;

-- ------------------------------------------------------------
-- 3. 外观规则（form 1..3；stage 决定用哪张素材）
-- ------------------------------------------------------------
create table if not exists public.pet_form_rule (
  form         int primary key check (form between 1 and 3),
  unlock_level int not null check (unlock_level between 1 and 5),
  stage        text not null check (stage in ('baby', 'adult', 'skin')),
  label        text not null
);

-- ------------------------------------------------------------
-- 4. 学生拥有的宠物（每只一行）
-- ------------------------------------------------------------
create table if not exists public.pet_owned (
  class        text not null,
  student_name text not null,
  pet_key      text not null references public.pet_species(pet_key) on delete cascade,
  level        int  not null default 1 check (level between 1 and 5),
  food_fed     int  not null default 0 check (food_fed >= 0),   -- 本级已喂粮食
  form         int  not null default 1 check (form between 1 and 3),
  slot         int  not null default 0 check (slot >= 0),      -- 乐园里的固定位置（1 起，0 = 未分配）
  placed       boolean not null default true,                  -- 是否摆在乐园里（false = 收回背包）
  source       text not null default 'pick',                    -- pick / egg_pick / egg_blind
  acquired_at  timestamptz not null default now(),
  primary key (class, student_name, pet_key)
);

alter table public.pet_owned add column if not exists slot int not null default 0;
alter table public.pet_owned add column if not exists placed boolean not null default true;

create index if not exists idx_pet_owned_stu on public.pet_owned(class, student_name);

-- 位置回填（幂等）：slot=0 的行按领养时间排队补号
-- 说明：不给 slot 建唯一索引，避免整段脚本因个别脏数据中断；
--       分配在 pet_lock 事务锁内用 max(slot)+1，自检里查重复即可。
do $$
begin
  update public.pet_owned o
     set slot = sub.n
    from (select class, student_name, pet_key,
                 row_number() over (partition by class, student_name
                                    order by acquired_at, pet_key) as n
            from public.pet_owned
           where slot = 0) sub
   where o.class        = sub.class
     and o.student_name = sub.student_name
     and o.pet_key      = sub.pet_key
     and o.slot         = 0;
end $$;

-- ------------------------------------------------------------
-- 5. 学生宠物状态（每人一行的「当前」信息）
-- ------------------------------------------------------------
create table if not exists public.pet_state (
  class        text not null,
  student_name text not null,
  active_pet   text,                                   -- 当前展示的宠物
  touch_date   date,
  touch_count  int  not null default 0 check (touch_count >= 0),
  adopted_at   timestamptz,
  updated_at   timestamptz not null default now(),
  primary key (class, student_name)
);

-- ------------------------------------------------------------
-- 6. 粮食余额 + 流水
-- ------------------------------------------------------------
create table if not exists public.pet_food (
  class         text not null,
  student_name  text not null,
  balance       int not null default 0 check (balance >= 0),
  total_gained  int not null default 0 check (total_gained  >= 0),  -- 星光值转化 + 盲盒折算（毛额，不因回退减少）
  total_bought  int not null default 0 check (total_bought  >= 0),  -- 商店购买
  total_fed     int not null default 0 check (total_fed     >= 0),  -- 已喂给宠物
  total_revoked int not null default 0 check (total_revoked >= 0),  -- 星光值回退时扣回的未用粮食
  updated_at    timestamptz not null default now(),
  primary key (class, student_name),
  -- 恒等式：余额 = 获得 + 购买 − 喂养 − 扣回
  constraint chk_pet_food_balance
    check (balance = total_gained + total_bought - total_fed - total_revoked)
);

alter table public.pet_food add column if not exists total_revoked int not null default 0;

create table if not exists public.pet_food_ledger (
  id            uuid primary key default gen_random_uuid(),
  class         text not null,
  student_name  text not null,
  amount        int  not null,                 -- 正=获得，负=消耗/扣回
  balance_after int  not null default 0,
  source        text not null default 'earn',  -- earn / buy / feed / revoke / opening
  ref           text,
  note          text,
  created_at    timestamptz not null default now()
);

create index if not exists idx_pet_food_ledger_stu
  on public.pet_food_ledger(class, student_name, created_at desc);

-- ------------------------------------------------------------
-- 7. 开蛋记录
-- ------------------------------------------------------------
create table if not exists public.pet_egg_log (
  id           uuid primary key default gen_random_uuid(),
  class        text not null,
  student_name text not null,
  egg_key      text not null,                  -- egg:blind / egg:<pet_key>
  pet_key      text not null,                  -- 实际开出的宠物
  is_hidden    boolean not null default false,
  duplicated   boolean not null default false, -- 开到已拥有的 → 折算粮食
  cost         int  not null default 0,
  created_at   timestamptz not null default now()
);

create index if not exists idx_pet_egg_log_stu
  on public.pet_egg_log(class, student_name, created_at desc);

-- ------------------------------------------------------------
-- 7b. 背包：还没孵出来的蛋
--     · 买蛋不再当场开，蛋先进这里
--     · 指定蛋：hatch_at 为 null → 在背包里用小型孵蛋器直接打开
--     · 盲盒蛋：hatch_at = 购买时间 + 6 小时；可用道具加速
-- ------------------------------------------------------------
create table if not exists public.pet_egg_item (
  id           uuid primary key default gen_random_uuid(),
  class        text not null,
  student_name text not null,
  egg_key      text not null,                  -- egg:blind / egg:<pet_key>
  is_blind     boolean not null default false,
  hatch_at     timestamptz,                    -- null = 指定蛋，可直接开
  speedup_sec  int  not null default 0 check (speedup_sec >= 0),  -- 累计已加速秒数（留痕）
  status       text not null default 'waiting'
                 check (status in ('waiting', 'used')),
  cost         int  not null default 0,
  created_at   timestamptz not null default now(),
  used_at      timestamptz
);

create index if not exists idx_pet_egg_item_stu
  on public.pet_egg_item(class, student_name, created_at desc);

-- ------------------------------------------------------------
-- 7c. 背包：道具
--     · incubator 小型孵蛋器：每人永久 1 个，不消耗、不售卖
--     · timebox   时空孵化箱：加速 3 小时，5 星光值
--     · tweezers  镊子：加速 3 小时，5 星光值
-- ------------------------------------------------------------
create table if not exists public.pet_bag_item (
  class        text not null,
  student_name text not null,
  item_key     text not null
                 check (item_key in ('incubator', 'timebox', 'tweezers')),
  qty          int  not null default 0 check (qty >= 0),
  updated_at   timestamptz not null default now(),
  primary key (class, student_name, item_key)
);

-- 每个学生开局自带一个小型孵蛋器（幂等；已有的不覆盖）
insert into public.pet_bag_item(class, student_name, item_key, qty)
select i.class, i.student_name, 'incubator', 1
  from public.student_info i
on conflict (class, student_name, item_key) do nothing;

-- ------------------------------------------------------------
-- 8. RLS：只给教师（authenticated）直连；anon 只能走 RPC
-- ------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array[
    'pet_species','pet_level_rule','pet_form_rule',
    'pet_owned','pet_state','pet_food','pet_food_ledger','pet_egg_log',
    'pet_egg_item','pet_bag_item'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists p_%s_teacher on public.%I', t, t);
    execute format('create policy p_%s_teacher on public.%I for all to authenticated using (true) with check (true)', t, t);
  end loop;
end $$;

-- ------------------------------------------------------------
-- 9. 种子数据：等级规则 / 外观规则 / 图鉴
-- ------------------------------------------------------------
insert into public.pet_level_rule(tier, level, need_food, scale) values
  ('normal', 1,  40, 0.52),
  ('normal', 2,  60, 0.64),
  ('normal', 3,  80, 0.78),
  ('normal', 4, 100, 0.90),
  ('normal', 5,   0, 1.00),
  ('mythic', 1,  60, 0.52),
  ('mythic', 2,  80, 0.64),
  ('mythic', 3, 100, 0.78),
  ('mythic', 4, 120, 0.90),
  ('mythic', 5,   0, 1.00)
on conflict (tier, level) do update
  set need_food = excluded.need_food,
      scale     = excluded.scale;

insert into public.pet_form_rule(form, unlock_level, stage, label) values
  (1, 1, 'baby',  '幼体'),
  (2, 3, 'adult', '成年体'),
  (3, 5, 'skin',  '成熟体')
on conflict (form) do update
  set unlock_level = excluded.unlock_level,
      stage        = excluded.stage,
      label        = excluded.label;

insert into public.pet_species(pet_key, name, trait, copy, baby_img, adult_img, skin_img, has_skin, color, color_alt, is_hidden, sort_order) values
  ('cheetah',      '斑斑猎豹', '勇气型', '敏捷又专注，总能勇敢地跨出第一步。',
   'assets/pets/cheetah-baby.webp', 'assets/pets/cheetah-adult.webp', 'assets/pets/cheetah-skin.webp', true, '#DACBB4', '#EADFD7', false, 10),
  ('seal',         '糯米海豹', '温柔型', '安静又可靠，会认真倾听每个伙伴。',
   'assets/pets/seal-baby.webp', 'assets/pets/seal-adult.webp', 'assets/pets/seal-skin.webp', true, '#D2BCBC', '#E5DCDD', false, 20),
  ('koala',        '灰灰考拉', '沉稳型', '遇到难题也不着急，慢慢想就会找到答案。',
   'assets/pets/koala-baby.webp', 'assets/pets/koala-adult.webp', 'assets/pets/koala-skin.webp', true, '#D2BCBC', '#E5DCDD', false, 30),
  ('owl',          '森林猫头鹰', '观察型', '善于发现细微变化，不放过每一个新线索。',
   'assets/pets/owl-baby.webp', 'assets/pets/owl-adult.webp', 'assets/pets/owl-skin.webp', true, '#D2C7BC', '#E5DFDC', false, 40),
  ('dog-white-old','奶油狗狗', '友善型', '微笑是它的超能力，总能让大家放松下来。',
   'assets/pets/dog-white-old-baby.webp', 'assets/pets/dog-white-old-adult.webp', 'assets/pets/dog-white-old-skin.webp', true, '#D2C7BC', '#E5DFDC', false, 50),
  ('tiger',        '微笑虎',   '自信型', '带着大大的笑容，相信每次尝试都有意义。',
   'assets/pets/tiger-baby.webp', 'assets/pets/tiger-adult.webp', 'assets/pets/tiger-skin.webp', true, '#D9C7B5', '#E9E4D8', false, 60),
  ('wolf',         '银影灰狼', '守护型', '沉稳的守护者，认真守护每一位伙伴。',
   'assets/pets/wolf-baby.webp', 'assets/pets/wolf-adult.webp', 'assets/pets/wolf-skin.webp', true, '#ADB2B6', '#D2D5D6', false, 70),
  ('dog-brown',    '长耳狗狗', '伙伴型', '长大后依然热情，是最可靠的学习伙伴。',
   'assets/pets/dog-brown-baby.webp', 'assets/pets/dog-brown-adult.webp', 'assets/pets/dog-brown-skin.webp', true, '#C9AD96', '#E5D7CA', false, 80),
  ('fox',          '赤尾狐狸', '智慧型', '灵活又聪明，总能想到解决问题的新办法。',
   'assets/pets/fox-baby.webp', 'assets/pets/fox-adult.webp', 'assets/pets/fox-skin.webp', true, '#CE9469', '#E7CBB5', false, 90),
  ('rabbit',       '长耳灰兔', '敏捷型', '动作轻快，遇到学习挑战总能快速响应。',
   'assets/pets/rabbit-baby.webp', 'assets/pets/rabbit-adult.webp', 'assets/pets/rabbit-skin.webp', true, '#BEBAB8', '#DBD8D4', false, 100),
  ('dog-white',    '云朵狗狗', '乐观型', '蓬松又温暖，喜欢给同伴加油鼓劲。',
   'assets/pets/dog-white-baby.webp', 'assets/pets/dog-white-adult.webp', 'assets/pets/dog-white-skin.webp', true, '#D0CAC0', '#E8E3DC', false, 110),
  ('ostrich',      '长腿鸵鸟', '探索型', '看得远、跑得快，总是第一个发现新目标。',
   'assets/pets/ostrich-baby.webp', 'assets/pets/ostrich-adult.webp', 'assets/pets/ostrich-skin.webp', true, '#BCA58E', '#DDCDBC', false, 120),
  ('cat-black',    '黑曜猫咪', '观察型', '优雅又敏锐，擅长把复杂问题看得清清楚楚。',
   'assets/pets/cat-black-baby.webp', 'assets/pets/cat-black-adult.webp', 'assets/pets/cat-black-skin.webp', true, '#8D9294', '#BFC2C1', false, 130),
  ('shark',        '银鳍鲨鱼', '果断型', '目标清晰、行动果断，遇到困难也勇往直前。',
   'assets/pets/shark-baby.webp', 'assets/pets/shark-adult.webp', 'assets/pets/shark-skin.webp', true, '#96AAB2', '#C7D4D8', false, 140),
  -- 隐藏神兽：只有盲盒蛋能开出（独立设计的三阶段形象，不是普通宠物换色）
  ('dragon',   '青霄小龙', '神兽·龙', '腾云驾雾的小神龙，藏着无限可能。',
   'assets/pets/dragon-baby.webp', 'assets/pets/dragon-adult.webp', 'assets/pets/dragon-skin.webp', true, '#4FAE8A', '#E8C97A', true, 900),
  ('qilin',    '瑞彩麒麟', '神兽·麒麟', '带来好运与祥瑞的温和神兽。',
   'assets/pets/qilin-baby.webp', 'assets/pets/qilin-adult.webp', 'assets/pets/qilin-skin.webp', true, '#E3B85C', '#F5E9D0', true, 910),
  ('phoenix',  '丹羽凤凰', '神兽·凤凰', '浴火重生，永远充满希望。',
   'assets/pets/phoenix-baby.webp', 'assets/pets/phoenix-adult.webp', 'assets/pets/phoenix-skin.webp', true, '#F0743A', '#F7C560', true, 920),
  ('suanni',   '沧溟狻猊', '神兽·狻猊', '喜静善守，最爱趴在书桌旁陪你。',
   'assets/pets/suanni-baby.webp', 'assets/pets/suanni-adult.webp', 'assets/pets/suanni-skin.webp', true, '#4E6E96', '#D9DEE4', true, 930),
  ('qiongqi',  '紫电穷奇', '神兽·穷奇', '调皮的小神兽，喜欢挑战难题。',
   'assets/pets/qiongqi-baby.webp', 'assets/pets/qiongqi-adult.webp', 'assets/pets/qiongqi-skin.webp', true, '#5A4A66', '#C9A24A', true, 940)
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
      sort_order = excluded.sort_order;

-- 五只神兽按「神话档」喂食（每级多喂 2 次）
update public.pet_species
   set tier = 'mythic'
 where pet_key in ('dragon', 'qilin', 'phoenix', 'suanni', 'qiongqi');

-- ------------------------------------------------------------
-- 10. 商店：放开 item_type，新增粮食与宠物蛋
--     宠物类商品**不参与**「首次兑换半价」，避免一只蛋半价被反复利用
-- ------------------------------------------------------------
do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.shop_item'::regclass
       and contype = 'c'
       and pg_get_constraintdef(oid) like '%item_type%'
  loop
    execute format('alter table public.shop_item drop constraint %I', c.conname);
  end loop;
end $$;

alter table public.shop_item
  add constraint shop_item_item_type_check
  check (item_type in ('avatar', 'frame', 'daily', 'theme', 'pet_food', 'pet_egg', 'pet_tool'));

-- 宠物粮食：1 星光值 = 1 份（批量购买走 pet_buy_food）
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note)
values ('pet_food', 'pet_food', '宠物粮食', 1, '宠物', 5000, true, '1 星光值换 1 份粮食，喂给宠物长大')
on conflict (item_key) do update
  set item_type = excluded.item_type, name = excluded.name, price = excluded.price,
      group_name = excluded.group_name, sort_order = excluded.sort_order,
      enabled = true, note = excluded.note, updated_at = now();

-- 盲盒蛋（20 星光值）：买回来先进背包，需孵化 6 小时
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note)
values ('egg:blind', 'pet_egg', '盲盒宠物蛋', 20, '宠物蛋', 5100, true, '随机孵出一只伙伴，有小概率开出隐藏宠物；需孵化 6 小时，可用道具加速')
on conflict (item_key) do update
  set item_type = excluded.item_type, name = excluded.name, price = excluded.price,
      group_name = excluded.group_name, sort_order = excluded.sort_order,
      enabled = true, note = excluded.note, updated_at = now();

-- 指定宠物蛋（40 星光值）：只卖普通物种，隐藏宠物只能靠盲盒
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note)
select 'egg:' || s.pet_key, 'pet_egg', s.name || '宠物蛋', 40, '宠物蛋', 5200 + s.sort_order, true,
       '孵出「' || s.name || '」；在背包里用小型孵蛋器直接打开'
  from public.pet_species s
 where s.enabled and not s.is_hidden
on conflict (item_key) do update
  set item_type = excluded.item_type, name = excluded.name, price = excluded.price,
      group_name = excluded.group_name, sort_order = excluded.sort_order,
      enabled = true, note = excluded.note, updated_at = now();

-- 孵化道具（各 5 星光值，各加速 3 小时；可重复购买）
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note)
values ('tool:timebox', 'pet_tool', '时空孵化箱', 5, '宠物道具', 5300, true, '让正在孵化的盲盒蛋提前 3 小时出壳'),
       ('tool:tweezers', 'pet_tool', '镊子', 5, '宠物道具', 5310, true, '让正在孵化的盲盒蛋提前 3 小时出壳')
on conflict (item_key) do update
  set item_type = excluded.item_type, name = excluded.name, price = excluded.price,
      group_name = excluded.group_name, sort_order = excluded.sort_order,
      enabled = true, note = excluded.note, updated_at = now();

-- ------------------------------------------------------------
-- 11. 开局粮食：老学生按历史星光值折算，封顶 60 份
--     （全额折算会让老学生一进模块就满级，失去养成过程）
--     已存在 pet_food 行的学生不会被重复发放（on conflict do nothing）
-- ------------------------------------------------------------
insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
select i.class, i.student_name,
       least(greatest(0, coalesce(i.xp, 0)), 60),
       least(greatest(0, coalesce(i.xp, 0)), 60),
       0, 0, 0
  from public.student_info i
on conflict (class, student_name) do nothing;

insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, note)
select f.class, f.student_name, f.balance, f.balance, 'opening', '模块上线：按历史星光值折算（封顶 60 份）'
  from public.pet_food f
 where f.balance > 0
   and not exists (select 1 from public.pet_food_ledger l
                    where l.class = f.class and l.student_name = f.student_name
                      and l.source = 'opening');

-- ------------------------------------------------------------
-- 12. 粮食同步触发器：跟 student_info.xp 的增量 1:1
--     正增量 → 发粮；负增量 → 扣回未用粮食（已喂的不动，等级不掉）
--     整段包在 exception 里，绝不阻塞学生提交
-- ------------------------------------------------------------

-- 保证每个学生都有粮食行（任何入口先调它，避免后续 update 命中 0 行）
create or replace function public.pet_food_ensure(p_class text, p_student text)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
  values (btrim(coalesce(p_class, '')), btrim(coalesce(p_student, '')), 0, 0, 0, 0, 0)
  on conflict (class, student_name) do nothing;
end;
$$;

create or replace function public.pet_food_sync()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_delta int := 0;
  v_bal   int := 0;
  v_rev   int := 0;
begin
  begin
    if tg_op = 'INSERT' then
      v_delta := greatest(0, coalesce(new.xp, 0));
    else
      v_delta := coalesce(new.xp, 0) - coalesce(old.xp, 0);
    end if;

    -- 新学生即使 0 星光值也先建行，保证后续喂养/购买有余额可查
    perform public.pet_food_ensure(new.class, new.student_name);

    if v_delta = 0 then
      return new;
    end if;

    if v_delta > 0 then
      update public.pet_food
         set balance      = balance + v_delta,
             total_gained = total_gained + v_delta,
             updated_at   = now()
       where class = new.class and student_name = new.student_name
      returning balance into v_bal;

      insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, note)
      values (new.class, new.student_name, v_delta, coalesce(v_bal, v_delta), 'earn', '星光值转化');
    else
      -- 只能扣回「还没喂掉的」那部分，已喂的不追回（等级不掉）
      select balance into v_bal from public.pet_food
       where class = new.class and student_name = new.student_name
       for update;

      v_rev := least(-v_delta, coalesce(v_bal, 0));
      if v_rev <= 0 then
        return new;
      end if;

      update public.pet_food
         set balance       = balance - v_rev,
             total_revoked = total_revoked + v_rev,
             updated_at    = now()
       where class = new.class and student_name = new.student_name
      returning balance into v_bal;

      insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, note)
      values (new.class, new.student_name, -v_rev, coalesce(v_bal, 0), 'revoke', '星光值回退，扣回未用粮食');
    end if;
  exception when others then
    null;   -- 粮食同步失败不能阻塞任何星光值写入
  end;

  return new;
end;
$$;

drop trigger if exists trg_pet_food_sync on public.student_info;
create trigger trg_pet_food_sync
after insert or update of xp on public.student_info
for each row execute function public.pet_food_sync();

-- ------------------------------------------------------------
-- 13. 工具函数
-- ------------------------------------------------------------

-- 同一学生的宠物操作串行化，避免并发喂养/开蛋互相覆盖
create or replace function public.pet_lock(p_class text, p_student text)
returns void
language plpgsql
as $$
begin
  perform pg_advisory_xact_lock(hashtext('pet:' || coalesce(p_class, '') || '|' || coalesce(p_student, '')));
end;
$$;

-- 某学生当天表现摘要（供抚摸鼓励用；只读，不改任何数据）
create or replace function public.pet_today_mood(p_class text, p_student text)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_today  date := public.xp_today();
  v_self   smallint;
  v_pos    int := 0;
  v_neg    int := 0;
  v_star   int := 0;
  v_items  jsonb;
  v_it     jsonb;
  v_cat    text;
  v_xp     int;
begin
  select dr.self_evaluation, dr.behavior -> 'items'
    into v_self, v_items
    from public.daily_record dr
   where btrim(dr.class) = btrim(p_class)
     and btrim(dr.student_name) = btrim(p_student)
     and dr.record_date = v_today
   order by dr.create_at desc
   limit 1;

  if jsonb_typeof(v_items) = 'array' then
    for v_it in select e from jsonb_array_elements(v_items) e
     where e is distinct from 'null'::jsonb
    loop
      v_xp := public.record_item_xp(v_it);
      select t.category into v_cat
        from public.behavior_tags t
       where t.id::text = (v_it ->> 'id');
      if coalesce(v_cat, '') = 'negative' then
        v_neg := v_neg + 1;
      elsif v_xp > 0 then
        v_pos := v_pos + 1;
      end if;
    end loop;
  end if;

  select coalesce(sum(xp), 0) into v_star
    from public.xp_log
   where btrim(class) = btrim(p_class)
     and btrim(student_name) = btrim(p_student)
     and record_date = v_today
     and xp > 0;

  return jsonb_build_object(
    'date',      v_today,
    'has_record', v_self is not null or v_pos > 0 or v_neg > 0,
    'self_eval',  v_self,
    'positive',   v_pos,
    'negative',   v_neg,
    'star_today', v_star
  );
end;
$$;

-- ------------------------------------------------------------
-- 14. 读取：宠物主页
-- ------------------------------------------------------------
create or replace function public.pet_get_home(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_sid   uuid;
  v_state public.pet_state%rowtype;
  v_food  public.pet_food%rowtype;
  v_bal   int := 0;
  v_pets  jsonb;
  v_mood  jsonb;
  v_today date := public.xp_today();
  v_touch_left int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select id into v_sid from public.student_info
   where class = v_class and student_name = v_name limit 1;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_state from public.pet_state
   where class = v_class and student_name = v_name;

  select * into v_food from public.pet_food
   where class = v_class and student_name = v_name;

  select coalesce(balance, 0) into v_bal from public.student_wallet
   where class = v_class and student_name = v_name;

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',  o.pet_key,
           'name',     s.name,
           'trait',    s.trait,
           'level',    o.level,
           'food_fed', o.food_fed,
           'form',     o.form,
           'slot',     o.slot,
           'placed',   o.placed,
           'tier',     s.tier,
           'source',   o.source,
           'is_hidden', s.is_hidden,
           'color',    s.color,
           'color_alt', s.color_alt
         ) order by o.slot, o.acquired_at), '[]'::jsonb)
    into v_pets
    from public.pet_owned o
    join public.pet_species s on s.pet_key = o.pet_key
   where o.class = v_class and o.student_name = v_name;

  v_mood := public.pet_today_mood(v_class, v_name);

  v_touch_left := 5 - case
    when v_state.touch_date = v_today then coalesce(v_state.touch_count, 0)
    else 0 end;
  v_touch_left := greatest(0, v_touch_left);

  return jsonb_build_object(
    'ok',       true,
    'adopted',  v_state.adopted_at is not null,
    'active_pet', v_state.active_pet,
    'star',     v_bal,
    'food', jsonb_build_object(
      'balance',      coalesce(v_food.balance, 0),
      'total_gained', coalesce(v_food.total_gained, 0),
      'total_bought', coalesce(v_food.total_bought, 0),
      'total_fed',    coalesce(v_food.total_fed, 0),
      'total_revoked', coalesce(v_food.total_revoked, 0)
    ),
    'touch', jsonb_build_object('left', v_touch_left, 'max', 5),
    'today', v_mood,
    'pets',  v_pets,
    'species', coalesce((select jsonb_agg(jsonb_build_object(
           'pet_key',  s.pet_key,
           'name',     s.name,
           'trait',    s.trait,
           'copy',     s.copy,
           'baby_img', s.baby_img,
           'adult_img', s.adult_img,
           'skin_img', s.skin_img,
           'has_skin', s.has_skin,
           'color',    s.color,
           'color_alt', s.color_alt,
           'is_hidden', s.is_hidden,
           'tier',     s.tier,
           'sort_order', s.sort_order
         ) order by s.sort_order, s.pet_key)
       from public.pet_species s where s.enabled), '[]'::jsonb),
    'levels', coalesce((select jsonb_agg(jsonb_build_object(
           'tier', r.tier, 'level', r.level, 'need_food', r.need_food, 'scale', r.scale)
         order by r.tier, r.level) from public.pet_level_rule r), '[]'::jsonb),
    'feed_cost', 10,
    'forms', coalesce((select jsonb_agg(jsonb_build_object(
           'form', f.form, 'unlock_level', f.unlock_level, 'stage', f.stage, 'label', f.label)
         order by f.form) from public.pet_form_rule f), '[]'::jsonb)
  );
end;
$$;

-- ------------------------------------------------------------
-- 15. 领养：首次进入自选一只（免费，只能一次）
-- ------------------------------------------------------------
create or replace function public.pet_adopt(
  p_class text, p_student text, p_pet_key text
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_sp    public.pet_species%rowtype;
  v_state public.pet_state%rowtype;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);

  select * into v_sp from public.pet_species
   where pet_key = v_key and enabled;
  if v_sp.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_pet');
  end if;
  if v_sp.is_hidden then
    return jsonb_build_object('ok', false, 'reason', 'hidden_not_selectable');
  end if;

  insert into public.pet_state(class, student_name)
  values (v_class, v_name)
  on conflict (class, student_name) do nothing;

  select * into v_state from public.pet_state
   where class = v_class and student_name = v_name
   for update;

  if v_state.adopted_at is not null then
    return jsonb_build_object('ok', false, 'reason', 'already_adopted');
  end if;

  insert into public.pet_owned(class, student_name, pet_key, level, food_fed, form, slot, source)
  values (v_class, v_name, v_key, 1, 0, 1,
          (select coalesce(max(slot), 0) + 1 from public.pet_owned
            where class = v_class and student_name = v_name),
          'pick')
  on conflict (class, student_name, pet_key) do nothing;

  update public.pet_state
     set active_pet = v_key,
         adopted_at = now(),
         updated_at = now()
   where class = v_class and student_name = v_name;

  return jsonb_build_object('ok', true, 'pet_key', v_key, 'name', v_sp.name);
end;
$$;

-- ------------------------------------------------------------
-- 16. 喂养：一次喂食固定消耗 10 份粮食
--     · p_amount = 本次喂食次数（默认 1 次 = 10 粮）；最多只吃满当前这一级
--     · 普通宠物每级 4/6/8/10 次；神话宠物每级 6/8/10/12 次
--     · 升级**不自动换外观**，由学生自己选（保持当前形态 / 换新外观）
-- ------------------------------------------------------------
create or replace function public.pet_feed(
  p_class text, p_student text, p_pet_key text, p_amount int default 1
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c_feed_cost constant int := 10;                 -- 一次喂食 = 10 份粮食
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_own   public.pet_owned%rowtype;
  v_tier  text := 'normal';
  v_bal   int := 0;
  v_need  int;
  v_times int;
  v_use   int;
  v_lv0   int;
  v_form0 int;
  v_lv    int;
  v_fed   int;
  v_need2 int;
  v_unlock int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);
  perform public.pet_food_ensure(v_class, v_name);

  select * into v_own from public.pet_owned
   where class = v_class and student_name = v_name and pet_key = v_key
   for update;
  if v_own.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;

  select coalesce(tier, 'normal') into v_tier
    from public.pet_species where pet_key = v_key;

  v_lv0   := v_own.level;
  v_form0 := v_own.form;

  if v_own.level >= 5 then
    return jsonb_build_object('ok', false, 'reason', 'max_level', 'level', v_own.level);
  end if;

  select greatest(0, need_food - v_own.food_fed) into v_need
    from public.pet_level_rule where tier = v_tier and level = v_own.level;
  v_need := coalesce(v_need, 0);

  select balance into v_bal from public.pet_food
   where class = v_class and student_name = v_name
   for update;

  v_times := greatest(1, coalesce(p_amount, 1));
  v_use   := least(c_feed_cost * v_times, v_need);

  if v_use <= 0 or coalesce(v_bal, 0) < v_use then
    return jsonb_build_object('ok', false, 'reason', 'not_enough_food',
                              'balance', coalesce(v_bal, 0), 'need', v_use,
                              'feed_cost', c_feed_cost);
  end if;

  update public.pet_food
     set balance   = balance - v_use,
         total_fed = total_fed + v_use,
         updated_at = now()
   where class = v_class and student_name = v_name
  returning balance into v_bal;

  insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
  values (v_class, v_name, -v_use, v_bal, 'feed', v_key, '喂养宠物');

  -- 逐级结算；本次最多只吃满「当前这一级」缺的粮食，不会越级浪费，
  -- 剩下的粮食原样留在余额里
  v_lv  := v_own.level;
  v_fed := v_own.food_fed + v_use;
  while v_lv < 5 loop
    select need_food into v_need2 from public.pet_level_rule
     where tier = v_tier and level = v_lv;
    exit when v_need2 is null or v_need2 <= 0 or v_fed < v_need2;
    v_fed := v_fed - v_need2;
    v_lv  := v_lv + 1;
  end loop;
  if v_lv >= 5 then v_fed := 0; end if;

  update public.pet_owned
     set level = v_lv, food_fed = v_fed
   where class = v_class and student_name = v_name and pet_key = v_key;

  -- 本次升级解锁了哪个外观（没有就是 0）
  select coalesce(max(form), 0) into v_unlock
    from public.pet_form_rule
   where unlock_level > v_lv0 and unlock_level <= v_lv;

  return jsonb_build_object(
    'ok', true,
    'pet_key',      v_key,
    'tier',         v_tier,
    'level_before', v_lv0,
    'level',        v_lv,
    'food_used',    v_use,
    'feed_times',   v_use / c_feed_cost,
    'food_left',    v_bal,
    'form',         v_form0,
    'unlocked_form', v_unlock,
    'max_level',    v_lv >= 5
  );
end;
$$;

-- ------------------------------------------------------------
-- 17. 切换外观（只能选已解锁的）
-- ------------------------------------------------------------
create or replace function public.pet_set_form(
  p_class text, p_student text, p_pet_key text, p_form int
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_own   public.pet_owned%rowtype;
  v_rule  public.pet_form_rule%rowtype;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);

  select * into v_own from public.pet_owned
   where class = v_class and student_name = v_name and pet_key = v_key
   for update;
  if v_own.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;

  select * into v_rule from public.pet_form_rule where form = p_form;
  if v_rule.form is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_form');
  end if;
  if v_own.level < v_rule.unlock_level then
    return jsonb_build_object('ok', false, 'reason', 'locked',
                              'need_level', v_rule.unlock_level, 'level', v_own.level);
  end if;

  update public.pet_owned set form = p_form
   where class = v_class and student_name = v_name and pet_key = v_key;

  return jsonb_build_object('ok', true, 'pet_key', v_key, 'form', p_form, 'label', v_rule.label);
end;
$$;

-- ------------------------------------------------------------
-- 18. 切换当前展示的宠物
-- ------------------------------------------------------------
create or replace function public.pet_set_active(
  p_class text, p_student text, p_pet_key text
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name and pet_key = v_key) then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;

  insert into public.pet_state(class, student_name, active_pet, adopted_at)
  values (v_class, v_name, v_key, now())
  on conflict (class, student_name) do update
    set active_pet = excluded.active_pet,
        updated_at = now();

  return jsonb_build_object('ok', true, 'active_pet', v_key);
end;
$$;

-- ------------------------------------------------------------
-- 19. 抚摸：每天 5 次；读取当天表现，良好时返回鼓励
--     抚摸不改等级、不改粮食，纯粹互动
--     新增 p_pet_key：摸哪一只就把它设为「正在看着」（可为 null=不切换）
--     注意：删掉旧的 2 参重载，避免 RPC 歧义
-- ------------------------------------------------------------
drop function if exists public.pet_touch(text, text);

create or replace function public.pet_touch(
  p_class text, p_student text, p_pet_key text default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_today date := public.xp_today();
  v_state public.pet_state%rowtype;
  v_used  int;
  v_mood  jsonb;
  v_good  boolean := false;
  v_why   text := '';
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);

  insert into public.pet_state(class, student_name)
  values (v_class, v_name)
  on conflict (class, student_name) do nothing;

  select * into v_state from public.pet_state
   where class = v_class and student_name = v_name
   for update;

  if v_state.adopted_at is null then
    return jsonb_build_object('ok', false, 'reason', 'not_adopted');
  end if;

  -- 指定了宠物：必须拥有，且顺手切成「正在看着」
  if v_key <> '' then
    if not exists (select 1 from public.pet_owned
                    where class = v_class and student_name = v_name and pet_key = v_key) then
      return jsonb_build_object('ok', false, 'reason', 'no_pet');
    end if;
    update public.pet_state
       set active_pet = v_key,
           updated_at = now()
     where class = v_class and student_name = v_name;
  end if;

  v_used := case when v_state.touch_date = v_today then coalesce(v_state.touch_count, 0) else 0 end;
  if v_used >= 5 then
    return jsonb_build_object('ok', false, 'reason', 'touch_limit', 'left', 0);
  end if;

  update public.pet_state
     set touch_date  = v_today,
         touch_count = v_used + 1,
         updated_at  = now()
   where class = v_class and student_name = v_name;

  v_mood := public.pet_today_mood(v_class, v_name);

  -- 表现良好判定：自评 ≥4 星 / 积极项 ≥2 且无消极项 / 今日星光 ≥4
  if coalesce((v_mood->>'self_eval')::int, 0) >= 4 then
    v_good := true; v_why := 'self_eval';
  elsif coalesce((v_mood->>'positive')::int, 0) >= 2
    and coalesce((v_mood->>'negative')::int, 0) = 0 then
    v_good := true; v_why := 'positive';
  elsif coalesce((v_mood->>'star_today')::int, 0) >= 4 then
    v_good := true; v_why := 'star';
  end if;

  return jsonb_build_object(
    'ok', true,
    'left', 5 - (v_used + 1),
    'pet_key', case when v_key <> '' then v_key else v_state.active_pet end,
    'cheer', v_good,
    'cheer_reason', v_why,
    'today', v_mood
  );
end;
$$;

-- ------------------------------------------------------------
-- 20. 买粮食（1 星光值 = 1 份；支持批量）
-- ------------------------------------------------------------
create or replace function public.pet_buy_food(
  p_class text, p_student text, p_qty int
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_qty   int  := coalesce(p_qty, 0);
  v_price int  := 1;
  v_pay   int;
  v_sp    jsonb;
  v_bal   int;
  v_oid   uuid;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if v_qty < 1 or v_qty > 999 then
    return jsonb_build_object('ok', false, 'reason', 'bad_qty');
  end if;

  perform public.pet_lock(v_class, v_name);

  select price into v_price from public.shop_item where item_key = 'pet_food' and enabled;
  if v_price is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;
  -- 班级等级折扣：粮食单价 1（≤10）本来就不打折；单价被调高后自动走统一口径
  v_price := public.shop_price_of(v_class, v_price);
  v_pay := v_price * v_qty;

  v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：宠物粮食 ×' || v_qty, 'spend');
  if not coalesce((v_sp->>'ok')::boolean, false) then
    return jsonb_build_object('ok', false, 'reason', 'not_enough',
                              'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
  end if;

  insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
  values (v_class, v_name, v_qty, 0, v_qty, 0, 0)
  on conflict (class, student_name) do update
    set balance      = public.pet_food.balance + v_qty,
        total_bought = public.pet_food.total_bought + v_qty,
        updated_at   = now()
  returning balance into v_bal;

  insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
  values (v_class, v_name, v_qty, v_bal, 'buy', 'pet_food', '商店购买 ×' || v_qty);

  insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                qty, unit_price, star_spent, status, refund_status, source, ref_key)
  values (v_class, v_name, 'pet_food', 'pet_food', '宠物粮食',
          v_qty, v_price, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
  returning id into v_oid;

  return jsonb_build_object('ok', true, 'qty', v_qty, 'food', v_bal,
                            'balance', (v_sp->>'balance')::int, 'order_id', v_oid);
end;
$$;

-- ------------------------------------------------------------
-- 21. 开蛋（**内部函数**，只给 pet_bag_hatch 调用）
--     p_egg_key = 'egg:blind' 盲盒 / 'egg:<pet_key>' 指定
--     不给 anon 授权：否则可以绕过购买直接开蛋
-- ------------------------------------------------------------
create or replace function public.pet_open_egg(
  p_class text, p_student text, p_egg_key text, p_cost int default 0
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_egg   text := btrim(coalesce(p_egg_key, ''));
  v_blind boolean := (v_egg = 'egg:blind');
  v_want  text := nullif(replace(v_egg, 'egg:', ''), '');
  v_pick  text;
  v_hidden boolean := false;
  v_dup   boolean := false;
  v_sp    public.pet_species%rowtype;
  v_cost  int := greatest(0, coalesce(p_cost, 0));
  v_bal   int;
  v_comp  int := 0;
  v_log   uuid;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);
  perform public.pet_food_ensure(v_class, v_name);

  if not v_blind then
    -- 指定蛋：必须是可售的普通物种
    select * into v_sp from public.pet_species
     where pet_key = v_want and enabled and not is_hidden;
    if v_sp.pet_key is null then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;
    v_pick := v_sp.pet_key;
    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      return jsonb_build_object('ok', false, 'reason', 'owned');
    end if;
  else
    -- 盲盒：8% 隐藏（优先未拥有的隐藏款），否则普通物种（优先未拥有的）
    if random() < 0.08 then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.is_hidden
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
    end if;

    if v_pick is null then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and not s.is_hidden
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
    end if;

    -- 全部收集齐了：退回普通池（允许重复，重复的折算粮食）
    if v_pick is null then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and not s.is_hidden
       order by random() limit 1;
    end if;

    if v_pick is null then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;

    select * into v_sp from public.pet_species where pet_key = v_pick;
    v_hidden := v_sp.is_hidden;

    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      v_dup := true;
    end if;
  end if;

  if not v_dup then
    -- 新宠物：排在乐园的下一个空位，并设为「正在看着」
    insert into public.pet_owned(class, student_name, pet_key, level, food_fed, form, slot, source)
    values (v_class, v_name, v_pick, 1, 0, 1,
            (select coalesce(max(slot), 0) + 1 from public.pet_owned
              where class = v_class and student_name = v_name),
            case when v_blind then 'egg_blind' else 'egg_pick' end);

    insert into public.pet_state(class, student_name, active_pet, adopted_at)
    values (v_class, v_name, v_pick, now())
    on conflict (class, student_name) do update
      set active_pet = excluded.active_pet,
          adopted_at = coalesce(public.pet_state.adopted_at, excluded.adopted_at),
          updated_at = now();
  else
    -- 开到已拥有的：折算 15 份粮食，不浪费这次机会
    v_comp := 15;
    update public.pet_food
       set balance      = balance + v_comp,
           total_gained = total_gained + v_comp,
           updated_at   = now()
     where class = v_class and student_name = v_name
    returning balance into v_bal;

    insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
    values (v_class, v_name, v_comp, coalesce(v_bal, v_comp), 'earn', v_pick, '盲盒重复，折算粮食');
  end if;

  insert into public.pet_egg_log(class, student_name, egg_key, pet_key, is_hidden, duplicated, cost)
  values (v_class, v_name, v_egg, v_pick, v_hidden, v_dup, v_cost)
  returning id into v_log;

  return jsonb_build_object(
    'ok', true,
    'log_id',    v_log,
    'pet_key',   v_pick,
    'name',      v_sp.name,
    'is_hidden', v_hidden,
    'duplicated', v_dup,
    'food_compensation', v_comp
  );
end;
$$;

-- ------------------------------------------------------------
-- 21b. 背包：保证每个学生都有小型孵蛋器（永久道具，不消耗）
-- ------------------------------------------------------------
create or replace function public.pet_bag_ensure(p_class text, p_student text)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
begin
  if v_class = '' or v_name = '' then
    return;
  end if;
  insert into public.pet_bag_item(class, student_name, item_key, qty)
  values (v_class, v_name, 'incubator', 1)
  on conflict (class, student_name, item_key) do nothing;
end;
$$;

-- ------------------------------------------------------------
-- 21c. 背包：读取（宠物 / 蛋 / 道具）
-- ------------------------------------------------------------
create or replace function public.pet_get_bag(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_pets  jsonb;
  v_eggs  jsonb;
  v_items jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_bag_ensure(v_class, v_name);

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',  o.pet_key,
           'name',     s.name,
           'trait',    s.trait,
           'level',    o.level,
           'food_fed', o.food_fed,
           'form',     o.form,
           'slot',     o.slot,
           'placed',   o.placed,
           'tier',     s.tier,
           'is_hidden', s.is_hidden,
           'baby_img', s.baby_img,
           'adult_img', s.adult_img,
           'skin_img', s.skin_img,
           'color',    s.color,
           'color_alt', s.color_alt
         ) order by o.slot, o.acquired_at), '[]'::jsonb)
    into v_pets
    from public.pet_owned o
    join public.pet_species s on s.pet_key = o.pet_key
   where o.class = v_class and o.student_name = v_name;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id',        e.id,
           'egg_key',   e.egg_key,
           'is_blind',  e.is_blind,
           'pet_key',   case when e.is_blind then null else replace(e.egg_key, 'egg:', '') end,
           'name',      case when e.is_blind then '盲盒宠物蛋'
                             else coalesce(s.name, '') || '宠物蛋' end,
           'img',       case when e.is_blind then ''
                             else coalesce(s.baby_img, '') end,
           'hatch_at',  e.hatch_at,
           'ready',     (e.hatch_at is null or e.hatch_at <= now()),
           'remain_sec', case when e.hatch_at is null then 0
                              else greatest(0, ceil(extract(epoch from (e.hatch_at - now())))::int) end,
           'speedup_sec', e.speedup_sec,
           'created_at', e.created_at
         ) order by e.created_at), '[]'::jsonb)
    into v_eggs
    from public.pet_egg_item e
    left join public.pet_species s
           on not e.is_blind and s.pet_key = replace(e.egg_key, 'egg:', '')
   where e.class = v_class and e.student_name = v_name and e.status = 'waiting';

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_key', b.item_key,
           'qty',      b.qty
         ) order by b.item_key), '[]'::jsonb)
    into v_items
    from public.pet_bag_item b
   where b.class = v_class and b.student_name = v_name;

  return jsonb_build_object(
    'ok', true,
    'pets',  v_pets,
    'eggs',  v_eggs,
    'items', v_items,
    'server_now', now()
  );
end;
$$;

-- ------------------------------------------------------------
-- 21d. 背包：摆放 / 收回宠物（乐园里只显示 placed = true 的）
-- ------------------------------------------------------------
create or replace function public.pet_set_placed(
  p_class text, p_student text, p_pet_key text, p_placed boolean default true
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_put   boolean := coalesce(p_placed, true);
  v_state public.pet_state%rowtype;
  v_next  text;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);

  if not exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name and pet_key = v_key) then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;

  update public.pet_owned
     set placed = v_put
   where class = v_class and student_name = v_name and pet_key = v_key;

  -- 「正在看着」的那只被收回背包时，自动换成乐园里还摆着的第一只
  select * into v_state from public.pet_state
   where class = v_class and student_name = v_name;

  if v_state.active_pet = v_key and not v_put then
    select o.pet_key into v_next
      from public.pet_owned o
     where o.class = v_class and o.student_name = v_name and o.placed
     order by o.slot, o.acquired_at
     limit 1;

    update public.pet_state
       set active_pet = v_next,
           updated_at = now()
     where class = v_class and student_name = v_name;
  end if;

  return jsonb_build_object(
    'ok', true,
    'pet_key', v_key,
    'placed',  v_put,
    'active_pet', case when v_state.active_pet = v_key and not v_put then v_next
                       else v_state.active_pet end
  );
end;
$$;

-- ------------------------------------------------------------
-- 21e. 背包：开蛋
--     · 指定蛋：hatch_at 为 null，用小型孵蛋器直接打开（孵蛋器永久，不消耗）
--     · 盲盒蛋：必须等孵化时间到（6 小时），可用道具加速
-- ------------------------------------------------------------
create or replace function public.pet_bag_hatch(
  p_class text, p_student text, p_egg_id uuid
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_egg   public.pet_egg_item%rowtype;
  v_inc   int := 0;
  v_res   jsonb;
  v_left  int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);
  perform public.pet_bag_ensure(v_class, v_name);

  select * into v_egg from public.pet_egg_item
   where id = p_egg_id and class = v_class and student_name = v_name
   for update;

  if v_egg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_egg');
  end if;
  if v_egg.status <> 'waiting' then
    return jsonb_build_object('ok', false, 'reason', 'already_used');
  end if;

  -- 盲盒蛋：孵化时间没到不能开
  if v_egg.hatch_at is not null and v_egg.hatch_at > now() then
    v_left := greatest(0, ceil(extract(epoch from (v_egg.hatch_at - now())))::int);
    return jsonb_build_object('ok', false, 'reason', 'not_ready',
                              'remain_sec', v_left, 'hatch_at', v_egg.hatch_at);
  end if;

  -- 指定蛋：必须有小型孵蛋器（永久道具，不消耗）
  if not v_egg.is_blind then
    select qty into v_inc from public.pet_bag_item
     where class = v_class and student_name = v_name and item_key = 'incubator';
    if coalesce(v_inc, 0) < 1 then
      return jsonb_build_object('ok', false, 'reason', 'no_incubator');
    end if;
  end if;

  v_res := public.pet_open_egg(v_class, v_name, v_egg.egg_key, v_egg.cost);

  if not coalesce((v_res->>'ok')::boolean, false) then
    return v_res;
  end if;

  update public.pet_egg_item
     set status  = 'used',
         used_at = now()
   where id = v_egg.id;

  return v_res || jsonb_build_object('egg_id', v_egg.id, 'is_blind', v_egg.is_blind);
end;
$$;

-- ------------------------------------------------------------
-- 21f. 背包：用道具给盲盒蛋加速（时空孵化箱 / 镊子，各减 3 小时）
-- ------------------------------------------------------------
create or replace function public.pet_bag_speedup(
  p_class text, p_student text, p_egg_id uuid, p_tool text
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c_speed constant interval := interval '3 hours';
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_tool  text := btrim(coalesce(p_tool, ''));
  v_egg   public.pet_egg_item%rowtype;
  v_qty   int := 0;
  v_new   timestamptz;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if v_tool not in ('timebox', 'tweezers') then
    return jsonb_build_object('ok', false, 'reason', 'bad_tool');
  end if;

  perform public.pet_lock(v_class, v_name);

  select * into v_egg from public.pet_egg_item
   where id = p_egg_id and class = v_class and student_name = v_name
   for update;

  if v_egg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_egg');
  end if;
  if v_egg.status <> 'waiting' then
    return jsonb_build_object('ok', false, 'reason', 'already_used');
  end if;
  if not v_egg.is_blind then
    return jsonb_build_object('ok', false, 'reason', 'not_needed');
  end if;
  if v_egg.hatch_at is null or v_egg.hatch_at <= now() then
    return jsonb_build_object('ok', false, 'reason', 'already_ready');
  end if;

  select qty into v_qty from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = v_tool
   for update;

  if coalesce(v_qty, 0) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'no_tool', 'tool', v_tool);
  end if;

  update public.pet_bag_item
     set qty        = qty - 1,
         updated_at = now()
   where class = v_class and student_name = v_name and item_key = v_tool;

  -- 减 3 小时，但不会把时间减到「现在」之前
  v_new := greatest(now(), v_egg.hatch_at - c_speed);

  update public.pet_egg_item
     set hatch_at    = v_new,
         speedup_sec = speedup_sec + 10800
   where id = v_egg.id;

  return jsonb_build_object(
    'ok', true,
    'egg_id', v_egg.id,
    'tool',   v_tool,
    'tool_left', v_qty - 1,
    'hatch_at', v_new,
    'ready',   v_new <= now(),
    'remain_sec', greatest(0, ceil(extract(epoch from (v_new - now())))::int)
  );
end;
$$;

-- ------------------------------------------------------------
-- 22. buy_shop_item：加入 pet_food / pet_egg / pet_tool 三个分支
--     · 买蛋**不再当场开**，蛋进背包（盲盒蛋开始 6 小时孵化）
--     （完整保留 152 的日常卡 14 天冷却逻辑；本段必须最后执行）
-- ------------------------------------------------------------
create or replace function public.buy_shop_item(p_class text, p_student text, p_item_key text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  it      record;
  v_sp    jsonb;
  v_pay   int;
  v_disc  int;
  v_first boolean;
  v_held  int;
  v_cid   uuid;
  v_oid   uuid;
  v_eid   uuid;
  v_tool  text;
  v_qty   int;
  v_last  timestamptz;
  v_bal   int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 串行化同一学生的并发兑换，避免首次半价被重复使用
  perform 1 from public.student_wallet
   where class = v_class and student_name = v_name
   for update;

  select * into it from public.shop_item where item_key = btrim(p_item_key) and enabled;
  if it.item_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;

  -- 首次购买：从未有过「付过钱」的兑换，也没买过日常卡
  v_first := not exists (
               select 1 from public.student_inventory
                where class = v_class and student_name = v_name
                  and source = 'purchase' and price_paid > 0)
             and not exists (
               select 1 from public.student_coupon
                where class = v_class and student_name = v_name);

  -- 班级等级折扣：原价 > 10 才打折，折上折，四舍五入取整（见 0b 段）
  v_disc := public.shop_price_of(v_class, it.price);

  -- 宠物类商品不参与首次半价；首次半价与班级折扣不叠加，取更低的一个
  v_pay := case when v_first and it.price > 0
                  and it.item_type not in ('pet_food', 'pet_egg', 'pet_tool')
                then least(ceil(it.price / 2.0)::int, v_disc)
                else v_disc end;

  -- 日常卡：14 天冷却，冷却期内不允许购买
  if it.item_type = 'daily' then
    select max(c.issued_at) into v_last
      from public.student_coupon c
     where btrim(c.class) = v_class and btrim(c.student_name) = v_name
       and c.item_key = it.item_key;

    if v_last is not null and v_last > now() - interval '14 days' then
      return jsonb_build_object(
        'ok', false,
        'reason', 'cooldown',
        'days_left', ceil(extract(epoch from (v_last + interval '14 days' - now())) / 86400.0)::int,
        'cooldown_until', v_last + interval '14 days'
      );
    end if;
  end if;

  -- 宠物粮食：单份购买走这里（批量走 pet_buy_food）
  if it.item_type = 'pet_food' then
    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
    values (v_class, v_name, 1, 0, 1, 0, 0)
    on conflict (class, student_name) do update
      set balance      = public.pet_food.balance + 1,
          total_bought = public.pet_food.total_bought + 1,
          updated_at   = now();

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
    returning id into v_oid;

    return jsonb_build_object('ok', true, 'order_id', v_oid, 'item_key', it.item_key,
                              'item_type', it.item_type, 'name', it.name, 'price', v_pay,
                              'balance', case when v_sp is null then null else (v_sp->>'balance')::int end);
  end if;

  -- 宠物蛋：**不再当场开**，扣星光值后把蛋放进背包
  --     · 盲盒蛋：开始 6 小时孵化（hatch_at = now() + 6 小时）
  --     · 指定蛋：hatch_at 为 null，在背包里用小型孵蛋器直接打开
  if it.item_type = 'pet_egg' then
    -- 指定蛋：已拥有该伙伴，或背包里已经有同一颗蛋 → 不卖
    if it.item_key <> 'egg:blind' then
      if exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name
                    and pet_key = replace(it.item_key, 'egg:', '')) then
        return jsonb_build_object('ok', false, 'reason', 'owned');
      end if;
      if exists (select 1 from public.pet_egg_item
                  where class = v_class and student_name = v_name
                    and egg_key = it.item_key and status = 'waiting') then
        return jsonb_build_object('ok', false, 'reason', 'in_bag');
      end if;
    end if;

    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_egg_item(class, student_name, egg_key, is_blind, hatch_at, cost)
    values (v_class, v_name, it.item_key, it.item_key = 'egg:blind',
            case when it.item_key = 'egg:blind' then now() + interval '6 hours' else null end,
            v_pay)
    returning id into v_eid;

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
    returning id into v_oid;

    return jsonb_build_object('ok', true, 'order_id', v_oid, 'item_key', it.item_key,
                              'item_type', it.item_type, 'name', it.name, 'price', v_pay,
                              'balance', case when v_sp is null then null else (v_sp->>'balance')::int end,
                              'egg_id', v_eid,
                              'is_blind', it.item_key = 'egg:blind',
                              'hatch_at', case when it.item_key = 'egg:blind'
                                               then now() + interval '6 hours' else null end);
  end if;

  -- 孵化道具：时空孵化箱 / 镊子（各加速 3 小时，可重复购买，叠加数量）
  if it.item_type = 'pet_tool' then
    v_tool := replace(it.item_key, 'tool:', '');
    if v_tool not in ('timebox', 'tweezers') then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;

    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_bag_item(class, student_name, item_key, qty)
    values (v_class, v_name, v_tool, 1)
    on conflict (class, student_name, item_key) do update
      set qty        = public.pet_bag_item.qty + 1,
          updated_at = now()
    returning qty into v_qty;

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
    returning id into v_oid;

    return jsonb_build_object('ok', true, 'order_id', v_oid, 'item_key', it.item_key,
                              'item_type', it.item_type, 'name', it.name, 'price', v_pay,
                              'balance', case when v_sp is null then null else (v_sp->>'balance')::int end,
                              'tool', v_tool, 'held', v_qty);
  end if;

  -- 日常卡：可重复购买，不进库存表
  if it.item_type = 'daily' then
    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.student_coupon(class, student_name, item_key, name, price_paid)
    values (v_class, v_name, it.item_key, it.name, v_pay)
    returning id into v_cid;

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status,
                                  source, ref_key, coupon_id)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none',
            'purchase', 'buy:' || gen_random_uuid()::text, v_cid)
    returning id into v_oid;

    select count(*) into v_held from public.student_coupon
     where class = v_class and student_name = v_name
       and item_key = it.item_key and status = 'unused';

    return jsonb_build_object(
      'ok', true,
      'order_id', v_oid,
      'item_key', it.item_key,
      'item_type', it.item_type,
      'name', it.name,
      'price', v_pay,
      'first_discount_used', v_first,
      'held', v_held,
      'balance', case when v_sp is null then null else (v_sp->>'balance')::int end
    );
  end if;

  if exists (select 1 from public.student_inventory
              where class = v_class and student_name = v_name
                and item_type = it.item_type and item_key = it.item_key) then
    return jsonb_build_object('ok', false, 'reason', 'owned');
  end if;

  if v_pay > 0 then
    v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
    if not coalesce((v_sp->>'ok')::boolean, false) then
      return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
    end if;
  end if;

  insert into public.student_inventory(class, student_name, item_type, item_key, price_paid, source)
  values (v_class, v_name, it.item_type, it.item_key, v_pay, 'purchase')
  on conflict do nothing;

  insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                qty, unit_price, star_spent, status, refund_status,
                                source, ref_key, coupon_id)
  values (v_class, v_name, it.item_key, it.item_type, it.name,
          1, v_pay, v_pay, 'active', 'none',
          'purchase', 'buy:' || gen_random_uuid()::text, null)
  returning id into v_oid;

  return jsonb_build_object(
    'ok', true,
    'order_id', v_oid,
    'item_key', it.item_key,
    'item_type', it.item_type,
    'name', it.name,
    'price', v_pay,
    'first_discount_used', v_first,
    'balance', case when v_sp is null then null else (v_sp->>'balance')::int end
  );
end;
$$;

grant execute on function public.buy_shop_item(text, text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 23. get_shop_catalog：下发宠物类商品（owned / 可买状态）
--     · price = 原价；class_price = 班级折扣价；pay_price = 实际要扣的价
--       （首次半价与班级折扣不叠加，取更低者；宠物类不参与首次半价）
-- ------------------------------------------------------------
create or replace function public.get_shop_catalog(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_av    text;
  v_fr    text;
  v_ct    text;
  v_bal   int;
  v_lvl   int;
  v_rate  numeric;
  v_first boolean;
  v_items jsonb;
begin
  select avatar, coalesce(frame, 'none'), coalesce(card_theme, '')
    into v_av, v_fr, v_ct
    from public.student_info
   where class = v_class and student_name = v_name
   limit 1;

  select coalesce(balance, 0) into v_bal from public.student_wallet
   where class = v_class and student_name = v_name;

  v_lvl  := public.shop_class_level(v_class);
  v_rate := public.shop_discount_rate(v_class);

  v_first := not exists (
               select 1 from public.student_inventory
                where class = v_class and student_name = v_name
                  and source = 'purchase' and price_paid > 0)
             and not exists (
               select 1 from public.student_coupon
                where class = v_class and student_name = v_name);

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_key', s.item_key,
           'item_type', s.item_type,
           'name', s.name,
           'price', s.price,
           'class_price', public.shop_price_of(v_class, s.price),
           'discounted', (s.price > 10 and v_lvl > 7),
           'pay_price', case when v_first and s.price > 0
                              and s.item_type not in ('pet_food', 'pet_egg', 'pet_tool')
                             then least(ceil(s.price / 2.0)::int, public.shop_price_of(v_class, s.price))
                             else public.shop_price_of(v_class, s.price) end,
           'group_name', s.group_name,
           'sort_order', s.sort_order,
           'note', coalesce(s.note, ''),
           'held', case when s.item_type = 'daily' then (
                     select count(*) from public.student_coupon c
                      where c.class = v_class and c.student_name = v_name
                        and c.item_key = s.item_key and c.status = 'unused')::int
                   when s.item_type = 'pet_tool' then coalesce((
                     select b.qty from public.pet_bag_item b
                      where b.class = v_class and b.student_name = v_name
                        and b.item_key = replace(s.item_key, 'tool:', '')), 0)
                   else 0 end,
           'cooldown_left', case when s.item_type = 'daily' then coalesce((
                     select greatest(0, ceil(extract(epoch from (max(c.issued_at) + interval '14 days' - now())) / 86400.0))::int
                       from public.student_coupon c
                      where btrim(c.class) = v_class and btrim(c.student_name) = v_name
                        and c.item_key = s.item_key), 0)
                   else 0 end,
           'owned', case
                      when s.item_type in ('daily', 'pet_food', 'pet_tool') then false
                      when s.item_type = 'pet_egg' then exists (
                            select 1 from public.pet_owned o
                             where o.class = v_class and o.student_name = v_name
                               and o.pet_key = replace(s.item_key, 'egg:', ''))
                        or exists (
                            select 1 from public.pet_egg_item e
                             where e.class = v_class and e.student_name = v_name
                               and e.egg_key = s.item_key and e.status = 'waiting')
                      else (s.item_key = v_av and s.item_type = 'avatar')
                        or (s.item_key = v_fr and s.item_type = 'frame')
                        or exists (select 1 from public.student_inventory iv
                                    where iv.class = v_class and iv.student_name = v_name
                                      and iv.item_type = s.item_type and iv.item_key = s.item_key)
                    end,
           'equipped', (s.item_type = 'avatar' and s.item_key = v_av)
                       or (s.item_type = 'frame' and s.item_key = v_fr)
                       or (s.item_type = 'theme' and s.item_key = v_ct)
         ) order by s.sort_order, s.item_key), '[]'::jsonb)
    into v_items
    from public.shop_item s
   where s.enabled;

  return jsonb_build_object(
    'ok', true,
    'balance', coalesce(v_bal, 0),
    'avatar', v_av,
    'frame', coalesce(v_fr, 'none'),
    'card_theme', coalesce(v_ct, ''),
    'first_discount', v_first,
    'class_level', v_lvl,
    'discount_rate', v_rate,
    'discount_base_level', 7,
    'discount_min_price', 10,
    'items', v_items
  );
end;
$$;

grant execute on function public.get_shop_catalog(text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 24. 授权
-- ------------------------------------------------------------
grant execute on function public.pet_get_home(text, text)                      to anon, authenticated;
grant execute on function public.pet_adopt(text, text, text)                   to anon, authenticated;
grant execute on function public.pet_feed(text, text, text, integer)           to anon, authenticated;
grant execute on function public.pet_set_form(text, text, text, integer)       to anon, authenticated;
grant execute on function public.pet_set_active(text, text, text)              to anon, authenticated;
grant execute on function public.pet_touch(text, text, text)                  to anon, authenticated;
grant execute on function public.pet_buy_food(text, text, integer)             to anon, authenticated;
grant execute on function public.pet_today_mood(text, text)                    to anon, authenticated;
grant execute on function public.pet_get_bag(text, text)                       to anon, authenticated;
grant execute on function public.pet_set_placed(text, text, text, boolean)     to anon, authenticated;
grant execute on function public.pet_bag_hatch(text, text, uuid)               to anon, authenticated;
grant execute on function public.pet_bag_speedup(text, text, uuid, text)       to anon, authenticated;

-- 内部函数：一律不给 anon（否则可以绕过购买直接开蛋 / 直接加道具）
revoke execute on function public.pet_open_egg(text, text, text, integer) from public, anon, authenticated;
revoke execute on function public.pet_bag_ensure(text, text) from public, anon, authenticated;
revoke execute on function public.pet_lock(text, text) from public, anon, authenticated;
revoke execute on function public.pet_food_ensure(text, text) from public, anon, authenticated;
revoke execute on function public.pet_food_sync() from public, anon, authenticated;

-- ------------------------------------------------------------
-- 25. 自检
-- ------------------------------------------------------------
-- ① 规则与图鉴：
--    select tier, level, need_food, scale from public.pet_level_rule order by tier, level;
--    -- 期望 normal 40/60/80/100/0，mythic 60/80/100/120/0
--    select form, unlock_level, stage, label from public.pet_form_rule order by form;
--    select count(*) from public.pet_species;             -- 期望 19（14 普通 + 5 神兽）
--    select count(*) from public.pet_species where is_hidden;  -- 期望 5（龙/麒麟/凤凰/狻猊/穷奇）
--    select pet_key, tier from public.pet_species where tier='mythic';  -- 期望 5 只神兽
-- ①b 位置不重复（必须 0 行）：
--    select class, student_name, slot, count(*) from public.pet_owned
--     where slot > 0 group by 1,2,3 having count(*) > 1;
-- ② 商店：
--    select item_key, item_type, price from public.shop_item
--     where item_type in ('pet_food','pet_egg','pet_tool') order by sort_order;
--    -- 期望 1 粮食(1) + 1 盲盒蛋(20) + 14 指定蛋(40) + 时空孵化箱(5) + 镊子(5)
-- ②a 班级等级折扣（把 :cls 换成真实班级名）：
--    select public.shop_class_level('六年级一班'),
--           public.shop_discount_rate('六年级一班'),
--           public.shop_price_of('六年级一班', 20),
--           public.shop_price_of('六年级一班', 40),
--           public.shop_price_of('六年级一班', 10);
--    -- 7 级：rate = 1，20→20、40→40、10→10（≤10 不打折）
--    -- 8 级：rate = 0.95，20→19、40→38；9 级：20→18、40→36
--    select item_key, price, class_price, discounted, pay_price
--      from jsonb_to_recordset((public.get_shop_catalog('六年级一班', '某某') -> 'items'))
--           as x(item_key text, price int, class_price int, discounted boolean, pay_price int)
--     where item_type in ('pet_egg', 'pet_tool');
--    -- discounted = true 的行，class_price 一定小于 price；price ≤ 10 的行 discounted = false
-- ②b 背包（每位学生都应有 1 个小型孵蛋器）：
--    select class, student_name, item_key, qty from public.pet_bag_item order by 1,2,3;
--    select class, student_name, egg_key, is_blind, hatch_at, status
--      from public.pet_egg_item order by created_at desc limit 20;
--    -- 盲盒蛋 hatch_at 应为购买时间 + 6 小时；指定蛋 hatch_at 为 null
-- ②c 道具不会被加速扣成负数（必须 0 行）：
--    select * from public.pet_bag_item where qty < 0;
-- ③ 粮食恒等式（必须全部为 0 行）：
--    select * from public.pet_food
--     where balance <> total_gained + total_bought - total_fed - total_revoked;
-- ③b 粮食与星光值 1:1（对已有学生）：
--    select i.class, i.student_name, i.xp, coalesce(f.balance,0) as food
--      from public.student_info i left join public.pet_food f
--        on f.class=i.class and f.student_name=i.student_name limit 10;
--    -- 触发器生效后，xp 每 +1，food.balance 也 +1
-- ④ 触发器在位：
--    select tgname from pg_trigger where tgrelid='public.student_info'::regclass;
--    -- 期望含 trg_star_sync_wallet 与 trg_pet_food_sync
-- ⑤ 权限：新表不给 anon 直连
--    select tablename, rowsecurity from pg_tables where tablename like 'pet_%';
--    -- rowsecurity 全为 true；anon 无 policy
