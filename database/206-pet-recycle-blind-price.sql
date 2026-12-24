-- ============================================================================
-- 206 · 盲盒蛋孵出的宠物回收收益调低为 10 能量 + 10 粮食
-- ----------------------------------------------------------------------------
-- 口径（2026-12-25）：pet_owned.source = 'egg_blind'（盲盒蛋孵出）的宠物，
--   基因重置回收一律返 10 能量 + 10 粮食（不分 tier；盲盒蛋 15 能量，回收不再返满）。
--   其他来源（指定蛋 egg_pick / 克隆 / 其他 pick）保持原价：
--     普通 15 + 15；神话与天灾 25 + 25。
--   蛋回收（未孵化）规则不变：按实付 cost 一半退能量。
-- 改动：
--   1) pet_recycle：计价读 pet_owned.source，按上面口径返能量/粮食；
--   2) pet_get_bag：pets[] 增加 source / recycle_energy / recycle_food，
--      前端重置列表直接显示服务端口径，不再自行按 tier 猜价；
--   3) 前端 js/pet.js：resetSum / 列表 / 合计改用 p.recycle_energy / p.recycle_food（旧字段兜底）。
-- 幂等：create or replace，可重复执行。
-- 依赖：205（pet_recycle 两席位计时器版）、187（pet_get_bag）、158（pet_owned.source）。
-- ============================================================================

do $$
begin
  if to_regprocedure('public.pet_recycle(text,text,text[],uuid[])') is null then
    raise exception '线上没有 public.pet_recycle(text,text,text[],uuid[])，请先执行 205';
  end if;
  if to_regprocedure('public.pet_get_bag(text,text)') is null then
    raise exception '线上没有 public.pet_get_bag(text,text)';
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- 1) pet_recycle：盲盒孵出宠物回收 10+10
-- ---------------------------------------------------------------------------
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

  -- 宠物：按来源与 tier 计价，删记录、写能量
  foreach v_key in array v_pets loop
    v_i := v_i + 1;
    select coalesce(s.tier, 'normal'), s.name, coalesce(o.source, 'pick') into v_tier, v_nm, v_origin
      from public.pet_owned o
      join public.pet_species s on s.pet_key = o.pet_key
     where o.class = v_class and o.student_name = v_name and o.pet_key = v_key;

    -- 206 折价返还（能量 + 粮食同额）：
    --   · 盲盒蛋孵出的宠物（source='egg_blind'）：一律 10 + 10（盲盒蛋 15 能量，回收不再返还满能量）
    --   · 其他来源（指定蛋 / 克隆 / 其他）：普通 15 + 15；神话与天灾 25 + 25
    if v_origin = 'egg_blind' then
      v_gain := 10;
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

-- ---------------------------------------------------------------------------
-- 2) pet_get_bag：pets[] 补 source / recycle_energy / recycle_food
-- ---------------------------------------------------------------------------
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
           'outfit',   o.outfit,
           'slot',     o.slot,
           'placed',   o.placed,
           'tier',     s.tier,
           'source',   o.source,
           -- 206 基因重置回收价（与 pet_recycle 同一口径）：盲盒孵出 10+10；其他普通 15+15、神话/天灾 25+25
           'recycle_energy', case when coalesce(o.source, '') = 'egg_blind' then 10
                                  when coalesce(s.tier, 'normal') in ('mythic', 'disaster') then 25
                                  else 15 end,
           'recycle_food',   case when coalesce(o.source, '') = 'egg_blind' then 10
                                  when coalesce(s.tier, 'normal') in ('mythic', 'disaster') then 25
                                  else 15 end,
           'is_hidden', s.is_hidden,
           'baby_img', s.baby_img,
           'adult_img', s.adult_img,
           'skin_img', s.skin_img,
           'skin2_img', s.skin2_img,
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
           'name',      case when e.is_blind then '盲盒宠物蛋'
                             else coalesce(s.name, '') || '宠物蛋' end,
           'img',       case when e.is_blind then ''
                             else coalesce(s.baby_img, '') end,
           'hatch_at',  e.hatch_at,
           'ready',     (e.hatch_at is null or e.hatch_at <= now()),
           'remain_sec', case when e.hatch_at is null then 0
                              else greatest(0, ceil(extract(epoch from (e.hatch_at - now())))::int) end,
           'speedup_sec', e.speedup_sec,
           'created_at', e.created_at,
           -- 168 基因解码仪：解析结果（reveal_key 存物种 key；隐藏款只给问号）
           'revealed',    (e.reveal_key is not null and btrim(e.reveal_key) <> ''),
           'rare',        (e.reveal_key is not null
                           and rs.pet_key is not null
                           and (coalesce(rs.is_hidden, false) or coalesce(rs.tier, 'normal') <> 'normal')),
           'reveal_name', case when e.reveal_key is not null
                                and rs.pet_key is not null
                                and not coalesce(rs.is_hidden, false)
                                and coalesce(rs.tier, 'normal') = 'normal'
                               then coalesce(rs.name, '') else '' end,
           'reveal_img',  case when e.reveal_key is not null
                                and rs.pet_key is not null
                                and not coalesce(rs.is_hidden, false)
                                and coalesce(rs.tier, 'normal') = 'normal'
                               then coalesce(rs.baby_img, '') else '' end,
           -- 176 回收：退回孵化费一半
           'recycle_gain', greatest(0, floor(coalesce(e.cost, 0) / 2.0)::int)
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

  -- 基因重置编码器的两个席位：与 pet_recycle 的 slots 返回口径保持一致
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
    'pets',  v_pets,
    'eggs',  v_eggs,
    'items', v_items,
    'reset_slots', v_slots,
    'server_now', now()
  );
end;
$$;

grant execute on function public.pet_get_bag(text, text) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- 3) 自检
-- ---------------------------------------------------------------------------
do $$
declare
  v_src text;
  v_bag text;
begin
  v_src := pg_get_functiondef('public.pet_recycle(text,text,text[],uuid[])'::regprocedure);
  if position('egg_blind' in v_src) = 0 or position('v_gain := 10' in v_src) = 0 then
    raise exception '206 自检失败：pet_recycle 缺少盲盒来源 10+10 计价';
  end if;
  v_bag := pg_get_functiondef('public.pet_get_bag(text,text)'::regprocedure);
  if position('recycle_energy' in v_bag) = 0 or position('recycle_food' in v_bag) = 0 then
    raise exception '206 自检失败：pet_get_bag 未返回 recycle_energy / recycle_food';
  end if;
end $$;
