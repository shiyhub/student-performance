-- 202 · 宠物盲盒抽奖引擎重构（合并隐藏档 + 统一保底 + 买蛋后台定种 + 每蛋只计一次）
-- ---------------------------------------------------------------------------
-- 背景（2026-12-24 审计结论）：
--   · 旧版把「神话」与「天灾」各自按 8% 抽，且保底记录器只在孵化时被
--     pet_open_egg 读写；基因解码仪 pet_egg_decode 自己抽种、写 reveal_key，
--     到孵化时 5 参 pet_open_egg 按 reveal_key 直出，不再走记录器 →
--     「用解码仪」的蛋绕开保底，连续未命中计数也不会被消耗/第 9 抽强制失效。
--   · 需求口径：
--       1. 神话 + 天灾 = 同一「隐藏档」，合计初始概率 8%（不再各 8% 叠加）；
--          档内两者相对权重可配置（pet_pity_config.mythic_weight / disaster_weight）。
--       2. 本次抽取概率按抽取前计数 count 确定：
--              rate = min(1.0, base_rate + step_rate * count)   -- 默认 0.08 + 0.04*count
--          未命中隐藏档 → count + 1；命中任意神话/天灾 → count 清 0。
--       3. 每名学生独立计数，初始 0；连续 8 次未命中后，第 9 次强制命中隐藏档
--          （即 count_before >= hard_pity(=8) 时 forced，强制优先于随机）。
--       4. 概率封顶 100%。
--       5. 盲盒蛋「买蛋瞬间」由后台完成抽种（写入 pet_egg_item.preset_* 与
--          pet_pity_draw_log）；解码仪只负责揭示，孵化只负责发奖，均不再抽签、
--          不重复计数。每个蛋以 (ref_type='blind_egg', ref_id=egg_id) 唯一约束保证只计一次。
--       6. 并发：同一学生所有抽取串行化在 pet_blind_pity 行锁（SELECT ... FOR UPDATE）
--          上；同一颗蛋的预置/解码/孵化序化在 pet_egg_item 行锁上；
--          幂等：重复调用返回已有结果（already=true），不会重复计数或清 0。
--       7. 持久化：计数、日志全部在 Postgres 表（pet_blind_pity / pet_pity_draw_log），
--          函数无内存态；数据库/接口重启后状态不丢。
--
-- 结构：
--   A. 配置表 pet_pity_config（1 行）
--   B. 抽奖台账 pet_pity_draw_log（唯一 ref 约束，幂等/审计）
--   C. pet_egg_item 预置列 preset_key/preset_tier/preset_*（买蛋时后台定种）
--   D. pet_pity_rate(count) 纯函数：rate = least(1, base + step*count)
--   E. pet_pity_draw(class, student, ref_type, ref_id [, fixed_key, fixed_forced])
--        —— 唯一抽签+结算+台账函数（买蛋触发器、旧蛋补算共用）
--   F. pet_egg_ensure_preset(egg_id) —— 幂等确保有 preset（旧蛋兼容：已 reveal_key 的走结算不重抽）
--   G. 触发器 trg_pet_egg_preset：AFTER INSERT ON pet_egg_item（is_blind）→ 买蛋瞬间抽种
--   H. pet_egg_decode 重写：只揭示 preset，不碰记录器
--   I. pet_bag_hatch 重写：按 preset 发奖；pet_open_egg_preset 内部函数
--   J. 旧 pet_open_egg(4/5 参) 重定义：指定蛋保留，盲盒拒绝（禁止绕过记录器）
--   K. pet_get_pity 重定义：按新口径展示
--   L. 自检
-- ---------------------------------------------------------------------------

-- A. 配置表 -----------------------------------------------------------------
create table if not exists public.pet_pity_config (
  id             int primary key check (id = 1),
  base_rate      numeric not null default 0.08 check (base_rate >= 0 and base_rate <= 1),
  step_rate      numeric not null default 0.04 check (step_rate >= 0),
  hard_pity      int     not null default 8    check (hard_pity >= 1 and hard_pity <= 1000),
  mythic_weight  numeric not null default 1    check (mythic_weight >= 0),
  disaster_weight numeric not null default 1   check (disaster_weight >= 0),
  updated_at     timestamptz not null default now(),
  constraint pet_pity_config_weights_chk check (mythic_weight + disaster_weight > 0)
);
insert into public.pet_pity_config(id) values (1) on conflict (id) do nothing;

