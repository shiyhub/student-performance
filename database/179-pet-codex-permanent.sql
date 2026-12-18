-- ============================================================================
-- 179 · 星宠图鉴改为「获得过即永久解锁」（卖掉不退回置灰，收集奖励按历史最高算）
-- ----------------------------------------------------------------------------
-- 为什么要有这个脚本：
--   现在 pet_get_codex 是按「当前还拥有」判定的（读 pet_owned）；而 pet_recycle
--   回收伙伴时直接 delete from pet_owned，所以卖掉最后一只同种宠物后，图鉴会
--   从「已激活」退回置灰（隐藏款还会退回「？？？」）。
--   新口径：只要学生曾经获得过某个物种（领养 / 孵化 / 盲盒开出 / 克隆孵化），
--   图鉴就永久算已激活；回收只影响当前乐园里的伙伴，不影响图鉴卡片与收集进度。
--
-- 做法：
--   1. 新增存档表 pet_codex_unlock(class, student_name, pet_key, first_at)
--      —— 只增不删；主键 (class, student_name, pet_key)。
--   2. 在 pet_owned 上挂 AFTER INSERT 触发器：任何入伙路径（pet_adopt /
--      pet_open_egg / pet_bag_hatch / pet_gene_clone 后的孵化 …）都会自动记一笔；
--      已存在则忽略。
--   3. 一次性回填历史：
--        · 当前还在的宠物            ← pet_owned
--        · 以前回收过的伙伴          ← pet_energy_ledger / pet_food_ledger（source='recycle'，ref='pet:<key>'）
--        · 重置席位最近回收的伙伴    ← pet_reset_slot（ref_kind='pet'）
--        · 开蛋新获得过的物种        ← pet_egg_log（duplicated = false）
--   4. 重写 pet_get_codex / pet_codex_claim：
--        · owned / owned 计数 = 解锁存档 ∪ 当前拥有
--        · level / form 仍取 pet_owned（卖掉后没有当前等级 → 0，前端不显示 Lv）
--        · 收集奖励的可领取与「还差几只」按历史最高算：
--            peak = max(当前已解锁只数, 已领取记录里的最大里程碑)
--          （解锁只增不减，所以正常就是已解锁只数；后者兜住老数据里先领后卖的学生）
--
-- 幂等：可重复执行（表/触发器/函数/回填都 on conflict do nothing 或 least）。
-- 执行后立即生效，不需要刷前端；学生端刷新缓存后图鉴页看到新口径。
-- ============================================================================

-- ---------------------------------------------------------------- 1. 解锁存档表
create table if not exists public.pet_codex_unlock (
  class        text not null,
  student_name text not null,
  pet_key      text not null references public.pet_species(pet_key) on delete cascade,
  first_at     timestamptz not null default now(),
  primary key (class, student_name, pet_key)
);

alter table public.pet_codex_unlock enable row level security;

drop policy if exists p_pet_codex_unlock_teacher on public.pet_codex_unlock;
create policy p_pet_codex_unlock_teacher on public.pet_codex_unlock
  for all to authenticated using (true) with check (true);

-- ---------------------------------------------------------------- 2. 入伙即解锁
create or replace function public.pet_codex_unlock_touch()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  insert into public.pet_codex_unlock(class, student_name, pet_key, first_at)
  values (new.class, new.student_name, new.pet_key, coalesce(new.acquired_at, now()))
  on conflict (class, student_name, pet_key) do nothing;
  return new;
end;
$$;

revoke execute on function public.pet_codex_unlock_touch() from public, anon, authenticated;

drop trigger if exists trg_pet_codex_unlock on public.pet_owned;
create trigger trg_pet_codex_unlock
after insert on public.pet_owned
for each row execute function public.pet_codex_unlock_touch();

