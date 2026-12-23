-- ============================================================================
-- 192 · 粮食 / 能量同步失败留痕（P1-3）
-- ----------------------------------------------------------------------------
-- 问题：pet_food_sync / pet_energy_sync 的 exception when others then null
--       把同步失败完全吞掉，粮/能量与 xp 长期不一致时无日志、无告警。
-- 本脚本：
--   1. 新表 pet_sync_failure 记录失败函数、学生、错误信息（不阻塞 xp 写入）；
--   2. 重建两个触发器函数：失败时写一条留痕后照常返回 new；
--   3. 同步口径保持不变（粮食只扣未用部分、能量扣到 0 为止）。
-- 幂等：可重复执行。
-- ============================================================================

create table if not exists public.pet_sync_failure (
  id           bigserial primary key,
  fn           text not null,
  class        text,
  student_name text,
  message      text,
  created_at   timestamptz not null default now()
);
alter table public.pet_sync_failure enable row level security;
revoke all on public.pet_sync_failure from anon;
grant select on public.pet_sync_failure to authenticated;
create index if not exists idx_pet_sync_failure_time on public.pet_sync_failure(created_at desc);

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
      -- 只能扣回「还没喂掉的」那部分，已喂的不追回（等级不掉）
      select balance into v_bal from public.pet_food
       where class = new.class and student_name = new.student_name
       for update;

      v_rev := least(-v_delta, coalesce(v_bal, 0));
      if v_rev <= 0 then
        return new;
      end if;

      update public.pet_food
         set balance       = balance - v_rev,
             total_revoked = total_revoked + v_rev,
             updated_at    = now()
       where class = new.class and student_name = new.student_name
      returning balance into v_bal;

      insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, note)
      values (new.class, new.student_name, -v_rev, coalesce(v_bal, 0), 'revoke', '星光值回退，扣回未用粮食');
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
    begin
      insert into public.pet_sync_failure(fn, class, student_name, message)
      values ('pet_energy_sync', new.class, new.student_name, sqlerrm);
    exception when others then null;
    end;
  end;

  return new;
end;
$$;

-- 自检（只读）：
-- select fn, count(*) from public.pet_sync_failure group by fn;
-- select class, student_name, message, created_at from public.pet_sync_failure order by created_at desc limit 20;
