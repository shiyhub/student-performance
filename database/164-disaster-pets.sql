-- ------------------------------------------------------------
-- 164. 天灾级凶兽：四阶段形象 + 盲盒奖池（与神话级同级、同概率）
--     · 新增稀有度档位 disaster（天灾级），喂养消耗与神话档一致（60/80/100/120 粮）
--     · 天灾级走 4 个外观：幼体 / 成长体 / 成熟体 / 完全体
--       普通与神话档仍是 3 个外观，互不影响（外观规则按 tier 分开存）
--     · 盲盒蛋隐藏池：神话档 8% + 天灾档 8%，两档各自独立 8%，相加不互相挤占
--     · 天灾级全部为隐藏物种：只能由盲盒蛋开出，不出现在领养与指定蛋里
--     · 素材：assets/pets/<key>-{baby,grow,mature,ultimate}.webp（512 主图 + 256 缩略图）
--            assets/pets/smile/<key>-<stage>.webp（微笑精灵图）
--     · 可重复执行
-- ------------------------------------------------------------

-- 1. 放开档位枚举 ------------------------------------------------------------
alter table public.pet_species drop constraint if exists pet_species_tier_check;
alter table public.pet_species
  add constraint pet_species_tier_check check (tier in ('normal', 'mythic', 'disaster'));

alter table public.pet_level_rule drop constraint if exists pet_level_rule_tier_check;
alter table public.pet_level_rule
  add constraint pet_level_rule_tier_check check (tier in ('normal', 'mythic', 'disaster'));

-- 2. 物种表：四阶段图片映射（老的三张字段保留，供旧客户端与缩略图使用）--------
alter table public.pet_species add column if not exists stages jsonb;

comment on column public.pet_species.stages is
  '四阶段图片映射，例 {"baby":..,"grow":..,"mature":..,"ultimate":..}；为空时按 baby/adult/skin 老字段取图';

-- 3. 外观规则：按档位存，天灾级 4 个外观 --------------------------------------
alter table public.pet_form_rule add column if not exists tier text not null default 'normal';

do $$
begin
  -- 去掉旧的单列主键，换成 (tier, form)
  if exists (select 1 from pg_constraint c
              where c.conrelid = 'public.pet_form_rule'::regclass
                and c.contype = 'p'
                and pg_get_constraintdef(c.oid) = 'PRIMARY KEY (form)') then
    alter table public.pet_form_rule drop constraint pet_form_rule_pkey;
    alter table public.pet_form_rule add primary key (tier, form);
  end if;
  -- 旧的 form 1..3 与 stage 枚举限制放开到 1..4 / 四种阶段名
  if not exists (select 1 from pg_constraint c
                  where c.conrelid = 'public.pet_form_rule'::regclass
                    and c.contype = 'p' and pg_get_constraintdef(c.oid) = 'PRIMARY KEY (tier, form)') then
    alter table public.pet_form_rule add primary key (tier, form);
  end if;
end $$;

do $$
declare c record;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.pet_form_rule'::regclass
       and contype = 'c'
       and (pg_get_constraintdef(oid) like '%form >=%' or pg_get_constraintdef(oid) like '%stage = ANY%')
  loop
    execute format('alter table public.pet_form_rule drop constraint %I', c.conname);
  end loop;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pet_form_rule'::regclass
                    and conname = 'pet_form_rule_form_check') then
    alter table public.pet_form_rule
      add constraint pet_form_rule_form_check check (form between 1 and 4);
  end if;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pet_form_rule'::regclass
                    and conname = 'pet_form_rule_stage_check') then
    alter table public.pet_form_rule
      add constraint pet_form_rule_stage_check check (stage in ('baby', 'grow', 'mature', 'ultimate', 'adult', 'skin'));
  end if;
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pet_form_rule'::regclass
                    and conname = 'pet_form_rule_tier_check') then
    alter table public.pet_form_rule
      add constraint pet_form_rule_tier_check check (tier in ('normal', 'mythic', 'disaster'));
  end if;
end $$;

-- 普通 / 神话：三层外观（原样）
insert into public.pet_form_rule(tier, form, unlock_level, stage, label) values
  ('normal', 1, 1, 'baby',  '幼体'),
  ('normal', 2, 3, 'adult', '成年体'),
  ('normal', 3, 5, 'skin',  '成熟体')
