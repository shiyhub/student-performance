-- ============================================================================
-- 188 · 修复 pet_get_home 契约缺字段（P0-2）
-- ----------------------------------------------------------------------------
-- 线上 pet_get_home 只返回 164 版的字段，缺 energy / gene / park_max / forms_mythic：
--   · 顶栏「星宠能量」恒显示 0，兑换弹窗能量为 0；
--   · parkMax() 永远退回 3，park_full 提示不可达；
--   · 神话外观表只能靠 forms 里重复的 normal+mythic 行兜底。
-- 本脚本在 181 版 pet_get_home 基础上只增字段，不改旧字段：
--   energy        student_wallet.energy（与 pet_shop_catalog / pet_get_codex 同源）
--   gene          pet_bag_item(item_key='gene').qty
--   park_max      3（与前端 PARK_MAX / 165~170 硬上限一致）
--   forms_mythic  pet_form_rule where tier='mythic'
-- 幂等：create or replace，可重复执行。
-- ============================================================================

do $$
begin
  if to_regclass('public.student_wallet') is null or to_regclass('public.pet_bag_item') is null
     or to_regclass('public.pet_form_rule') is null then
    raise exception '缺少宠物基础表，请先确认 158 / 165~170 已执行';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'student_wallet'
                    and column_name = 'energy') then
    raise exception 'student_wallet 缺少 energy 列，请先确认 165~170 已执行';
  end if;
end $$;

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
  v_energy int := 0;
  v_gene  int := 0;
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

  select coalesce(balance, 0), coalesce(energy, 0) into v_bal, v_energy
    from public.student_wallet
   where class = v_class and student_name = v_name;

  select coalesce(qty, 0) into v_gene from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'gene';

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
    'energy',   coalesce(v_energy, 0),
    'gene',     coalesce(v_gene, 0),
    'park_max', 3,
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
        where f.tier = 'disaster'), '[]'::jsonb),
    'forms_mythic', coalesce((select jsonb_agg(jsonb_build_object(
           'form', f.form, 'unlock_level', f.unlock_level, 'stage', f.stage, 'label', f.label)
         order by f.form) from public.pet_form_rule f
        where f.tier = 'mythic'), '[]'::jsonb)
  );
end;
$$;

grant execute on function public.pet_get_home(text, text) to anon, authenticated;

-- 自检：应返回 ok=true 且含 energy / gene / park_max / forms_mythic
-- select public.pet_get_home('班级', '姓名') ? 'energy' as has_energy,
--        public.pet_get_home('班级', '姓名') ? 'gene' as has_gene,
--        public.pet_get_home('班级', '姓名') ? 'park_max' as has_park_max,
--        public.pet_get_home('班级', '姓名') ? 'forms_mythic' as has_forms_mythic;
