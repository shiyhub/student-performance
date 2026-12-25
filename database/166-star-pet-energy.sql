-- ============================================================================
-- 166 · 星宠能量 / 星宠基因码 / 基因解码克隆器 / 图鉴
-- ----------------------------------------------------------------------------
-- 1) 新货币「星宠能量」：student_wallet.energy + pet_energy_ledger 流水
--    星光值 → 星宠能量 1:1 单向兑换，不可逆
-- 2) 星宠商店改用星宠能量结算：shop_item.price_energy（null = 该商品不支持能量）
--    · 不改公共 get_shop_catalog / buy_shop_item，另开 pet_shop_catalog / pet_buy_energy_item
-- 3) 星宠基因码：30 能量兑 1 枚，不限次数、无冷却
-- 4) 基因解码克隆器：每人永久 1 个（pet_bag_item.dna_cloner，不消耗）
-- 5) 克隆：1 枚基因码 → 1 颗指定星宠蛋（已激活物种不可再克隆）
-- 6) 图鉴：按 tier 分普通/神话/天灾；激活数 1/3/5/7/10/15/20 → 1/2/3/4/5/7/10 能量，一次性领
--
-- 前置：158（宠物模块）/ 163 / 164 / 165 已执行
-- 说明：本补丁不触碰 v272 的三栏位、表情、弹窗层级
-- ============================================================================

-- ------------------------------------------------------------
-- 0. 前置守卫：缺 158 的表就别往下跑
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.pet_species') is null
     or to_regclass('public.pet_bag_item') is null
     or to_regclass('public.shop_item') is null
     or to_regclass('public.student_wallet') is null then
    raise exception '166 需要先执行 158 宠物模块 / 109 星光值';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 星宠能量：钱包列 + 流水
-- ------------------------------------------------------------
alter table public.student_wallet add column if not exists energy int not null default 0;

do $$
begin
  if not exists (select 1 from pg_constraint
                   where conrelid = 'public.student_wallet'::regclass
                     and conname = 'student_wallet_energy_check') then
    alter table public.student_wallet
      add constraint student_wallet_energy_check check (energy >= 0);
  end if;
end $$;

create table if not exists public.pet_energy_ledger (
  id            uuid primary key default gen_random_uuid(),
  class         text not null,
  student_name  text not null,
  amount        int  not null,                 -- 正 = 获得，负 = 消耗
  balance_after int  not null default 0,
  source        text not null default 'exchange', -- exchange 兑换 / shop 商店 / gene 基因码 / codex 图鉴 / clone 克隆
  ref           text,
  note          text,
  created_at    timestamptz not null default now()
);

create index if not exists idx_pet_energy_ledger_stu
  on public.pet_energy_ledger(class, student_name, created_at desc);

-- ------------------------------------------------------------
-- 2. 商店能量价：宠物类商品按现有星光价 1:1 平移
--    （粮 5 / 盲盒蛋 20 / 指定蛋 40 / 道具 5；后续调价只改这一列）
-- ------------------------------------------------------------
alter table public.shop_item add column if not exists price_energy int;

update public.shop_item
   set price_energy = price
 where price_energy is null
   and item_type in ('pet_food', 'pet_egg', 'pet_tool');

alter table public.shop_item drop constraint if exists shop_item_price_energy_check;
alter table public.shop_item
  add constraint shop_item_price_energy_check check (price_energy is null or price_energy >= 0);

comment on column public.shop_item.price_energy is
  '星宠商店单价（星宠能量）；null = 该商品不接受能量结算';

-- 商品名跟着改口：宠物蛋 → 星宠蛋（158 种子里是「盲盒宠物蛋」「XX宠物蛋」）
update public.shop_item
   set name = replace(name, '宠物蛋', '星宠蛋')
 where item_type = 'pet_egg'
   and name like '%宠物蛋%';

