-- ============================================================================
-- 198 · 盲盒保底记录器：神话与天灾（隐藏档）均重置保底
-- ----------------------------------------------------------------------------
-- 口径调整（用户确认）：开出神话（tier='mythic'）或天灾（tier='disaster'，含其隐藏款）
--   都视为「出了隐藏」，本次结算把记录器重置为 miss_streak=0、mythic_rate=0.08；
--   只有普通档（tier='normal' 或空）才继续 streak+1、rate+0.04。
--
-- 改动范围（仅结算条件）：
--   · 新增局部变量 v_reset := coalesce(v_sp.tier,'normal') in ('mythic','disaster')；
--   · 重置分支由 if v_mythic 改为 if v_reset（其余公式、常量、概率、强制保底 c_pity_miss=7 不变）；
--   · is_mythic（审计列 / 返回值 / last_is_mythic）仍严格表示 tier='mythic'，语义不变；
--     返回值 pity 新增 'reset' 布尔，前端可据此判断本次是否重置；
--   · forced（连败 7 次强制）仍只在真正开出神话档时为 true（v_forced and tier='mythic'）。
--
-- 同时重定义两个重载（保持签名与默认值不变，避免 4 参调用歧义）：
--   1. public.pet_open_egg(text,text,text,integer)            ← 196 版 + 本次结算改动
--   2. public.pet_open_egg(text,text,text,integer,text)       ← 197 版（reveal_key）+ 本次结算改动
-- 幂等：可重复执行。执行顺序：必须在 196、197 之后。
-- ============================================================================

-- 0. 前置检查
do $$
begin
  if to_regprocedure('public.pet_open_egg(text,text,text,integer)') is null then
    raise exception '缺少 4 参 pet_open_egg，请先执行 196-pet-pity-isolation.sql';
  end if;
  if to_regprocedure('public.pet_open_egg(text,text,text,integer,text)') is null then
    raise exception '缺少 5 参 pet_open_egg，请先执行 197-pet-open-egg-reveal.sql';
  end if;
  if pg_get_functiondef('public.pet_open_egg(text,text,text,integer)'::regprocedure) not like '%pet_blind_pity%' then
    raise exception '4 参 pet_open_egg 缺少记录器逻辑，请先执行 196';
  end if;
  if pg_get_functiondef('public.pet_open_egg(text,text,text,integer,text)'::regprocedure) not like '%v_reveal%' then
    raise exception '5 参 pet_open_egg 不是 197 版（缺 reveal_key），请先执行 197';
  end if;
end $$;

