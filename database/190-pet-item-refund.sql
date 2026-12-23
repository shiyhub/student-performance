-- ============================================================================
-- 190 · 宠物蛋 / 孵化道具 / 植物种子订单回退（P1-1）
-- ----------------------------------------------------------------------------
-- 问题：161 把 pet_egg / pet_tool / plant_seed 统一拦到 use_pet_refund，
--       但 refund_pet_food_order 只处理 pet_food，这三类订单无任何回退入口。
-- 本脚本：
--   1. 新表 pet_item_refund（幂等留痕 + 幂等键）；
--   2. 新函数 refund_pet_item_order：仅教师（shop_admin_guard）可调，校验并收回
--      一颗未孵化的等待中蛋 / 一件道具 / 一颗种子，退回星光值，写流水与审计；
--   3. 重建 shop_refund_impact：这三类订单返回 refundable 与可收回对象说明。
-- 说明：订单表未记录 egg_id / 道具行，按「同商品、同实付价、最近一条未使用记录」
--       匹配；已被孵化/消耗的订单返回 already_used / no_item。
-- 幂等：可重复执行。
-- ============================================================================

do $$
begin
  if to_regclass('public.pet_egg_item') is null or to_regclass('public.pet_bag_item') is null
     or to_regclass('public.pet_seed_item') is null or to_regclass('public.shop_refund_audit') is null then
    raise exception '缺少宠物订单回退依赖表，请先确认 158 / 160 / 161 已执行';
  end if;
end $$;

create table if not exists public.pet_item_refund (
  order_id       uuid primary key references public.shop_order(id),
  class          text not null,
  student_name   text not null,
  item_type      text not null,
  item_key       text not null,
  qty            int  not null default 1,
  stars_refunded int  not null default 0,
  idem_key       text unique,
  operator       text,
  reason         text,
  result         jsonb not null default '{}'::jsonb,
  created_at     timestamptz not null default now()
);
alter table public.pet_item_refund enable row level security;
revoke all on public.pet_item_refund from anon;
grant select on public.pet_item_refund to authenticated;