-- ------------------------------------------------------------
-- 3. 背包道具：新增 dna_cloner（永久）/ gene（基因码，可累加）
-- ------------------------------------------------------------
alter table public.pet_bag_item drop constraint if exists pet_bag_item_item_key_check;
alter table public.pet_bag_item
  add constraint pet_bag_item_item_key_check
  check (item_key in ('incubator', 'timebox', 'tweezers', 'dna_cloner', 'gene'));

-- ------------------------------------------------------------
-- 4. 图鉴领奖记录（一次性，主键防重复）
-- ------------------------------------------------------------
create table if not exists public.pet_codex_claim (
  class        text not null,
  student_name text not null,
  milestone    int  not null check (milestone > 0),
  reward       int  not null default 0,
  claimed_at   timestamptz not null default now(),
  primary key (class, student_name, milestone)
);

-- ------------------------------------------------------------
-- 5. 内部工具：能量增减 + 流水（唯一入口，调用方自己保证 amount 合法）
-- ------------------------------------------------------------
create or replace function public.pet_energy_add(
  p_class text, p_student text, p_amount int,
  p_source text default 'exchange', p_ref text default null, p_note text default null
) returns int
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_bal   int := 0;
begin
  if v_class = '' or v_name = '' or coalesce(p_amount, 0) = 0 then
    select coalesce(energy, 0) into v_bal from public.student_wallet
     where class = v_class and student_name = v_name;
    return coalesce(v_bal, 0);
  end if;

  insert into public.student_wallet(class, student_name, energy)
  values (v_class, v_name, greatest(0, p_amount))
  on conflict (class, student_name) do update
    set energy     = public.student_wallet.energy + p_amount,
        updated_at = now()
  returning energy into v_bal;

  insert into public.pet_energy_ledger(class, student_name, amount, balance_after, source, ref, note)
  values (v_class, v_name, p_amount, v_bal, coalesce(p_source, 'exchange'), p_ref, p_note);

  return v_bal;
end;
$$;

revoke execute on function public.pet_energy_add(text, text, int, text, text, text) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 6. 背包保证：孵蛋器 + 基因解码克隆器（永久，均不消耗）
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

  insert into public.pet_bag_item(class, student_name, item_key, qty)
  values (v_class, v_name, 'dna_cloner', 1)
  on conflict (class, student_name, item_key) do nothing;
end;
$$;

-- 存量学生补发克隆器
insert into public.pet_bag_item(class, student_name, item_key, qty)
select i.class, i.student_name, 'dna_cloner', 1
  from public.student_info i
on conflict (class, student_name, item_key) do nothing;

