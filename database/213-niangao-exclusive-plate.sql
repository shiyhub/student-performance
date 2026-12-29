-- ============================================================================
-- 213 · 2027 元旦限定「金桂年糕」（原年糕兽）+ 艺术铭牌（神话 / 天灾 / 2027 元旦）
-- ----------------------------------------------------------------------------
-- 需求口径（2026-12-29）：
--   1. 新增宠物「金桂年糕」（pet_key = niangao，原交付包里的年糕兽），与神话 / 天灾同级别：
--      tier = 'mythic'、非隐藏（图鉴「神话」分组可见）、单形态一张立绘。
--   2. 独享「2027 元旦」艺术铭牌；神话 / 天灾宠改用各自的「神话 / 天灾」艺术铭牌，
--      替换原来只写汉字的胶囊小标签（纯前端资源与展示，见 js/pet.js / css/pet.css）。
--   3. 宠物商店限时限量上架：售价 20 星宠能量（按班级折扣率显示折后价，与其它蛋一致）；
--      北京时间 2026-12-30 06:00 开售，2027-01-05 17:00 截止；每人限购 1 只。
--
-- 本脚本做什么（全部幂等，可整段重跑）：
--   A. pet_species 增加 exclusive 列（限定宠标记，默认 false）
--   B. 写入「金桂年糕」物种行（exclusive = true，tier = mythic，非隐藏，单形态）
--   C. shop_item 上架 egg:niangao：price = 20 且 price_energy = 20（pet_shop_catalog 读 price_energy）
--   D. 新建 pet_limited_sale（限时限量配置）与 pet_limited_purchase（每人已购登记，唯一键防超买）
--   E. 重定义 6 个函数（正文均取自线上同源脚本，仅做标注的改动）：
--        · pet_adopt              —— 限定宠不能当初始伙伴免费领养
--        · pet_gene_clone         —— 限定宠不能用基因码克隆
--        · pet_recycle            —— 限定宠 / 限定蛋不可回收（防误点永久失去 & 防套利）
--        · pet_pity_draw          —— 盲盒隐藏池只取 is_hidden 物种（金桂年糕不进盲盒）
--        · pet_shop_catalog       —— 商品附加 limited / sale_state / 起止时间 / 限购数 / 已购数
--        · pet_buy_energy_item    —— 校验开售窗口与每人限量；成功后写购买登记，返回 limited
--   F. 自检：物种 / 商品 / 限时配置 / 6 个函数源码关键标记
--
-- 依赖：158 / 166 / 170 / 203 / 205 / 207 已执行（线上现状）。
-- 执行位置：Supabase Dashboard → SQL Editor（整段 Run，单事务）。
-- ============================================================================

-- 0. 前置检查 ----------------------------------------------------------------
do $$
begin
  if to_regclass('public.pet_species') is null or to_regclass('public.shop_item') is null
     or to_regclass('public.pet_owned') is null or to_regclass('public.pet_egg_item') is null then
    raise exception '缺少宠物基础表，请先确认 158 / 166 已执行';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'shop_item' and column_name = 'price_energy') then
    raise exception 'shop_item 缺少 price_energy 列，请先执行 166';
  end if;
  if to_regprocedure('public.pet_shop_catalog(text,text)') is null
     or to_regprocedure('public.pet_buy_energy_item(text,text,text,integer)') is null
     or to_regprocedure('public.pet_recycle(text,text,text[],uuid[])') is null
     or to_regprocedure('public.pet_pity_draw(text,text,text,uuid,text,boolean)') is null then
    raise exception '缺少宠物商店 / 抽蛋函数，请先确认 166 / 170 / 203 / 205 / 207 已执行';
  end if;
end $$;

-- A. 限定标记列 --------------------------------------------------------------
alter table public.pet_species add column if not exists exclusive boolean not null default false;

comment on column public.pet_species.exclusive is
  '限定宠（true）：不进领养 / 克隆 / 盲盒 / 回收，只能通过限时商店购买（213 起：金桂年糕）';

-- A2. 先把旧神话 / 天灾物种的 exclusive 归零（避免历史脏数据；新限定宠在 B 步写 true）
update public.pet_species set exclusive = false where coalesce(exclusive, false) = true and pet_key <> 'niangao';

