-- ============================================================
-- 170. 星宠基因码：30 → 40 星宠能量
-- ------------------------------------------------------------
-- 起因：基因码 + 基因解码克隆器（永久免费）= 一颗指定星宠蛋。
-- 若基因码只要 30 能量，比直接在商店买指定蛋（40）还便宜，
-- 那商店里的指定蛋就没人买了 —— 两件商品做的是同一件事，
-- 价格必须对齐。
--
-- 口径：基因码 40 能量 / 枚，与指定蛋同价；不限次数、无冷却不变。
-- 单一来源：pet_gene_cost() 返回价格，兑换与商店目录都读它，
--           以后调价只改这一个小函数。
--
-- 影响：pet_gene_redeem（校验与扣费）、pet_shop_catalog（gene_cost 字段 →
--       前端「兑基因码 40」按钮上的数字）。
-- 依赖：166（星宠能量）。可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置守卫
-- ------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.pet_gene_redeem(text,text)') is null
     or to_regprocedure('public.pet_shop_catalog(text,text)') is null then
    raise exception '缺 166 星宠能量补丁（pet_gene_redeem / pet_shop_catalog），请先执行';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 价格单一来源
-- ------------------------------------------------------------
create or replace function public.pet_gene_cost()
returns int
language sql
immutable
as $$ select 40 $$;

comment on function public.pet_gene_cost() is '星宠基因码单价（星宠能量），与指定星宠蛋同价';

grant execute on function public.pet_gene_cost() to anon, authenticated;

-- ------------------------------------------------------------
-- 2. 兑换基因码：读 pet_gene_cost()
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
  v_cost   int  := public.pet_gene_cost();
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

grant execute on function public.pet_gene_redeem(text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 3. 商店目录：gene_cost 读同一个函数
--    （否则按钮上的数字还是 30，前端与后端对不上）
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
    'gene_cost', public.pet_gene_cost(),
    'items', v_items
  );
end;
$$;

grant execute on function public.pet_shop_catalog(text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 4. 自检
-- ------------------------------------------------------------
-- select public.pet_gene_cost() as 基因码单价,
--        public.pet_shop_catalog('六1班','小明')->>'gene_cost' as 目录里的单价;