-- ------------------------------------------------------------
-- 7. 兑换：星光值 → 星宠能量（1:1 单向）
-- ------------------------------------------------------------
create or replace function public.pet_energy_exchange(
  p_class text, p_student text, p_amount int
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_n     int  := coalesce(p_amount, 0);
  v_sp    jsonb;
  v_bal   int := 0;
  v_energy int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if v_n <= 0 then
    return jsonb_build_object('ok', false, 'reason', 'bad_amount');
  end if;
  if v_n > 10000 then
    return jsonb_build_object('ok', false, 'reason', 'bad_amount');
  end if;

  -- 串行化，避免并发兑换把余额扣成负数
  perform 1 from public.student_wallet
   where class = v_class and student_name = v_name
   for update;

  v_sp := public.star_spend(v_class, v_name, v_n, '兑换星宠能量', 'exchange');
  if not coalesce((v_sp->>'ok')::boolean, false) then
    return jsonb_build_object(
      'ok', false,
      'reason', 'not_enough_star',
      'balance', coalesce((v_sp->>'balance')::int, 0),
      'need', v_n
    );
  end if;

  v_energy := public.pet_energy_add(v_class, v_name, v_n, 'exchange', null, '星光值 1:1 兑换');
  v_bal    := coalesce((v_sp->>'balance')::int, 0);

  return jsonb_build_object(
    'ok', true,
    'amount', v_n,
    'star', v_bal,
    'energy', v_energy
  );
end;
$$;

-- ------------------------------------------------------------
-- 8. 兑换星宠基因码：30 能量 / 枚，不限次数、无冷却
-- ------------------------------------------------------------
create or replace function public.pet_gene_redeem(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_cost   int  := 30;
  v_energy int  := 0;
  v_gene   int  := 0;
  v_left   int  := 0;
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

  select coalesce(energy, 0) into v_energy from public.student_wallet
   where class = v_class and student_name = v_name;

  if coalesce(v_energy, 0) < v_cost then
    return jsonb_build_object('ok', false, 'reason', 'not_enough',
                              'energy', coalesce(v_energy, 0),
                              'need', v_cost,
                              'short', v_cost - coalesce(v_energy, 0));
  end if;

  v_left := public.pet_energy_add(v_class, v_name, -v_cost, 'gene', null, '兑换星宠基因码');

  insert into public.pet_bag_item(class, student_name, item_key, qty)
  values (v_class, v_name, 'gene', 1)
  on conflict (class, student_name, item_key) do update
    set qty        = public.pet_bag_item.qty + 1,
        updated_at = now()
  returning qty into v_gene;

  return jsonb_build_object(
    'ok', true,
    'energy', v_left,
    'gene', v_gene,
    'cost', v_cost
  );
end;
$$;

-- ------------------------------------------------------------
-- 9. 星宠商店目录（能量价；只含宠物类商品）
-- ------------------------------------------------------------
create or replace function public.pet_shop_catalog(p_class text, p_student text)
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
                         else false end
         ) order by s.sort_order, s.item_key), '[]'::jsonb)
    into v_items
    from public.shop_item s
   where s.enabled
     and s.price_energy is not null
     and s.item_type in ('pet_food', 'pet_egg', 'pet_tool');

  return jsonb_build_object(
    'ok', true,
    'energy', coalesce(v_energy, 0),
    'gene',   coalesce(v_gene, 0),
    'cloner', coalesce(v_cloner, 0) > 0,
    'gene_cost', 30,
    'items', v_items
  );
end;
$$;

-- ------------------------------------------------------------
-- 10. 用星宠能量购买（粮 / 蛋 / 孵化道具）
--     · 指定蛋已拥有 / 背包已有同款 → 不卖
--     · 先校验后扣费，避免白扣能量
-- ------------------------------------------------------------
create or replace function public.pet_buy_energy_item(
  p_class text, p_student text, p_item_key text, p_qty int default 1
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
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
    insert into public.pet_egg_item(class, student_name, egg_key, is_blind, hatch_at, cost)
    values (v_class, v_name, it.item_key, it.item_key = 'egg:blind',
            case when it.item_key = 'egg:blind' then now() + interval '6 hours' else null end,
            0)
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
    'is_blind', it.item_key = 'egg:blind',
    'hatch_at', case when it.item_key = 'egg:blind' then now() + interval '6 hours' else null end
  );
end;
$$;

-- ------------------------------------------------------------
-- 11. 克隆：1 枚基因码 → 1 颗指定星宠蛋
--     · 已激活物种不可再克隆（图鉴里显示「已激活」）
--     · 背包里已有同款蛋 → 不重复生成
-- ------------------------------------------------------------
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