-- B. 新宠物：金桂年糕（原年糕兽）—— 神话级 · 非隐藏 · 单形态 -------------------
--    主图：assets/pets/niangao.webp（512）+ niangao-s.webp（256 缩略）
--    整图精灵（四帧，闭眼笑→蹦跳→转圈→闭眼笑）：assets/pets/smile/mythic/niangao-hop.webp
--    三阶段字段都指向同一张图（单形态），前端 formTable 对该 key 只给一档，不出外观切换条
insert into public.pet_species(
  pet_key, name, trait, copy, baby_img, adult_img, skin_img,
  has_skin, color, color_alt, is_hidden, tier, sort_order, stages, enabled, exclusive
) values (
  'niangao', '金桂年糕', '祥瑞·年糕兽',
  '刚出笼的糯米年糕带着金桂花香，头顶一片青竹叶，把新年的甜糯好运送给你。',
  'assets/pets/niangao.webp', 'assets/pets/niangao.webp', 'assets/pets/niangao.webp',
  false, '#F6EEDF', '#E8C98A', false, 'mythic', 960, null, true, true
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
      enabled    = true,
      exclusive  = true;

-- C. 商店上架：egg:niangao（20 星宠能量；price 与 price_energy 同时写） -----------
insert into public.shop_item(
  item_key, item_type, name, price, price_energy, group_name, sort_order, enabled, note
) values (
  'egg:niangao', 'pet_egg', '金桂年糕星宠蛋', 20, 20, '宠物蛋', 5150, true,
  '2027 元旦限定：12 月 30 日 06:00 至 1 月 5 日 17:00 限时兑换，每人限 1 只；用星宠孵化器直接打开'
)
on conflict (item_key) do update
  set item_type    = excluded.item_type,
      name         = excluded.name,
      price        = excluded.price,
      price_energy = excluded.price_energy,
      group_name   = excluded.group_name,
      sort_order   = excluded.sort_order,
      enabled      = true,
      note         = excluded.note,
      updated_at   = now();

-- D. 限时限量配置 + 每人购买登记 ----------------------------------------------
create table if not exists public.pet_limited_sale (
  item_key          text primary key references public.shop_item(item_key) on delete cascade,
  start_at          timestamptz not null,
  end_at            timestamptz not null,
  per_student_limit int not null default 1 check (per_student_limit between 1 and 100),
  enabled           boolean not null default true,
  note              text,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  constraint pet_limited_sale_window_chk check (end_at > start_at)
);
comment on table public.pet_limited_sale is
  '限时限量商品配置（213）：现在只有 egg:niangao；start_at / end_at 是带时区的时间点，窗口内才可购买';

alter table public.pet_limited_sale enable row level security;
drop policy if exists p_pet_limited_sale_teacher on public.pet_limited_sale;
create policy p_pet_limited_sale_teacher on public.pet_limited_sale
  for all to authenticated using (true) with check (true);
revoke all on public.pet_limited_sale from public, anon;
grant select, insert, update, delete on public.pet_limited_sale to authenticated;

create table if not exists public.pet_limited_purchase (
  id           uuid primary key default gen_random_uuid(),
  class        text not null,
  student_name text not null,
  item_key     text not null,
  pet_key      text,
  egg_id       uuid,
  order_id     uuid,
  price_paid   int not null default 0,
  created_at   timestamptz not null default now(),
  constraint pet_limited_purchase_uk unique (class, student_name, item_key)
);
comment on table public.pet_limited_purchase is
  '限时限量商品购买登记（213）：每人每商品一行；蛋回收 / 孵出都不会删除，保证「每人限一只」不可绕过';
create index if not exists idx_pet_limited_purchase_item on public.pet_limited_purchase(item_key);

alter table public.pet_limited_purchase enable row level security;
drop policy if exists p_pet_limited_purchase_teacher on public.pet_limited_purchase;
create policy p_pet_limited_purchase_teacher on public.pet_limited_purchase
  for all to authenticated using (true) with check (true);
revoke all on public.pet_limited_purchase from public, anon;
grant select, insert, update, delete on public.pet_limited_purchase to authenticated;

-- 限时窗口：北京时间 2026-12-30 06:00:00 起 ～ 2027-01-05 17:00:00 止（含 +08 偏移，任何会话时区都一致）
insert into public.pet_limited_sale(item_key, start_at, end_at, per_student_limit, enabled, note)
values ('egg:niangao', '2026-12-30 06:00:00+08', '2027-01-05 17:00:00+08', 1, true, '2027 元旦限定 · 金桂年糕')
on conflict (item_key) do update
  set start_at          = excluded.start_at,
      end_at            = excluded.end_at,
      per_student_limit = excluded.per_student_limit,
      enabled           = true,
      note              = excluded.note,
      updated_at        = now();

-- E. 函数重定义 ----------------------------------------------------------------
-- E1. pet_adopt：限定宠（exclusive）不能当初始伙伴免费领养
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

  -- 213：限时限定宠（exclusive，如 2027 元旦限定的金桂年糕）不能当初始伙伴免费领养
  if coalesce(v_sp.exclusive, false) then
    return jsonb_build_object('ok', false, 'reason', 'exclusive_not_selectable');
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

grant execute on function public.pet_adopt(text, text, text) to anon, authenticated;

-- E2. pet_gene_clone（166 版）：限定宠返回 exclusive，不扣基因码
create or replace function public.pet_gene_clone(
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
  sp      record;
  v_gene  int := 0;
  v_eid   uuid;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select pet_key, name, enabled, is_hidden, baby_img into sp
    from public.pet_species where pet_key = v_key;
  if sp.pet_key is null or not sp.enabled then
    return jsonb_build_object('ok', false, 'reason', 'bad_pet');
  end if;

  -- 213：限时限定宠（exclusive，如 2027 元旦限定的金桂年糕）不走克隆：只能在限时商店按人限量购买
  if exists (select 1 from public.pet_species x where x.pet_key = sp.pet_key and x.exclusive) then
    return jsonb_build_object('ok', false, 'reason', 'exclusive', 'name', sp.name);
  end if;

  -- 隐藏物种（神话 / 天灾）只能在盲盒里遇见，克隆器不开放
  if sp.is_hidden then
    return jsonb_build_object('ok', false, 'reason', 'hidden', 'name', sp.name);
  end if;

  perform public.pet_bag_ensure(v_class, v_name);
  perform 1 from public.student_wallet
   where class = v_class and student_name = v_name
   for update;

  if exists (select 1 from public.pet_owned
              where class = v_class and student_name = v_name and pet_key = v_key) then
    return jsonb_build_object('ok', false, 'reason', 'owned', 'name', sp.name);
  end if;

  if exists (select 1 from public.pet_egg_item
              where class = v_class and student_name = v_name
                and egg_key = 'egg:' || v_key and status = 'waiting') then
    return jsonb_build_object('ok', false, 'reason', 'in_bag', 'name', sp.name);
  end if;

  select coalesce(qty, 0) into v_gene from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'gene'
   for update;

  if coalesce(v_gene, 0) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'no_gene', 'gene', coalesce(v_gene, 0));
  end if;

  update public.pet_bag_item
     set qty        = qty - 1,
         updated_at = now()
   where class = v_class and student_name = v_name and item_key = 'gene'
   returning qty into v_gene;

  insert into public.pet_egg_item(class, student_name, egg_key, is_blind, hatch_at, cost)
  values (v_class, v_name, 'egg:' || v_key, false, null, 0)
  returning id into v_eid;

  return jsonb_build_object(
    'ok', true,
    'egg_id', v_eid,
    'pet_key', v_key,
    'name', sp.name,
    'img', sp.baby_img,
    'gene', v_gene
  );
end;
$$;

grant execute on function public.pet_gene_clone(text, text, text) to anon, authenticated;

-- E3. pet_recycle（207 版）：限定伙伴 / 限定蛋返回 exclusive，不占席位、不删宠、不返能量
CREATE OR REPLACE FUNCTION public.pet_recycle(p_class text, p_student text, p_pets text[] DEFAULT '{}'::text[], p_eggs uuid[] DEFAULT '{}'::uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_pets  text[] := '{}';
  v_eggs  uuid[] := '{}';
  v_n     int := 0;
  v_have  int := 0;
  v_free  int := 0;
  v_slots int[] := '{}';
  v_i     int := 0;
  v_key   text;
  v_eid   uuid;
  v_egg   public.pet_egg_item%rowtype;
  v_tier  text;
  v_nm    text;
  v_origin text;   -- 206：pet_owned.source（egg_blind = 盲盒孵出 / egg_pick = 指定蛋 / pick = 其他）
  v_gain  int;
  v_food_gain  int;
  v_food_total int := 0;
  v_fbal  int;
  v_total int := 0;
  v_cnt   int := 0;
  v_done_pets text[] := '{}';
  v_done_eggs uuid[] := '{}';
  v_take  int;
  v_act   text;
  v_rows  jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);
  perform public.pet_bag_ensure(v_class, v_name);

  select coalesce(qty, 0) into v_have from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'reset';
  if coalesce(v_have, 0) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'no_reset');
  end if;

  -- 参数清洗：去空、去重
  select coalesce(array_agg(distinct x), '{}') into v_pets
    from unnest(coalesce(p_pets, '{}')) x
   where btrim(coalesce(x, '')) <> '';
  select coalesce(array_agg(distinct x), '{}') into v_eggs
    from unnest(coalesce(p_eggs, '{}')) x
   where x is not null;

  v_n := coalesce(cardinality(v_pets), 0) + coalesce(cardinality(v_eggs), 0);
  if v_n = 0 then
    return jsonb_build_object('ok', false, 'reason', 'nothing');
  end if;
  if v_n > 2 then
    return jsonb_build_object('ok', false, 'reason', 'too_many', 'max', 2);
  end if;

  -- 205：不设每日次数上限。规则 = 两个内置席位计时器，各自 8 小时；
  -- 每次回收占 1 席，席位到点（ready_at <= now()）自动解锁；空闲席位不足即 cooling。

  -- 可回收的宠物必须真的拥有
  select count(*) into v_take
    from unnest(v_pets) k
   where exists (select 1 from public.pet_owned o
                  where o.class = v_class and o.student_name = v_name and o.pet_key = k);
  if v_take <> coalesce(cardinality(v_pets), 0) then
    return jsonb_build_object('ok', false, 'reason', 'bad_pet');
  end if;

  -- 213：限时限定伙伴（exclusive，如 2027 元旦限定的金桂年糕）不可用基因重置回收：
  -- 避免误点后永久失去（每人限购 1 只、不能回购），也避免按神话价回收造成能量套利
  if exists (select 1
               from unnest(v_pets) k
               join public.pet_owned o
                 on o.class = v_class and o.student_name = v_name and o.pet_key = k
               join public.pet_species s on s.pet_key = o.pet_key
              where s.exclusive) then
    return jsonb_build_object('ok', false, 'reason', 'exclusive');
  end if;

  -- 可回收的蛋必须还在背包、未孵化、买过（克隆蛋 cost = 0 不退）
  select count(*) into v_take
    from unnest(v_eggs) e
   where exists (select 1 from public.pet_egg_item x
                  where x.id = e and x.class = v_class and x.student_name = v_name
                    and x.status = 'waiting' and x.cost >= 2);
  if v_take <> coalesce(cardinality(v_eggs), 0) then
    return jsonb_build_object('ok', false, 'reason', 'bad_egg');
  end if;

  -- 213：限定宠的蛋（如 egg:niangao）同样不可回收
  if exists (select 1
               from unnest(v_eggs) e
               join public.pet_egg_item x
                 on x.id = e and x.class = v_class and x.student_name = v_name
               join public.pet_species s on ('egg:' || s.pet_key) = x.egg_key
              where s.exclusive) then
    return jsonb_build_object('ok', false, 'reason', 'exclusive');
  end if;

  -- 席位：找出未在冷却的
  select coalesce(array_agg(slot order by slot), '{}') into v_slots
    from (values (1), (2)) as s(slot)
   where not exists (select 1 from public.pet_reset_slot r
                      where r.class = v_class and r.student_name = v_name
                        and r.slot = s.slot and r.ready_at > now());

  v_free := coalesce(cardinality(v_slots), 0);
  if v_free < v_n then
    return jsonb_build_object(
      'ok', false, 'reason', 'cooling',
      'free', v_free, 'need', v_n,
      'slots', coalesce((
        select jsonb_agg(jsonb_build_object(
                 'slot', s.slot,
                 'busy', (r.ready_at is not null and r.ready_at > now()),
                 'remain_sec', case when r.ready_at is null or r.ready_at <= now() then 0
                                    else ceil(extract(epoch from (r.ready_at - now())))::int end
               ) order by s.slot)
          from (values (1), (2)) as s(slot)
          left join public.pet_reset_slot r
                 on r.class = v_class and r.student_name = v_name and r.slot = s.slot
      ), '[]'::jsonb));
  end if;

  -- 宠物：按来源与 tier 计价，删记录、写能量
  foreach v_key in array v_pets loop
    v_i := v_i + 1;
    select coalesce(s.tier, 'normal'), s.name, coalesce(o.source, 'pick') into v_tier, v_nm, v_origin
      from public.pet_owned o
      join public.pet_species s on s.pet_key = o.pet_key
     where o.class = v_class and o.student_name = v_name and o.pet_key = v_key;

    -- 207 折价返还（能量 + 粮食同额）：
    --   · 盲盒蛋孵出的宠物（source='egg_blind'）：普通 10 + 10；神话与天灾 20 + 20
    --   · 其他来源（指定蛋 / 克隆 / 其他）：普通 15 + 15；神话与天灾 25 + 25
    if v_origin = 'egg_blind' then
      v_gain := case when v_tier in ('mythic', 'disaster') then 20 else 10 end;
    elsif v_tier in ('mythic', 'disaster') then
      v_gain := 25;
    else
      v_gain := 15;
    end if;
    v_food_gain := v_gain;

    delete from public.pet_owned
     where class = v_class and student_name = v_name and pet_key = v_key;

    perform public.pet_energy_add(v_class, v_name, v_gain, 'recycle', 'pet:' || v_key,
                                 coalesce(v_nm, v_key) || ' · 基因重置');

    -- 同时折返粮食：余额与流水一起记账（恒等式 balance = gained + bought - fed - revoked 仍成立）
    perform public.pet_food_ensure(v_class, v_name);
    update public.pet_food
       set balance      = balance + v_food_gain,
           total_gained = total_gained + v_food_gain,
           updated_at   = now()
     where class = v_class and student_name = v_name
    returning balance into v_fbal;

    insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
    values (v_class, v_name, v_food_gain, coalesce(v_fbal, v_food_gain), 'recycle',
            'pet:' || v_key, coalesce(v_nm, v_key) || ' · 基因重置折算粮食');

    v_food_total := v_food_total + v_food_gain;

    insert into public.pet_reset_slot(class, student_name, slot, ready_at, ref_kind, ref_key, at)
    values (v_class, v_name, v_slots[v_i], now() + interval '8 hours', 'pet', v_key, now())
    on conflict (class, student_name, slot) do update
      set ready_at = excluded.ready_at,
          ref_kind = excluded.ref_kind,
          ref_key  = excluded.ref_key,
          at       = excluded.at;

    v_total := v_total + v_gain;
    v_cnt   := v_cnt + 1;
    v_done_pets := array_append(v_done_pets, v_key);
  end loop;

  -- 蛋：按买入能量价的一半退回
  foreach v_eid in array v_eggs loop
    v_i := v_i + 1;
    select * into v_egg from public.pet_egg_item
     where id = v_eid and class = v_class and student_name = v_name
     for update;

    v_gain := greatest(0, floor(v_egg.cost / 2.0)::int);

    update public.pet_egg_item
       set status  = 'used',
           used_at = now()
     where id = v_egg.id;

    if v_gain > 0 then
      perform public.pet_energy_add(v_class, v_name, v_gain, 'recycle', 'egg:' || v_egg.id::text,
                                   case when v_egg.is_blind then '盲盒星宠蛋 · 基因重置'
                                        else '星宠蛋 · 基因重置' end);
      v_total := v_total + v_gain;
    end if;

    insert into public.pet_reset_slot(class, student_name, slot, ready_at, ref_kind, ref_key, at)
    values (v_class, v_name, v_slots[v_i], now() + interval '8 hours', 'egg', v_egg.id::text, now())
    on conflict (class, student_name, slot) do update
      set ready_at = excluded.ready_at,
          ref_kind = excluded.ref_kind,
          ref_key  = excluded.ref_key,
          at       = excluded.at;

    v_cnt := v_cnt + 1;
    v_done_eggs := array_append(v_done_eggs, v_egg.id);
  end loop;

  -- 正在看着的那只被回收了：换成剩下的第一只
  if not exists (select 1 from public.pet_state st
                  join public.pet_owned o on o.class = st.class and o.student_name = st.student_name
                                            and o.pet_key = st.active_pet
                 where st.class = v_class and st.student_name = v_name) then
    select o.pet_key into v_act from public.pet_owned o
     where o.class = v_class and o.student_name = v_name
     order by o.slot limit 1;
    update public.pet_state
       set active_pet = v_act, updated_at = now()
     where class = v_class and student_name = v_name;
  end if;

  select jsonb_agg(jsonb_build_object(
           'slot', s.slot,
           'busy', (r.ready_at is not null and r.ready_at > now()),
           'remain_sec', case when r.ready_at is null or r.ready_at <= now() then 0
                              else ceil(extract(epoch from (r.ready_at - now())))::int end
         ) order by s.slot)
    into v_rows
    from (values (1), (2)) as s(slot)
    left join public.pet_reset_slot r
           on r.class = v_class and r.student_name = v_name and r.slot = s.slot;

  select energy into v_free from public.student_wallet
   where class = v_class and student_name = v_name;

  select balance into v_fbal from public.pet_food
   where class = v_class and student_name = v_name;

  return jsonb_build_object(
    'ok', true,
    'count', v_cnt,
    'gained', v_total,
    'food_gained', v_food_total,
    'food_balance', coalesce(v_fbal, 0),
    'energy', coalesce(v_free, 0),
    'pets', to_jsonb(v_done_pets),
    'eggs', to_jsonb(v_done_eggs),
    'slots', coalesce(v_rows, '[]'::jsonb));
