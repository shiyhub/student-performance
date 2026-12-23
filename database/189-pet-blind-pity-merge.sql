-- ============================================================================
-- 189 · 盲盒保底与天灾奖池合并（P0-4 / P1-8）
-- ----------------------------------------------------------------------------
-- 问题：
--   160 的 pet_open_egg 实现了「4% 起、每抽 +4%、连败 7 次第 8 抽强制」的保底，
--   164 重写 pet_open_egg 时改成了固定 8% 神话 + 8% 天灾，并且不再读写
--   pet_blind_pity、不再写 pet_egg_log 的 is_mythic / pity_forced / rate_before /
--   streak_before。线上实测 pet_get_pity.total_draws 恒为 0、history 却已有开蛋记录。
--
-- 本脚本合并两版口径（只改盲盒；指定蛋逻辑与 164 完全一致）：
--   · 天灾档保持 8% 固定；神话档保留保底：基础 8%，每次未出神话 +4%，上限 92%，
--     连续 7 次未出神话 → 下一次强制神话（若神话池已集齐，则让位天灾/普通池）；
--   · pet_blind_pity 正常写入，pet_egg_log 恢复 4 个审计列；
--   · pet_get_pity 的 base_rate 同步改为 0.08，与开蛋概率一致。
-- 幂等：create or replace，可重复执行。
-- ============================================================================

do $$
begin
  if to_regclass('public.pet_blind_pity') is null or to_regclass('public.pet_egg_log') is null then
    raise exception '缺少 pet_blind_pity / pet_egg_log，请先确认 158 / 160 已执行';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pet_egg_log'
                    and column_name = 'is_mythic') then
    raise exception 'pet_egg_log 缺少 is_mythic 列，请先确认 160 已执行';
  end if;
end $$;

-- 旧记录器若还是 160 的 4% 基准，统一抬到合并后的 8% 基准（连败数/抽数保留）
update public.pet_blind_pity
   set mythic_rate = 0.08,
       updated_at  = now()
 where mythic_rate is not null and mythic_rate < 0.08;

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
  v_after_rate   numeric;
  v_after_streak int;
  v_total        int;
begin
  if v_class = '' or v_name = '' then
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

    -- 以实际开出的物种为准结算（神话池被停用/已集齐时，按实际档位算）
    v_mythic := (coalesce(v_sp.tier, 'normal') = 'mythic');
    v_forced := v_forced and v_mythic;

    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      v_dup := true;
    end if;

    if v_mythic then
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
        'pity_at',      c_pity_miss,
        'next_forced',  (v_after_streak >= c_pity_miss)
      ) else null end
  );
end;
$$;

revoke execute on function public.pet_open_egg(text, text, text, integer) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 保底读取：基础概率与开蛋保持一致（0.08）
-- ------------------------------------------------------------
create or replace function public.pet_get_pity(p_class text, p_student text)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  c_base_rate constant numeric := 0.08;
  c_pity_miss constant int     := 7;
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_pity  public.pet_blind_pity%rowtype;
  v_rate  numeric;
  v_streak int;
  v_hist  jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_pity from public.pet_blind_pity
   where class = v_class and student_name = v_name;

  v_rate   := greatest(coalesce(v_pity.mythic_rate, c_base_rate), c_base_rate);
  v_streak := coalesce(v_pity.miss_streak, 0);

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',   l.pet_key,
           'name',      s.name,
           'is_mythic', l.is_mythic,
           'forced',    l.pity_forced,
           'duplicated', l.duplicated,
           'created_at', l.created_at
         ) order by l.created_at desc), '[]'::jsonb)
    into v_hist
    from (
      select * from public.pet_egg_log
       where class = v_class and student_name = v_name and egg_key = 'egg:blind'
       order by created_at desc limit 10
    ) l
    left join public.pet_species s on s.pet_key = l.pet_key;

  return jsonb_build_object(
    'ok', true,
    'total_draws',   coalesce(v_pity.total_draws, 0),
    'miss_streak',   v_streak,
    'mythic_rate',   v_rate,
    'normal_rate',   1 - v_rate,
    'base_rate',     c_base_rate,
    'pity_at',       c_pity_miss,
    'next_forced',   (v_streak >= c_pity_miss),
    'draws_to_pity', greatest(0, c_pity_miss - v_streak),
    'last_result',   v_pity.last_result,
    'last_is_mythic', coalesce(v_pity.last_is_mythic, false),
    'last_forced',   coalesce(v_pity.last_forced, false),
    'updated_at',    v_pity.updated_at,
    'history',       v_hist
  );
end;
$$;

grant execute on function public.pet_get_pity(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
