-- ------------------------------------------------------------
-- 165. 乐园展示上限改为 3 个栏位（第一行前三只）
--     · 一次性收回：每人按 slot 升序只保留前 3 只，其余 placed = false（进背包）
--     · pet_set_placed：已摆满 3 只时再摆返回 reason = park_full
--     · pet_open_egg：新伙伴在乐园满员时直接进背包，弹窗文案据此区分
--     · pet_get_home：返回 park_max = 3，前端不再写死
--     · 可重复执行
-- ------------------------------------------------------------

-- 1. 数据收回：每人只留 slot 最小的 3 只 --------------------------------
--    slot 相同（0 或重复号）时按领养时间、pet_key 兜底，保证结果稳定可重跑
with ranked as (
  select class, student_name, pet_key,
         row_number() over (partition by class, student_name
                            order by slot, acquired_at, pet_key) as rn
    from public.pet_owned
   where placed
)
update public.pet_owned o
   set placed = false
  from ranked r
 where o.class = r.class
   and o.student_name = r.student_name
   and o.pet_key = r.pet_key
   and r.rn > 3;

-- 2. 「正在看着」若指向已被收回的那只，换成乐园里还摆着的第一只 -----------
update public.pet_state s
   set active_pet = (
         select o.pet_key
           from public.pet_owned o
          where o.class = s.class and o.student_name = s.student_name and o.placed
          order by o.slot, o.acquired_at, o.pet_key
          limit 1),
       updated_at = now()
 where s.active_pet is not null
   and not exists (
         select 1 from public.pet_owned o
          where o.class = s.class and o.student_name = s.student_name
            and o.pet_key = s.active_pet and o.placed);

-- 3. 摆放 / 收回：加上限 ------------------------------------------------
create or replace function public.pet_set_placed(
  p_class text, p_student text, p_pet_key text, p_placed boolean default true
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_key   text := btrim(coalesce(p_pet_key, ''));
  v_put   boolean := coalesce(p_placed, true);
  v_state public.pet_state%rowtype;
  v_next  text;
  v_used  int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);

  if not exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name and pet_key = v_key) then
    return jsonb_build_object('ok', false, 'reason', 'no_pet');
  end if;

  -- 乐园固定 3 个栏位：新摆一只前先看还有没有空位（已摆着的那只重复摆放不算占位）
  if v_put then
    select count(*) into v_used
      from public.pet_owned
     where class = v_class and student_name = v_name and placed and pet_key <> v_key;
    if v_used >= 3 then
      return jsonb_build_object('ok', false, 'reason', 'park_full', 'max', 3, 'used', v_used);
    end if;
  end if;

  update public.pet_owned
     set placed = v_put
   where class = v_class and student_name = v_name and pet_key = v_key;

  -- 「正在看着」的那只被收回背包时，自动换成乐园里还摆着的第一只
  select * into v_state from public.pet_state
   where class = v_class and student_name = v_name;

  if v_state.active_pet = v_key and not v_put then
    select o.pet_key into v_next
      from public.pet_owned o
     where o.class = v_class and o.student_name = v_name and o.placed
     order by o.slot, o.acquired_at
     limit 1;

    update public.pet_state
       set active_pet = v_next,
           updated_at = now()
     where class = v_class and student_name = v_name;
  end if;

  return jsonb_build_object(
    'ok', true,
    'pet_key', v_key,
    'placed',  v_put,
    'active_pet', case when v_state.active_pet = v_key and not v_put then v_next
                       else v_state.active_pet end
  );
end;
$$;

-- 3b. 主页：返回 park_max ----------------------------------------------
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
    'park_max', 3,   -- 乐园展示上限：第一行三个栏位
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

-- 3c. 开蛋：满员时新伙伴进背包 ----------------------------------------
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
  v_used  int := 0;   -- 已摆放数量：满 3 位时新伙伴直接进背包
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
    -- 新伙伴：排在乐园的下一个空位；乐园满 3 位时直接进背包（placed = false）
    select count(*) into v_used
      from public.pet_owned
     where class = v_class and student_name = v_name and placed;

    insert into public.pet_owned(class, student_name, pet_key, level, food_fed, form, slot, placed, source)
    values (v_class, v_name, v_pick, 1, 0, 1,
            (select coalesce(max(slot), 0) + 1 from public.pet_owned
              where class = v_class and student_name = v_name),
            (v_used < 3),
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
    'food_compensation', v_comp,
    'placed', (not v_dup) and (v_used < 3)
  );
end;
$$;

-- 4. 权限（create or replace 保留原 ACL，这里重声明一次以防被清） ----------
grant execute on function public.pet_set_placed(text, text, text, boolean)  to anon, authenticated;
grant execute on function public.pet_get_home(text, text)                  to anon, authenticated;
grant execute on function public.pet_open_egg(text, text, text, integer)   to anon, authenticated;

-- 5. 自检 ----------------------------------------------------------------
--  select class, student_name, count(*) filter (where placed) as parked,
--         count(*) as owned
--    from public.pet_owned group by 1,2 having count(*) filter (where placed) > 3;
--    -- 期望 0 行
