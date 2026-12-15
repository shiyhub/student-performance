-- ============================================================
-- 176-pet-recycle-change.sql
-- 基因重置回收改价：回收改为「折价返还」，不再能靠买盲盒蛋→孵化→回收刷能量
-- ------------------------------------------------------------
-- 旧规则（会套利）：
--   · 盲盒蛋 20 能量（高等级折后 18~19），普通伙伴回收 +25、神话/天灾 +40；
--     开普通也净赚 5，一天两席位最多 6 轮 → 能量越刷越多。
-- 新规则（与 165~170 里的 pet_recycle 原实现相比只改宠物返利，其余一律不动）：
--   · 普通伙伴：回收得 15 星宠能量 + 15 份粮食
--   · 神话 / 天灾（含盲盒隐藏款）：回收得 25 星宠能量 + 25 份粮食
--   · 盲盒开重复折算 15 粮食、蛋回收退半价、两席位各 8 小时冷却、孵化 6 小时：全部不变
--   · 粮食进 pet_food.balance 与 total_gained（保持 balance = gained + bought - fed - revoked），
--     并写一条 pet_food_ledger(source='recycle', ref='pet:<key>')
--   · 返回体新增 food_gained / food_balance，前端据此刷新顶栏粮食并提示「x 星宠能量 + x 粮食」
-- 说明：本文件函数体复制自线上实际运行的 pet_recycle（2026-12-15 从 SQL Editor 导出），
--       仅改了上面几处；p_pets / p_eggs 的参数类型、默认值、权限均与原来一致。
-- 可重复执行。执行位置：Supabase Dashboard → SQL Editor（整段 Run，单事务）。
-- ============================================================

-- 0. 前置检查
do $$
begin
  if to_regprocedure('public.pet_recycle(text,text,text[],uuid[])') is null then
    raise exception '线上没有 public.pet_recycle(text,text,text[],uuid[])，请确认项目后再执行';
  end if;
  if to_regclass('public.pet_food') is null or to_regclass('public.pet_food_ledger') is null
     or to_regclass('public.pet_owned') is null or to_regclass('public.pet_species') is null
     or to_regclass('public.pet_reset_slot') is null or to_regclass('public.student_wallet') is null then
    raise exception '缺少宠物相关表，请先确认 158 与 165~170 已执行';
  end if;
end $$;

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


-- ============================================================
-- 1. 执行后自查（另行运行，只读）
-- ============================================================
-- ① 函数里新价目与粮食字段在位（应分别返回含 15/25 与 food_gained 的定义）
-- select pg_get_functiondef('public.pet_recycle(text,text,text[],uuid[])'::regprocedure)
--        like '%then 25 else 15 end%'                        as has_new_price,
--        pg_get_functiondef('public.pet_recycle(text,text,text[],uuid[])'
--          ::regprocedure) like '%food_gained%'              as has_food_out;
-- ② 粮食恒等式（必须 0 行）
-- select * from public.pet_food
--  where balance <> total_gained + total_bought - total_fed - total_revoked;
-- ③ 回收粮食流水（跑过一次回收后看）
-- select class, student_name, amount, balance_after, source, ref, note, created_at
--   from public.pet_food_ledger where source = 'recycle' order by created_at desc limit 20;
-- ④ 学生端验收：
--   背包 → 基因重置编码器 → 勾一只普通伙伴，底部应显示「可得 15 星宠能量 + 15 粮食」，
--   确认后提示「换回 15 星宠能量 + 15 粮食」，顶栏能量 +15、粮食 +15。
