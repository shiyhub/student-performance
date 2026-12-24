-- 203 · 净化版天灾按天灾处理（统一天灾档口径 + 数据兜底）
-- ---------------------------------------------------------------------------
-- 口径（用户 2026-12-24 确认）：
--   · 天灾档 = 所有 tier='disaster' 的启用物种：灾厄版（dis-*，灾厄虚空混沌…）与
--     净化版（hundun / qiongqi2 / taowu / taotie / xiangliu / fei，净化虚空混沌…）
--     同属「天灾」档，共享 disaster_weight 权重、同享隐藏命中与保底清零。
--   · 命中净化版天灾：计为命中隐藏档 → miss_streak 清零、rate 回到 base_rate；
--     解码只显示「稀有/天灾档」(rare:true, tier='disaster')，不露名字与图片；
--     孵化 is_hidden=true、is_mythic=false、pity.reset=true。
--   · 抽取池按「档位 tier」判定，不再依赖 is_hidden 标记：
--       隐藏档（mythic / disaster）→ enabled 且 tier = 档位（含净化版）
--       普通档 → enabled 且 not is_hidden 且 tier='normal'
--     decode / hatch 的隐藏展示判定同样按档位，避免某些行 is_hidden 漂移后
--     净化版天灾被当成普通宠露名或进不了隐藏池。
--   · 202 底部注释「净化版天灾两池都不进」作废，以本文件为准；本文件幂等，可重复执行。
-- ---------------------------------------------------------------------------

-- 1. 数据兜底：6 只净化版天灾必须 隐藏 + 启用 + 天灾档（不删任何已拥有宠物）--------
update public.pet_species
   set is_hidden = true,
       enabled   = true
 where pet_key in ('hundun', 'qiongqi2', 'taowu', 'taotie', 'xiangliu', 'fei')
   and tier = 'disaster'
   and (is_hidden is distinct from true or enabled is distinct from true);

-- 同时也兜住其它 tier='disaster' 的物种：天灾档一律隐藏
update public.pet_species
   set is_hidden = true
 where tier = 'disaster'
   and is_hidden is distinct from true;

