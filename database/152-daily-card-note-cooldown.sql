-- ============================================================
-- 152 · 免作业卡：加说明 + 14 天冷却（冷却期内不允许购买）
-- ------------------------------------------------------------
-- 规则：
--   · 一张卡免除「一日一门课」的作业，不含周末作业；
--   · 同一张卡两次购买之间强制 14 天冷却，冷却期内 buy_shop_item 直接拒绝；
--   · 冷却起算点 = 上次购买该卡的 issued_at（student_coupon），退款删卡则冷却随之解除。
--
-- 说明文案存在 shop_item.note，由 get_shop_catalog 一并下发给前端，
-- 以后改文案只改这一列，不用重新发版。
-- ============================================================

-- ------------------------------------------------------------
-- 1. 说明列 + 免作业卡文案
-- ------------------------------------------------------------
alter table public.shop_item add column if not exists note text;

update public.shop_item
   set note = '免一日一门课作业，不含周末；14 天冷却期内不可购买',
       updated_at = now()
 where item_key = 'no_homework';

-- ------------------------------------------------------------
-- 2. 购买：日常卡 14 天冷却拦截（在扣星光值之前）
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
  v_first boolean;
  v_held  int;
  v_cid   uuid;
  v_oid   uuid;
  v_last  timestamptz;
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

  v_pay := case when v_first and it.price > 0 then ceil(it.price / 2.0)::int else it.price end;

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
-- 3. 目录：下发说明文案与冷却剩余天数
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
           'pay_price', case when v_first and s.price > 0 then ceil(s.price / 2.0)::int else s.price end,
           'group_name', s.group_name,
           'sort_order', s.sort_order,
           'note', coalesce(s.note, ''),
           'held', case when s.item_type = 'daily' then (
                     select count(*) from public.student_coupon c
                      where c.class = v_class and c.student_name = v_name
                        and c.item_key = s.item_key and c.status = 'unused')::int
                   else 0 end,
           -- 日常卡：距上次购买满 14 天前，剩余冷却天数（0 = 现在就能买）
           'cooldown_left', case when s.item_type = 'daily' then coalesce((
                     select greatest(0, ceil(extract(epoch from (max(c.issued_at) + interval '14 days' - now())) / 86400.0))::int
                       from public.student_coupon c
                      where btrim(c.class) = v_class and btrim(c.student_name) = v_name
                        and c.item_key = s.item_key), 0)
                   else 0 end,
           'owned', case when s.item_type = 'daily' then false else
                      (s.item_key = v_av and s.item_type = 'avatar')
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
    'items', v_items
  );
end;
$$;

grant execute on function public.get_shop_catalog(text, text) to anon, authenticated;