-- 1. 4 参版（196 逻辑 + 神话/天灾均重置）
create or replace function public.pet_open_egg(
  p_class text, p_student text, p_egg_key text, p_cost int default 0
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c_base_rate constant numeric := 0.08;  -- 神话基础概率 8%（天灾固定 8%，见 c_disaster_rate）
  c_disaster_rate constant numeric := 0.08;
  c_step      constant numeric := 0.04;  -- 每未出神话一次：神话 +4%
  c_max_rate  constant numeric := 0.92;  -- 神话上限 92%，给天灾留 8%
  c_pity_miss constant int     := 7;     -- 连续 7 次未出神话 → 第 8 次强制神话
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
  -- 保底记录器
  v_rate         numeric := 0.08;
  v_streak       int     := 0;
  v_forced       boolean := false;
  v_mythic       boolean := false;
  v_reset        boolean := false;
  v_after_rate   numeric;
  v_after_streak int;
  v_total        int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 196：只允许 student_info 中真实存在的 (class, student_name) 建立/推进记录器。
  -- 拼错或伪造的身份不会写出孤儿行，也不会与别班同名学生的记录器串用。
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);
  perform public.pet_food_ensure(v_class, v_name);

  if not v_blind then
    -- 指定蛋：必须是可售的普通物种（不碰保底记录器）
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
    -- 盲盒：读/建该学生的保底记录器
    insert into public.pet_blind_pity(class, student_name, mythic_rate)
    values (v_class, v_name, c_base_rate)
    on conflict (class, student_name) do nothing;

    select mythic_rate, miss_streak
      into v_rate, v_streak
      from public.pet_blind_pity
     where class = v_class and student_name = v_name
       for update;

    -- 196：记录器行必须按 (class, student_name) 精确命中；读不到说明表状态异常，放弃本次开蛋
    if not found then
      return jsonb_build_object('ok', false, 'reason', 'pity_unavailable');
    end if;

    -- 160 时代的旧行可能仍是 0.04 基础概率，合并后统一抬到 0.08 起
    v_rate   := greatest(coalesce(v_rate, c_base_rate), c_base_rate);
    v_streak := coalesce(v_streak, 0);

    v_forced := (v_streak >= c_pity_miss);
    v_mythic := v_forced or (random() < v_rate);

    if v_mythic then
      v_band := 'mythic';
    elsif random() < c_disaster_rate then
      v_band := 'disaster';
    else
      v_band := null;
    end if;

    if v_band is not null then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.is_hidden
         and coalesce(s.tier, 'normal') = v_band
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;

      -- 该档已集齐：让这一份机会落到另一隐藏档，不白费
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

    -- 普通池：优先还没拥有的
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

    -- 198：神话档与天灾档（两只隐藏档）都算「出了隐藏」，命中即重置保底记录器
    v_reset := (coalesce(v_sp.tier, 'normal') in ('mythic', 'disaster'));

    -- 以实际开出的物种为准结算（神话池被停用/已集齐时，按实际档位算）
    v_mythic := (coalesce(v_sp.tier, 'normal') = 'mythic');
    v_forced := v_forced and v_mythic;

    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      v_dup := true;
    end if;

    if v_reset then
      v_after_rate   := c_base_rate;
      v_after_streak := 0;
    else
      v_after_rate   := least(c_max_rate, v_rate + c_step);
      v_after_streak := v_streak + 1;
    end if;

    update public.pet_blind_pity
       set total_draws    = total_draws + 1,
           miss_streak    = v_after_streak,
           mythic_rate    = v_after_rate,
           last_result    = v_pick,
           last_is_mythic = v_mythic,
           last_forced    = v_forced,
           updated_at     = now()
     where class = v_class and student_name = v_name
    returning total_draws into v_total;

    -- 196：只更新本学生这一行；若没命中（行被并发删除等）不继续写宠物/日志，避免记录器与实际脱节
    if v_total is null then
      return jsonb_build_object('ok', false, 'reason', 'pity_unavailable');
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

  insert into public.pet_egg_log(class, student_name, egg_key, pet_key, is_hidden, duplicated, cost,
                                 is_mythic, pity_forced, rate_before, streak_before)
  values (v_class, v_name, v_egg, v_pick, v_hidden, v_dup, v_cost,
          (coalesce(v_sp.tier, 'normal') = 'mythic'),
          case when v_blind then v_forced else false end,
          case when v_blind then v_rate else null end,
          case when v_blind then v_streak else null end)
  returning id into v_log;

  return jsonb_build_object(
    'ok', true,
    'log_id',    v_log,
    'pet_key',   v_pick,
    'name',      v_sp.name,
    'is_hidden', v_hidden,
    'is_mythic', (coalesce(v_sp.tier, 'normal') = 'mythic'),
    'duplicated', v_dup,
    'food_compensation', v_comp,
    'pity', case when v_blind then jsonb_build_object(
        'total_draws',  coalesce(v_total, 1),
        'miss_streak',  v_after_streak,
        'mythic_rate',  v_after_rate,
        'normal_rate',  1 - v_after_rate,
        'rate_before',  v_rate,
        'streak_before', v_streak,
        'forced',       v_forced,
        'reset',        v_reset,
        'pity_at',      c_pity_miss,
        'next_forced',  (v_after_streak >= c_pity_miss)
      ) else null end
  );
end;
$$;