-- ------------------------------------------------------------
-- 12. 图鉴：按 tier 分组 + 里程碑状态
--     里程碑：1/3/5/7/10/15/20 → 1/2/3/4/5/7/10 能量（合计激活数，一次性）
-- ------------------------------------------------------------
create or replace function public.pet_get_codex(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_owned  int  := 0;
  v_total  int  := 0;
  v_species jsonb;
  v_claims jsonb;
  v_energy int  := 0;
  v_gene   int  := 0;
begin
  if v_class = '' or v_name = '' or not exists (
       select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_bag_ensure(v_class, v_name);

  select coalesce(energy, 0) into v_energy from public.student_wallet
   where class = v_class and student_name = v_name;
  select coalesce(qty, 0) into v_gene from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'gene';

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',   s.pet_key,
           'name',      s.name,
           'trait',     s.trait,
           'tier',      s.tier,
           'is_hidden', s.is_hidden,
           'baby_img',  s.baby_img,
           'adult_img', s.adult_img,
           'skin_img',  s.skin_img,
           'stages',    s.stages,
           'color',     s.color,
           'color_alt', s.color_alt,
           'sort_order', s.sort_order,
           'owned',     (o.pet_key is not null),
           'level',     coalesce(o.level, 0),
           'form',      coalesce(o.form, 0)
         ) order by s.tier, s.sort_order, s.pet_key), '[]'::jsonb)
    into v_species
    from public.pet_species s
    left join public.pet_owned o
           on o.pet_key = s.pet_key and o.class = v_class and o.student_name = v_name
   where s.enabled;

  select count(*)::int into v_total
    from public.pet_species where enabled;

  select count(*)::int into v_owned
    from public.pet_owned o
    join public.pet_species s on s.pet_key = o.pet_key
   where o.class = v_class and o.student_name = v_name and s.enabled;

  select coalesce(jsonb_agg(jsonb_build_object(
           'milestone', m.m,
           'reward',    m.r,
           'claimed',   (c.milestone is not null),
           'can_claim', (v_owned >= m.m and c.milestone is null)
         ) order by m.m), '[]'::jsonb)
    into v_claims
    from (values (1, 1), (3, 2), (5, 3), (7, 4), (10, 5), (15, 7), (20, 10)) as m(m, r)
    left join public.pet_codex_claim c
           on c.class = v_class and c.student_name = v_name and c.milestone = m.m;

  return jsonb_build_object(
    'ok', true,
    'owned',  coalesce(v_owned, 0),
    'total',  coalesce(v_total, 0),
    'energy', coalesce(v_energy, 0),
    'gene',   coalesce(v_gene, 0),
    'species', coalesce(v_species, '[]'::jsonb),
    'claims',  coalesce(v_claims, '[]'::jsonb)
  );
end;
$$;

-- ------------------------------------------------------------
-- 13. 图鉴里程碑领奖（一次性）
-- ------------------------------------------------------------
create or replace function public.pet_codex_claim(p_class text, p_student text, p_milestone int)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_name   text := btrim(coalesce(p_student, ''));
  v_m      int  := coalesce(p_milestone, 0);
  v_reward int  := 0;
  v_owned  int  := 0;
  v_energy int  := 0;
  v_ok     boolean := false;
