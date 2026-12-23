-- ============================================================================
-- 193 · 喂食整十结算 / 加速时长据实累计 / 回收每日上限（P1-5 P1-6 P1-9）
-- ----------------------------------------------------------------------------
-- P1-5 pet_feed：一次喂食固定 10 份，本级只差 5 份时原来只扣 5 份（非整十流水）。
--      改为按「到满级还差多少」计算，本级吃满后余量顺延到下一级；只有冲满级
--      的最后一喂可能出现余数，并返回 partial_feed 标记。
-- P1-6 pet_bag_speedup：speedup_sec 原来固定 +10800，蛋剩余不足 3 小时时虚高；
--      改为累计实际减少的秒数。
-- P1-9 pet_recycle：新增每日宠物回收上限 2 只（reason='daily_limit'），
--      降低「买蛋→孵化→回收」的套利空间；蛋回收与冷却规则不变。
-- 幂等：create or replace，可重复执行。
-- ============================================================================

do $$
begin
  if to_regprocedure('public.pet_recycle(text,text,text[],uuid[])') is null then
    raise exception '线上没有 pet_recycle(text,text,text[],uuid[])，请先确认 176 已执行';
  end if;
end $$;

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
  v_need_all int := 0;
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

  -- 到满级为止还差多少粮：一次喂食固定 10 份，本级吃满后余量顺延到下一级，
  -- 不再出现「本级只差 5 份就只扣 5 份」的非整十流水（只有最后一级收尾时才会出现余数）
  select coalesce(sum(case when level = v_own.level then need_food - v_own.food_fed else need_food end), 0)
    into v_need_all
    from public.pet_level_rule
   where tier = v_tier and level between v_own.level and 4;

  select balance into v_bal from public.pet_food
   where class = v_class and student_name = v_name
   for update;

  v_times := greatest(1, coalesce(p_amount, 1));
  v_use   := least(c_feed_cost * v_times, greatest(0, v_need_all));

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
   where form <= 4 and coalesce(tier, 'normal') = coalesce(v_tier, 'normal')
     and unlock_level > v_lv0 and unlock_level <= v_lv;

  return jsonb_build_object(
    'ok', true,
    'pet_key',      v_key,
    'tier',         v_tier,
    'level_before', v_lv0,
    'level',        v_lv,
    'food_used',    v_use,
    'feed_times',   (v_use + c_feed_cost - 1) / c_feed_cost,
    'partial_feed', (v_use % c_feed_cost) <> 0,
    'food_left',    v_bal,
    'form',         v_form0,
    'unlocked_form', v_unlock,
    'max_level',    v_lv >= 5
  );
end;
$$;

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
         -- 只累计实际减少的秒数：蛋剩余不足 3 小时时不会虚报「已加速 3 小时」
         speedup_sec = speedup_sec + greatest(0, floor(extract(epoch from (v_egg.hatch_at - v_new)))::int)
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

CREATE OR REPLACE FUNCTION public.pet_recycle(p_class text, p_student text, p_pets text[] DEFAULT '{}'::text[], p_eggs uuid[] DEFAULT '{}'::uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  c_daily_pets constant int := 2;   -- 每天最多回收 2 只宠物（防止买蛋→孵化→回收套利）
  v_today_pets int := 0;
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
     and ref_kind = 'pet' and at >= date_trunc('day', now());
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
$function$
