-- 167-desaster-dual.sql  ·  天灾双版本：净化 / 灾厄
-- ------------------------------------------------------------
-- 背景：线上六只天灾的主图一直是第一版（圆润毛绒风），第二版（硬边厚甲凶兽）当初
--       只在本机包里、从未上线。与其覆盖，改成两个形态共存：
--         · 净化版：沿用现有图片与文件名，只改名称与文案，解除隐藏（可买指定蛋、可克隆）
--         · 灾厄版：新图（assets/pets/dis-<key>-*.webp），保持隐藏，只能盲盒里见
--
-- 1) 旧六只 → 净化版：name 加「净化」前缀、trait 改「净化·X」、copy 改写、is_hidden = false
-- 2) 新增六只 → 灾厄版：pet_key = dis-<旧key>，sort_order 1060~1110，is_hidden = true
-- 3) 净化版指定蛋上架（40 星宠能量，与普通指定蛋同价）
-- 4) 盲盒：神话 / 灾厄两档各 12%，普通兜底池排除 tier = disaster
--
-- 幂等：改名带 name not like '净化%' 守卫；新物种 / 商品走 on conflict；函数 create or replace
-- 依赖：158（pet_species / shop_item）、164（disaster 档规则与盲盒）、166（price_energy）
-- ------------------------------------------------------------

do $$
begin
  if to_regclass('public.pet_species') is null
     or to_regclass('public.shop_item') is null then
    raise exception '167 前置缺失：请先执行 158 / 164 / 166';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'shop_item'
                    and column_name = 'price_energy') then
    raise exception '167 前置缺失：shop_item.price_energy 不存在，请先执行 166';
  end if;
  if not exists (select 1 from public.pet_species where pet_key = 'hundun') then
    raise exception '167 前置缺失：六只天灾（164）未入库';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 旧六只 → 净化版
--    只动名称与文案，图片路径、pet_key、已有 pet_owned 记录一律不动。
-- ------------------------------------------------------------
update public.pet_species
   set name      = '净化' || name,
       trait     = replace(trait, '天灾·', '净化·'),
       copy      = case pet_key
                     when 'hundun'   then '净化术洗去了一层凶气，剩下这团安静呼吸的混沌。'
                     when 'qiongqi2' then '火翼收了半副，风一起来还是会张开。'
                     when 'taowu'    then '鬃毛还是火色，脾气收了大半。'
                     when 'taotie'   then '獠牙磨过一次，见着吃的还是张得很大。'
                     when 'xiangliu' then '九个头总算商量得出结果，多数时候是在睡觉。'
                     when 'fei'      then '赤瞳蒙了一层雾，走过的地方开始长草。'
                     else copy
                   end,
       is_hidden = false
 where pet_key in ('hundun', 'qiongqi2', 'taowu', 'taotie', 'xiangliu', 'fei')
   and name not like '净化%';

-- ------------------------------------------------------------
-- 2. 新增六只 → 灾厄版
--    图片为第二版素材，文件名统一 dis-<旧key>-<stage>.webp，与净化版互不覆盖。
--    stages 与 pet_get_home 拼的路径一致；tier = disaster 复用四阶段与 60/80/100/120 喂养规则。
-- ------------------------------------------------------------
insert into public.pet_species(
  pet_key, name, trait, copy, baby_img, adult_img, skin_img,
  has_skin, color, color_alt, is_hidden, tier, sort_order, stages
) values
  ('dis-hundun', '灾厄虚空混沌', '灾厄·混沌', '一团会呼吸的混沌，靠近时连时间都变慢。',
   'assets/pets/dis-hundun-baby.webp', 'assets/pets/dis-hundun-grow.webp', 'assets/pets/dis-hundun-mature.webp',
   true, '#C0512F', '#F0A44E', true, 'disaster', 1060,
   '{"baby":"assets/pets/dis-hundun-baby.webp","grow":"assets/pets/dis-hundun-grow.webp","mature":"assets/pets/dis-hundun-mature.webp","ultimate":"assets/pets/dis-hundun-ultimate.webp"}'::jsonb),

  ('dis-qiongqi2', '灾厄焚翼穷奇', '灾厄·穷奇', '展开火翼便遮住半片天，长啸一声云都退开。',
   'assets/pets/dis-qiongqi2-baby.webp', 'assets/pets/dis-qiongqi2-grow.webp', 'assets/pets/dis-qiongqi2-mature.webp',
   true, '#B4652C', '#7A1D14', true, 'disaster', 1070,
   '{"baby":"assets/pets/dis-qiongqi2-baby.webp","grow":"assets/pets/dis-qiongqi2-grow.webp","mature":"assets/pets/dis-qiongqi2-mature.webp","ultimate":"assets/pets/dis-qiongqi2-ultimate.webp"}'::jsonb),

  ('dis-taowu', '灾厄炎鬃梼杌', '灾厄·梼杌', '鬃毛像烧着的火，脾气也像。',
   'assets/pets/dis-taowu-baby.webp', 'assets/pets/dis-taowu-grow.webp', 'assets/pets/dis-taowu-mature.webp',
   true, '#8E3F22', '#E2733A', true, 'disaster', 1080,
   '{"baby":"assets/pets/dis-taowu-baby.webp","grow":"assets/pets/dis-taowu-grow.webp","mature":"assets/pets/dis-taowu-mature.webp","ultimate":"assets/pets/dis-taowu-ultimate.webp"}'::jsonb),

  ('dis-taotie', '灾厄噬渊饕餮', '灾厄·饕餮', '什么都想吞下去，连深渊也一样。',
   'assets/pets/dis-taotie-baby.webp', 'assets/pets/dis-taotie-grow.webp', 'assets/pets/dis-taotie-mature.webp',
   true, '#CFC3B4', '#6B2A22', true, 'disaster', 1090,
   '{"baby":"assets/pets/dis-taotie-baby.webp","grow":"assets/pets/dis-taotie-grow.webp","mature":"assets/pets/dis-taotie-mature.webp","ultimate":"assets/pets/dis-taotie-ultimate.webp"}'::jsonb),

  ('dis-xiangliu', '灾厄九首相柳', '灾厄·相柳', '九个头同时说话，谁也不知道在商量什么。',
   'assets/pets/dis-xiangliu-baby.webp', 'assets/pets/dis-xiangliu-grow.webp', 'assets/pets/dis-xiangliu-mature.webp',
   true, '#2E8C86', '#8FE0D2', true, 'disaster', 1100,
   '{"baby":"assets/pets/dis-xiangliu-baby.webp","grow":"assets/pets/dis-xiangliu-grow.webp","mature":"assets/pets/dis-xiangliu-mature.webp","ultimate":"assets/pets/dis-xiangliu-ultimate.webp"}'::jsonb),

  ('dis-fei', '灾厄赤瞳之蜚', '灾厄·蜚', '走过的地方草木枯萎，赤瞳一睁便是灾祸。',
   'assets/pets/dis-fei-baby.webp', 'assets/pets/dis-fei-grow.webp', 'assets/pets/dis-fei-mature.webp',
   true, '#7A4A38', '#3B6B2E', true, 'disaster', 1110,
   '{"baby":"assets/pets/dis-fei-baby.webp","grow":"assets/pets/dis-fei-grow.webp","mature":"assets/pets/dis-fei-mature.webp","ultimate":"assets/pets/dis-fei-ultimate.webp"}'::jsonb)