end;
$function$;
grant execute on function public.pet_recycle(text, text, text[], uuid[]) to anon, authenticated;


-- E4. pet_pity_draw（203 版）：盲盒的隐藏档只从 is_hidden 物种里抽（金桂年糕非隐藏，不进盲盒池）
create or replace function public.pet_pity_draw(
  p_class text,
  p_student text,
  p_ref_type text,
  p_ref_id uuid,
  p_fixed_key text default null,
  p_fixed_forced boolean default false
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_ref_type text := coalesce(nullif(btrim(coalesce(p_ref_type, '')), ''), 'blind_egg');
  v_fixed text := nullif(btrim(coalesce(p_fixed_key, '')), '');

  v_base numeric := 0.08;
  v_step numeric := 0.04;
  v_hard int := 8;
  v_mw   numeric := 1;
  v_dw   numeric := 1;

  v_pity public.pet_blind_pity%rowtype;
  v_exist public.pet_pity_draw_log%rowtype;
  v_count_before int := 0;
  v_total_before int := 0;
  v_rate numeric := 0.08;
  v_forced boolean := false;
  v_hit boolean := false;
  v_band text := null;
  v_other text := null;
  v_pick text := null;
  v_sp public.pet_species%rowtype;
  v_tier text := 'normal';
  v_count_after int := 0;
  v_rate_after numeric := 0.08;
  v_total_after int := 0;
  v_log_id uuid;
  v_is_mythic boolean := false;
  v_source text := 'draw';
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 幂等快路径：同一 ref 已结算过直接返回（不加锁也安全，因为日志只插不改）
  select * into v_exist from public.pet_pity_draw_log
   where ref_type = v_ref_type and ref_id = p_ref_id;
  if v_exist.id is not null then
    return jsonb_build_object(
      'ok', true, 'already', true, 'draw_id', v_exist.id,
      'pet_key', v_exist.pet_key, 'tier', v_exist.tier, 'band', v_exist.band,
      'hit', v_exist.hit_tier, 'forced', v_exist.forced,
      'count_before', v_exist.count_before, 'count_after', v_exist.count_after,
      'rate_before', v_exist.rate_before, 'rate_after', v_exist.rate_after,
      'total_before', v_exist.total_before, 'total_after', v_exist.total_after,
      'source', v_exist.source
    );
  end if;

  -- 取配置（缺行用默认值兜底，语义与表默认一致）
  select base_rate, step_rate, hard_pity, mythic_weight, disaster_weight
    into v_base, v_step, v_hard, v_mw, v_dw
    from public.pet_pity_config where id = 1;
  v_base := coalesce(v_base, 0.08);
  v_step := coalesce(v_step, 0.04);
  v_hard := coalesce(v_hard, 8);
  v_mw   := coalesce(v_mw, 1);
  v_dw   := coalesce(v_dw, 1);
  if v_mw + v_dw <= 0 then
    return jsonb_build_object('ok', false, 'reason', 'bad_config');
  end if;

  -- 每名学生独立记录器：确保行存在（初始 0 / 0.08）
  insert into public.pet_blind_pity(class, student_name, total_draws, miss_streak, mythic_rate)
  values (v_class, v_name, 0, 0, v_base)
  on conflict (class, student_name) do nothing;

  -- 行锁串行化同一学生的所有抽签
  select * into v_pity from public.pet_blind_pity
   where class = v_class and student_name = v_name
   for update;
  if v_pity.class is null then
    return jsonb_build_object('ok', false, 'reason', 'pity_unavailable');
  end if;

  -- 行锁内再查一次台账（防止并发同 ref 都通过快路径）
  select * into v_exist from public.pet_pity_draw_log
   where ref_type = v_ref_type and ref_id = p_ref_id;
  if v_exist.id is not null then
    return jsonb_build_object(
      'ok', true, 'already', true, 'draw_id', v_exist.id,
      'pet_key', v_exist.pet_key, 'tier', v_exist.tier, 'band', v_exist.band,
      'hit', v_exist.hit_tier, 'forced', v_exist.forced,
      'count_before', v_exist.count_before, 'count_after', v_exist.count_after,
      'rate_before', v_exist.rate_before, 'rate_after', v_exist.rate_after,
      'total_before', v_exist.total_before, 'total_after', v_exist.total_after,
      'source', v_exist.source
    );
  end if;

  v_count_before := greatest(0, coalesce(v_pity.miss_streak, 0));
  v_total_before := greatest(0, coalesce(v_pity.total_draws, 0));
  -- 概率按「抽取前计数」确定，封顶 100%
  v_rate := least(1.0::numeric, greatest(0.0::numeric, v_base + v_step * v_count_before));

  if v_fixed is not null then
    -- 旧蛋补记账：物种已定，只按档位结算
    v_pick := v_fixed;
    v_forced := false;
    v_source := 'legacy_settle';
  else
    -- 强制保底优先于随机概率
    v_forced := (v_count_before >= v_hard);
    if v_forced then
      v_hit := true;
    else
      v_hit := (random() < v_rate);
    end if;

    if v_hit then
      -- 隐藏档内按权重选神话 / 天灾
      if v_dw <= 0 then
        v_band := 'mythic';
      elsif v_mw <= 0 then
        v_band := 'disaster';
      elsif random() < (v_mw / (v_mw + v_dw)) then
        v_band := 'mythic';
      else
        v_band := 'disaster';
      end if;
      v_other := case when v_band = 'mythic' then 'disaster' else 'mythic' end;

      -- 档内优先未拥有，其次该档任意（允许重复 → 孵化时折算粮食，保证命中必为隐藏）
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.is_hidden and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
         and coalesce(s.tier, 'normal') = v_band
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
      if v_pick is null then
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and s.is_hidden and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
           and coalesce(s.tier, 'normal') = v_band
         order by random() limit 1;
      end if;
      -- 本档无可用物种 → 另一隐藏档（权重仅决定首选倾向，不改变总概率）
      if v_pick is null then
        v_band := v_other;
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and s.is_hidden and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
           and coalesce(s.tier, 'normal') = v_band
           and not exists (select 1 from public.pet_owned o
                            where o.class = v_class and o.student_name = v_name
                              and o.pet_key = s.pet_key)
         order by random() limit 1;
        if v_pick is null then
          select s.pet_key into v_pick
            from public.pet_species s
           where s.enabled and s.is_hidden and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
             and coalesce(s.tier, 'normal') = v_band
           order by random() limit 1;
        end if;
      end if;
      -- 两档都没有任何启用物种：退回普通池，按未命中处理
      if v_pick is null then
        v_hit := false;
        v_band := null;
      end if;
    end if;

    if v_pick is null then
      -- 普通池：只取 tier=normal 且非隐藏（排除净化版天灾等 tier=disaster 的非隐藏物种）
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and not s.is_hidden
         and coalesce(s.tier, 'normal') = 'normal'
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
      if v_pick is null then
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and not s.is_hidden
           and coalesce(s.tier, 'normal') = 'normal'
         order by random() limit 1;
      end if;
      if v_pick is null then
        return jsonb_build_object('ok', false, 'reason', 'bad_item');
      end if;
    end if;
  end if;

  select * into v_sp from public.pet_species where pet_key = v_pick;
  if v_sp.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;
  v_tier := coalesce(v_sp.tier, 'normal');
  -- 以实际物种档位判定是否命中隐藏档（神话/天灾），只有命中才清零
  v_hit := (v_tier in ('mythic', 'disaster'));
  if v_hit then
    v_band := v_tier;
  else
    v_band := null;
  end if;
  v_is_mythic := (v_tier = 'mythic');

  if v_hit then
    v_count_after := 0;
    v_rate_after := least(1.0::numeric, greatest(0.0::numeric, v_base));
  else
    v_count_after := v_count_before + 1;
    v_rate_after := least(1.0::numeric, greatest(0.0::numeric, v_base + v_step * v_count_after));
  end if;
  v_total_after := v_total_before + 1;

  -- 先写台账（唯一约束兜底）；若并发冲突则返回已有记录，不重复更新记录器
  insert into public.pet_pity_draw_log(
    class, student_name, ref_type, ref_id, pet_key, tier, band, hit_tier, forced,
    count_before, count_after, rate_before, rate_after, total_before, total_after, source
  ) values (
    v_class, v_name, v_ref_type, p_ref_id, v_pick, v_tier, v_band,
    v_hit, (v_hit and v_forced),
    v_count_before, v_count_after, v_rate, v_rate_after, v_total_before, v_total_after, v_source
  )
  on conflict (ref_type, ref_id) do nothing
  returning id into v_log_id;

  if v_log_id is null then
    select * into v_exist from public.pet_pity_draw_log
     where ref_type = v_ref_type and ref_id = p_ref_id;
    return jsonb_build_object(
      'ok', true, 'already', true, 'draw_id', v_exist.id,
      'pet_key', v_exist.pet_key, 'tier', v_exist.tier, 'band', v_exist.band,
      'hit', v_exist.hit_tier, 'forced', v_exist.forced,
      'count_before', v_exist.count_before, 'count_after', v_exist.count_after,
      'rate_before', v_exist.rate_before, 'rate_after', v_exist.rate_after,
      'total_before', v_exist.total_before, 'total_after', v_exist.total_after
    );
  end if;

  update public.pet_blind_pity
     set total_draws    = v_total_after,
         miss_streak    = v_count_after,
         mythic_rate    = v_rate_after,
         last_result    = v_pick,
         last_is_mythic = v_is_mythic,
         last_forced    = (v_hit and v_forced),
         updated_at     = now()
   where class = v_class and student_name = v_name;

  return jsonb_build_object(
    'ok', true, 'already', false, 'draw_id', v_log_id,
    'pet_key', v_pick, 'name', v_sp.name, 'tier', v_tier, 'band', v_band,
    'hit', v_hit, 'forced', (v_hit and v_forced),
    'count_before', v_count_before, 'count_after', v_count_after,
    'rate_before', v_rate, 'rate_after', v_rate_after,
    'total_before', v_total_before, 'total_after', v_total_after,
    'source', v_source
  );
end;
$$;

revoke execute on function public.pet_pity_draw(text, text, text, uuid, text, boolean) from public, anon, authenticated;


-- E5. pet_shop_catalog（170 版）：每个商品多返回 limited / sale_state / sale_start / sale_end / limit_per_student / bought
CREATE OR REPLACE FUNCTION public.pet_shop_catalog(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_energy int  := 0;
  v_gene   int  := 0;
  v_cloner int  := 0;
  v_items  jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_bag_ensure(v_class, v_name);

  select coalesce(energy, 0) into v_energy from public.student_wallet
   where class = v_class and student_name = v_name;

  select coalesce(qty, 0) into v_gene from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'gene';

  select coalesce(qty, 0) into v_cloner from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'dna_cloner';

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_key',   s.item_key,
           'item_type',  s.item_type,
           'name',       s.name,
           'price',      s.price_energy,
           'pay_price',  public.shop_price_of(v_class, s.price_energy),
           'group_name', s.group_name,
           'sort_order', s.sort_order,
           'note',       coalesce(s.note, ''),
           'held',       case when s.item_type = 'pet_tool' then coalesce((
                           select b.qty from public.pet_bag_item b
                            where b.class = v_class and b.student_name = v_name
                              and b.item_key = replace(s.item_key, 'tool:', '')), 0)
                         else 0 end,
           'owned',      case when s.item_type = 'pet_egg' and s.item_key <> 'egg:blind' then
                           exists (select 1 from public.pet_owned o
                                    where o.class = v_class and o.student_name = v_name
                                      and o.pet_key = replace(s.item_key, 'egg:', ''))
                         else false end,
           'in_bag',     case when s.item_type = 'pet_egg' and s.item_key <> 'egg:blind' then
                           exists (select 1 from public.pet_egg_item e
                                    where e.class = v_class and e.student_name = v_name
                                      and e.egg_key = s.item_key and e.status = 'waiting')
                         else false end,
           -- 213：限时限量（2027 元旦限定 · 金桂年糕）：只卖窗口内、每人限购；bought = 已购数量
           'limited',    (ls.item_key is not null),
           'sale_state', case when ls.item_key is null then 'on'
                               when now() <  ls.start_at then 'before'
                               when now() >= ls.end_at   then 'ended'
                               else 'on' end,
           'sale_start', ls.start_at,
           'sale_end',   ls.end_at,
           'limit_per_student', ls.per_student_limit,
           'bought',     case when ls.item_key is null then 0 else (
                           select count(*) from public.pet_limited_purchase p
                            where p.class = v_class and p.student_name = v_name
                              and p.item_key = s.item_key) end
         ) order by s.sort_order, s.item_key), '[]'::jsonb)
    into v_items
    from public.shop_item s
    left join public.pet_limited_sale ls
           on ls.item_key = s.item_key and ls.enabled
   where s.enabled
     and s.price_energy is not null
     and s.item_type in ('pet_food', 'pet_egg', 'pet_tool');

  return jsonb_build_object(
    'ok', true,
    'energy', coalesce(v_energy, 0),
    'gene',   coalesce(v_gene, 0),
    'cloner', coalesce(v_cloner, 0) > 0,
    'gene_cost', public.pet_gene_cost(),
    'items', v_items
  );
