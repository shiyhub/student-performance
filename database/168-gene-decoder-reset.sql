-- ============================================================
-- 168. 星宠 · 基因解码仪 + 基因重置编码器
-- ------------------------------------------------------------
-- 一、基因解码仪 decoder（永久道具，每人 1 件）
--     在背包里「解析」一颗盲盒蛋的基因：
--       · 普通物种 → 直接给出物种名与形象（蛋卡显示缩略图）
--       · 神话 / 天灾 → 只标「稀有基因」，不给名字不给图（显示问号）
--     解析结果写进 pet_egg_item.reveal_key，之后一直可见；
--     孵化时以 reveal_key 为准（pet_open_egg 的 p_force 参数）。
--
-- 二、基因重置编码器 reset（永久道具，每人 1 件）
--     把已孵化的星宠反逆转、拆回星宠能量：普通 25、神话/天灾 40；
--     未孵化的蛋也可退回（按买入能量价的一半，克隆蛋 cost=0 退不了）。
--     每次最多 2 个单位；内置 8 小时冷却，按 2 个席位独立计算，
--     没被用到的席位不进入冷却。
--
-- 依赖：158 宠物模块 → 163 → 164 天灾 → 165 三栏位 → 166 星宠能量 → 167 双版本
-- 幂等：可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置守卫
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.pet_egg_item') is null
     or to_regclass('public.pet_bag_item') is null
     or to_regclass('public.pet_owned') is null
     or to_regclass('public.student_wallet') is null then
    raise exception '缺少宠物模块基础表，请先执行 158 / 164 / 166 号补丁';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'student_wallet'
                    and column_name = 'energy') then
    raise exception 'student_wallet.energy 不存在，请先执行 166-star-pet-energy.sql';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'pet_energy_add') then
    raise exception '缺少 pet_energy_add()，请先执行 166-star-pet-energy.sql';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 蛋表：解析结果
-- ------------------------------------------------------------
alter table public.pet_egg_item add column if not exists reveal_key   text;
alter table public.pet_egg_item add column if not exists revealed_at  timestamptz;

comment on column public.pet_egg_item.reveal_key  is '基因解码仪解析出的物种 key；null = 未解析';
comment on column public.pet_egg_item.revealed_at is '解析时间';

-- ------------------------------------------------------------
-- 2. 背包道具白名单：补 decoder / reset
-- ------------------------------------------------------------
alter table public.pet_bag_item drop constraint if exists pet_bag_item_item_key_check;
alter table public.pet_bag_item
  add constraint pet_bag_item_item_key_check
  check (item_key in ('incubator', 'timebox', 'tweezers', 'dna_cloner', 'gene', 'decoder', 'reset'));

-- ------------------------------------------------------------
-- 3. 每人永久 1 件：孵蛋器 / 克隆器 / 解码仪 / 重置编码器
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

  insert into public.pet_bag_item(class, student_name, item_key, qty)
  values (v_class, v_name, 'decoder', 1)
  on conflict (class, student_name, item_key) do nothing;

  insert into public.pet_bag_item(class, student_name, item_key, qty)
  values (v_class, v_name, 'reset', 1)
  on conflict (class, student_name, item_key) do nothing;
end;
$$;

-- 存量学生补发两件新道具（永久，不消耗）
insert into public.pet_bag_item(class, student_name, item_key, qty)
select i.class, i.student_name, 'decoder', 1
  from public.student_info i
on conflict (class, student_name, item_key) do nothing;

insert into public.pet_bag_item(class, student_name, item_key, qty)
select i.class, i.student_name, 'reset', 1
  from public.student_info i
on conflict (class, student_name, item_key) do nothing;

-- ------------------------------------------------------------
-- 4. 盲盒抽取：抽成独立函数，解码与开蛋共用同一套概率
--    24% 隐藏池（神话 12% / 灾厄 12%），普通池排除 tier = disaster
-- ------------------------------------------------------------
create or replace function public.pet_egg_roll(p_class text, p_student text)
returns text
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_pick  text;
  v_roll  double precision;
  v_band  text;