on conflict (tier, form) do update
  set unlock_level = excluded.unlock_level,
      stage        = excluded.stage,
      label        = excluded.label;

-- 天灾级：四层外观
insert into public.pet_form_rule(tier, form, unlock_level, stage, label) values
  ('disaster', 1, 1, 'baby',     '幼体'),
  ('disaster', 2, 2, 'grow',     '成长体'),
  ('disaster', 3, 3, 'mature',   '成熟体'),
  ('disaster', 4, 5, 'ultimate', '完全体')
on conflict (tier, form) do update
  set unlock_level = excluded.unlock_level,
      stage        = excluded.stage,
      label        = excluded.label;

-- 4. 喂养规则：天灾档与神话档消耗一致 ----------------------------------------
insert into public.pet_level_rule(tier, level, need_food, scale) values
  ('disaster', 1,  60, 0.52),
  ('disaster', 2,  80, 0.64),
  ('disaster', 3, 100, 0.78),
  ('disaster', 4, 120, 0.90),
  ('disaster', 5,   0, 1.00)
on conflict (tier, level) do update
  set need_food = excluded.need_food,
      scale     = excluded.scale;

-- 5. 六只天灾级凶兽 ----------------------------------------------------------
insert into public.pet_species(
  pet_key, name, trait, copy, baby_img, adult_img, skin_img,
  has_skin, color, color_alt, is_hidden, tier, sort_order, stages
) values
  ('hundun', '虚空混沌', '天灾·混沌', '一团会呼吸的混沌，靠近时连时间都变慢。',
   'assets/pets/hundun-baby.webp', 'assets/pets/hundun-grow.webp', 'assets/pets/hundun-mature.webp',
   true, '#C0512F', '#F0A44E', true, 'disaster', 1000,
   '{"baby":"assets/pets/hundun-baby.webp","grow":"assets/pets/hundun-grow.webp","mature":"assets/pets/hundun-mature.webp","ultimate":"assets/pets/hundun-ultimate.webp"}'::jsonb),
  ('qiongqi2', '焚翼穷奇', '天灾·穷奇', '展开火翼便遮住半片天，长啸一声云都退开。',
   'assets/pets/qiongqi2-baby.webp', 'assets/pets/qiongqi2-grow.webp', 'assets/pets/qiongqi2-mature.webp',
   true, '#B4652C', '#7A1D14', true, 'disaster', 1010,
   '{"baby":"assets/pets/qiongqi2-baby.webp","grow":"assets/pets/qiongqi2-grow.webp","mature":"assets/pets/qiongqi2-mature.webp","ultimate":"assets/pets/qiongqi2-ultimate.webp"}'::jsonb),
  ('taowu', '炎鬃梼杌', '天灾·梼杌', '鬃毛像烧着的火，脾气也像。',
   'assets/pets/taowu-baby.webp', 'assets/pets/taowu-grow.webp', 'assets/pets/taowu-mature.webp',
   true, '#8E3F22', '#E2733A', true, 'disaster', 1020,
   '{"baby":"assets/pets/taowu-baby.webp","grow":"assets/pets/taowu-grow.webp","mature":"assets/pets/taowu-mature.webp","ultimate":"assets/pets/taowu-ultimate.webp"}'::jsonb),
  ('taotie', '噬渊饕餮', '天灾·饕餮', '什么都想吞下去，连深渊也一样。',
   'assets/pets/taotie-baby.webp', 'assets/pets/taotie-grow.webp', 'assets/pets/taotie-mature.webp',
   true, '#CFC3B4', '#6B2A22', true, 'disaster', 1030,
   '{"baby":"assets/pets/taotie-baby.webp","grow":"assets/pets/taotie-grow.webp","mature":"assets/pets/taotie-mature.webp","ultimate":"assets/pets/taotie-ultimate.webp"}'::jsonb),
  ('xiangliu', '九首相柳', '天灾·相柳', '九个头同时说话，谁也不知道在商量什么。',
   'assets/pets/xiangliu-baby.webp', 'assets/pets/xiangliu-grow.webp', 'assets/pets/xiangliu-mature.webp',
   true, '#2E8C86', '#8FE0D2', true, 'disaster', 1040,
   '{"baby":"assets/pets/xiangliu-baby.webp","grow":"assets/pets/xiangliu-grow.webp","mature":"assets/pets/xiangliu-mature.webp","ultimate":"assets/pets/xiangliu-ultimate.webp"}'::jsonb),
  ('fei', '赤瞳之蜚', '天灾·蜚', '走过的地方草木枯萎，赤瞳一睁便是灾祸。',
   'assets/pets/fei-baby.webp', 'assets/pets/fei-grow.webp', 'assets/pets/fei-mature.webp',
   true, '#7A4A38', '#3B6B2E', true, 'disaster', 1050,
   '{"baby":"assets/pets/fei-baby.webp","grow":"assets/pets/fei-grow.webp","mature":"assets/pets/fei-mature.webp","ultimate":"assets/pets/fei-ultimate.webp"}'::jsonb)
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