end;
$$;

grant execute on function public.pet_shop_catalog(text, text) to anon, authenticated;

-- E6. pet_buy_energy_item（205 版）：限时限量校验 + 购买登记；返回多一个 limited 字段
CREATE OR REPLACE FUNCTION public.pet_buy_energy_item(p_class text, p_student text, p_item_key text, p_qty integer DEFAULT 1)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_qty    int  := greatest(1, least(50, coalesce(p_qty, 1)));
  it       record;
  v_unit   int  := 0;
  v_cost   int  := 0;
  v_energy int  := 0;
  v_left   int  := 0;
  v_tool   text;
  v_held   int  := 0;
  v_eid    uuid;
  v_oid    uuid;
  -- 213：限时限量商品（pet_limited_sale / pet_limited_purchase）
  v_sale   public.pet_limited_sale%rowtype;
  v_bought int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_bag_ensure(v_class, v_name);

  perform 1 from public.student_wallet
   where class = v_class and student_name = v_name
   for update;

  select * into it from public.shop_item
   where item_key = btrim(p_item_key) and enabled and price_energy is not null;
  if it.item_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;

  -- 213：限时限量商品（2027 元旦限定 · 金桂年糕）
  --   · 开售前（北京时间 12-30 06:00 之前）→ not_started
  --   · 截止后（北京时间 01-05 17:00 起）  → ended
  --   · 该学生已购数量达到每人限量              → limit
  --   窗口用 timestamptz 比较，与数据库时区无关；每人已购数查登记表（回收/孵化都不清零）
  select * into v_sale from public.pet_limited_sale
   where item_key = it.item_key and enabled;
  if v_sale.item_key is not null then
    if now() < v_sale.start_at then
      return jsonb_build_object('ok', false, 'reason', 'not_started',
                                'start_at', v_sale.start_at, 'end_at', v_sale.end_at);
    end if;
    if now() >= v_sale.end_at then
      return jsonb_build_object('ok', false, 'reason', 'ended',
                                'start_at', v_sale.start_at, 'end_at', v_sale.end_at);
    end if;
    select count(*) into v_bought from public.pet_limited_purchase
     where class = v_class and student_name = v_name and item_key = it.item_key;
    if v_bought >= v_sale.per_student_limit then
      return jsonb_build_object('ok', false, 'reason', 'limit',
                                'limit', v_sale.per_student_limit, 'bought', v_bought);
    end if;
  end if;

  -- 宠物粮按份数买（1/10/50）；蛋一次一颗；道具按数量叠加
  if it.item_type = 'pet_egg' then
    v_qty := 1;
  end if;

  -- 指定蛋：已拥有 / 背包里已有 → 不卖（先判断，避免扣了能量拿不到蛋）
  if it.item_type = 'pet_egg' and it.item_key <> 'egg:blind' then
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

  if it.item_type = 'pet_tool' then
    v_tool := replace(it.item_key, 'tool:', '');
    if v_tool not in ('timebox', 'tweezers') then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;
  end if;

  v_unit := public.shop_price_of(v_class, it.price_energy);
  v_cost := v_unit * v_qty;

  select coalesce(energy, 0) into v_energy from public.student_wallet
   where class = v_class and student_name = v_name;

  if coalesce(v_energy, 0) < v_cost then
    return jsonb_build_object('ok', false, 'reason', 'not_enough',
                              'energy', coalesce(v_energy, 0),
                              'price', v_cost,
                              'short', v_cost - coalesce(v_energy, 0));
  end if;

  v_left := public.pet_energy_add(v_class, v_name, -v_cost, 'shop', it.item_key,
                                  it.name || ' ×' || v_qty);

  -- 发货：粮食
  if it.item_type = 'pet_food' then
    insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
    values (v_class, v_name, v_qty, 0, v_qty, 0, 0)
    on conflict (class, student_name) do update
      set balance      = public.pet_food.balance + v_qty,
          total_bought = public.pet_food.total_bought + v_qty,
          updated_at   = now();

  -- 发货：星宠蛋（进背包，不当场开）
  elsif it.item_type = 'pet_egg' then
    -- 205：记录实付能量（原为 0 → 回收时 floor(cost/2)=0 且前端不显示回收按钮）
    insert into public.pet_egg_item(class, student_name, egg_key, is_blind, hatch_at, cost)
    values (v_class, v_name, it.item_key, it.item_key = 'egg:blind',
            case when it.item_key = 'egg:blind' then now() + interval '6 hours' else null end,
            v_cost)
    returning id into v_eid;

  -- 发货：孵化道具
  elsif it.item_type = 'pet_tool' then
    insert into public.pet_bag_item(class, student_name, item_key, qty)
    values (v_class, v_name, v_tool, v_qty)
    on conflict (class, student_name, item_key) do update
      set qty        = public.pet_bag_item.qty + v_qty,
          updated_at = now()
    returning qty into v_held;

  else
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;

  begin
    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            v_qty, v_unit, 0, 'active', 'none', 'purchase', 'energy:' || gen_random_uuid()::text)
    returning id into v_oid;
  exception when undefined_column or undefined_table then
    v_oid := null;
  end;

  -- 213：限时限量商品登记一次购买（唯一键 class+student+item_key，超买由上面的计数检查与唯一键双重兜底）
  if v_sale.item_key is not null then
    insert into public.pet_limited_purchase(class, student_name, item_key, pet_key, egg_id, order_id, price_paid)
    values (v_class, v_name, it.item_key,
            case when it.item_key like 'egg:%' then replace(it.item_key, 'egg:', '') else null end,
            v_eid, v_oid, v_cost)
    on conflict (class, student_name, item_key) do nothing;
  end if;

  return jsonb_build_object(
    'ok', true,
    'order_id', v_oid,
    'item_key', it.item_key,
    'item_type', it.item_type,
    'name', it.name,
    'qty', v_qty,
    'price', v_cost,
    'energy', v_left,
    'egg_id', v_eid,
    'tool', v_tool,
    'held', v_held,
    'limited', (v_sale.item_key is not null),
    'is_blind', it.item_key = 'egg:blind',
    'hatch_at', case when it.item_key = 'egg:blind' then now() + interval '6 hours' else null end
  );