-- 2. 5 参版（197 逻辑 + reveal_key + 神话/天灾均重置；无默认值）
create or replace function public.pet_open_egg(
  p_class text, p_student text, p_egg_key text, p_cost int, p_reveal_key text
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  c_base_rate constant numeric := 0.08;  -- 神话基础概率 8%（天灾固定 8%，见 c_disaster_rate）
  c_disaster_rate constant numeric := 0.08;
  c_step      constant numeric := 0.04;  -- 每未出神话一次：神话 +4%
  c_max_rate  constant numeric := 0.92;  -- 神话上限 92%，给天灾留 8%
  c_pity_miss constant int     := 7;     -- 连续 7 次未出神话 → 第 8 次强制神话
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_egg   text := btrim(coalesce(p_egg_key, ''));
  v_reveal text := btrim(coalesce(p_reveal_key, ''));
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
  -- 保底记录器
  v_rate         numeric := 0.08;
  v_streak       int     := 0;
  v_forced       boolean := false;
  v_mythic       boolean := false;
  v_reset        boolean := false;
  v_after_rate   numeric;
  v_after_streak int;
  v_total        int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 196：只允许 student_info 中真实存在的 (class, student_name) 建立/推进记录器。
  -- 拼错或伪造的身份不会写出孤儿行，也不会与别班同名学生的记录器串用。
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_lock(v_class, v_name);
  perform public.pet_food_ensure(v_class, v_name);

  if not v_blind then
    -- 指定蛋：必须是可售的普通物种（不碰保底记录器）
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
    -- 盲盒：读/建该学生的保底记录器
    insert into public.pet_blind_pity(class, student_name, mythic_rate)
    values (v_class, v_name, c_base_rate)
    on conflict (class, student_name) do nothing;

    select mythic_rate, miss_streak
      into v_rate, v_streak
      from public.pet_blind_pity
     where class = v_class and student_name = v_name
       for update;

    -- 196：记录器行必须按 (class, student_name) 精确命中；读不到说明表状态异常，放弃本次开蛋
    if not found then
      return jsonb_build_object('ok', false, 'reason', 'pity_unavailable');
    end if;

    -- 160 时代的旧行可能仍是 0.04 基础概率，合并后统一抬到 0.08 起
    v_rate   := greatest(coalesce(v_rate, c_base_rate), c_base_rate);
    v_streak := coalesce(v_streak, 0);

    -- 197：基因解码仪解析出的物种（reveal_key）优先，直接指定本次开出的物种；空则走原随机/保底
    if v_reveal <> '' then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.pet_key = v_reveal and s.enabled;
    end if;

    v_forced := (v_streak >= c_pity_miss);
    v_mythic := v_forced or (random() < v_rate);

    if v_mythic then
      v_band := 'mythic';
    elsif random() < c_disaster_rate then
      v_band := 'disaster';
    else
      v_band := null;
    end if;

    if v_pick is null and v_band is not null then
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and s.is_hidden
         and coalesce(s.tier, 'normal') = v_band
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;

      -- 该档已集齐：让这一份机会落到另一隐藏档，不白费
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

    -- 普通池：优先还没拥有的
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

    -- 198：神话档与天灾档（两只隐藏档）都算「出了隐藏」，命中即重置保底记录器
    v_reset := (coalesce(v_sp.tier, 'normal') in ('mythic', 'disaster'));

    -- 以实际开出的物种为准结算（神话池被停用/已集齐时，按实际档位算）
    v_mythic := (coalesce(v_sp.tier, 'normal') = 'mythic');
    v_forced := v_forced and v_mythic;

    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      v_dup := true;
    end if;

    if v_reset then
      v_after_rate   := c_base_rate;
      v_after_streak := 0;
    else
      v_after_rate   := least(c_max_rate, v_rate + c_step);
      v_after_streak := v_streak + 1;
    end if;

    update public.pet_blind_pity
       set total_draws    = total_draws + 1,
           miss_streak    = v_after_streak,
           mythic_rate    = v_after_rate,
           last_result    = v_pick,
           last_is_mythic = v_mythic,
           last_forced    = v_forced,
           updated_at     = now()
     where class = v_class and student_name = v_name
    returning total_draws into v_total;

    -- 196：只更新本学生这一行；若没命中（行被并发删除等）不继续写宠物/日志，避免记录器与实际脱节
    if v_total is null then
      return jsonb_build_object('ok', false, 'reason', 'pity_unavailable');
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

  insert into public.pet_egg_log(class, student_name, egg_key, pet_key, is_hidden, duplicated, cost,
                                 is_mythic, pity_forced, rate_before, streak_before)
  values (v_class, v_name, v_egg, v_pick, v_hidden, v_dup, v_cost,
          (coalesce(v_sp.tier, 'normal') = 'mythic'),
          case when v_blind then v_forced else false end,
          case when v_blind then v_rate else null end,
          case when v_blind then v_streak else null end)
  returning id into v_log;

  return jsonb_build_object(
    'ok', true,
    'log_id',    v_log,
    'pet_key',   v_pick,
    'name',      v_sp.name,
    'is_hidden', v_hidden,
    'is_mythic', (coalesce(v_sp.tier, 'normal') = 'mythic'),
    'duplicated', v_dup,
    'food_compensation', v_comp,
    'pity', case when v_blind then jsonb_build_object(
        'total_draws',  coalesce(v_total, 1),
        'miss_streak',  v_after_streak,
        'mythic_rate',  v_after_rate,
        'normal_rate',  1 - v_after_rate,
        'rate_before',  v_rate,
        'streak_before', v_streak,
        'forced',       v_forced,
        'reset',        v_reset,
        'pity_at',      c_pity_miss,
        'next_forced',  (v_after_streak >= c_pity_miss)
      ) else null end
  );
end;
$$;

-- 3. 权限回收（两个重载都是内部函数）
revoke execute on function public.pet_open_egg(text, text, text, integer)       from public, anon, authenticated;
revoke execute on function public.pet_open_egg(text, text, text, integer, text) from public, anon, authenticated;

-- 4. 自检：两个重载都已带 v_reset、默认值数量不变、调用无歧义、anon 不可执行
do $$
declare
  v_4 text;
  v_5 text;
  v_r jsonb;
begin
  v_4 := pg_get_functiondef('public.pet_open_egg(text,text,text,integer)'::regprocedure);
  v_5 := pg_get_functiondef('public.pet_open_egg(text,text,text,integer,text)'::regprocedure);
  if v_4 not like '%v_reset%' or v_4 not like '%disaster%' then
    raise exception '4 参 pet_open_egg 未包含 v_reset 结算逻辑';
  end if;
  if v_5 not like '%v_reset%' or v_5 not like '%v_reveal%' then
    raise exception '5 参 pet_open_egg 未包含 v_reset / v_reveal 逻辑';
  end if;

  if (select pronargdefaults::int from pg_proc where oid='public.pet_open_egg(text,text,text,integer)'::regprocedure) <> 1 then
    raise exception '4 参 pet_open_egg 默认值数量异常';
  end if;
  if (select pronargdefaults::int from pg_proc where oid='public.pet_open_egg(text,text,text,integer,text)'::regprocedure) <> 0 then
    raise exception '5 参 pet_open_egg 不得带默认值（会与 4 参调用产生歧义）';
  end if;

  v_r := public.pet_open_egg('__no_class__', '__no_student__', 'egg:blind', 0);
  if coalesce((v_r->>'ok')::boolean, true) then
    raise exception '4 参 pet_open_egg 自检异常：%', v_r;
  end if;
  v_r := public.pet_open_egg('__no_class__', '__no_student__', 'egg:blind', 0, null);
  if coalesce((v_r->>'ok')::boolean, true) then
    raise exception '5 参 pet_open_egg 自检异常：%', v_r;
  end if;

  if has_function_privilege('anon', 'public.pet_open_egg(text,text,text,integer)', 'execute')
     or has_function_privilege('anon', 'public.pet_open_egg(text,text,text,integer,text)', 'execute') then
    raise exception 'anon 可执行内部函数 pet_open_egg';
  end if;
end $$;

notify pgrst, 'reload schema';
