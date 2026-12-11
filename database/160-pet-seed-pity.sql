-- ============================================================
-- 160 · 植物种子 + 初始粮食补助 + 盲盒保底
-- ------------------------------------------------------------
-- 规则：
--   ① 宠物商店新增三种植物，**以「种子」形式**展示和购买，定价 5 星光值
--        seed:dandelion 蒲公英种子 / seed:oxalis 酢浆草种子 / seed:foxtail 狗尾草种子
--        种子可重复购买，数量累计在背包（pet_seed_item）
--   ② 每名学生账户发放 **88 份粮食补助**作为初始启动资金
--        只发一次（按 pet_food_ledger 的 source='subsidy' + ref='startup88' 判重）
--        计入 total_gained，粮食恒等式不变；以后新增的学生首次进模块自动发
--   ③ 盲盒蛋保底 + 概率递增（**每名学生独立记录器**，互不影响）
--        初始：神话 4% / 普通 96%
--        每开出一次**普通**宠物：神话概率 +4%，普通概率相应 −4%，连续未出神话 +1
--        连续 7 次未出神话 → **第 8 次强制开出神话**（保底优先于概率判定）
--        一旦开出神话：概率重置为 4% / 96%，连续未出神话清零
--        记录器：pet_blind_pity（抽取次数 / 连续未出神话 / 当前概率 / 抽取结果）
--        每次开蛋在 pet_egg_log 留痕（是否神话、是否保底、判定前概率与连败数）
--
-- 边界（重要）：
--   · 本脚本**不修改 student_info.xp**，不新增任何加分入口
--   · 买种子只消耗可消费星光值（star_spend），走 shop_order 留痕
--   · 种子不参与「首次兑换半价」，也不参与班级等级折扣（原价 5 ≤ 10，本来就不打折）
--   · 新表全部开启 RLS 且不给 anon 任何 policy，只能经 security definer RPC 访问
--   · pet_open_egg 仍是内部函数，签名不变（4 参），**不给 anon 授权**
--
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run（单事务，失败全回滚）
-- 前置：158-pet-module.sql 已执行
-- 可重复执行（幂等）。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.pet_species') is null then
    raise exception '缺少 public.pet_species，请先执行 158-pet-module.sql';
  end if;
  if to_regprocedure('public.pet_open_egg(text,text,text,integer)') is null then
    raise exception '缺少 public.pet_open_egg(text,text,text,integer)，请先执行 158-pet-module.sql';
  end if;
  if to_regclass('public.shop_item') is null then
    raise exception '缺少 public.shop_item';
  end if;
  if to_regclass('public.pet_food_ledger') is null then
    raise exception '缺少 public.pet_food_ledger';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 植物图鉴 + 学生持有的种子