alter table public.pet_pity_config enable row level security;
drop policy if exists pet_pity_config_teacher on public.pet_pity_config;
create policy pet_pity_config_teacher on public.pet_pity_config
  for all to authenticated using (true) with check (true);
revoke all on public.pet_pity_config from public, anon;
grant select, insert, update, delete on public.pet_pity_config to authenticated;

-- B. 抽奖台账 ---------------------------------------------------------------
create table if not exists public.pet_pity_draw_log (
  id            uuid primary key default gen_random_uuid(),
  class         text not null,
  student_name  text not null,
  ref_type      text not null default 'blind_egg',
  ref_id        uuid not null,
  pet_key       text not null,
  tier          text not null default 'normal',
  band          text,
  hit_tier      boolean not null default false,
  forced        boolean not null default false,
  count_before  int not null,
  count_after   int not null,
  rate_before   numeric not null,
  rate_after    numeric not null,
  total_before  int not null,
  total_after   int not null,
  source        text not null default 'draw',
  created_at    timestamptz not null default now(),
  constraint pet_pity_draw_ref_uk unique (ref_type, ref_id)
);
alter table public.pet_pity_draw_log enable row level security;
drop policy if exists pet_pity_draw_log_teacher on public.pet_pity_draw_log;
create policy pet_pity_draw_log_teacher on public.pet_pity_draw_log
  for all to authenticated using (true) with check (true);
revoke all on public.pet_pity_draw_log from public, anon;
grant select, insert, update, delete on public.pet_pity_draw_log to authenticated;

-- C. 蛋预置列 ---------------------------------------------------------------
alter table public.pet_egg_item add column if not exists preset_key          text;
alter table public.pet_egg_item add column if not exists preset_tier         text;
alter table public.pet_egg_item add column if not exists preset_at           timestamptz;
alter table public.pet_egg_item add column if not exists preset_forced       boolean not null default false;
alter table public.pet_egg_item add column if not exists preset_rate         numeric;
alter table public.pet_egg_item add column if not exists preset_rate_after   numeric;
alter table public.pet_egg_item add column if not exists preset_count_before int;
alter table public.pet_egg_item add column if not exists preset_count_after  int;
alter table public.pet_egg_item add column if not exists preset_draw_id      uuid;

-- D. 概率公式（纯函数，按抽取前计数）----------------------------------------
create or replace function public.pet_pity_rate(p_count int)
returns numeric
language sql
stable
security definer
set search_path to 'public'
as $$
  select least(1.0::numeric,
               greatest(0.0::numeric,
                 coalesce((select base_rate from public.pet_pity_config where id = 1), 0.08)
                 + coalesce((select step_rate from public.pet_pity_config where id = 1), 0.04)
                   * greatest(0, coalesce(p_count, 0))));
$$;