-- ---------------------------------------------------------------- 3. 历史回填
-- 多个来源合并去重，保留最早时间；已解锁的只把 first_at 提前，不覆盖
insert into public.pet_codex_unlock(class, student_name, pet_key, first_at)
select x.class, x.student_name, x.pet_key, min(x.first_at)
  from (
        -- ① 当前还在乐园 / 背包里的伙伴
        select o.class, o.student_name, o.pet_key, o.acquired_at as first_at
          from public.pet_owned o
        union all
        -- ② 以前回收掉的伙伴（能量流水，pet_energy_add 的 ref = 'pet:' || pet_key）
        select l.class, l.student_name, substr(l.ref, 5), l.created_at
          from public.pet_energy_ledger l
         where l.source = 'recycle'
           and l.ref like 'pet:%'
        union all
        -- ②b 回收同时折返的粮食流水（同上 ref 口径）
        select f.class, f.student_name, substr(f.ref, 5), f.created_at
          from public.pet_food_ledger f
         where f.source = 'recycle'
           and f.ref like 'pet:%'
        union all
        -- ③ 重置席位最近一次回收记录（每席位只留最新一条，兜底用）
        select r.class, r.student_name, r.ref_key, coalesce(r.at, r.ready_at, now())
          from public.pet_reset_slot r
         where r.ref_kind = 'pet'
           and r.ref_key is not null
        union all
        -- ④ 开蛋新获得过的物种（重复折算粮食的 duplicated = true 不算新获得）
        select e.class, e.student_name, e.pet_key, e.created_at
          from public.pet_egg_log e
         where coalesce(e.duplicated, false) = false
       ) x
  join public.pet_species s on s.pet_key = x.pet_key
 where btrim(coalesce(x.class, '')) <> ''
   and btrim(coalesce(x.student_name, '')) <> ''
   and x.pet_key is not null
 group by x.class, x.student_name, x.pet_key
on conflict (class, student_name, pet_key) do update
   set first_at = least(public.pet_codex_unlock.first_at, excluded.first_at);

-- ---------------------------------------------------------------- 4. 图鉴读取
-- 返回字段与旧版完全一致；owned 改为「解锁存档 ∪ 当前拥有」，level/form 仍取当前宠物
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

-- ---------------------------------------------------------------- 5. 领取收集奖励
-- 资格按历史最高算：peak = max(已解锁只数, 已领取记录里的最大里程碑)
create or replace function public.pet_codex_claim(
  p_class text, p_student text, p_milestone int
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class    text := btrim(coalesce(p_class, ''));
  v_name     text := btrim(coalesce(p_student, ''));
  v_sid      uuid;
  v_reward   int;
  v_unlocked int := 0;
  v_peak     int := 0;
  v_energy   int := 0;
  v_rows     int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select id into v_sid from public.student_info
   where class = v_class and student_name = v_name limit 1;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  v_reward := case p_milestone
                when 1  then 1
                when 3  then 2
                when 5  then 3
                when 7  then 4
                when 10 then 5
                when 15 then 7
                when 20 then 10
                else null end;
  if v_reward is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_milestone');
  end if;

  perform public.pet_lock(v_class, v_name);

  select count(*) into v_unlocked
    from public.pet_species s
   where s.enabled
     and (exists (select 1 from public.pet_codex_unlock u
                   where u.class = v_class and u.student_name = v_name and u.pet_key = s.pet_key)
       or exists (select 1 from public.pet_owned o
                   where o.class = v_class and o.student_name = v_name and o.pet_key = s.pet_key));

  select greatest(v_unlocked, coalesce(max(c.milestone), 0)) into v_peak
    from public.pet_codex_claim c
   where c.class = v_class and c.student_name = v_name;

  if v_peak < p_milestone then
    return jsonb_build_object('ok', false, 'reason', 'not_reached',
                              'need', p_milestone, 'owned', v_peak);
  end if;

  insert into public.pet_codex_claim(class, student_name, milestone, reward, claimed_at)
  values (v_class, v_name, p_milestone, v_reward, now())
  on conflict do nothing;
  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    return jsonb_build_object('ok', false, 'reason', 'claimed');
  end if;

  perform public.pet_energy_add(v_class, v_name, v_reward, 'codex', 'm:' || p_milestone,
                                '图鉴收集奖励 · 解锁 ' || p_milestone || ' 只');
  select coalesce(energy, 0) into v_energy
    from public.student_wallet
   where class = v_class and student_name = v_name;

  return jsonb_build_object('ok', true, 'milestone', p_milestone,
                            'reward', v_reward, 'energy', v_energy);
end;
$$;

-- ---------------------------------------------------------------- 6. 授权
grant execute on function public.pet_get_codex(text, text)         to anon, authenticated;
grant execute on function public.pet_codex_claim(text, text, integer) to anon, authenticated;

-- ---------------------------------------------------------------- 7. 自检
-- 期望：解锁存档至少覆盖当前所有宠物（漏记 = 0）；解锁数 ≥ 当前宠物数
select '解锁存档' as 检查项,
       (select count(*) from public.pet_codex_unlock) as 存档行数,
       (select count(*) from public.pet_owned) as 当前宠物流水,
       (select count(*) from public.pet_owned o
         where not exists (select 1 from public.pet_codex_unlock u
                            where u.class = o.class and u.student_name = o.student_name
                              and u.pet_key = o.pet_key)) as 未解锁的当前宠物;