-- ------------------------------------------------------------
create table if not exists public.plant_species (
  seed_key   text primary key,
  name       text not null,
  note       text not null default '',
  img        text not null default '',   -- 512 主图
  img_small  text not null default '',   -- 256 缩略图
  sort_order int  not null default 100,
  enabled    boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.pet_seed_item (
  class        text not null,
  student_name text not null,
  seed_key     text not null references public.plant_species(seed_key) on delete cascade,
  qty          int  not null default 0 check (qty >= 0),
  updated_at   timestamptz not null default now(),
  primary key (class, student_name, seed_key)
);

create index if not exists idx_pet_seed_item_stu
  on public.pet_seed_item(class, student_name);

-- ------------------------------------------------------------
-- 2. 盲盒保底记录器（每名学生一行，互不影响）
-- ------------------------------------------------------------
create table if not exists public.pet_blind_pity (
  class          text not null,
  student_name   text not null,
  total_draws    int  not null default 0 check (total_draws >= 0),      -- 盲盒抽取总次数
  miss_streak    int  not null default 0 check (miss_streak >= 0),      -- 连续未出神话次数
  mythic_rate    numeric(5,4) not null default 0.04
                   check (mythic_rate >= 0 and mythic_rate <= 1),      -- 当前神话概率（普通 = 1 − 它）
  last_result    text,                                                  -- 上一次开出的 pet_key
  last_is_mythic boolean not null default false,
  last_forced    boolean not null default false,                        -- 上一次是不是保底强制
  updated_at     timestamptz not null default now(),
  primary key (class, student_name)
);

-- 开蛋留痕：是否神话 / 是否保底 / 判定前的概率与连败数
alter table public.pet_egg_log add column if not exists is_mythic     boolean not null default false;
alter table public.pet_egg_log add column if not exists pity_forced   boolean not null default false;
alter table public.pet_egg_log add column if not exists rate_before   numeric(5,4);
alter table public.pet_egg_log add column if not exists streak_before int;

-- ------------------------------------------------------------
-- 3. RLS：只给教师（authenticated）直连；anon 只能走 RPC
-- ------------------------------------------------------------
do $$
declare t text;
begin
  foreach t in array array['plant_species', 'pet_seed_item', 'pet_blind_pity'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('drop policy if exists p_%s_teacher on public.%I', t, t);
    execute format('create policy p_%s_teacher on public.%I for all to authenticated using (true) with check (true)', t, t);
  end loop;
end $$;

-- ------------------------------------------------------------
-- 4. 种子数据：三种植物 + 商店条目（一律 5 星光值）
-- ------------------------------------------------------------
insert into public.plant_species(seed_key, name, note, img, img_small, sort_order, enabled) values
  ('dandelion', '蒲公英种子', '路边墙角最常见的野花，落地就能开出一朵小黄花',
   'assets/plants/dandelion.webp', 'assets/plants/dandelion-s.webp', 10, true),
  ('oxalis',    '酢浆草种子', '三片小叶子像小爱心，生命力特别顽强',
   'assets/plants/oxalis.webp',    'assets/plants/oxalis-s.webp',    20, true),
  ('foxtail',   '狗尾草种子', '毛茸茸的穗子像小狗的尾巴，风一吹就摇',
   'assets/plants/foxtail.webp',   'assets/plants/foxtail-s.webp',   30, true)
on conflict (seed_key) do update
  set name = excluded.name, note = excluded.note,
      img = excluded.img, img_small = excluded.img_small,
      sort_order = excluded.sort_order, enabled = excluded.enabled;

-- 放开 item_type，新增 plant_seed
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
  check (item_type in ('avatar', 'frame', 'daily', 'theme',
                       'pet_food', 'pet_egg', 'pet_tool', 'plant_seed'));

insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note)
values
  ('seed:dandelion', 'plant_seed', '蒲公英种子', 5, '植物种子', 5410, true, '路边墙角最常见的野花，落地就能开出一朵小黄花'),
  ('seed:oxalis',    'plant_seed', '酢浆草种子', 5, '植物种子', 5420, true, '三片小叶子像小爱心，生命力特别顽强'),
  ('seed:foxtail',   'plant_seed', '狗尾草种子', 5, '植物种子', 5430, true, '毛茸茸的穗子像小狗的尾巴，风一吹就摇')
on conflict (item_key) do update
  set item_type = excluded.item_type, name = excluded.name, price = excluded.price,
      group_name = excluded.group_name, sort_order = excluded.sort_order,
      enabled = true, note = excluded.note, updated_at = now();

-- ------------------------------------------------------------
-- 5. 初始启动资金：每名学生 88 份粮食补助（只发一次）
--    · 计入 total_gained，恒等式 balance = gained + bought − fed − revoked 保持成立
--    · 判重键：pet_food_ledger(source='subsidy', ref='startup88')
-- ------------------------------------------------------------
create or replace function public.pet_food_grant_startup(p_class text, p_student text)
returns boolean
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c_amount constant int := 88;
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_bal    int;
begin
  if v_class = '' or v_name = '' then
    return false;
  end if;
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return false;
  end if;

  -- 同一学生串行，避免并发各发一次
  perform public.pet_lock(v_class, v_name);

  if exists (select 1 from public.pet_food_ledger
              where class = v_class and student_name = v_name
                and source = 'subsidy' and ref = 'startup88') then
    return false;
  end if;

  insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
  values (v_class, v_name, c_amount, c_amount, 0, 0, 0)
  on conflict (class, student_name) do update
    set balance      = public.pet_food.balance + c_amount,
        total_gained = public.pet_food.total_gained + c_amount,
        updated_at   = now()
  returning balance into v_bal;

  insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
  values (v_class, v_name, c_amount, coalesce(v_bal, c_amount), 'subsidy', 'startup88',
          '初始启动资金：粮食补助 88 份');

  return true;
end;
$$;

-- 以后新增的学生：第一次建粮食行时自动发（幂等，发过就不再发）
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

  perform public.pet_food_grant_startup(p_class, p_student);
end;
$$;

-- 现有学生一次性补发（重复执行本脚本不会重复发）
do $$
declare r record;
begin
  for r in select class, student_name from public.student_info loop
    perform public.pet_food_grant_startup(r.class, r.student_name);
  end loop;
end $$;

-- ------------------------------------------------------------
-- 6. 开蛋：盲盒走「保底 + 概率递增」，每名学生独立记录器
--    签名不变（4 参），仍是内部函数
-- ------------------------------------------------------------
create or replace function public.pet_open_egg(
  p_class text, p_student text, p_egg_key text, p_cost int default 0
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c_base_rate constant numeric := 0.04;  -- 初始神话概率 4%（普通 96%）
  c_step      constant numeric := 0.04;  -- 每开出一次普通：神话 +4%，普通 −4%
  c_pity_miss constant int     := 7;     -- 连续 7 次未出神话 → 第 8 次强制神话
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_egg    text := btrim(coalesce(p_egg_key, ''));
  v_blind  boolean := (v_egg = 'egg:blind');
  v_want   text := nullif(replace(v_egg, 'egg:', ''), '');
  v_pick   text;
  v_hidden boolean := false;
  v_dup    boolean := false;
  v_sp     public.pet_species%rowtype;
  v_cost   int := greatest(0, coalesce(p_cost, 0));
  v_bal    int;
  v_comp   int := 0;
  v_log    uuid;
  -- 保底记录器
  v_rate         numeric := 0.04;
  v_streak       int     := 0;
  v_forced       boolean := false;
  v_mythic       boolean := false;
  v_after_rate   numeric;
  v_after_streak int;
  v_total        int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);
  perform public.pet_food_ensure(v_class, v_name);

  if not v_blind then
    -- 指定蛋：必须是可售的普通物种（不碰保底记录器）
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
    -- 盲盒：先读这位学生自己的记录器（没有就建一行）
    insert into public.pet_blind_pity(class, student_name)
    values (v_class, v_name)
    on conflict (class, student_name) do nothing;

    select mythic_rate, miss_streak
      into v_rate, v_streak
      from public.pet_blind_pity
     where class = v_class and student_name = v_name
       for update;

    v_rate   := coalesce(v_rate, c_base_rate);
    v_streak := coalesce(v_streak, 0);

    -- 保底优先于概率判定
    v_forced := (v_streak >= c_pity_miss);
    v_mythic := v_forced or (random() < v_rate);

    if v_mythic then
      -- 神话池：优先还没拥有的
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.tier = 'mythic'
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
      if v_pick is null then
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and s.tier = 'mythic'
         order by random() limit 1;
      end if;
    end if;

    if v_pick is null then
      -- 普通池：优先还没拥有的
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.tier <> 'mythic'
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
    end if;

    -- 全部收集齐了：退回普通池（允许重复，重复的折算粮食）
    if v_pick is null then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.tier <> 'mythic'
       order by random() limit 1;
    end if;

    if v_pick is null then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;

    select * into v_sp from public.pet_species where pet_key = v_pick;
    v_hidden := v_sp.is_hidden;

    -- 以实际开出的物种为准结算（神话池被停用、只能给普通时，按普通算）
    v_mythic := (v_sp.tier = 'mythic');
    v_forced := v_forced and v_mythic;

    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      v_dup := true;
    end if;

    if v_mythic then
      -- 开出神话：概率重置 4% / 96%，连败清零
      v_after_rate   := c_base_rate;
      v_after_streak := 0;
    else
      -- 开出普通：神话 +4%（普通相应 −4%），连败 +1
      v_after_rate   := least(1, v_rate + c_step);
      v_after_streak := v_streak + 1;
    end if;

    update public.pet_blind_pity
       set total_draws    = total_draws + 1,
           miss_streak    = v_after_streak,
           mythic_rate    = v_after_rate,
           last_result    = v_pick,
           last_is_mythic = v_mythic,
           last_forced    = v_forced,
           updated_at     = now()
     where class = v_class and student_name = v_name
    returning total_draws into v_total;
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

  insert into public.pet_egg_log(class, student_name, egg_key, pet_key, is_hidden, duplicated, cost,
                                 is_mythic, pity_forced, rate_before, streak_before)
  values (v_class, v_name, v_egg, v_pick, v_hidden, v_dup, v_cost,
          (v_sp.tier = 'mythic'),
          case when v_blind then v_forced else false end,
          case when v_blind then v_rate else null end,
          case when v_blind then v_streak else null end)
  returning id into v_log;

  return jsonb_build_object(
    'ok', true,
    'log_id',    v_log,
    'pet_key',   v_pick,
    'name',      v_sp.name,
    'is_hidden', v_hidden,
    'is_mythic', (v_sp.tier = 'mythic'),
    'duplicated', v_dup,
    'food_compensation', v_comp,
    'pity', case when v_blind then jsonb_build_object(
        'total_draws',  coalesce(v_total, 1),
        'miss_streak',  v_after_streak,
        'mythic_rate',  v_after_rate,
        'normal_rate',  1 - v_after_rate,
        'rate_before',  v_rate,
        'streak_before', v_streak,
        'forced',       v_forced,
        'pity_at',      c_pity_miss,
        'next_forced',  (v_after_streak >= c_pity_miss)
      ) else null end
  );
end;
$$;

-- ------------------------------------------------------------
-- 7. 读取保底记录器（只读，不建行）
-- ------------------------------------------------------------
create or replace function public.pet_get_pity(p_class text, p_student text)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  c_base_rate constant numeric := 0.04;
  c_pity_miss constant int     := 7;
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_pity  public.pet_blind_pity%rowtype;
  v_rate  numeric;
  v_streak int;
  v_hist  jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_pity from public.pet_blind_pity
   where class = v_class and student_name = v_name;

  v_rate   := coalesce(v_pity.mythic_rate, c_base_rate);
  v_streak := coalesce(v_pity.miss_streak, 0);

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',   l.pet_key,
           'name',      s.name,
           'is_mythic', l.is_mythic,
           'forced',    l.pity_forced,
           'duplicated', l.duplicated,
           'created_at', l.created_at
         ) order by l.created_at desc), '[]'::jsonb)
    into v_hist
    from (
      select * from public.pet_egg_log
       where class = v_class and student_name = v_name and egg_key = 'egg:blind'
       order by created_at desc limit 10
    ) l
    left join public.pet_species s on s.pet_key = l.pet_key;

  return jsonb_build_object(
    'ok', true,
    'total_draws',   coalesce(v_pity.total_draws, 0),
    'miss_streak',   v_streak,
    'mythic_rate',   v_rate,
    'normal_rate',   1 - v_rate,
    'base_rate',     c_base_rate,
    'pity_at',       c_pity_miss,
    'next_forced',   (v_streak >= c_pity_miss),
    'draws_to_pity', greatest(0, c_pity_miss - v_streak),
    'last_result',   v_pity.last_result,
    'last_is_mythic', coalesce(v_pity.last_is_mythic, false),
    'last_forced',   coalesce(v_pity.last_forced, false),
    'updated_at',    v_pity.updated_at,
    'history',       v_hist
  );
