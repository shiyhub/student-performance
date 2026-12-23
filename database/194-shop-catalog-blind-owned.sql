-- ============================================================================
-- 194 · 平台商店目录：盲盒蛋不再误判「已拥有」（P2）
-- ----------------------------------------------------------------------------
-- get_shop_catalog 的 owned 对 egg:blind 会拿 pet_key='blind' 去 pet_owned 查，
-- 并拿等待中的盲盒蛋当「已拥有」。盲盒可重复购买，应只由 in_bag 表达持有状态：
--   · egg:blind 的 owned 恒为 false；
--   · 新增 in_bag 字段（背包里是否有同款等待中的蛋），其余字段与 160 版一致。
-- 幂等：create or replace，可重复执行。
-- ============================================================================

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
                      when s.item_type = 'pet_egg' and s.item_key = 'egg:blind' then false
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
           'in_bag', case when s.item_type = 'pet_egg' then exists (
                            select 1 from public.pet_egg_item e
                             where e.class = v_class and e.student_name = v_name
                               and e.egg_key = s.item_key and e.status = 'waiting')
                        else false end,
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

grant execute on function public.get_shop_catalog(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