-- E. 唯一抽签 + 结算 + 台账 ------------------------------------------------
-- p_fixed_key：非空时不做随机，按给定物种结算（仅用于旧蛋已 reveal_key 的补记账，
--               以及内部测试/迁移回填）；否则按统一隐藏档规则抽签。
-- 并发：
--   1) 先 INSERT ... ON CONFLICT DO NOTHING 保证行存在；
--   2) SELECT ... FOR UPDATE 锁住该学生记录器行（同一学生所有抽签在此串行）；
--   3) 拿到锁后再次查台账（READ COMMITTED 下能看到刚刚提交的并发结果）→ 幂等返回；
--   4) 台账 unique(ref_type, ref_id) 最后兜底，绝不可能重复计数。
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
       where s.enabled and s.is_hidden
         and coalesce(s.tier, 'normal') = v_band
         and not exists (select 1 from public.pet_owned o
                          where o.class = v_class and o.student_name = v_name
                            and o.pet_key = s.pet_key)
       order by random() limit 1;
      if v_pick is null then
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and s.is_hidden
           and coalesce(s.tier, 'normal') = v_band
         order by random() limit 1;
      end if;
      -- 本档无可用物种 → 另一隐藏档（权重仅决定首选倾向，不改变总概率）
      if v_pick is null then
        v_band := v_other;
        select s.pet_key into v_pick
          from public.pet_species s
         where s.enabled and s.is_hidden
           and coalesce(s.tier, 'normal') = v_band
           and not exists (select 1 from public.pet_owned o
                            where o.class = v_class and o.student_name = v_name
                              and o.pet_key = s.pet_key)
         order by random() limit 1;
        if v_pick is null then
          select s.pet_key into v_pick
            from public.pet_species s
           where s.enabled and s.is_hidden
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