end;
$function$;

grant execute on function public.pet_buy_energy_item(text, text, text, integer) to anon, authenticated;

-- F. 自检 ----------------------------------------------------------------------
do $$
declare
  v_sp   public.pet_species%rowtype;
  v_it   public.shop_item%rowtype;
  v_sale public.pet_limited_sale%rowtype;
  v_src  text;
begin
  -- 1) 物种
  select * into v_sp from public.pet_species where pet_key = 'niangao';
  if not found then
    raise exception '213 自检失败：pet_species 无 niangao 行';
  end if;
  if v_sp.name <> '金桂年糕' or coalesce(v_sp.tier, '') <> 'mythic' or v_sp.is_hidden or not v_sp.enabled
     or not coalesce(v_sp.exclusive, false) then
    raise exception '213 自检失败：金桂年糕档位异常 name=% tier=% is_hidden=% enabled=% exclusive=%',
      v_sp.name, v_sp.tier, v_sp.is_hidden, v_sp.enabled, v_sp.exclusive;
  end if;
  if v_sp.baby_img <> 'assets/pets/niangao.webp' or v_sp.adult_img <> 'assets/pets/niangao.webp'
     or v_sp.skin_img <> 'assets/pets/niangao.webp' or v_sp.stages is not null then
    raise exception '213 自检失败：金桂年糕主图 / 单形态字段异常';
  end if;

  -- 2) 商品
  select * into v_it from public.shop_item where item_key = 'egg:niangao';
  if not found or v_it.item_type <> 'pet_egg' or v_it.price <> 20 or v_it.price_energy <> 20
     or not v_it.enabled then
    raise exception '213 自检失败：egg:niangao 未正确上架（price/price_energy 应为 20）';
  end if;

  -- 3) 限时配置
  select * into v_sale from public.pet_limited_sale where item_key = 'egg:niangao';
  if not found then
    raise exception '213 自检失败：pet_limited_sale 无 egg:niangao 行';
  end if;
  if v_sale.start_at <> timestamptz '2026-12-30 06:00:00+08'
     or v_sale.end_at <> timestamptz '2027-01-05 17:00:00+08'
     or v_sale.per_student_limit <> 1 or not v_sale.enabled then
    raise exception '213 自检失败：限时窗口 / 限购数异常 start=% end=% limit=%',
      v_sale.start_at, v_sale.end_at, v_sale.per_student_limit;
  end if;

  -- 4) 函数源码关键标记
  v_src := pg_get_functiondef('public.pet_shop_catalog(text,text)'::regprocedure);
  if position('pet_limited_sale' in v_src) = 0 or position('sale_state' in v_src) = 0
     or position('pet_limited_purchase' in v_src) = 0 then
    raise exception '213 自检失败：pet_shop_catalog 缺少限时限量字段';
  end if;
  v_src := pg_get_functiondef('public.pet_buy_energy_item(text,text,text,integer)'::regprocedure);
  if position('pet_limited_sale' in v_src) = 0 or position('not_started' in v_src) = 0
     or position('pet_limited_purchase' in v_src) = 0 or position('v_sale.item_key' in v_src) = 0 then
    raise exception '213 自检失败：pet_buy_energy_item 缺少限时限量校验 / 登记';
  end if;
  v_src := pg_get_functiondef('public.pet_pity_draw(text,text,text,uuid,text,boolean)'::regprocedure);
  if position('s.is_hidden and coalesce(s.tier' in v_src) = 0 then
    raise exception '213 自检失败：pet_pity_draw 隐藏池未限定 is_hidden';
  end if;
  v_src := pg_get_functiondef('public.pet_gene_clone(text,text,text)'::regprocedure);
  if position('''exclusive''' in v_src) = 0 then
    raise exception '213 自检失败：pet_gene_clone 缺少限定宠拦截';
  end if;
  v_src := pg_get_functiondef('public.pet_recycle(text,text,text[],uuid[])'::regprocedure);
  if position('''exclusive''' in v_src) = 0 or position('s.exclusive' in v_src) = 0 then
    raise exception '213 自检失败：pet_recycle 缺少限定宠 / 限定蛋拦截';
  end if;
  v_src := pg_get_functiondef('public.pet_adopt(text,text,text)'::regprocedure);
  if position('exclusive_not_selectable' in v_src) = 0 then
    raise exception '213 自检失败：pet_adopt 缺少限定宠拦截';
  end if;