begin
  if v_class = '' or v_name = '' or not exists (
       select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select r into v_reward
    from (values (1, 1), (3, 2), (5, 3), (7, 4), (10, 5), (15, 7), (20, 10)) as m(m, r)
   where m.m = v_m;
  if v_reward is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_milestone');
  end if;

  perform 1 from public.student_wallet
   where class = v_class and student_name = v_name
   for update;

  select count(*)::int into v_owned
    from public.pet_owned o
    join public.pet_species s on s.pet_key = o.pet_key
   where o.class = v_class and o.student_name = v_name and s.enabled;

  if coalesce(v_owned, 0) < v_m then
    return jsonb_build_object('ok', false, 'reason', 'not_reached',
                              'owned', coalesce(v_owned, 0), 'need', v_m);
  end if;

  insert into public.pet_codex_claim(class, student_name, milestone, reward)
  values (v_class, v_name, v_m, v_reward)
  on conflict (class, student_name, milestone) do nothing
  returning true into v_ok;

  if not coalesce(v_ok, false) then
    return jsonb_build_object('ok', false, 'reason', 'claimed', 'milestone', v_m);
  end if;

  v_energy := public.pet_energy_add(v_class, v_name, v_reward, 'codex',
                                    'codex:' || v_m, '图鉴 ' || v_m || ' 只');

  return jsonb_build_object(
    'ok', true,
    'milestone', v_m,
    'reward', v_reward,
    'energy', v_energy
  );
end;
$$;

-- ------------------------------------------------------------
-- 14. 主页：补 energy / gene / cloner / 已领里程碑
--     （其余返回结构保持 165 的样子）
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
  v_energy int := 0;
  v_gene  int := 0;
  v_cloner int := 0;
  v_claims jsonb;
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

  perform public.pet_bag_ensure(v_class, v_name);

  select * into v_state from public.pet_state
   where class = v_class and student_name = v_name;

  select * into v_food from public.pet_food
   where class = v_class and student_name = v_name;

  select coalesce(balance, 0), coalesce(energy, 0)
    into v_bal, v_energy
    from public.student_wallet
   where class = v_class and student_name = v_name;

  select coalesce(qty, 0) into v_gene from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'gene';

  select coalesce(qty, 0) into v_cloner from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'dna_cloner';

  select coalesce(jsonb_agg(milestone order by milestone), '[]'::jsonb)
    into v_claims
    from public.pet_codex_claim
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
    'energy',   v_energy,
    'gene',     v_gene,
    'cloner',   v_cloner > 0,
    'gene_cost', 30,
    'codex_claims', v_claims,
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
           'stages',   s.stages,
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
    'park_max', 3,
    'forms', coalesce((select jsonb_agg(jsonb_build_object(
           'form', f.form, 'unlock_level', f.unlock_level, 'stage', f.stage, 'label', f.label)
         order by f.form) from public.pet_form_rule f
        where coalesce(f.tier, 'normal') in ('normal', 'mythic')), '[]'::jsonb),
    'forms_disaster', coalesce((select jsonb_agg(jsonb_build_object(
           'form', f.form, 'unlock_level', f.unlock_level, 'stage', f.stage, 'label', f.label)
         order by f.form) from public.pet_form_rule f
        where f.tier = 'disaster'), '[]'::jsonb)
  );
end;
$$;

-- ------------------------------------------------------------
-- 15. 背包：蛋名改「星宠蛋」，道具名由前端映射
--     （结构保持 164 的样子，只改文案）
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
           'stages',   s.stages,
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
           'name',      case when e.is_blind then '盲盒星宠蛋'
                             else coalesce(s.name, '') || '星宠蛋' end,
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
-- 16. 权限
-- ------------------------------------------------------------
grant execute on function public.pet_energy_exchange(text, text, int)          to anon, authenticated;
grant execute on function public.pet_gene_redeem(text, text)                   to anon, authenticated;
grant execute on function public.pet_shop_catalog(text, text)                 to anon, authenticated;
grant execute on function public.pet_buy_energy_item(text, text, text, int)    to anon, authenticated;
grant execute on function public.pet_gene_clone(text, text, text)              to anon, authenticated;
grant execute on function public.pet_get_codex(text, text)                     to anon, authenticated;
grant execute on function public.pet_codex_claim(text, text, int)              to anon, authenticated;

revoke execute on function public.pet_energy_add(text, text, int, text, text, text)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- 17. 自检（跑完人工核对这几行）
-- ------------------------------------------------------------
--   select column_name, data_type, column_default
--     from information_schema.columns
--    where table_name = 'student_wallet' and column_name = 'energy';        -- 1 行
--   select item_type, count(*), min(price_energy), max(price_energy)
--     from public.shop_item where item_type like 'pet_%' group by item_type; -- 三项都有值
--   select count(*) from public.pet_bag_item where item_key = 'dna_cloner';
--     -- 应 = 学生数
--   select count(*) from public.pet_bag_item b
--     where b.item_key = 'gene';                                            -- 初始 0 行即可
