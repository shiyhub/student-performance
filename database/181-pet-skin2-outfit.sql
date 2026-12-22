-- ============================================================================
-- 181 · 基础宠物成熟体「双服装」：旧衣（skin_img）+ 新衣（skin2_img）自由换装
-- ----------------------------------------------------------------------------
-- 背景：
--   22 只基础宠物（普通档）的主图这一轮整体换新：
--     · 幼体（baby）             不变（不涉及）
--     · 成年体（adult）          换新图
--     · 成熟体（form = 3）       有两套：旧衣改稿（skin）+ 新衣（skin2）
--   学生要求「两套都要」：成熟体默认显示旧衣，另给一个「换装」开关切到新衣。
--
-- 做法：
--   1. pet_species 新增 skin2_img（空串 = 该物种没有第二套服装；神话 / 天灾均为空）
--   2. pet_owned   新增 outfit（1 = 经典装/旧衣，2 = 新装/新衣），默认 1 —— 老数据不用回填
--   3. 给 22 只基础宠物写 skin2_img = assets/pets/<key>-skin2.webp
--   4. pet_get_home / pet_get_bag / pet_get_codex 多返回 skin2_img（物种）与 outfit（拥有）
--      —— 只加字段、不改旧字段，老前端忽略新字段不受影响
--   5. 新 RPC pet_set_outfit(p_class, p_student, p_pet_key, p_outfit)
--      校验：已拥有该伙伴；p_outfit ∈ {1,2}；选 2 时该物种必须有 skin2_img
--      （只影响 form = 3 成熟体的立绘；幼体 / 成年体 / 神话 / 天灾不显示换装开关）
--
-- 幂等：列 if not exists / 已存在约束跳过 / create or replace / 重复执行结果一致。
-- 顺序：先发布新版前端与素材（assets/pets/*-skin2*.webp、assets/pets/smile/*-skin2.webp），
--       再执行本脚本。本脚本未执行时老前端照常显示旧图（skin_img），不会白屏。
-- ============================================================================

-- ---------------------------------------------------------------- 1. 表结构
alter table public.pet_species add column if not exists skin2_img text not null default '';
comment on column public.pet_species.skin2_img is
  '第二套服装（新衣）主图路径；空串 = 没有第二套服装（神话 / 天灾 / 老物种）';

alter table public.pet_owned add column if not exists outfit smallint not null default 1;
comment on column public.pet_owned.outfit is
  '成熟体（form=3）用哪套服装：1 = 经典装（skin_img），2 = 新装（skin2_img）';

do $$
begin
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.pet_owned'::regclass
                    and conname = 'pet_owned_outfit_check') then
    alter table public.pet_owned
      add constraint pet_owned_outfit_check check (outfit in (1, 2));
  end if;
end $$;

-- ---------------------------------------------------------------- 2. 22 只基础宠物的新衣
update public.pet_species s
   set skin2_img = v.img
  from (values
    ('cat-black',     'assets/pets/cat-black-skin2.webp'),
    ('cheetah',       'assets/pets/cheetah-skin2.webp'),
    ('dog-brown',     'assets/pets/dog-brown-skin2.webp'),
    ('dog-white',     'assets/pets/dog-white-skin2.webp'),
    ('dog-white-old', 'assets/pets/dog-white-old-skin2.webp'),
    ('fox',           'assets/pets/fox-skin2.webp'),
    ('golden-cat',    'assets/pets/golden-cat-skin2.webp'),
    ('husky',         'assets/pets/husky-skin2.webp'),
    ('koala',         'assets/pets/koala-skin2.webp'),
    ('lynx',          'assets/pets/lynx-skin2.webp'),
    ('ostrich',       'assets/pets/ostrich-skin2.webp'),
    ('owl',           'assets/pets/owl-skin2.webp'),
    ('panda',         'assets/pets/panda-skin2.webp'),
    ('rabbit',        'assets/pets/rabbit-skin2.webp'),
    ('red-panda',     'assets/pets/red-panda-skin2.webp'),
    ('samoyed',       'assets/pets/samoyed-skin2.webp'),
    ('seal',          'assets/pets/seal-skin2.webp'),
    ('shark',         'assets/pets/shark-skin2.webp'),
    ('snow-leopard',  'assets/pets/snow-leopard-skin2.webp'),
    ('snowy-owl',     'assets/pets/snowy-owl-skin2.webp'),
    ('tiger',         'assets/pets/tiger-skin2.webp'),
    ('wolf',          'assets/pets/wolf-skin2.webp')
  ) as v(pet_key, img)
 where s.pet_key = v.pet_key;

-- ---------------------------------------------------------------- 3. 主页接口（= 164 原版 + skin2_img / outfit）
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
           'outfit',   o.outfit,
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
           'skin2_img', s.skin2_img,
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

-- ---------------------------------------------------------------- 4. 背包接口（= 164 原版 + skin2_img / outfit）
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
           'outfit',   o.outfit,
           'slot',     o.slot,
           'placed',   o.placed,
           'tier',     s.tier,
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

-- ---------------------------------------------------------------- 5. 图鉴接口（= 179 原版 + skin2_img）
create or replace function public.pet_get_codex(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class   text := btrim(coalesce(p_class, ''));
  v_name    text := btrim(coalesce(p_student, ''));
  v_sid     uuid;
  v_gene    int := 0;
  v_energy  int := 0;
  v_owned   int := 0;
  v_peak    int := 0;
  v_total   int := 0;
  v_species jsonb;
  v_claims  jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select id into v_sid from public.student_info
   where class = v_class and student_name = v_name limit 1;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select coalesce(sum(qty), 0) into v_gene
    from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'gene';

  select coalesce(energy, 0) into v_energy
    from public.student_wallet
   where class = v_class and student_name = v_name;

  select count(*) into v_total from public.pet_species where enabled;

  select count(*) into v_owned
    from public.pet_species s
   where s.enabled
     and (exists (select 1 from public.pet_codex_unlock u
                   where u.class = v_class and u.student_name = v_name and u.pet_key = s.pet_key)
       or exists (select 1 from public.pet_owned o
                   where o.class = v_class and o.student_name = v_name and o.pet_key = s.pet_key));

  -- 历史最高：已解锁只数只增不减；再兜住老数据里「先领奖后卖掉」的学生（已领取最高档即历史到过）
  select greatest(v_owned, coalesce(max(c.milestone), 0)) into v_peak
    from public.pet_codex_claim c
   where c.class = v_class and c.student_name = v_name;

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',    s.pet_key,
           'name',       s.name,
           'tier',       s.tier,
           'trait',      s.trait,
           'color',      s.color,
           'color_alt',  s.color_alt,
           'is_hidden',  s.is_hidden,
           'sort_order', s.sort_order,
           'baby_img',   s.baby_img,
           'adult_img',  s.adult_img,
           'skin_img',   s.skin_img,
           'skin2_img',  s.skin2_img,
           'stages',     s.stages,
           'owned',      (u.pet_key is not null or o.pet_key is not null),
           'level',      coalesce(o.level, 0),
           'form',       coalesce(o.form, 0)
         ) order by s.sort_order, s.pet_key), '[]'::jsonb)
    into v_species
    from public.pet_species s
    left join public.pet_owned o
      on o.class = v_class and o.student_name = v_name and o.pet_key = s.pet_key
    left join public.pet_codex_unlock u
      on u.class = v_class and u.student_name = v_name and u.pet_key = s.pet_key
   where s.enabled;

  select coalesce(jsonb_agg(jsonb_build_object(
           'milestone', m.milestone,
           'reward',    m.reward,
           'claimed',   (c.milestone is not null),
           'can_claim', (c.milestone is null and v_peak >= m.milestone)
         ) order by m.milestone), '[]'::jsonb)
    into v_claims
    from (values (1, 1), (3, 2), (5, 3), (7, 4), (10, 5), (15, 7), (20, 10))
           as m(milestone, reward)
    left join public.pet_codex_claim c
      on c.class = v_class and c.student_name = v_name and c.milestone = m.milestone;

  return jsonb_build_object(
    'ok', true, 'gene', v_gene, 'owned', v_owned, 'total', v_total,
    'claims', v_claims, 'energy', v_energy, 'species', v_species
  );
end;
$$;

-- ---------------------------------------------------------------- 6. 换装 RPC
create or replace function public.pet_set_outfit(
  p_class text, p_student text, p_pet_key text, p_outfit int
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_out   int  := coalesce(p_outfit, 0);
  v_own   public.pet_owned%rowtype;
  v_sp    public.pet_species%rowtype;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if v_out not in (1, 2) then
    return jsonb_build_object('ok', false, 'reason', 'bad_outfit');
  end if;

  perform public.pet_lock(v_class, v_name);

  select * into v_sp from public.pet_species where pet_key = v_key;
  if v_sp.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;
  if v_out = 2 and coalesce(v_sp.skin2_img, '') = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_outfit');
  end if;

  select * into v_own from public.pet_owned
   where class = v_class and student_name = v_name and pet_key = v_key
   for update;
  if v_own.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;

  update public.pet_owned set outfit = v_out
   where class = v_class and student_name = v_name and pet_key = v_key;

  return jsonb_build_object(
    'ok', true, 'pet_key', v_key, 'outfit', v_out,
    'label', case when v_out = 2 then '新装' else '经典装' end
  );
end;
$$;

-- ---------------------------------------------------------------- 7. 授权
grant execute on function public.pet_get_home(text, text)                  to anon, authenticated;
grant execute on function public.pet_get_bag(text, text)                   to anon, authenticated;
grant execute on function public.pet_get_codex(text, text)                 to anon, authenticated;
grant execute on function public.pet_set_outfit(text, text, text, integer) to anon, authenticated;

-- ---------------------------------------------------------------- 8. 自检（SQL Editor 会显示这条结果）
select
  (select count(*) from information_schema.columns
    where table_schema = 'public' and table_name = 'pet_species' and column_name = 'skin2_img') as has_skin2_col,
  (select count(*) from information_schema.columns
    where table_schema = 'public' and table_name = 'pet_owned' and column_name = 'outfit') as has_outfit_col,
  (select count(*) from public.pet_species where skin2_img <> '') as species_with_skin2,
  (select count(*) from public.pet_species where skin2_img <> '' and tier <> 'normal') as skin2_on_non_normal,
  (select count(*) from public.pet_owned where outfit not in (1, 2)) as bad_outfit_rows,
  (select string_agg(pet_key, ',' order by pet_key) from public.pet_species
    where pet_key in ('cat-black','cheetah','dog-brown','dog-white','dog-white-old','fox','golden-cat','husky',
                      'koala','lynx','ostrich','owl','panda','rabbit','red-panda','samoyed','seal','shark',
                      'snow-leopard','snowy-owl','tiger','wolf') and skin2_img = '') as missing_base_keys;
-- 期望：has_skin2_col=1、has_outfit_col=1、species_with_skin2=22、skin2_on_non_normal=0、bad_outfit_rows=0、missing_base_keys 为空