begin
  if v_class = '' or v_name = '' then
    return null;
  end if;

  v_roll := random();
  v_band := case when v_roll <  0.12 then 'mythic'
                 when v_roll <  0.24 then 'disaster'
                 else null end;

  if v_band is not null then
    select s.pet_key into v_pick
      from public.pet_species s
     where s.enabled and s.is_hidden
       and coalesce(s.tier, 'normal') = v_band
       and not exists (select 1 from public.pet_owned o
                        where o.class = v_class and o.student_name = v_name
                          and o.pet_key = s.pet_key)
     order by random() limit 1;

    -- 该档已集齐：让这一份机会落到另一档，不白费
    if v_pick is null then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.is_hidden
         and coalesce(s.tier, 'normal') = case when v_band = 'mythic' then 'disaster' else 'mythic' end
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
    end if;
  end if;

  -- 普通池：非隐藏、且排除天灾（净化版不隐藏，也不从天降）
  if v_pick is null then
    select s.pet_key into v_pick
      from public.pet_species s
     where s.enabled and not s.is_hidden
       and coalesce(s.tier, 'normal') <> 'disaster'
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
       and coalesce(s.tier, 'normal') <> 'disaster'
     order by random() limit 1;
  end if;

  return v_pick;
end;
$$;

-- ------------------------------------------------------------
-- 5. 开蛋：盲盒支持「按已解析结果落地」
--    旧 4 参版本 drop 掉，避免两个重载并存产生歧义
-- ------------------------------------------------------------
drop function if exists public.pet_open_egg(text, text, text, int);
drop function if exists public.pet_open_egg(text, text, text, int, text);

create or replace function public.pet_open_egg(
  p_class text, p_student text, p_egg_key text,
  p_cost int default 0, p_force text default null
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
  v_force text := nullif(btrim(coalesce(p_force, '')), '');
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
    -- 指定蛋：必须是可售的普通物种（净化版解除隐藏后即可指定）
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
    -- 已解析过的盲盒：按解析结果落地，不再重掷
    if v_force is not null then
      select * into v_sp from public.pet_species
       where pet_key = v_force and enabled;
      if v_sp.pet_key is not null then
        v_pick := v_sp.pet_key;
        v_hidden := coalesce(v_sp.is_hidden, false);
        if exists (select 1 from public.pet_owned
                    where class = v_class and student_name = v_name and pet_key = v_pick) then
          v_dup := true;
        end if;
      end if;
      -- 物种被停用：退回盲盒抽取，不白瞎一颗蛋
    end if;

    if v_pick is null then
      v_pick := public.pet_egg_roll(v_class, v_name);
      if v_pick is null then
        return jsonb_build_object('ok', false, 'reason', 'bad_item');
      end if;
      select * into v_sp from public.pet_species where pet_key = v_pick;
      v_hidden := coalesce(v_sp.is_hidden, false);
      if exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name and pet_key = v_pick) then
        v_dup := true;
      end if;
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
    'tier',      v_sp.tier,
    'duplicated', v_dup,
    'food_compensation', v_comp
  );
end;
$$;

