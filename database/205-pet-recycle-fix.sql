-- ============================================================================
-- 205 · 修复「宠物不可回收」（基因重置回收两处服务端 bug）
-- ----------------------------------------------------------------------------
-- 现象 A：白天（北京时间 00:00~08:00）回收宠物被拒：reason='daily_limit'，
--        提示「今天已经回收过 2 只伙伴了」——其实那 2 只是昨天下午回收的。
--        根因：193 的每日上限用 date_trunc('day', now())（UTC 零点切日），
--        而 using at >= UTC 零点；北京时间 00:00~08:00 时 UTC 仍是前一天，
--        前一天 08:00 之后的记录全部算进「今天」。改为 Asia/Shanghai 自然日。
-- 现象 B：从商店买的蛋（盲盒 / 指定）回收价 0：前端不显示「回收」按钮，
--        绕过前端直接调 pet_recycle 返回 bad_egg。
--        根因：线上 pet_buy_energy_item 插 pet_egg_item 时把 cost 硬编码成 0
--        （158 原版写的是实付 v_pay）；而 193 回收按 cost>=2 校验、
--        退款 floor(cost/2)。修复：写实付 v_cost；并回填历史 waiting 蛋。
-- 历史蛋回填：
--   1) 优先按 shop_order（同班同人、同 item_key、下单时间与蛋创建时间相差 <2s）
--      取当时实付 unit_price；
--   2) 找不到订单的盲盒蛋（订单表异常/缺失）退回按当前折后价 shop_price_of 回填；
--   3) 克隆蛋（cost=0 且无订单）保持 0 —— 设计上克隆蛋不退款。
-- 前端：runRecycle 补 bad_egg / bad_pet 文案。
-- 幂等：create or replace + 条件 update，可重复执行。
-- 依赖：176/193（pet_recycle）、202（pet_egg_item.preset_* 不动）、shop_item/shop_order。
-- ============================================================================

do $$
begin
  if to_regprocedure('public.pet_recycle(text,text,text[],uuid[])') is null then
    raise exception '线上没有 public.pet_recycle(text,text,text[],uuid[])，请先确认 193 已执行';
  end if;
  if to_regprocedure('public.pet_buy_energy_item(text,text,text,integer)') is null then
    raise exception '线上没有 public.pet_buy_energy_item(text,text,text,integer)';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1) pet_recycle：每日宠物回收上限改为按北京时间自然日
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pet_recycle(p_class text, p_student text, p_pets text[] DEFAULT '{}'::text[], p_eggs uuid[] DEFAULT '{}'::uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c_daily_pets constant int := 2;   -- 每天最多回收 2 只宠物（防止买蛋→孵化→回收套利）
  v_today_pets int := 0;
  -- 205：每日上限按北京时间（UTC+8）自然日切；原来 date_trunc('day', now()) 按 UTC，
  -- 本地 00:00~08:00 期间会把前一天的回收算进「今天」→ 误报 daily_limit（学生体感：宠物不可回收）
  v_day_start timestamptz := (date_trunc('day', now() at time zone 'Asia/Shanghai') at time zone 'Asia/Shanghai');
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

  -- 每日宠物回收上限：两席位 8 小时冷却仍可一天回收多轮，这里再按自然日封顶
  select count(*) into v_today_pets
    from public.pet_reset_slot
   where class = v_class and student_name = v_name
     and ref_kind = 'pet' and at >= v_day_start;
  if v_today_pets + coalesce(cardinality(v_pets), 0) > c_daily_pets then
    return jsonb_build_object('ok', false, 'reason', 'daily_limit',
                              'limit', c_daily_pets, 'used', v_today_pets);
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

    -- 折价返还：普通 15 能量 + 15 粮食；神话与天灾 25 能量 + 25 粮食（低于盲盒蛋价，回收不再能刷能量）
    v_gain := case when v_tier in ('mythic', 'disaster') then 25 else 15 end;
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

-- ---------------------------------------------------------------------------
-- 2) pet_buy_energy_item：买蛋写入实付能量 cost（修复前为 0）
-- ---------------------------------------------------------------------------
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
$function$;

-- ---------------------------------------------------------------------------
-- 2) 历史待孵化蛋回填实付价（只动 waiting 且 cost<=0 的蛋）
-- ---------------------------------------------------------------------------
-- 2a) 从 shop_order 精确回填（含盲盒蛋与指定蛋；克隆蛋不会产生 shop_order，自动跳过）
update public.pet_egg_item e
   set cost = o.unit_price
  from public.shop_order o
 where o.class = e.class
   and o.student_name = e.student_name
   and o.item_key = e.egg_key
   and o.source = 'purchase'
   and coalesce(o.unit_price, 0) >= 2
   and e.status = 'waiting'
   and coalesce(e.cost, 0) <= 0
   and abs(extract(epoch from (o.created_at - e.created_at))) < 2;

-- 2b) 没匹配到订单的盲盒蛋（盲盒不可能来自克隆）：按当前折后价兜底
update public.pet_egg_item e
   set cost = public.shop_price_of(e.class, s.price_energy)
  from public.shop_item s
 where s.item_key = 'egg:blind'
   and s.price_energy is not null
   and e.is_blind
   and e.status = 'waiting'
   and coalesce(e.cost, 0) <= 0
   and public.shop_price_of(e.class, s.price_energy) >= 2;

-- ---------------------------------------------------------------------------
-- 3) 自检
-- ---------------------------------------------------------------------------
do $$
declare
  v_src text;
  v_buy text;
begin
  v_src := pg_get_functiondef('public.pet_recycle(text,text,text[],uuid[])'::regprocedure);
  if position('Asia/Shanghai' in v_src) = 0 then
    raise exception '205 自检失败：pet_recycle 未按 Asia/Shanghai 切日';
  end if;
  v_buy := pg_get_functiondef('public.pet_buy_energy_item(text,text,text,integer)'::regprocedure);
  if position('v_cost)' in v_buy) = 0 or position('returning id into v_eid' in v_buy) = 0 then
    raise exception '205 自检失败：pet_buy_energy_item 未把实付写入 pet_egg_item.cost';
  end if;
end $$;