-- 6. 接口：主页多带一份天灾外观表与四阶段图片 --------------------------------
create or replace function public.pet_get_home(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_sid   uuid;
  v_state public.pet_state%rowtype;
  v_food  public.pet_food%rowtype;
  v_bal   int := 0;
  v_pets  jsonb;
  v_mood  jsonb;
  v_today date := public.xp_today();
  v_touch_left int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select id into v_sid from public.student_info
   where class = v_class and student_name = v_name limit 1;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_state from public.pet_state
   where class = v_class and student_name = v_name;

  select * into v_food from public.pet_food
   where class = v_class and student_name = v_name;

  select coalesce(balance, 0) into v_bal from public.student_wallet
   where class = v_class and student_name = v_name;

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',  o.pet_key,
           'name',     s.name,
           'trait',    s.trait,
           'level',    o.level,
           'food_fed', o.food_fed,
           'form',     o.form,
           'slot',     o.slot,
           'placed',   o.placed,
           'tier',     s.tier,
           'source',   o.source,
           'is_hidden', s.is_hidden,
           'color',    s.color,
           'color_alt', s.color_alt
         ) order by o.slot, o.acquired_at), '[]'::jsonb)
    into v_pets
    from public.pet_owned o
    join public.pet_species s on s.pet_key = o.pet_key
   where o.class = v_class and o.student_name = v_name;

  v_mood := public.pet_today_mood(v_class, v_name);

  v_touch_left := 5 - case
    when v_state.touch_date = v_today then coalesce(v_state.touch_count, 0)
    else 0 end;
  v_touch_left := greatest(0, v_touch_left);

  return jsonb_build_object(
    'ok',       true,
    'adopted',  v_state.adopted_at is not null,
    'active_pet', v_state.active_pet,
    'star',     v_bal,
    'food', jsonb_build_object(
      'balance',      coalesce(v_food.balance, 0),
      'total_gained', coalesce(v_food.total_gained, 0),
      'total_bought', coalesce(v_food.total_bought, 0),
      'total_fed',    coalesce(v_food.total_fed, 0),
      'total_revoked', coalesce(v_food.total_revoked, 0)
    ),
    'touch', jsonb_build_object('left', v_touch_left, 'max', 5),
    'today', v_mood,
    'pets',  v_pets,
    'species', coalesce((select jsonb_agg(jsonb_build_object(
           'pet_key',  s.pet_key,
           'name',     s.name,
           'trait',    s.trait,
           'copy',     s.copy,
           'baby_img', s.baby_img,
           'adult_img', s.adult_img,
           'skin_img', s.skin_img,
           'stages',   s.stages,
           'has_skin', s.has_skin,
           'color',    s.color,
           'color_alt', s.color_alt,
           'is_hidden', s.is_hidden,
           'tier',     s.tier,
           'sort_order', s.sort_order
         ) order by s.sort_order, s.pet_key)
       from public.pet_species s where s.enabled), '[]'::jsonb),
    'levels', coalesce((select jsonb_agg(jsonb_build_object(
           'tier', r.tier, 'level', r.level, 'need_food', r.need_food, 'scale', r.scale)
         order by r.tier, r.level) from public.pet_level_rule r), '[]'::jsonb),
    'feed_cost', 10,
    'forms', coalesce((select jsonb_agg(jsonb_build_object(
           'form', f.form, 'unlock_level', f.unlock_level, 'stage', f.stage, 'label', f.label)
         order by f.form) from public.pet_form_rule f
        where coalesce(f.tier, 'normal') in ('normal', 'mythic')), '[]'::jsonb),
    'forms_disaster', coalesce((select jsonb_agg(jsonb_build_object(
           'form', f.form, 'unlock_level', f.unlock_level, 'stage', f.stage, 'label', f.label)
         order by f.form) from public.pet_form_rule f
        where f.tier = 'disaster'), '[]'::jsonb)
  );