grant execute on function public.pet_open_egg(text, text, text, int, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 6. 开蛋入口：把解析结果一起带进来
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

  -- 指定蛋：必须有星宠孵化器（永久道具，不消耗）
  if not v_egg.is_blind then
    select qty into v_inc from public.pet_bag_item
     where class = v_class and student_name = v_name and item_key = 'incubator';
    if coalesce(v_inc, 0) < 1 then
      return jsonb_build_object('ok', false, 'reason', 'no_incubator');
    end if;
  end if;

  v_res := public.pet_open_egg(v_class, v_name, v_egg.egg_key, v_egg.cost, v_egg.reveal_key);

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
-- 7. 基因解码仪：解析一颗盲盒蛋
--    返回 common = true 才带 name / img；稀有只给 rare = true
-- ------------------------------------------------------------
create or replace function public.pet_egg_decode(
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
  v_dec   int := 0;
  v_pick  text;
  v_sp    public.pet_species%rowtype;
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
  if not v_egg.is_blind then
    return jsonb_build_object('ok', false, 'reason', 'not_blind');
  end if;

  select qty into v_dec from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'decoder';
  if coalesce(v_dec, 0) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'no_decoder');
  end if;

  -- 已解析过：原样复述，不重掷、不额外消耗
  if v_egg.reveal_key is not null then
    select * into v_sp from public.pet_species where pet_key = v_egg.reveal_key;
    if v_sp.pet_key is not null then
      return jsonb_build_object(
        'ok', true, 'already', true, 'egg_id', v_egg.id,
        'tier', v_sp.tier, 'rare', coalesce(v_sp.is_hidden, false),
        'pet_key', case when coalesce(v_sp.is_hidden, false) then null else v_sp.pet_key end,
        'name',    case when coalesce(v_sp.is_hidden, false) then ''    else v_sp.name end,
        'img',     case when coalesce(v_sp.is_hidden, false) then ''    else coalesce(v_sp.baby_img, '') end,
        'revealed_at', v_egg.revealed_at);
    end if;
    -- 物种已停用：允许重新解析
  end if;

  v_pick := public.pet_egg_roll(v_class, v_name);
  if v_pick is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;

  select * into v_sp from public.pet_species where pet_key = v_pick;

  update public.pet_egg_item
     set reveal_key  = v_pick,
         revealed_at = now()
   where id = v_egg.id;

  return jsonb_build_object(
    'ok', true, 'already', false, 'egg_id', v_egg.id,
    'tier', v_sp.tier,
    'rare', coalesce(v_sp.is_hidden, false),
    'pet_key', case when coalesce(v_sp.is_hidden, false) then null else v_sp.pet_key end,
    'name',    case when coalesce(v_sp.is_hidden, false) then ''    else v_sp.name end,
    'img',     case when coalesce(v_sp.is_hidden, false) then ''    else coalesce(v_sp.baby_img, '') end,
    'revealed_at', now());
end;
$$;

grant execute on function public.pet_egg_decode(text, text, uuid) to anon, authenticated;

-- ------------------------------------------------------------
-- 8. 基因重置编码器：席位
--    2 个席位，各自 8 小时；只用 1 个单位时只占 1 个席位，
--    另一个席位不进入冷却（"未使用席位不进冷却"）。
-- ------------------------------------------------------------
create table if not exists public.pet_reset_slot (
  class        text not null,
  student_name text not null,
  slot         int  not null check (slot between 1 and 2),
  ready_at     timestamptz not null,
  ref_kind     text,
  ref_key      text,
  at           timestamptz not null default now(),
  primary key (class, student_name, slot)
);

create index if not exists idx_pet_reset_slot_stu
  on public.pet_reset_slot(class, student_name, ready_at desc);

alter table public.pet_reset_slot enable row level security;
drop policy if exists pet_reset_slot_read on public.pet_reset_slot;
create policy pet_reset_slot_read on public.pet_reset_slot
  for select to anon, authenticated using (true);

-- ------------------------------------------------------------
-- 9. 席位与价目（前端弹窗直接用这个）
-- ------------------------------------------------------------
create or replace function public.pet_reset_info(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_have  int := 0;
  v_slots jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_bag_ensure(v_class, v_name);

  select coalesce(qty, 0) into v_have from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'reset';

  select coalesce(jsonb_agg(jsonb_build_object(
           'slot',       s.slot,
           'busy',       (r.ready_at is not null and r.ready_at > now()),
           'remain_sec', case when r.ready_at is null or r.ready_at <= now() then 0
                              else ceil(extract(epoch from (r.ready_at - now())))::int end,
           'ready_at',   r.ready_at,
           'ref_key',    r.ref_key
         ) order by s.slot), '[]'::jsonb)
    into v_slots
    from (values (1), (2)) as s(slot)
    left join public.pet_reset_slot r
           on r.class = v_class and r.student_name = v_name and r.slot = s.slot;

  return jsonb_build_object(
    'ok', true,
    'have', coalesce(v_have, 0),
    'cool_sec', 28800,
    'cap', 2,
    'price', jsonb_build_object('normal', 25, 'mythic', 40, 'disaster', 40),
    'slots', v_slots
  );
end;
$$;

grant execute on function public.pet_reset_info(text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 10. 回收：宠物 25 / 40，蛋按买入价一半；合计不超过 2 个单位
-- ------------------------------------------------------------
create or replace function public.pet_recycle(
  p_class text, p_student text,
  p_pets text[] default '{}', p_eggs uuid[] default '{}'
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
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
  v_gain  int;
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

  -- 可回收的宠物必须真的拥有
  select count(*) into v_take
    from unnest(v_pets) k
   where exists (select 1 from public.pet_owned o
                  where o.class = v_class and o.student_name = v_name and o.pet_key = k);
  if v_take <> coalesce(cardinality(v_pets), 0) then
    return jsonb_build_object('ok', false, 'reason', 'bad_pet');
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

  -- 宠物：按 tier 计价，删记录、写能量
  foreach v_key in array v_pets loop
    v_i := v_i + 1;
    select coalesce(s.tier, 'normal'), s.name into v_tier, v_nm
      from public.pet_owned o
      join public.pet_species s on s.pet_key = o.pet_key
     where o.class = v_class and o.student_name = v_name and o.pet_key = v_key;

    v_gain := case when v_tier in ('mythic', 'disaster') then 40 else 25 end;

    delete from public.pet_owned
     where class = v_class and student_name = v_name and pet_key = v_key;

    perform public.pet_energy_add(v_class, v_name, v_gain, 'recycle', 'pet:' || v_key,
                                 coalesce(v_nm, v_key) || ' · 基因重置');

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

  return jsonb_build_object(
    'ok', true,
    'count', v_cnt,
    'gained', v_total,
    'energy', coalesce(v_free, 0),
    'pets', to_jsonb(v_done_pets),
    'eggs', to_jsonb(v_done_eggs),
    'slots', coalesce(v_rows, '[]'::jsonb));
end;
$$;

grant execute on function public.pet_recycle(text, text, text[], uuid[]) to anon, authenticated;

-- ------------------------------------------------------------
-- 11. 背包：蛋加上解析结果与回收价，宠物仍按原样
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
  v_slots jsonb;
  v_dec   int := 0;
  v_rst   int := 0;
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
           'cost',      e.cost,
           'revealed',  (e.reveal_key is not null),
           'rare',      case when e.reveal_key is null then null
                             else coalesce(rs.is_hidden, false) end,
           'reveal_key',  case when rs.is_hidden then null else e.reveal_key end,
           'reveal_name', case when rs.is_hidden then '' else coalesce(rs.name, '') end,
           'reveal_img',  case when rs.is_hidden then '' else coalesce(rs.baby_img, '') end,
           'recycle_gain', case when e.cost >= 2 then floor(e.cost / 2.0)::int else 0 end,
           'created_at', e.created_at
         ) order by e.created_at), '[]'::jsonb)
    into v_eggs
    from public.pet_egg_item e
    left join public.pet_species s
           on not e.is_blind and s.pet_key = replace(e.egg_key, 'egg:', '')
    left join public.pet_species rs
           on e.reveal_key is not null and rs.pet_key = e.reveal_key
   where e.class = v_class and e.student_name = v_name and e.status = 'waiting';

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_key', b.item_key,
           'qty',      b.qty
         ) order by b.item_key), '[]'::jsonb)
    into v_items
    from public.pet_bag_item b
   where b.class = v_class and b.student_name = v_name;

  select coalesce(qty, 0) into v_dec from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'decoder';
  select coalesce(qty, 0) into v_rst from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'reset';

  select coalesce(jsonb_agg(jsonb_build_object(
           'slot', s.slot,
           'busy', (r.ready_at is not null and r.ready_at > now()),
           'remain_sec', case when r.ready_at is null or r.ready_at <= now() then 0
                              else ceil(extract(epoch from (r.ready_at - now())))::int end
         ) order by s.slot), '[]'::jsonb)
    into v_slots
    from (values (1), (2)) as s(slot)
    left join public.pet_reset_slot r
           on r.class = v_class and r.student_name = v_name and r.slot = s.slot;

  return jsonb_build_object(
    'ok', true,
    'pets', v_pets,
    'eggs', v_eggs,
    'items', v_items,
    'decoder', coalesce(v_dec, 0),
    'reset',   coalesce(v_rst, 0),
    'reset_slots', v_slots,
    'reset_cool_sec', 28800,
    'energy', (select coalesce(energy, 0) from public.student_wallet
                where class = v_class and student_name = v_name),
    'gene',   coalesce((select qty from public.pet_bag_item
                         where class = v_class and student_name = v_name and item_key = 'gene'), 0));
end;
$$;

grant execute on function public.pet_get_bag(text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 自检（手工执行时逐条 open）
-- ------------------------------------------------------------
--  select item_key, qty from public.pet_bag_item
--   where class = '六年级一班' and student_name = '测试学生'
--     and item_key in ('decoder','reset');
--    -- 期望 decoder 1 / reset 1

--  select egg_key, reveal_key, revealed_at from public.pet_egg_item
--   where class = '六年级一班' and student_name = '测试学生' and status = 'waiting';
--    -- 解析过的盲盒蛋 reveal_key 有值

--  select * from public.pet_reset_slot
--   where class = '六年级一班' and student_name = '测试学生' order by slot;
--    -- 用过的席位 ready_at = now() + 8h，没用过的没有行

--  select * from public.pet_energy_ledger
--   where class = '六年级一班' and student_name = '测试学生' and source = 'recycle'
--   order by created_at desc limit 5;