end;
$$;

-- ------------------------------------------------------------
-- 8. buy_shop_item：新增 plant_seed 分支（其余与 158 完全一致）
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
  v_seed  text;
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
                  and it.item_type not in ('pet_food', 'pet_egg', 'pet_tool', 'plant_seed')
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

  -- 植物种子：可重复购买，数量累计在背包里（不参与首次半价 / 班级折扣）
  if it.item_type = 'plant_seed' then
    v_seed := replace(it.item_key, 'seed:', '');
    if not exists (select 1 from public.plant_species
                    where seed_key = v_seed and enabled) then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;

    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_seed_item(class, student_name, seed_key, qty)
    values (v_class, v_name, v_seed, 1)
    on conflict (class, student_name, seed_key) do update
      set qty        = public.pet_seed_item.qty + 1,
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
                              'seed', v_seed, 'held', v_qty);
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

-- ------------------------------------------------------------
-- 9. get_shop_catalog：下发种子图片与持有数量（其余与 158 完全一致）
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
                              and s.item_type not in ('pet_food', 'pet_egg', 'pet_tool', 'plant_seed')
                             then least(ceil(s.price / 2.0)::int, public.shop_price_of(v_class, s.price))
                             else public.shop_price_of(v_class, s.price) end,
           'group_name', s.group_name,
           'sort_order', s.sort_order,
           'note', coalesce(s.note, ''),
           'img', case when s.item_type = 'plant_seed' then coalesce((
                     select p.img from public.plant_species p
                      where p.seed_key = replace(s.item_key, 'seed:', '')), '') else '' end,
           'img_small', case when s.item_type = 'plant_seed' then coalesce((
                     select p.img_small from public.plant_species p
                      where p.seed_key = replace(s.item_key, 'seed:', '')), '') else '' end,
           'held', case when s.item_type = 'daily' then (
                     select count(*) from public.student_coupon c
                      where c.class = v_class and c.student_name = v_name
                        and c.item_key = s.item_key and c.status = 'unused')::int
                   when s.item_type = 'pet_tool' then coalesce((
                     select b.qty from public.pet_bag_item b
                      where b.class = v_class and b.student_name = v_name
                        and b.item_key = replace(s.item_key, 'tool:', '')), 0)
                   when s.item_type = 'plant_seed' then coalesce((
                     select d.qty from public.pet_seed_item d
                      where d.class = v_class and d.student_name = v_name
                        and d.seed_key = replace(s.item_key, 'seed:', '')), 0)
                   else 0 end,
           'cooldown_left', case when s.item_type = 'daily' then coalesce((
                     select greatest(0, ceil(extract(epoch from (max(c.issued_at) + interval '14 days' - now())) / 86400.0))::int
                       from public.student_coupon c
                      where btrim(c.class) = v_class and btrim(c.student_name) = v_name
                        and c.item_key = s.item_key), 0)
                   else 0 end,
           'owned', case
                      when s.item_type in ('daily', 'pet_food', 'pet_tool', 'plant_seed') then false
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

