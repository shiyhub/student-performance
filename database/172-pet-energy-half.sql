-- ============================================================================
-- 172 · 星光值 50% 转化为星宠能量
-- ----------------------------------------------------------------------------
-- 规则：学生每获得 1 点星光值，同步获得 0.5 点星宠能量。
--       · 只对「今后」的增量生效，不回补存量（用户 2026-12-14 确认）
--       · 删记录 / 改小星光值时同步回收，但能量扣到 0 为止，不出现负数
--
-- 为什么要有 energy_carry：
--   日常加分多是 +1、+2。若直接 floor(delta * 0.5)，+1 分永远算出 0，
--   规则在实际使用中等于不存在。所以把「半个能量」存起来：
--     (carry + delta) ÷ 2 的商 → 加能量，余数（0 或 1）→ 留在 carry
--   +1 分先记半个，第二次 +1 立刻变成 1 点，长期严格 50%，一分不丢。
--
-- 为什么单独做触发器，不塞进 star_sync_wallet：
--   star_sync_wallet 是核心账目（钱包 / 流水 / 班级经验），131 号已经改过一版，
--   再动它风险大。这里照 pet_food_sync 的做法另挂一个 after 触发器，互不干扰。
--
-- 存储位置（2026-12-14 线上实测）：
--   student_wallet.energy          能量余额（165~170 期间新增的列）
--   pet_energy_ledger(amount, balance_after, source, note, ref)  能量流水
--
-- 幂等：可重复执行。不会重复加列、不会重复挂触发器。
-- ============================================================================

-- ---------------------------------------------------------------- 1. 半单位寄存列
alter table public.student_wallet
  add column if not exists energy_carry int not null default 0;

do $$
begin
  if not exists (
    select 1 from pg_constraint
     where conrelid = 'public.student_wallet'::regclass
       and conname = 'chk_wallet_energy_carry'
  ) then
    alter table public.student_wallet
      add constraint chk_wallet_energy_carry check (energy_carry in (0, 1));
  end if;
end $$;

-- ---------------------------------------------------------------- 2. 同步函数
create or replace function public.pet_energy_sync()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_delta  int := 0;   -- 本次星光值增量
  v_carry  int := 0;   -- 已寄存的半个能量（0 或 1）
  v_half   int := 0;   -- 半单位总数
  v_gain   int := 0;   -- 应发放（负数为应回收）
  v_carry2 int := 0;   -- 新的寄存值
  v_before int := 0;
  v_after  int := 0;
  v_actual int := 0;   -- 实际变动（被 0 截断后的值）
begin
  begin
    if tg_op = 'INSERT' then
      v_delta := greatest(0, coalesce(new.xp, 0));
    else
      v_delta := coalesce(new.xp, 0) - coalesce(old.xp, 0);
    end if;

    -- 钱包行必须先存在（新学生带 0 分也要建，后续才有地方加）
    insert into public.student_wallet(class, student_name, balance, total_earned, total_spent, energy)
    values (new.class, new.student_name, 0, 0, 0, 0)
    on conflict (class, student_name) do nothing;

    if v_delta = 0 then
      return new;
    end if;

    select coalesce(energy, 0), coalesce(energy_carry, 0)
      into v_before, v_carry
      from public.student_wallet
     where class = new.class and student_name = new.student_name
       for update;

    if not found then
      return new;
    end if;

    v_half   := v_carry + v_delta;
    v_gain   := floor(v_half / 2.0);        -- 正数加、负数扣
    v_carry2 := v_half - v_gain * 2;        -- 恒为 0 或 1

    -- 能量不为负：扣到 0 就停
    v_after  := greatest(0, v_before + v_gain);
    v_actual := v_after - v_before;

    update public.student_wallet
       set energy       = v_after,
           energy_carry = v_carry2,
           updated_at   = now()
     where class = new.class and student_name = new.student_name;

    if v_actual <> 0 then
      insert into public.pet_energy_ledger(class, student_name, amount, balance_after, source, note, ref)
      values (new.class, new.student_name, v_actual, v_after, 'xp_half', '星光值 50% 转化', 'xp');
    end if;
  exception when others then
    null;   -- 能量同步失败不能阻塞任何星光值写入（同 pet_food_sync）
  end;

  return new;
end;
$$;

revoke all on function public.pet_energy_sync() from public, anon, authenticated;

-- ---------------------------------------------------------------- 3. 触发器
drop trigger if exists trg_pet_energy_sync on public.student_info;
create trigger trg_pet_energy_sync
after insert or update of xp on public.student_info
for each row execute function public.pet_energy_sync();

-- ---------------------------------------------------------------- 4. 自检
-- 4.1 寄存列与约束是否就位（期望 2 行）
select '列/约束' as 检查项, 'student_wallet.energy_carry' as 对象,
       count(*)::text as 命中
  from information_schema.columns
 where table_schema = 'public' and table_name = 'student_wallet'
   and column_name = 'energy_carry'
union all
select '约束', 'chk_wallet_energy_carry', count(*)::text
  from pg_constraint
 where conrelid = 'public.student_wallet'::regclass
   and conname = 'chk_wallet_energy_carry'
union all
select '触发器', 'trg_pet_energy_sync', count(*)::text
  from pg_trigger
 where tgrelid = 'public.student_info'::regclass
   and tgname = 'trg_pet_energy_sync'
   and not tgisinternal;

-- 4.2 carry 算法纯计算自检（不碰数据，6 组全过才通过）
do $$
declare
  r record;
  g int;
  c int;
begin
  for r in
    select * from (values
      (0,  1,  0, 1),
      (1,  1,  1, 0),
      (0,  2,  1, 0),
      (1,  2,  1, 1),
      (0, -1, -1, 1),
      (1, -1,  0, 0),
      (0,  4,  2, 0)
    ) t(carry, delta, gain, carry2)
  loop
    g := floor((r.carry + r.delta) / 2.0);
    c := (r.carry + r.delta) - g * 2;
    if g <> r.gain or c <> r.carry2 then
      raise exception 'carry 算法错: carry=% delta=% 得(gain=%,carry=%) 期望(%,%)',
        r.carry, r.delta, g, c, r.gain, r.carry2;
    end if;
  end loop;
  raise notice 'carry 算法自检通过（7 组）';
end $$;

-- ============================================================================
-- 上线后怎么验证真的生效（在 SQL Editor 另开一次跑）：
--   select class, student_name, xp from public.student_info order by xp desc limit 3;
--   然后在教师端给其中一位加 2 点星光值，再跑：
--   select class, student_name, energy, energy_carry, updated_at
--     from public.student_wallet order by updated_at desc limit 3;
--   select amount, balance_after, source, note, created_at
--     from public.pet_energy_ledger order by created_at desc limit 3;
-- 期望：energy +1、ledger 多一行 amount=1 source=xp_half。
--       若加了 1 分而 energy 没动，看 energy_carry 是否为 1 —— 那是正常的「攒半个」。
-- ============================================================================
