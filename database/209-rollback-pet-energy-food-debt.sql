-- ============================================================================
-- 209 · 回退连带星宠能量与粮食（欠账式回退，余额可为负）
-- ----------------------------------------------------------------------------
-- 背景：星光值回退（撤销记录 / 乱点回退 / 乱点扣分 / 手动调小）时，
--       172/192 的同步口径是：
--         · 星宠能量：按 50% 回收，但扣到 0 为止（greatest(0, …)）；
--         · 粮食    ：只扣回「还没用掉」的余额（least(-delta, balance)）。
--       这样一来，只要学生已经把能量花掉（买蛋/买粮/基因码）或粮食喂掉，
--       回退时能量和粮食就一分都扣不回来 —— 乱点换来的好处留在了学生身上。
--
-- 本脚本改成「欠账式回退」（与 208 的负分机制同一思路）：
--   1) 解除 student_wallet.energy >= 0、pet_food.balance >= 0 两条约束
--      （pet_food 的恒等式 balance = total_gained + total_bought - total_fed - total_revoked 保留）；
--   2) pet_food_sync：星光值每回退 1 分，粮食欠账 +1（余额照扣，不足记负），
--      total_revoked 同步增加，恒等式始终成立；
--   3) pet_energy_sync：星光值回退时能量按 50% 照扣（floor 半单位算法不变），
--      不再截断为 0，可扣成负数；
--      · 之后学生正常表现获得星光值 → 能量/粮食按同一口径先还欠账，再变正；
--      · 余额为负期间：喂养、买粮食/蛋/道具等「余额不足」校验自然拦截；
--      · 已经喂掉的宠物等级/进度不追回（欠账靠后续粮食偿还）。
--
-- 前置：172（半能量） / 192（同步留痕）已执行；与 208（负分机制）配合使用。
-- 可重复执行（幂等）。执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- ============================================================================

-- ------------------------------------------------------------
-- 1. 解除能量 / 粮食余额下限约束（只删这两条；保留粮食恒等式）
-- ------------------------------------------------------------
do $$
declare
  r record;
begin
  for r in
    select c.conrelid::regclass as tbl, c.conname
      from pg_constraint c
     where c.contype = 'c'
       and (
         (c.conrelid = 'public.student_wallet'::regclass
          and pg_get_constraintdef(c.oid) ilike '%energy >= 0%')
         or
         (c.conrelid = 'public.pet_food'::regclass
          and pg_get_constraintdef(c.oid) ilike '%(balance >= 0)%')
       )
  loop
    execute format('alter table %s drop constraint %I', r.tbl, r.conname);
  end loop;
end $$;

-- ------------------------------------------------------------
-- 2. 粮食同步：回退全额扣回（不足记负）；增加写流水 / 失败留痕口径同 192
-- ------------------------------------------------------------
create or replace function public.pet_food_sync()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_delta int := 0;
  v_bal   int := 0;
  v_rev   int := 0;
begin
  begin
    if tg_op = 'INSERT' then
      v_delta := greatest(0, coalesce(new.xp, 0));
    else
      v_delta := coalesce(new.xp, 0) - coalesce(old.xp, 0);
    end if;

    -- 新学生即使 0 星光值也先建行，保证后续喂养/购买有余额可查
    perform public.pet_food_ensure(new.class, new.student_name);

    if v_delta = 0 then
      return new;
    end if;

    if v_delta > 0 then
      update public.pet_food
         set balance      = balance + v_delta,
             total_gained = total_gained + v_delta,
             updated_at   = now()
       where class = new.class and student_name = new.student_name
      returning balance into v_bal;

      insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, note)
      values (new.class, new.student_name, v_delta, coalesce(v_bal, v_delta), 'earn', '星光值转化');
    else
      -- v209：全额扣回，不再受余额下限限制；已用掉的部分记欠账（balance 为负）
      v_rev := -v_delta;

      update public.pet_food
         set balance       = balance - v_rev,
             total_revoked = total_revoked + v_rev,
             updated_at    = now()
       where class = new.class and student_name = new.student_name
      returning balance into v_bal;

      insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, note)
      values (new.class, new.student_name, -v_rev, coalesce(v_bal, 0), 'revoke',
              '星光值回退，扣回粮食（不足记欠账）');
    end if;
  exception when others then
    begin
      insert into public.pet_sync_failure(fn, class, student_name, message)
      values ('pet_food_sync', new.class, new.student_name, sqlerrm);
    exception when others then null;
    end;
  end;

  return new;
