-- ============================================================================
-- 195 · 商店折扣封顶：班级等级 15 级之后商品不再继续打折
-- ----------------------------------------------------------------------------
-- 现状（158 起）：班级 7 级 = 原价；7 级之后每升 1 级再打一次九五折（折上折），
--   折扣率 = 0.95 ^ (班级等级 - 7)，没有上限 —— 等级越高越便宜，20 级就是 0.95^13 ≈ 5.1 折。
-- 本次：折扣按「有效等级 = least(班级等级, 15)」计算：
--   · 7 级及以下：原价（rate = 1）
--   · 8 ~ 15 级：每升 1 级 ×0.95（14 级 0.95^7 ≈ 7.0 折，15 级 0.95^8 ≈ 6.63 折）
--   · 15 级以上：折扣率停在 15 级的 0.95^8 ≈ 0.6634，不再继续下降
--   价格计算仍只走 shop_price_of → shop_discount_rate（get_shop_catalog / buy_shop_item
--   以及宠物蛋/道具/种子/头像/主题/日常卡都自动生效），不在别处再算一遍。
--
-- 改动：
--   1. 重定义 shop_discount_rate(text)：指数改为 greatest(0, least(15, 班级等级) - 7)
--   2. 重定义 get_shop_catalog(text, text)：返回体新增 discount_cap_level = 15（其余字段不变）
--      —— 前端据此在超过 15 级时标注「15 级起折扣封顶」
--   3. shop_class_level / shop_price_of 不动（auto 继承新折扣率）
--
-- 幂等：create or replace，可重复执行。
-- ============================================================================

-- 0. 前置检查
do $$
begin
  if to_regprocedure('public.shop_class_level(text)') is null
     or to_regprocedure('public.shop_discount_rate(text)') is null
     or to_regprocedure('public.shop_price_of(text,integer)') is null then
    raise exception '缺少商店折扣函数（shop_class_level / shop_discount_rate / shop_price_of），请先确认 158-pet-module.sql 已执行';
  end if;
  if to_regclass('public.class_progress') is null then
    raise exception '缺少 public.class_progress，请先执行 109-star-currency.sql';
  end if;
end $$;

-- 1. 折扣率：7 级原价，每级 95 折，15 级封顶
create or replace function public.shop_discount_rate(p_class text)
returns numeric
language sql
stable
security definer
set search_path to 'public'
as $$
  -- n = 有效等级 - 7；有效等级封顶 15 → n 最大 8（0.95^8 ≈ 0.6634，约 6.63 折）
  select power(0.95::numeric, greatest(0, least(15, public.shop_class_level(p_class)) - 7));
$$;

revoke execute on function public.shop_discount_rate(text) from public, anon, authenticated;

-- 2. 商店目录：返回体加 discount_cap_level（其余与 194 版一致）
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
    'discount_cap_level', 15,
    'items', v_items
  );
end;
$$;

grant execute on function public.get_shop_catalog(text, text) to anon, authenticated;


notify pgrst, 'reload schema';

-- ============================================================================
-- 3. 执行后自查（只读，可另行运行）
-- ============================================================================
-- ① 逐等级看折扣率（把 '六年级一班' 换成实际班级；改 class_progress.level 前后对比更直观）：
-- select c.class, c.level,
--        public.shop_discount_rate(c.class) as rate,
--        public.shop_price_of(c.class, 20)  as price_20,
--        public.shop_price_of(c.class, 40)  as price_40
--   from public.class_progress c order by c.level desc;
-- 期望：level <= 7 → rate = 1；8 → 0.95；14 → 0.6983；15/16/20 → 都是 0.6634...
--       price_20：7 级 20，8 级 19，15 级 13，16 级及以后仍为 13（不再下降）
-- ② 函数返回带 discount_cap_level：
-- select public.get_shop_catalog('六年级一班', '姓名') -> 'discount_cap_level' as cap,
--        public.get_shop_catalog('六年级一班', '姓名') -> 'discount_rate'  as rate;
-- ③ 学生端验收（刷新后）：
--   班级等级 > 15 时：商店顶部仍显示「班级 N 级 · 高于 10 星光值的商品打 6.63 折（15 级起折扣封顶）」，
--   价格与 15 级时一致，不再随等级继续下降。