-- ------------------------------------------------------------
-- 10. 授权
-- ------------------------------------------------------------
grant execute on function public.pet_get_pity(text, text) to anon, authenticated;

-- 内部函数：一律不给 anon
revoke execute on function public.pet_open_egg(text, text, text, integer) from public, anon, authenticated;
revoke execute on function public.pet_food_ensure(text, text) from public, anon, authenticated;
revoke execute on function public.pet_food_grant_startup(text, text) from public, anon, authenticated;
revoke execute on function public.pet_lock(text, text) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 11. 自检
-- ------------------------------------------------------------
-- ① 种子商品（期望 3 行，price 都是 5）：
--    select item_key, item_type, name, price, group_name from public.shop_item
--     where item_type = 'plant_seed' order by sort_order;
-- ② 88 粮补助：每名学生恰好一条（必须 0 行）：
--    select class, student_name, count(*) from public.pet_food_ledger
--     where source = 'subsidy' and ref = 'startup88' group by 1,2 having count(*) > 1;
--    select count(*) from public.pet_food_ledger where source = 'subsidy' and ref = 'startup88';
--    -- 期望 = student_info 的学生数
-- ③ 粮食恒等式（必须 0 行）：
--    select * from public.pet_food
--     where balance <> total_gained + total_bought - total_fed - total_revoked;
-- ④ 保底记录器（每名学生一行，互不影响）：
--    select class, student_name, total_draws, miss_streak, mythic_rate,
--           last_result, last_is_mythic, last_forced
--      from public.pet_blind_pity order by updated_at desc limit 20;
--    -- 未抽过盲盒的学生没有行；抽过后 miss_streak 只能是 0..7（开出神话即归零）
-- ⑤ 开蛋留痕：
--    select pet_key, is_mythic, pity_forced, rate_before, streak_before, created_at
--      from public.pet_egg_log where egg_key = 'egg:blind' order by created_at desc limit 20;
--    -- 同一学生的 rate_before 应按 0.04 → 0.08 → 0.12 … 递增，开出神话后回到 0.04
-- ⑥ 保底强制只可能发生在连败 7 次之后（必须 0 行）：
--    select * from public.pet_egg_log where pity_forced and coalesce(streak_before, 0) < 7;
-- ⑦ 权限：新表不给 anon 直连
--    select tablename, rowsecurity from pg_tables
--     where tablename in ('plant_species','pet_seed_item','pet_blind_pity');
--    -- rowsecurity 全为 true；anon 无 policy
