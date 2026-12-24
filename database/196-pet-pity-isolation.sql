-- ============================================================================
-- 注意：结算口径（神话/天灾均重置保底）已由 198-pet-disaster-pity-reset.sql 覆盖；
--       若重跑本文件，请随后重跑 198 以恢复该口径。
-- 196 · 盲盒保底记录器（pet_blind_pity）学生间隔离加固
-- ----------------------------------------------------------------------------
-- 目标：不同学生的记录器在数据与状态上相互隔离 —— 任何读写 / 状态变更只命中
--       本人的 (class, student_name) 行，不波及其他学生，也不产生孤儿行。
--
-- 现状核对（189 已做对的，本次原样保留）：
--   · 主键 (class, student_name)：同名学生不同班各占一行；
--   · pet_open_egg 盲盒分支先 insert ... on conflict do nothing，再按主键
--     select ... for update 锁本人行，update 带 class + student_name 双条件；
--   · 指定蛋分支完全不碰记录器；
--   · pet_get_pity 只读单行 + 本人 history；pet_open_egg 已对 anon/authenticated 回收。
--
-- 本次加固（不改变概率、保底参数、记录器字段、RPC 授权边界）：
--   1. 表级权限显式收紧：revoke anon/public 对 pet_blind_pity 的一切权限
--      （原先只靠 RLS 兜底）；authenticated 教师直连策略原样保留。
--   2. pet_open_egg 增加三道隔离/一致性守卫（函数体其余部分与 189 逐字一致）：
--        a) 学生必须存在于 student_info，否则返回 no_student（不建孤儿行）；
--        b) 记录器行必须按主键命中（for update 后 not found → pity_unavailable）；
--        c) update 必须命中本学生这一行（returning total_draws 为 null → pity_unavailable）。
--   3. 末尾自检：主键、RLS、anon 无表权限、无 anon 策略、内部函数 anon 不可执行、
--      pet_get_pity 仍对 anon 开放（保持既有学生端调用边界）。
--
-- 与既有规则的冲突点（本脚本不擅自改动，见交付说明）：
--   · pet_get_pity 以明文 p_class/p_student 标识身份（学生端无登录），知道班级+姓名
--     即可读该生记录器 —— 既有身份模型，P0-3 要求保持原样；未改。
--   · authenticated 教师策略为 for all using(true)：教师账号可读写全表 —— 既有
--     教师直连边界；未收紧。
--
-- 幂等：可重复执行（create or replace + 条件索引 + 权限语句）。
-- 执行顺序：必须在 189 之后执行（本脚本重定义 pet_open_egg，覆盖为 189 版 + 守卫）。
-- ============================================================================

-- 0. 前置检查：189 的记录器函数与表必须在位
do $$
begin
  if to_regclass('public.pet_blind_pity') is null then
    raise exception '缺少 public.pet_blind_pity，请先执行 160-pet-seed-pity.sql';
  end if;
  if to_regprocedure('public.pet_open_egg(text,text,text,integer)') is null then
    raise exception '缺少 public.pet_open_egg，请先执行 189-pet-blind-pity-merge.sql';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pet_blind_pity'
                    and column_name = 'miss_streak') then
    raise exception 'pet_blind_pity 缺少 miss_streak 列，请先确认 160 已执行';
  end if;
end $$;

-- 1. 记录器主键 (class, student_name) 必须存在（on conflict 的目标与隔离的根基）
do $$
begin
  if not exists (
    select 1
      from pg_constraint c
     where c.conrelid = 'public.pet_blind_pity'::regclass
       and c.contype in ('p', 'u')
       and (select array_agg(a.attname::text order by k.ord)
              from unnest(c.conkey) with ordinality as k(attnum, ord)
              join pg_attribute a on a.attrelid = c.conrelid and a.attnum = k.attnum)
           = array['class', 'student_name']
  ) then
    create unique index if not exists pet_blind_pity_class_student_uidx
      on public.pet_blind_pity(class, student_name);
  end if;
end $$;

-- 2. 表级权限：anon 不再有任何直连权限（原先仅靠 RLS 拦截）；教师（authenticated）直连边界不变
revoke all on table public.pet_blind_pity from public, anon;
grant select, insert, update, delete on table public.pet_blind_pity to authenticated;

-- 3. pet_open_egg：189 版 + 三道隔离守卫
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
        'pity_at',      c_pity_miss,
        'next_forced',  (v_after_streak >= c_pity_miss)
      ) else null end
  );
end;
$$;

revoke execute on function public.pet_open_egg(text, text, text, integer) from public, anon, authenticated;

-- 4. 自检：隔离边界必须成立，否则直接报错（不悄悄放行）
do $$
declare
  v_rls  boolean;
  v_pol  int;
begin
  select c.relrowsecurity into v_rls
    from pg_class c where c.oid = 'public.pet_blind_pity'::regclass;
  if not coalesce(v_rls, false) then
    raise exception 'pet_blind_pity 未开启 RLS';
  end if;

  if has_table_privilege('anon', 'public.pet_blind_pity', 'select')
     or has_table_privilege('anon', 'public.pet_blind_pity', 'insert')
     or has_table_privilege('anon', 'public.pet_blind_pity', 'update')
     or has_table_privilege('anon', 'public.pet_blind_pity', 'delete') then
    raise exception 'anon 仍持有 pet_blind_pity 表权限，隔离未收紧';
  end if;

  if not has_table_privilege('authenticated', 'public.pet_blind_pity', 'select')
     or not has_table_privilege('authenticated', 'public.pet_blind_pity', 'update') then
    raise exception 'authenticated 失去教师直连权限，权限边界被误改';
  end if;

  select count(*) into v_pol
    from pg_policies
   where schemaname = 'public' and tablename = 'pet_blind_pity'
     and 'anon' = any(roles);
  if v_pol > 0 then
    raise exception 'pet_blind_pity 存在 anon 策略，隔离未收紧';
  end if;

  if has_function_privilege('anon', 'public.pet_open_egg(text,text,text,integer)', 'execute') then
    raise exception 'anon 可执行内部函数 pet_open_egg';
  end if;

  if not has_function_privilege('anon', 'public.pet_get_pity(text,text)', 'execute') then
    raise exception 'anon 失去 pet_get_pity 执行权限，学生端边界被误改';
  end if;
end $$;

notify pgrst, 'reload schema';