-- F. 幂等确保蛋有预置物种 ----------------------------------------------------
--   · 新蛋：触发器在买蛋时已写好 preset_*，这里直接返回已有结果；
--   · 旧蛋（迁移前买的）：
--       - 已有 reveal_key（旧解码器定的种）→ 不重抽，按该物种做一次结算补记账；
--       - 既无 preset 也无 reveal_key → 走一次正常抽取（含保底），只计一次。
create or replace function public.pet_egg_ensure_preset(p_egg_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_egg public.pet_egg_item%rowtype;
  v_res jsonb;
  v_fixed text := null;
  v_tier text;
  v_log public.pet_pity_draw_log%rowtype;
begin
  select * into v_egg from public.pet_egg_item where id = p_egg_id for update;
  if v_egg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_egg');
  end if;
  if not v_egg.is_blind then
    return jsonb_build_object('ok', false, 'reason', 'not_blind');
  end if;
  if v_egg.preset_key is not null and btrim(v_egg.preset_key) <> '' then
    return jsonb_build_object('ok', true, 'already', true, 'egg_id', v_egg.id,
      'pet_key', v_egg.preset_key, 'tier', v_egg.preset_tier,
      'forced', v_egg.preset_forced, 'draw_id', v_egg.preset_draw_id);
  end if;

  if v_egg.reveal_key is not null and btrim(v_egg.reveal_key) <> '' then
    v_fixed := btrim(v_egg.reveal_key);
  end if;

  v_res := public.pet_pity_draw(v_egg.class, v_egg.student_name, 'blind_egg', v_egg.id, v_fixed, false);
  if not coalesce((v_res->>'ok')::boolean, false) then
    return v_res;
  end if;

  select * into v_log from public.pet_pity_draw_log where id = (v_res->>'draw_id')::uuid;

  update public.pet_egg_item
     set preset_key          = v_log.pet_key,
         preset_tier         = v_log.tier,
         preset_at           = coalesce(v_egg.preset_at, now()),
         preset_forced       = v_log.forced,
         preset_rate         = v_log.rate_before,
         preset_rate_after   = v_log.rate_after,
         preset_count_before = v_log.count_before,
         preset_count_after  = v_log.count_after,
         preset_draw_id      = v_log.id
   where id = v_egg.id;

  return v_res || jsonb_build_object('already', coalesce((v_res->>'already')::boolean, false) and v_log.id is not null);
end;
$$;

revoke execute on function public.pet_egg_ensure_preset(uuid) from public, anon, authenticated;

-- G. 买蛋瞬间后台抽种：AFTER INSERT 触发器 -----------------------------------
create or replace function public.pet_egg_preset_trigger()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_res jsonb;
begin
  if not NEW.is_blind then
    return NEW;
  end if;
  -- 已带 preset（例如数据修复/测试直接写入）则跳过
  if NEW.preset_key is not null and btrim(NEW.preset_key) <> '' then
    return NEW;
  end if;
  v_res := public.pet_egg_ensure_preset(NEW.id);
  if not coalesce((v_res->>'ok')::boolean, false) then
    -- 抽种失败则整笔买蛋回滚：不允许存在「没计入记录器」的盲盒蛋
    raise exception 'pet egg preset failed: %', coalesce(v_res->>'reason', 'unknown');
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_pet_egg_preset on public.pet_egg_item;
create trigger trg_pet_egg_preset
after insert on public.pet_egg_item
for each row
when (NEW.is_blind)
execute function public.pet_egg_preset_trigger();

-- H. 解码仪：只揭示 preset，不抽签、不改记录器 --------------------------------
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
  v_hidden := v_sp.is_hidden;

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

-- I1. 发奖（不碰记录器）------------------------------------------------------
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
  v_hidden := v_sp.is_hidden;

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

-- I2. 按蛋行发奖（读取 preset；不再抽签/结算记录器）---------------------------
create or replace function public.pet_open_egg_preset(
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
  v_egg public.pet_egg_item%rowtype;
  v_sp public.pet_species%rowtype;
  v_preset jsonb;
  v_log public.pet_pity_draw_log%rowtype;
  v_pick text;
  v_pity jsonb := null;
  v_meta jsonb := null;
begin
  select * into v_egg from public.pet_egg_item
   where id = p_egg_id and class = v_class and student_name = v_name
   for update;
  if v_egg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_egg');
  end if;
  if v_egg.status <> 'waiting' then
    return jsonb_build_object('ok', false, 'reason', 'already_used');
  end if;

  if v_egg.is_blind then
    -- 旧蛋兜底：未预置则补算一次并落台账；已预置直接复用，绝不重复计数
    v_preset := public.pet_egg_ensure_preset(v_egg.id);
    if not coalesce((v_preset->>'ok')::boolean, false) then
      return v_preset;
    end if;
    select * into v_egg from public.pet_egg_item where id = p_egg_id;
    v_pick := v_egg.preset_key;
    select * into v_log from public.pet_pity_draw_log where id = v_egg.preset_draw_id;
    if v_log.id is not null then
      v_meta := jsonb_build_object(
        'draw_id', v_log.id, 'forced', v_log.forced,
        'rate_before', v_log.rate_before, 'streak_before', v_log.count_before,
        'rate_after', v_log.rate_after, 'count_after', v_log.count_after,
        'total_after', v_log.total_after
      );
    end if;
  else
    v_pick := nullif(replace(v_egg.egg_key, 'egg:', ''), '');
    select * into v_sp from public.pet_species
     where pet_key = v_pick and enabled and not is_hidden;
    if v_sp.pet_key is null then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;
    if exists (select 1 from public.pet_owned
                where class = v_class and student_name = v_name and pet_key = v_pick) then
      return jsonb_build_object('ok', false, 'reason', 'owned');
    end if;
  end if;

  if v_pick is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;

  return public.pet_hatch_commit(v_class, v_name, v_egg.egg_key, v_pick, v_egg.cost, v_meta);
end;
$$;

revoke execute on function public.pet_open_egg_preset(text, text, uuid) from public, anon, authenticated;

-- I3. pet_bag_hatch 重写（保留原校验；改调 pet_open_egg_preset） ---------------
create or replace function public.pet_bag_hatch(p_class text, p_student text, p_egg_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $function$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_egg   public.pet_egg_item%rowtype;
  v_inc   int := 0;
  v_res   jsonb;
  v_left  int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  perform public.pet_lock(v_class, v_name);
  perform public.pet_bag_ensure(v_class, v_name);
  select * into v_egg from public.pet_egg_item
   where id = p_egg_id and class = v_class and student_name = v_name
   for update;
  if v_egg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_egg');
  end if;
  if v_egg.status <> 'waiting' then
    return jsonb_build_object('ok', false, 'reason', 'already_used');
  end if;
  -- 盲盒蛋：孵化时间没到不能开
  if v_egg.hatch_at is not null and v_egg.hatch_at > now() then
    v_left := greatest(0, ceil(extract(epoch from (v_egg.hatch_at - now())))::int);
    return jsonb_build_object('ok', false, 'reason', 'not_ready',
                              'remain_sec', v_left, 'hatch_at', v_egg.hatch_at);
  end if;
  -- 指定蛋：必须有星宠孵化器（永久道具，不消耗）
  if not v_egg.is_blind then
    select qty into v_inc from public.pet_bag_item
     where class = v_class and student_name = v_name and item_key = 'incubator';
    if coalesce(v_inc, 0) < 1 then
      return jsonb_build_object('ok', false, 'reason', 'no_incubator');
    end if;
  end if;

  v_res := public.pet_open_egg_preset(v_class, v_name, v_egg.id);
  if not coalesce((v_res->>'ok')::boolean, false) then
    return v_res;
  end if;

  update public.pet_egg_item
     set status = 'used',
         used_at = now()
   where id = v_egg.id;
  return v_res || jsonb_build_object('egg_id', v_egg.id, 'is_blind', v_egg.is_blind);
end;
$function$;
grant execute on function public.pet_bag_hatch(text, text, uuid) to anon, authenticated;

-- J. 旧 pet_open_egg（4/5 参）不再承担盲盒抽签：盲盒返回 blind_via_hatch_only ----
--   指定蛋仍可工作（保留给旧内部调用方）；盲盒一律走 pet_bag_hatch → preset。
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
  v_want  text := nullif(replace(v_egg, 'egg:', ''), '');
  v_sp    public.pet_species%rowtype;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if v_egg = 'egg:blind' then
    return jsonb_build_object('ok', false, 'reason', 'blind_via_hatch_only');
  end if;
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  perform public.pet_lock(v_class, v_name);
  select * into v_sp from public.pet_species
   where pet_key = v_want and enabled and not is_hidden;
  if v_sp.pet_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;
  if exists (select 1 from public.pet_owned
              where class = v_class and student_name = v_name and pet_key = v_sp.pet_key) then
    return jsonb_build_object('ok', false, 'reason', 'owned');
  end if;
  return public.pet_hatch_commit(v_class, v_name, v_egg, v_sp.pet_key, p_cost, null);
end;
$$;
revoke execute on function public.pet_open_egg(text, text, text, integer) from public, anon, authenticated;

create or replace function public.pet_open_egg(
  p_class text, p_student text, p_egg_key text, p_cost int, p_reveal_key text
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  return public.pet_open_egg(p_class, p_student, p_egg_key, p_cost);
end;
$$;
revoke execute on function public.pet_open_egg(text, text, text, integer, text) from public, anon, authenticated;

-- K. pet_get_pity 重定义（兼容旧字段，按新口径）--------------------------------
create or replace function public.pet_get_pity(p_class text, p_student text)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_pity  public.pet_blind_pity%rowtype;
  v_base numeric := coalesce((select base_rate from public.pet_pity_config where id = 1), 0.08);
  v_step numeric := coalesce((select step_rate from public.pet_pity_config where id = 1), 0.04);
  v_hard int := coalesce((select hard_pity from public.pet_pity_config where id = 1), 8);
  v_mw numeric := coalesce((select mythic_weight from public.pet_pity_config where id = 1), 1);
  v_dw numeric := coalesce((select disaster_weight from public.pet_pity_config where id = 1), 1);
  v_streak int := 0;
  v_rate numeric := 0.08;
  v_hist jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info
                  where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  select * into v_pity from public.pet_blind_pity
   where class = v_class and student_name = v_name;
  v_streak := greatest(0, coalesce(v_pity.miss_streak, 0));
  v_rate := least(1.0::numeric, greatest(0.0::numeric, v_base + v_step * v_streak));

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key', l.pet_key,
           'name', s.name,
           'is_mythic', l.is_mythic,
           'forced', l.pity_forced,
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
    'tier_rate',     v_rate,
    'normal_rate',   greatest(0, 1 - v_rate),
    'base_rate',     v_base,
    'step_rate',     v_step,
    'hard_pity',     v_hard,
    'mythic_weight', v_mw,
    'disaster_weight', v_dw,
    'pity_at',       v_hard,
    'next_forced',   (v_streak >= v_hard),
    'draws_to_pity', greatest(0, v_hard - v_streak),
    'last_result',   v_pity.last_result,
    'last_is_mythic', coalesce(v_pity.last_is_mythic, false),
    'last_forced',   coalesce(v_pity.last_forced, false),
    'updated_at',    v_pity.updated_at,
    'history',       v_hist
  );
end;
$$;
grant execute on function public.pet_get_pity(text, text) to anon, authenticated;

-- L. 自检 -------------------------------------------------------------------
do $$
declare
  v_cnt int;
  v_src text;
begin
  select count(*) into v_cnt from public.pet_pity_config where id = 1;
  if v_cnt <> 1 then raise exception '202: pet_pity_config 缺少默认行'; end if;
  if to_regprocedure('public.pet_pity_rate(integer)') is null then raise exception '202: 缺少 pet_pity_rate'; end if;
  if to_regprocedure('public.pet_pity_draw(text,text,text,uuid,text,boolean)') is null then raise exception '202: 缺少 pet_pity_draw'; end if;
  if to_regprocedure('public.pet_egg_ensure_preset(uuid)') is null then raise exception '202: 缺少 pet_egg_ensure_preset'; end if;
  if to_regprocedure('public.pet_open_egg_preset(text,text,uuid)') is null then raise exception '202: 缺少 pet_open_egg_preset'; end if;
  select count(*) into v_cnt from pg_trigger
   where tgname = 'trg_pet_egg_preset' and tgrelid = 'public.pet_egg_item'::regclass and not tgisinternal;
  if v_cnt <> 1 then raise exception '202: 缺少触发器 trg_pet_egg_preset'; end if;
  select prosrc into v_src from pg_proc where oid = 'public.pet_egg_decode(text,text,uuid)'::regprocedure;
  if position('pet_pity_draw' in v_src) > 0 and position('pet_egg_ensure_preset' in v_src) = 0 then
    raise exception '202: pet_egg_decode 未走 ensure_preset';
  end if;
  -- 权限：anon 不可直接读写记录器/台账，不可执行内部抽签函数
  if has_table_privilege('anon', 'public.pet_blind_pity', 'select')
     or has_table_privilege('anon', 'public.pet_pity_draw_log', 'select')
     or has_table_privilege('anon', 'public.pet_pity_config', 'select') then
    raise exception '202: anon 不应对记录器/台账/配置有表权限';
  end if;
  if has_function_privilege('anon', 'public.pet_pity_draw(text,text,text,uuid,text,boolean)', 'execute')
     or has_function_privilege('anon', 'public.pet_egg_ensure_preset(uuid)', 'execute')
     or has_function_privilege('anon', 'public.pet_open_egg_preset(text,text,uuid)', 'execute')
     or has_function_privilege('anon', 'public.pet_hatch_commit(text,text,text,text,integer,jsonb)', 'execute') then
    raise exception '202: anon 不应对内部抽签/发奖函数有执行权限';
  end if;
  if not has_function_privilege('anon', 'public.pet_egg_decode(text,text,uuid)', 'execute')
     or not has_function_privilege('anon', 'public.pet_bag_hatch(text,text,uuid)', 'execute')
     or not has_function_privilege('anon', 'public.pet_get_pity(text,text)', 'execute') then
    raise exception '202: anon 应可执行 decode/hatch/get_pity';
  end if;
end;
$$;

-- 备注：
-- · 202 不修改 pet_species 数据；普通池过滤 tier='normal'，使净化版天灾
--   （tier='disaster'）不会被当作普通宠抽到。隐藏档池沿用「is_hidden」过滤。
-- · 净化版天灾（hundun/qiongqi2/taowu/taotie/xiangliu/fei）按天灾口径处理：
--   由 203-pet-purified-disaster.sql 把隐藏档池/decode/hatch 改为按档位 tier 判定，
--   并兜底其 is_hidden=true、enabled=true（请随后执行 203）。
-- · 货架/购买函数（pet_buy_energy_item / pet_shop_catalog）保持原样；
--   买蛋经由 trg_pet_egg_preset 自动接入新引擎，无需改动库外函数。