on conflict (pet_key) do update
  set name       = excluded.name,
      trait      = excluded.trait,
      copy       = excluded.copy,
      baby_img   = excluded.baby_img,
      adult_img  = excluded.adult_img,
      skin_img   = excluded.skin_img,
      has_skin   = excluded.has_skin,
      color      = excluded.color,
      color_alt  = excluded.color_alt,
      is_hidden  = excluded.is_hidden,
      tier       = excluded.tier,
      sort_order = excluded.sort_order,
      stages     = excluded.stages,
      enabled    = true;

-- ------------------------------------------------------------
-- 3. 净化版指定蛋上架（40 星宠能量）
--    净化版解除隐藏后，pet_open_egg 的指定蛋分支即放行；
--    这里把六件商品补进 shop_item，让商店与图鉴克隆入口都能拿到。
-- ------------------------------------------------------------
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note, price_energy)
select 'egg:' || s.pet_key, 'pet_egg', s.name || '星宠蛋', 40, '宠物蛋', 5200 + s.sort_order, true,
       '孵出「' || s.name || '」；在背包里用星宠孵化器直接打开', 40
  from public.pet_species s
 where s.pet_key in ('hundun', 'qiongqi2', 'taowu', 'taotie', 'xiangliu', 'fei')
on conflict (item_key) do update
  set item_type  = excluded.item_type,
      name       = excluded.name,
      price      = excluded.price,
      group_name = excluded.group_name,
      sort_order = excluded.sort_order,
      enabled    = true,
      note       = excluded.note,
      price_energy = excluded.price_energy,
      updated_at = now();

-- ------------------------------------------------------------
-- 4. 盲盒：神话 12% + 灾厄 12%
--    普通兜底池要排除 tier = disaster —— 净化版已经 is_hidden = false，
--    不排除的话它会像普通宠物一样从天而降，天灾就不再稀缺。
-- ------------------------------------------------------------
create or replace function public.pet_open_egg(
  p_class text, p_student text, p_egg_key text, p_cost int default 0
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
  v_pick  text;
  v_hidden boolean := false;
  v_dup   boolean := false;
  v_sp    public.pet_species%rowtype;
  v_cost  int := greatest(0, coalesce(p_cost, 0));
  v_bal   int;
  v_comp  int := 0;
  v_log   uuid;
  v_roll  double precision;
  v_band  text;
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
    -- 盲盒：隐藏池 24% —— 神话档 12%、灾厄档 12%，两档概率一致
    --   单次取随机数划三段，保证两档各自恰好 12%，相加不互相挤占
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

    -- 普通池：只出非隐藏且非天灾的物种（净化版虽然不隐藏，也不从天降）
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

    if v_pick is null then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;

    select * into v_sp from public.pet_species where pet_key = v_pick;
    v_hidden := v_sp.is_hidden;

    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      v_dup := true;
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
    'duplicated', v_dup,
    'food_compensation', v_comp
  );
end;
$$;

grant execute on function public.pet_open_egg(text, text, text, int) to anon, authenticated;

-- ------------------------------------------------------------
-- 自检（手工执行时逐条 open）
-- ------------------------------------------------------------
--  select tier, is_hidden, count(*) from public.pet_species
--   where enabled group by tier, is_hidden order by tier, is_hidden;
--    -- 期望 normal 22 / mythic 5 hidden / disaster 12（其中 6 只净化不隐藏、6 只灾厄隐藏）

--  select pet_key, name from public.pet_species
--   where tier = 'disaster' order by sort_order;
--    -- 期望 净化虚空混沌… 六只 + 灾厄虚空混沌… 六只

--  select count(*), min(price_energy), max(price_energy) from public.shop_item
--   where item_type = 'pet_egg';
--    -- 期望 29 件（盲盒 1 + 指定蛋 28：普通 22 + 净化 6），能量价 20 / 40

--  select count(*) from public.pet_species where enabled;
--    -- 期望 39（33 + 6）