-- 2. 抽签函数：隐藏档池按 tier 判定（净化版天灾进入天灾档池）-----------------------
-- 注意：新函数体由 202 原文改写，只把隐藏档池条件 s.enabled and s.is_hidden
--       换成 s.enabled and coalesce(s.tier,'normal') in ('mythic','disaster')。
create or replace function public.pet_pity_draw(
  p_class text,
  p_student text,
  p_ref_type text,
  p_ref_id uuid,
  p_fixed_key text default null,
  p_fixed_forced boolean default false
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_ref_type text := coalesce(nullif(btrim(coalesce(p_ref_type, '')), ''), 'blind_egg');
  v_fixed text := nullif(btrim(coalesce(p_fixed_key, '')), '');

  v_base numeric := 0.08;
  v_step numeric := 0.04;
  v_hard int := 8;
  v_mw   numeric := 1;
  v_dw   numeric := 1;

  v_pity public.pet_blind_pity%rowtype;
  v_exist public.pet_pity_draw_log%rowtype;
  v_count_before int := 0;
  v_total_before int := 0;
  v_rate numeric := 0.08;
  v_forced boolean := false;
  v_hit boolean := false;
  v_band text := null;
  v_other text := null;
  v_pick text := null;
  v_sp public.pet_species%rowtype;
  v_tier text := 'normal';
  v_count_after int := 0;
  v_rate_after numeric := 0.08;
  v_total_after int := 0;
  v_log_id uuid;
  v_is_mythic boolean := false;
  v_source text := 'draw';
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 幂等快路径：同一 ref 已结算过直接返回（不加锁也安全，因为日志只插不改）
  select * into v_exist from public.pet_pity_draw_log
   where ref_type = v_ref_type and ref_id = p_ref_id;
  if v_exist.id is not null then
    return jsonb_build_object(
      'ok', true, 'already', true, 'draw_id', v_exist.id,
      'pet_key', v_exist.pet_key, 'tier', v_exist.tier, 'band', v_exist.band,
      'hit', v_exist.hit_tier, 'forced', v_exist.forced,
      'count_before', v_exist.count_before, 'count_after', v_exist.count_after,
      'rate_before', v_exist.rate_before, 'rate_after', v_exist.rate_after,
      'total_before', v_exist.total_before, 'total_after', v_exist.total_after,
      'source', v_exist.source
    );
  end if;

  -- 取配置（缺行用默认值兜底，语义与表默认一致）
  select base_rate, step_rate, hard_pity, mythic_weight, disaster_weight
    into v_base, v_step, v_hard, v_mw, v_dw
    from public.pet_pity_config where id = 1;
  v_base := coalesce(v_base, 0.08);
  v_step := coalesce(v_step, 0.04);
  v_hard := coalesce(v_hard, 8);
  v_mw   := coalesce(v_mw, 1);
  v_dw   := coalesce(v_dw, 1);
  if v_mw + v_dw <= 0 then
    return jsonb_build_object('ok', false, 'reason', 'bad_config');
  end if;

  -- 每名学生独立记录器：确保行存在（初始 0 / 0.08）
  insert into public.pet_blind_pity(class, student_name, total_draws, miss_streak, mythic_rate)
  values (v_class, v_name, 0, 0, v_base)
  on conflict (class, student_name) do nothing;

  -- 行锁串行化同一学生的所有抽签
  select * into v_pity from public.pet_blind_pity
   where class = v_class and student_name = v_name
   for update;
  if v_pity.class is null then
    return jsonb_build_object('ok', false, 'reason', 'pity_unavailable');
  end if;

  -- 行锁内再查一次台账（防止并发同 ref 都通过快路径）
  select * into v_exist from public.pet_pity_draw_log
   where ref_type = v_ref_type and ref_id = p_ref_id;
  if v_exist.id is not null then
    return jsonb_build_object(
      'ok', true, 'already', true, 'draw_id', v_exist.id,
      'pet_key', v_exist.pet_key, 'tier', v_exist.tier, 'band', v_exist.band,
      'hit', v_exist.hit_tier, 'forced', v_exist.forced,
      'count_before', v_exist.count_before, 'count_after', v_exist.count_after,
      'rate_before', v_exist.rate_before, 'rate_after', v_exist.rate_after,
      'total_before', v_exist.total_before, 'total_after', v_exist.total_after,
      'source', v_exist.source
    );
  end if;

  v_count_before := greatest(0, coalesce(v_pity.miss_streak, 0));
  v_total_before := greatest(0, coalesce(v_pity.total_draws, 0));
  -- 概率按「抽取前计数」确定，封顶 100%
  v_rate := least(1.0::numeric, greatest(0.0::numeric, v_base + v_step * v_count_before));

  if v_fixed is not null then
    -- 旧蛋补记账：物种已定，只按档位结算
    v_pick := v_fixed;
    v_forced := false;
    v_source := 'legacy_settle';
  else
    -- 强制保底优先于随机概率
    v_forced := (v_count_before >= v_hard);
    if v_forced then
      v_hit := true;
    else
      v_hit := (random() < v_rate);
    end if;

    if v_hit then
      -- 隐藏档内按权重选神话 / 天灾
      if v_dw <= 0 then
        v_band := 'mythic';
      elsif v_mw <= 0 then
        v_band := 'disaster';
      elsif random() < (v_mw / (v_mw + v_dw)) then
        v_band := 'mythic';
      else
        v_band := 'disaster';
      end if;
      v_other := case when v_band = 'mythic' then 'disaster' else 'mythic' end;

      -- 档内优先未拥有，其次该档任意（允许重复 → 孵化时折算粮食，保证命中必为隐藏）
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
         and coalesce(s.tier, 'normal') = v_band
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
      if v_pick is null then
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
           and coalesce(s.tier, 'normal') = v_band
         order by random() limit 1;
      end if;
      -- 本档无可用物种 → 另一隐藏档（权重仅决定首选倾向，不改变总概率）
      if v_pick is null then
        v_band := v_other;
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
           and coalesce(s.tier, 'normal') = v_band
           and not exists (select 1 from public.pet_owned o
                            where o.class = v_class and o.student_name = v_name
                              and o.pet_key = s.pet_key)
         order by random() limit 1;
        if v_pick is null then
          select s.pet_key into v_pick
            from public.pet_species s
           where s.enabled and coalesce(s.tier, 'normal') in ('mythic', 'disaster')
             and coalesce(s.tier, 'normal') = v_band
           order by random() limit 1;
        end if;
      end if;
      -- 两档都没有任何启用物种：退回普通池，按未命中处理
      if v_pick is null then
        v_hit := false;
        v_band := null;
      end if;
    end if;

    if v_pick is null then
      -- 普通池：只取 tier=normal 且非隐藏（排除净化版天灾等 tier=disaster 的非隐藏物种）
      select s.pet_key into v_pick
        from public.pet_species s
       where s.enabled and not s.is_hidden
         and coalesce(s.tier, 'normal') = 'normal'
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
      if v_pick is null then
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and not s.is_hidden
           and coalesce(s.tier, 'normal') = 'normal'
         order by random() limit 1;
      end if;
      if v_pick is null then
        return jsonb_build_object('ok', false, 'reason', 'bad_item');
      end if;
    end if;
  end if;

  select * into v_sp from public.pet_species where pet_key = v_pick;
  if v_sp.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;
  v_tier := coalesce(v_sp.tier, 'normal');
  -- 以实际物种档位判定是否命中隐藏档（神话/天灾），只有命中才清零
  v_hit := (v_tier in ('mythic', 'disaster'));
  if v_hit then
    v_band := v_tier;
  else
    v_band := null;
  end if;
  v_is_mythic := (v_tier = 'mythic');

  if v_hit then
    v_count_after := 0;
    v_rate_after := least(1.0::numeric, greatest(0.0::numeric, v_base));
  else
    v_count_after := v_count_before + 1;
    v_rate_after := least(1.0::numeric, greatest(0.0::numeric, v_base + v_step * v_count_after));
  end if;
  v_total_after := v_total_before + 1;

  -- 先写台账（唯一约束兜底）；若并发冲突则返回已有记录，不重复更新记录器
  insert into public.pet_pity_draw_log(
    class, student_name, ref_type, ref_id, pet_key, tier, band, hit_tier, forced,
    count_before, count_after, rate_before, rate_after, total_before, total_after, source
  ) values (
    v_class, v_name, v_ref_type, p_ref_id, v_pick, v_tier, v_band,
    v_hit, (v_hit and v_forced),
    v_count_before, v_count_after, v_rate, v_rate_after, v_total_before, v_total_after, v_source
  )
  on conflict (ref_type, ref_id) do nothing
  returning id into v_log_id;

  if v_log_id is null then
    select * into v_exist from public.pet_pity_draw_log
     where ref_type = v_ref_type and ref_id = p_ref_id;
    return jsonb_build_object(
      'ok', true, 'already', true, 'draw_id', v_exist.id,
      'pet_key', v_exist.pet_key, 'tier', v_exist.tier, 'band', v_exist.band,
      'hit', v_exist.hit_tier, 'forced', v_exist.forced,
      'count_before', v_exist.count_before, 'count_after', v_exist.count_after,
      'rate_before', v_exist.rate_before, 'rate_after', v_exist.rate_after,
      'total_before', v_exist.total_before, 'total_after', v_exist.total_after
    );
  end if;

  update public.pet_blind_pity
     set total_draws    = v_total_after,
         miss_streak    = v_count_after,
         mythic_rate    = v_rate_after,
         last_result    = v_pick,
         last_is_mythic = v_is_mythic,
         last_forced    = (v_hit and v_forced),
         updated_at     = now()
   where class = v_class and student_name = v_name;

  return jsonb_build_object(
    'ok', true, 'already', false, 'draw_id', v_log_id,
    'pet_key', v_pick, 'name', v_sp.name, 'tier', v_tier, 'band', v_band,
    'hit', v_hit, 'forced', (v_hit and v_forced),
    'count_before', v_count_before, 'count_after', v_count_after,
    'rate_before', v_rate, 'rate_after', v_rate_after,
    'total_before', v_total_before, 'total_after', v_total_after,
    'source', v_source
  );
end;
$$;

revoke execute on function public.pet_pity_draw(text, text, text, uuid, text, boolean) from public, anon, authenticated;

-- 3. 解码：隐藏判定按档位（清洗净化版天灾绝不露名/图）----------------------------
create or replace function public.pet_egg_decode(
  p_class text,
  p_student text,
  p_egg_id uuid
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_egg   public.pet_egg_item%rowtype;
  v_sp    public.pet_species%rowtype;
  v_dec   int := 0;
  v_preset jsonb;
  v_already boolean := false;
  v_hidden boolean := false;
  v_revealed_at timestamptz;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_egg from public.pet_egg_item
   where id = p_egg_id and class = v_class and student_name = v_name
   for update;
  if v_egg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_egg');
  end if;
  if not v_egg.is_blind then
    return jsonb_build_object('ok', false, 'reason', 'not_blind');
  end if;
  if v_egg.status <> 'waiting' then
    return jsonb_build_object('ok', false, 'reason', 'already_used');
  end if;

  select qty into v_dec from public.pet_bag_item
   where class = v_class and student_name = v_name and item_key = 'decoder';
  if coalesce(v_dec, 0) < 1 then
    return jsonb_build_object('ok', false, 'reason', 'no_decoder');
  end if;

  -- 买蛋时已定种；这里只是兜底确保（旧蛋/异常数据）。幂等，不重复计数。
  v_preset := public.pet_egg_ensure_preset(v_egg.id);
  if not coalesce((v_preset->>'ok')::boolean, false) then
    return v_preset;
  end if;

  select * into v_egg from public.pet_egg_item where id = p_egg_id;
  select * into v_sp from public.pet_species where pet_key = v_egg.preset_key;
  if v_sp.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;
  v_hidden := coalesce(v_sp.tier, 'normal') in ('mythic', 'disaster') or coalesce(v_sp.is_hidden, false);

  if v_egg.reveal_key is null or btrim(v_egg.reveal_key) = '' then
    update public.pet_egg_item
       set reveal_key = v_egg.preset_key,
           revealed_at = now()
     where id = v_egg.id
     returning revealed_at into v_revealed_at;
  else
    v_already := true;
    v_revealed_at := v_egg.revealed_at;
  end if;

  -- 隐藏款只告诉「稀有/档位」，不露名字与图片；普通款直接告知物种
  return jsonb_build_object(
    'ok', true,
    'img',      case when v_hidden then '' else coalesce(v_sp.baby_img, '') end,
    'name',     case when v_hidden then '' else coalesce(v_sp.name, '') end,
    'rare',     v_hidden,
    'tier',     coalesce(v_sp.tier, 'normal'),
    'egg_id',   v_egg.id,
    'already',  v_already,
    'pet_key',  case when v_hidden then null else v_sp.pet_key end,
    'revealed_at', v_revealed_at
  );
end;
$$;

grant execute on function public.pet_egg_decode(text, text, uuid) to anon, authenticated;

-- 4. 发奖：is_hidden 标记按档位 -------------------------------------------------
create or replace function public.pet_hatch_commit(
  p_class text,
  p_student text,
  p_egg_key text,
  p_pick text,
  p_cost int,
  p_pity jsonb default null
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_egg_key text := btrim(coalesce(p_egg_key, ''));
  v_pick text := btrim(coalesce(p_pick, ''));
  v_cost int := greatest(0, coalesce(p_cost, 0));
  v_blind boolean := (v_egg_key = 'egg:blind');
  v_sp public.pet_species%rowtype;
  v_hidden boolean := false;
  v_dup boolean := false;
  v_comp int := 0;
  v_bal int;
  v_log uuid;
  v_log_id uuid;
  v_tier text := 'normal';
  v_forced boolean := false;
  v_rate_before numeric := null;
  v_streak_before int := null;
  v_pity_obj jsonb := null;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  select * into v_sp from public.pet_species where pet_key = v_pick;
  if v_sp.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;
  v_tier := coalesce(v_sp.tier, 'normal');
  v_hidden := coalesce(v_tier, 'normal') in ('mythic', 'disaster') or coalesce(v_sp.is_hidden, false);

  perform public.pet_food_ensure(v_class, v_name);

  if exists (select 1 from public.pet_owned
              where class = v_class and student_name = v_name and pet_key = v_pick) then
    v_dup := true;
  else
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
  end if;

  if v_dup then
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

  if v_blind then
    if p_pity is not null then
      v_forced := coalesce((p_pity->>'forced')::boolean, false);
      v_rate_before := nullif(p_pity->>'rate_before', '')::numeric;
      v_streak_before := nullif(p_pity->>'streak_before', '')::int;
      v_log_id := nullif(p_pity->>'draw_id', '')::uuid;
      v_pity_obj := jsonb_build_object(
        'draw_id',      p_pity->>'draw_id',
        'total_draws',  (p_pity->>'total_after')::int,
        'miss_streak',  (p_pity->>'count_after')::int,
        'mythic_rate',  (p_pity->>'rate_after')::numeric,
        'normal_rate',  1 - (p_pity->>'rate_after')::numeric,
        'rate_before',  (p_pity->>'rate_before')::numeric,
        'streak_before',(p_pity->>'count_before')::int,
        'forced',       v_forced,
        'reset',        (v_tier in ('mythic', 'disaster')),
        'pity_at',      coalesce((select hard_pity from public.pet_pity_config where id = 1), 8),
        'next_forced',  ((p_pity->>'count_after')::int >= coalesce((select hard_pity from public.pet_pity_config where id = 1), 8))
      );
    end if;
  end if;

  insert into public.pet_egg_log(class, student_name, egg_key, pet_key, is_hidden, duplicated, cost,
                                 is_mythic, pity_forced, rate_before, streak_before)
  values (v_class, v_name, v_egg_key, v_pick, v_hidden, v_dup, v_cost,
          (v_tier = 'mythic'),
          case when v_blind then v_forced else false end,
          case when v_blind then v_rate_before else null end,
          case when v_blind then v_streak_before else null end)
  returning id into v_log;

  return jsonb_build_object(
    'ok', true,
    'log_id', v_log,
    'pity_draw_id', v_log_id,
    'pet_key', v_pick,
    'name', v_sp.name,
    'is_hidden', v_hidden,
    'is_mythic', (v_tier = 'mythic'),
    'duplicated', v_dup,
    'food_compensation', v_comp,
    'pity', v_pity_obj
  );
end;
$$;

revoke execute on function public.pet_hatch_commit(text, text, text, text, int, jsonb) from public, anon, authenticated;

-- 5. 自检 ---------------------------------------------------------------------
do $$
declare
  v_cnt int;
  v_src text;
  v_bad text;
begin
  -- 净化版 6 只：必须 tier='disaster' + is_hidden + enabled
  select string_agg(pet_key, ',') into v_bad
    from public.pet_species
   where pet_key in ('hundun', 'qiongqi2', 'taowu', 'taotie', 'xiangliu', 'fei')
     and not (coalesce(tier,'normal') = 'disaster' and is_hidden and enabled);
  if v_bad is not null then
    raise exception '203: 净化版天灾数据不符（需 disaster + hidden + enabled）：%', v_bad;
  end if;
  select count(*) into v_cnt
    from public.pet_species
   where pet_key in ('hundun', 'qiongqi2', 'taowu', 'taotie', 'xiangliu', 'fei');
  if v_cnt <> 6 then
    raise exception '203: 净化版天灾物种数量应为 6，实际 %', v_cnt;
  end if;
  -- 所有天灾档物种一律隐藏
  select string_agg(pet_key, ',') into v_bad
    from public.pet_species where tier = 'disaster' and not is_hidden;
  if v_bad is not null then
    raise exception '203: 存在非隐藏的天灾档物种：%', v_bad;
  end if;

  -- 函数体：隐藏池按 tier 判定；decode/hatch 隐藏判定按档位
  select prosrc into v_src from pg_proc where oid = 'public.pet_pity_draw(text,text,text,uuid,text,boolean)'::regprocedure;
  if position('s.enabled and s.is_hidden' in v_src) > 0 then
    raise exception '203: pet_pity_draw 仍按 is_hidden 过滤隐藏池';
  end if;
  if position('in (''mythic'', ''disaster'')' in v_src) = 0 then
    raise exception '203: pet_pity_draw 未按档位（mythic/disaster）过滤隐藏池';
  end if;
  select prosrc into v_src from pg_proc where oid = 'public.pet_egg_decode(text,text,uuid)'::regprocedure;
  if position('in (''mythic'', ''disaster'')' in v_src) = 0 then
    raise exception '203: pet_egg_decode 隐藏判定未按档位';
  end if;
  select prosrc into v_src from pg_proc where oid = 'public.pet_hatch_commit(text,text,text,text,integer,jsonb)'::regprocedure;
  if position('in (''mythic'', ''disaster'')' in v_src) = 0 then
    raise exception '203: pet_hatch_commit is_hidden 未按档位';
  end if;

  -- 权限沿用 202：anon 不可执行内部抽签/发奖函数
  if has_function_privilege('anon', 'public.pet_pity_draw(text,text,text,uuid,text,boolean)', 'execute')
     or has_function_privilege('anon', 'public.pet_hatch_commit(text,text,text,text,integer,jsonb)', 'execute')
     or has_function_privilege('anon', 'public.pet_egg_ensure_preset(uuid)', 'execute') then
    raise exception '203: anon 不应对内部函数有执行权限';
  end if;
  if not has_function_privilege('anon', 'public.pet_egg_decode(text,text,uuid)', 'execute') then
    raise exception '203: anon 应可执行 pet_egg_decode';
  end if;
end;
$$;

notify pgrst, 'reload schema';