end $$;

-- ============================================================
-- G. 验证（取消注释后执行；只读）
-- ============================================================
-- ① 物种 + 商品 + 限时配置
-- select pet_key, name, tier, is_hidden, enabled, exclusive, sort_order from public.pet_species where pet_key = 'niangao';
-- select item_key, name, price, price_energy, enabled, sort_order from public.shop_item where item_key = 'egg:niangao';
-- select * from public.pet_limited_sale;
-- ② 商店目录（替换成实际班级 / 学生）：应多出 egg:niangao，带 limited=true / sale_state / limit_per_student=1 / bought
-- select jsonb_pretty(public.pet_shop_catalog('六年级一班', '测试学生'));
-- ③ 开售前直调购买应返回 not_started（不扣能量）；开售后（北京时间 12-30 06:00 之后）第一次成功、第二次 limit
-- select public.pet_buy_energy_item('六年级一班', '测试学生', 'egg:niangao', 1);
-- select public.pet_buy_energy_item('六年级一班', '测试学生', 'egg:niangao', 1);
-- ④ 学生端：宠物乐园 → 商店 → 星宠蛋：出现带「2027 元旦限定」金边卡片（金桂年糕星宠蛋 + 元旦铭牌）；
--    开售前按钮为「12月30日 06:00 开售」不可点；开售后可兑换；兑换后背包出现蛋，用孵蛋器打开得「金桂年糕」，
--    乐园 / 图鉴 / 背包 / 侧栏显示 2027 元旦铭牌；神话 / 天灾宠显示各自的艺术铭牌。