end;
$$;

-- ------------------------------------------------------------
-- 3. 星宠能量同步：回退时按 50% 照扣，不再截断为 0（可扣成负数）
--    半单位寄存（energy_carry）算法与 172/192 完全一致
-- ------------------------------------------------------------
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
  v_actual int := 0;   -- 实际变动（v209：不再被 0 截断，欠账可为负）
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

    -- v209：不设下限，回退时能量照扣（已花掉的部分记负，后续获得先还欠账）
    v_after  := v_before + v_gain;
    v_actual := v_after - v_before;

    update public.student_wallet
       set energy       = v_after,
           energy_carry = v_carry2,
           updated_at   = now()
     where class = new.class and student_name = new.student_name;

    if v_actual <> 0 then
      insert into public.pet_energy_ledger(class, student_name, amount, balance_after, source, note, ref)
      values (new.class, new.student_name, v_actual, v_after, 'xp_half',
              case when v_actual < 0 then '星光值 50% 回退（不足记欠账）' else '星光值 50% 转化' end, 'xp');
    end if;
  exception when others then
    begin
      insert into public.pet_sync_failure(fn, class, student_name, message)
      values ('pet_energy_sync', new.class, new.student_name, sqlerrm);
    exception when others then null;
    end;
  end;

  return new;
end;
$$;

revoke all on function public.pet_food_sync()   from public, anon, authenticated;
revoke all on function public.pet_energy_sync() from public, anon, authenticated;

-- ------------------------------------------------------------
-- 4. 确保两个同步触发器都挂在 student_info 上（幂等重建，指向最新函数）
-- ------------------------------------------------------------
drop trigger if exists trg_pet_food_sync on public.student_info;
create trigger trg_pet_food_sync
after insert or update of xp on public.student_info
for each row execute function public.pet_food_sync();

drop trigger if exists trg_pet_energy_sync on public.student_info;
create trigger trg_pet_energy_sync
after insert or update of xp on public.student_info
for each row execute function public.pet_energy_sync();

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 自检（本次执行显示的就是这一条）
-- ------------------------------------------------------------
select jsonb_pretty(jsonb_build_object(
  '能量下限约束已移除', not exists (
    select 1 from pg_constraint c
     where c.conrelid = 'public.student_wallet'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) ilike '%energy >= 0%'
  ),
  '粮食下限约束已移除', not exists (
    select 1 from pg_constraint c
     where c.conrelid = 'public.pet_food'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) ilike '%(balance >= 0)%'
  ),
  '粮食恒等式约束仍在', exists (
    select 1 from pg_constraint c
     where c.conrelid = 'public.pet_food'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) ilike '%total_gained%total_bought%total_fed%total_revoked%'
  ),
  'pet_food_sync 全额扣回（无 least 截断）', (
    select prosrc not like '%least(-v_delta%' and prosrc like '%v_rev := -v_delta%'
      from pg_proc where proname = 'pet_food_sync' limit 1
  ),
  'pet_energy_sync 不再截断为 0', (
    select prosrc not like '%greatest(0, v_before + v_gain)%'
      from pg_proc where proname = 'pet_energy_sync' limit 1
  ),
  '两个触发器都在', (
    select count(*)::int from pg_trigger
     where tgrelid = 'public.student_info'::regclass
       and not tgisinternal
       and tgname in ('trg_pet_food_sync', 'trg_pet_energy_sync')
  ) = 2,
  '当前能量为负的学生数', (
    select count(*)::int from public.student_wallet where coalesce(energy, 0) < 0
  ),
  '当前粮食为负的学生数', (
    select count(*)::int from public.pet_food where coalesce(balance, 0) < 0
  ),
  '同步失败留痕条数', (
    select count(*)::int from public.pet_sync_failure
  )
)) as 检查结果;