end;
$$;

-- 7. 接口：背包带四阶段图片 --------------------------------------------------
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
           'slot',     o.slot,
           'placed',   o.placed,
           'tier',     s.tier,
           'is_hidden', s.is_hidden,
           'baby_img', s.baby_img,
           'adult_img', s.adult_img,
           'skin_img', s.skin_img,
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
           'created_at', e.created_at
         ) order by e.created_at), '[]'::jsonb)
    into v_eggs
    from public.pet_egg_item e
    left join public.pet_species s
           on not e.is_blind and s.pet_key = replace(e.egg_key, 'egg:', '')
   where e.class = v_class and e.student_name = v_name and e.status = 'waiting';

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_key', b.item_key,
           'qty',      b.qty
         ) order by b.item_key), '[]'::jsonb)
    into v_items
    from public.pet_bag_item b
   where b.class = v_class and b.student_name = v_name;

  return jsonb_build_object(
    'ok', true,
    'pets',  v_pets,
    'eggs',  v_eggs,
    'items', v_items,
    'server_now', now()
  );
end;
$$;

-- 8. 接口：喂养与换装按档位取外观规则 ----------------------------------------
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

  select balance into v_bal from public.pet_food
   where class = v_class and student_name = v_name
   for update;

  v_times := greatest(1, coalesce(p_amount, 1));
  v_use   := least(c_feed_cost * v_times, v_need);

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
    'feed_times',   v_use / c_feed_cost,
    'food_left',    v_bal,
    'form',         v_form0,
    'unlocked_form', v_unlock,
    'max_level',    v_lv >= 5
  );
end;
$$;

create or replace function public.pet_set_form(
  p_class text, p_student text, p_pet_key text, p_form int
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_own   public.pet_owned%rowtype;
  v_rule  public.pet_form_rule%rowtype;
  v_tier  text := 'normal';
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);

  select * into v_own from public.pet_owned
   where class = v_class and student_name = v_name and pet_key = v_key
   for update;
  if v_own.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;

  select coalesce(tier, 'normal') into v_tier
    from public.pet_species where pet_key = v_key;
  v_tier := coalesce(v_tier, 'normal');

  select * into v_rule from public.pet_form_rule
   where form = p_form and coalesce(tier, 'normal') = v_tier;
  if v_rule.form is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_form');
  end if;
  if v_own.level < v_rule.unlock_level then
    return jsonb_build_object('ok', false, 'reason', 'locked',
                              'need_level', v_rule.unlock_level, 'level', v_own.level);
  end if;

  update public.pet_owned set form = p_form
   where class = v_class and student_name = v_name and pet_key = v_key;

  return jsonb_build_object('ok', true, 'pet_key', v_key, 'form', p_form, 'label', v_rule.label);
end;
$$;

-- 9. 接口：盲盒隐藏池拆成神话 8% + 天灾 8% ------------------------------------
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
    -- 指定蛋：必须是可售的普通物种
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
    -- 盲盒：隐藏池 16% —— 神话档 8%、天灾档 8%，两档概率一致
    --   单次取随机数划三段，保证两档各自恰好 8%，相加不互相挤占
    v_roll := random();
    v_band := case when v_roll <  0.08 then 'mythic'
                   when v_roll <  0.16 then 'disaster'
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

    if v_pick is null then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and not s.is_hidden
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

-- 10. 自检 ----------------------------------------------------------------
--  select tier, count(*) from public.pet_species where is_hidden group by tier;
--    -- 期望 mythic 5、disaster 6
--  select tier, form, unlock_level, stage, label from public.pet_form_rule order by tier, form;
--    -- 期望 normal/mythic 三行、disaster 四行
--  select pet_key, stages->>'ultimate' from public.pet_species where tier = 'disaster';
--    -- 期望六条完全体路径