create or replace function public.refund_pet_item_order(
  p_order_id uuid,
  p_operator text default null,
  p_reason   text default null,
  p_idem_key text default null
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_guard   jsonb := public.shop_admin_guard();
  o         record;
  v_op      text;
  v_reason  text := btrim(coalesce(p_reason, ''));
  v_idem    text := nullif(btrim(coalesce(p_idem_key, '')), '');
  v_done    record;
  v_wal_b   int := 0;
  v_wal_a   int := 0;
  v_spent_b int := 0;
  v_spent_a int := 0;
  v_ledger  uuid;
  v_res     jsonb;
  v_action  text := '';
  v_egg_id  uuid;
  v_egg     record;
  v_tool    text;
  v_seed    text;
  v_qty     int := 0;
begin
  if coalesce((v_guard->>'ok')::boolean, false) is not true then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  v_op := nullif(btrim(coalesce(p_operator, '')), '');
  if v_op is null then
    begin
      v_op := nullif(btrim(coalesce(current_setting('request.jwt.claims', true), '')::jsonb ->> 'email'), '');
    exception when others then
      v_op := null;
    end;
  end if;
  v_op := coalesce(v_op, '教师');

  if v_reason = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_reason');
  end if;

  if v_idem is not null then
    select * into v_done from public.pet_item_refund where idem_key = v_idem;
    if v_done.order_id is not null then
      if v_done.order_id <> p_order_id then
        return jsonb_build_object('ok', false, 'reason', 'idem_conflict');
      end if;
      return v_done.result || jsonb_build_object('idempotent', true, 'replayed', true);
    end if;
  end if;

  select * into o from public.shop_order where id = p_order_id for update;
  if o.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_order');
  end if;
  if o.item_type not in ('pet_egg', 'pet_tool', 'plant_seed') then
    return jsonb_build_object('ok', false, 'reason', 'not_pet_item');
  end if;
  if o.status = 'refunded' then
    return jsonb_build_object('ok', false, 'reason', 'already_refunded');
  end if;
  if o.status <> 'active' then
    return jsonb_build_object('ok', false, 'reason', 'order_not_active');
  end if;

  perform public.pet_lock(btrim(o.class), o.student_name);

  if o.item_type = 'pet_egg' then
    select * into v_egg from public.pet_egg_item e
     where e.class = btrim(o.class) and e.student_name = o.student_name
       and e.egg_key = o.item_key and e.status = 'waiting' and e.cost = o.unit_price
     order by e.created_at desc limit 1
     for update;
    if v_egg.id is null then
      if exists (select 1 from public.pet_egg_item e
                  where e.class = btrim(o.class) and e.student_name = o.student_name
                    and e.egg_key = o.item_key and e.status = 'used') then
        return jsonb_build_object('ok', false, 'reason', 'already_used');
      end if;
      return jsonb_build_object('ok', false, 'reason', 'no_item');
    end if;
    delete from public.pet_egg_item where id = v_egg.id;
    v_action := 'remove_egg';
    v_qty := 1;
  elsif o.item_type = 'pet_tool' then
    v_tool := replace(o.item_key, 'tool:', '');
    select coalesce(qty, 0) into v_qty from public.pet_bag_item
     where class = btrim(o.class) and student_name = o.student_name and item_key = v_tool
     for update;
    if coalesce(v_qty, 0) < 1 then
      return jsonb_build_object('ok', false, 'reason', 'no_item');
    end if;
    update public.pet_bag_item
       set qty = qty - 1, updated_at = now()
     where class = btrim(o.class) and student_name = o.student_name and item_key = v_tool;
    v_action := 'remove_tool';
    v_qty := 1;
  else
    v_seed := replace(o.item_key, 'seed:', '');
    select coalesce(qty, 0) into v_qty from public.pet_seed_item
     where class = btrim(o.class) and student_name = o.student_name and seed_key = v_seed
     for update;
    if coalesce(v_qty, 0) < 1 then
      return jsonb_build_object('ok', false, 'reason', 'no_item');
    end if;
    update public.pet_seed_item
       set qty = qty - 1, updated_at = now()
     where class = btrim(o.class) and student_name = o.student_name and seed_key = v_seed;
    v_action := 'remove_seed';
    v_qty := 1;
  end if;

  select coalesce(balance, 0), coalesce(total_spent, 0) into v_wal_b, v_spent_b
    from public.student_wallet
   where btrim(class) = btrim(o.class) and student_name = o.student_name
   for update;
  if v_wal_b is null then
    insert into public.student_wallet(class, student_name, balance, total_earned, total_spent, energy)
    values (btrim(o.class), o.student_name, 0, 0, 0, 0)
    on conflict (class, student_name) do nothing;
    v_wal_b := 0; v_spent_b := 0;
  end if;

  update public.student_wallet
     set balance     = balance + o.star_spent,
         total_spent = greatest(0, total_spent - o.star_spent),
         updated_at  = now()
   where btrim(class) = btrim(o.class) and student_name = o.student_name
  returning balance, total_spent into v_wal_a, v_spent_a;

  if o.star_spent > 0 then
    insert into public.star_ledger(class, student_name, amount, balance_after, reason, source, ref_table, ref_id)
    values (btrim(o.class), o.student_name, o.star_spent, coalesce(v_wal_a, 0),
            '回退：' || coalesce(nullif(o.item_name, ''), o.item_key) || '（' || v_reason || '）',
            'refund', 'shop_order', o.id)
    returning id into v_ledger;
  end if;

  update public.shop_order
     set status        = 'refunded',
         refund_status = 'refunded',
         refunded_at   = now(),
         refunded_by   = v_op,
         refund_reason = v_reason
   where id = o.id;

  insert into public.shop_refund_audit(
    order_id, action, class, student_name, item_key, item_name, item_type, qty,
    stars_refunded, balance_before, balance_after, status_before, status_after,
    equip_action, inventory_action, coupon_action, ledger_id, operator, reason, detail)
  values (
    o.id, 'refund', btrim(o.class), o.student_name, o.item_key, o.item_name, o.item_type, o.qty,
    o.star_spent, v_wal_b, coalesce(v_wal_a, 0), o.status, 'refunded',
    '', '', '', v_ledger, v_op, v_reason,
    jsonb_build_object('kind', 'pet_item', 'pet_item_action', v_action,
                       'item_type', o.item_type, 'item_key', o.item_key));

  v_res := jsonb_build_object(
    'ok', true,
    'order_id', o.id,
    'class', btrim(o.class),
    'student_name', o.student_name,
    'item_name', o.item_name,
    'item_type', o.item_type,
    'qty', o.qty,
    'stars_refunded', o.star_spent,
    'balance_before', v_wal_b,
    'balance_after', coalesce(v_wal_a, 0),
    'total_spent_before', v_spent_b,
    'total_spent_after', coalesce(v_spent_a, 0),
    'pet_item_action', v_action,
    'operator', v_op,
    'reason', v_reason,
    'refunded_at', now(),
    'verified', true,
    'idempotent', false,
    'replayed', false);

  insert into public.pet_item_refund(
    order_id, class, student_name, item_type, item_key, qty, stars_refunded,
    idem_key, operator, reason, result)
  values (
    o.id, btrim(o.class), o.student_name, o.item_type, o.item_key, o.qty, o.star_spent,
    v_idem, v_op, v_reason, v_res);

  return v_res;
end;
$$;

revoke execute on function public.refund_pet_item_order(uuid, text, text, text) from public, anon;
grant  execute on function public.refund_pet_item_order(uuid, text, text, text) to authenticated;

create or replace function public.shop_refund_impact(p_order_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  o        record;
  v_bal    int := 0;
  v_earned int := 0;
  v_spent  int := 0;
  v_av     text;
  v_fr     text;
  v_ct     text;
  v_coupon_id     uuid;
  v_coupon_status text := '';
  v_equip  text := '';
  v_equip_to text := '';
  v_block  text := '';
  v_inv    boolean := false;
  v_pet_action text := '';
  v_pet_held   int := 0;
  v_egg_id     uuid;
  v_tool       text;
  v_seed       text;
begin
  if (public.shop_admin_guard()->>'ok')::boolean is not true then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into o from public.shop_order where id = p_order_id;
  if o.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_order');
  end if;

  select coalesce(balance, 0), coalesce(total_earned, 0), coalesce(total_spent, 0)
    into v_bal, v_earned, v_spent
    from public.student_wallet
   where btrim(class) = btrim(o.class) and student_name = o.student_name;

  v_bal   := coalesce(v_bal, 0);
  v_earned := coalesce(v_earned, 0);
  v_spent := coalesce(v_spent, 0);

  select avatar, coalesce(frame, 'none'), coalesce(card_theme, '')
    into v_av, v_fr, v_ct
    from public.student_info
   where btrim(class) = btrim(o.class) and student_name = o.student_name
   limit 1;

  v_inv := exists (
    select 1 from public.student_inventory iv
     where btrim(iv.class) = btrim(o.class) and iv.student_name = o.student_name
       and iv.item_type = o.item_type and iv.item_key = o.item_key);

  if o.coupon_id is not null then
    select c.id, c.status into v_coupon_id, v_coupon_status
      from public.student_coupon c where c.id = o.coupon_id;
  elsif o.item_type = 'daily' then
    select c.id, c.status into v_coupon_id, v_coupon_status
      from public.student_coupon c
     where btrim(c.class) = btrim(o.class) and c.student_name = o.student_name
       and c.item_key = o.item_key and c.status = 'unused'
     order by c.issued_at desc limit 1;
  end if;

  if o.item_type = 'avatar' and coalesce(v_av, '') = o.item_key then
    v_equip := 'avatar'; v_equip_to := '回落到按姓名自动分配的头像';
  elsif o.item_type = 'frame' and coalesce(v_fr, 'none') = o.item_key then
    v_equip := 'frame'; v_equip_to := '取下头像框';
  elsif o.item_type = 'theme' and coalesce(v_ct, '') = o.item_key then
    v_equip := 'theme'; v_equip_to := '清空卡片主题';
  end if;

  if o.status = 'refunded' then
    v_block := 'already_refunded';
  elsif o.status <> 'active' then
    v_block := 'order_not_active';
  elsif o.item_type = 'daily' and v_coupon_id is not null and coalesce(v_coupon_status, '') = 'used' then
    v_block := 'coupon_used';
  elsif o.item_type = 'pet_food' then
    v_block := 'use_pet_refund';   -- 粮食订单走 161 的专用回退（会收回粮食与成长值）
  elsif o.item_type = 'pet_egg' then
    select e.id into v_egg_id from public.pet_egg_item e
     where e.class = btrim(o.class) and e.student_name = o.student_name
       and e.egg_key = o.item_key and e.status = 'waiting' and e.cost = o.unit_price
     order by e.created_at desc limit 1;
    if v_egg_id is not null then
      v_pet_action := 'remove_egg';
    elsif exists (select 1 from public.pet_egg_item e
                   where e.class = btrim(o.class) and e.student_name = o.student_name
                     and e.egg_key = o.item_key and e.status = 'used') then
      v_block := 'already_used';
    else
      v_block := 'no_item';
    end if;
  elsif o.item_type = 'pet_tool' then
    v_tool := replace(o.item_key, 'tool:', '');
    select coalesce(qty, 0) into v_pet_held from public.pet_bag_item
     where class = btrim(o.class) and student_name = o.student_name and item_key = v_tool;
    if v_pet_held >= 1 then v_pet_action := 'remove_tool'; else v_block := 'no_item'; end if;
  elsif o.item_type = 'plant_seed' then
    v_seed := replace(o.item_key, 'seed:', '');
    select coalesce(qty, 0) into v_pet_held from public.pet_seed_item
     where class = btrim(o.class) and student_name = o.student_name and seed_key = v_seed;
    if v_pet_held >= 1 then v_pet_action := 'remove_seed'; else v_block := 'no_item'; end if;
  end if;

  return jsonb_build_object(
    'ok', true,
    'order', jsonb_build_object(
      'id', o.id, 'class', o.class, 'student_name', o.student_name,
      'item_key', o.item_key, 'item_type', o.item_type, 'item_name', o.item_name,
      'qty', o.qty, 'unit_price', o.unit_price, 'star_spent', o.star_spent,
      'status', o.status, 'refund_status', o.refund_status,
      'source', o.source, 'created_at', o.created_at,
      'refunded_at', o.refunded_at, 'refunded_by', o.refunded_by,
      'refund_reason', o.refund_reason),
    'refundable', (v_block = ''),
    'block_reason', v_block,
    'stars', o.star_spent,
    'balance_before', v_bal,
    'balance_after', v_bal + o.star_spent,
    'total_earned', v_earned,
    'total_spent_before', v_spent,
    'total_spent_after', greatest(0, v_spent - o.star_spent),
    'in_inventory', v_inv,
    'inventory_action', case when v_inv then 'removed' else '' end,
    'equip_action', case when v_equip = '' then '' else 'unequip_' || v_equip end,
    'equip_field', v_equip,
    'equip_current', case when v_equip = 'avatar' then coalesce(v_av, '')
                          when v_equip = 'frame'  then coalesce(v_fr, '')
                          when v_equip = 'theme'  then coalesce(v_ct, '')
                          else '' end,
    'equip_reset_to', v_equip_to,
    'coupon_status', coalesce(v_coupon_status, ''),
    'coupon_action', case when o.item_type = 'daily' and v_coupon_id is not null
                           and coalesce(v_coupon_status, '') = 'unused' then 'removed' else '' end,
    'ledger_action', case when o.star_spent > 0 then 'add' else '' end,
    'pet_item_action', v_pet_action,
    'pet_item_held', v_pet_held
  );
end;
$$;

notify pgrst, 'reload schema';
