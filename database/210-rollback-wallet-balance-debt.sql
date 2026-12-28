-- ============================================================================
-- 210 · 回退连带可消费星光余额（欠账式，student_wallet.balance 可为负）
-- ----------------------------------------------------------------------------
-- 背景：209 已让星宠能量 / 粮食在回退时可以记欠账（负余额），但学生钱包的
--       「可消费星光余额」仍是旧口径：109/131 的 star_sync_wallet 在负差额时
--       用 greatest(0, balance + v_delta) 截到 0，student_wallet.balance 也有
--       CHECK (balance >= 0)。结果学生把余额花掉后，回退不会产生欠账。
--
-- 本脚本：
--   1) 解除 student_wallet.balance >= 0 约束；
--   2) 重建 star_sync_wallet：负差额不再截断为 0，余额照扣（可为负，记欠账），
--      正向获得仍按原口径加到余额与累计获得，star_ledger 流水 legacy 口径不变；
--      （沿用 131：测试学生只记个人星光值，不推高班级经验）
--   3) 已重新挂好 trg_star_sync_wallet 触发器（指向最新函数）。
--
-- 口径说明：
--   · 余额为负期间，star_spend / 买商品 / 兑换能量（要求 balance >= 金额）都会
--     因余额不足被拦截；
--   · 之后认真表现获得星光值，先自动还欠账再变正（与能量/粮食欠账一致）；
--   · total_earned 仍由 star_adjust_xp 按 208 口径回退（下限 0），total_spent 不动。
--
-- 前置：建议 208、209 已执行；本脚本可单独执行、可重复执行（幂等）。
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run
-- ============================================================================

-- ------------------------------------------------------------
-- 1. 解除可消费余额下限约束
-- ------------------------------------------------------------
do $$
declare
  r record;
begin
  for r in
    select c.conname
      from pg_constraint c
     where c.conrelid = 'public.student_wallet'::regclass
       and c.contype = 'c'
       and pg_get_constraintdef(c.oid) ilike '%(balance >= 0)%'
  loop
    execute format('alter table public.student_wallet drop constraint %I', r.conname);
  end loop;
end $$;

-- ------------------------------------------------------------
-- 2. star_sync_wallet：负差额不截断（欠账可为负）
--    其余与 131 完全一致：正向加余额/累计获得/写 earn 流水/加班级经验
-- ------------------------------------------------------------
create or replace function public.star_sync_wallet()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_delta int := 0;
  v_rate  int := 1;
  v_bal   int;
begin
  if tg_op = 'INSERT' then
    v_delta := greatest(0, coalesce(new.xp, 0));
  else
    v_delta := coalesce(new.xp, 0) - coalesce(old.xp, 0);
  end if;

  if tg_op = 'INSERT' and v_delta <= 0 then
    insert into public.student_wallet(class, student_name, balance, total_earned, total_spent)
    values (new.class, new.student_name, 0, 0, 0)
    on conflict (class, student_name) do nothing;
    return new;
  end if;

  if v_delta > 0 then
    insert into public.student_wallet(class, student_name, balance, total_earned, total_spent)
    values (new.class, new.student_name, v_delta, v_delta, 0)
    on conflict (class, student_name) do update
      set balance = public.student_wallet.balance + v_delta,
          total_earned = public.student_wallet.total_earned + v_delta,
          updated_at = now()
    returning balance into v_bal;

    insert into public.star_ledger(class, student_name, amount, balance_after, reason, source)
    values (new.class, new.student_name, v_delta, coalesce(v_bal, v_delta), '在校表现获得', 'earn');

    select coalesce(value, 1)::int into v_rate from public.star_config where key = 'star_to_class_xp';
    -- v131：测试学生只记个人星光值，不推高班级等级/抽奖机会
    if coalesce(v_rate, 1) > 0 and coalesce(new.is_test, false) = false then
      perform public.class_add_xp(new.class, v_delta * v_rate);
    end if;

  elsif v_delta < 0 then
    -- v210：不再 greatest(0, …) 截断；已花掉的部分记欠账（balance 为负），后续获得先还欠账
    update public.student_wallet
       set balance = balance + v_delta,
           updated_at = now()
     where class = new.class and student_name = new.student_name
    returning balance into v_bal;

    if v_bal is not null then
      insert into public.star_ledger(class, student_name, amount, balance_after, reason, source)
      values (new.class, new.student_name, v_delta, v_bal, '记录调整扣减', 'adjust');
    end if;
  end if;

  return new;
end;
$$;

-- ------------------------------------------------------------
-- 3. 确保触发器存在（幂等重建，指向最新函数）
-- ------------------------------------------------------------
drop trigger if exists trg_star_sync_wallet on public.student_info;
create trigger trg_star_sync_wallet
after insert or update of xp on public.student_info
for each row execute function public.star_sync_wallet();

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 自检（本次执行显示的就是这一条）
-- ------------------------------------------------------------
select jsonb_pretty(jsonb_build_object(
  '可消费余额下限约束已移除', not exists (
    select 1 from pg_constraint c
     where c.conrelid = 'public.student_wallet'::regclass and c.contype = 'c'
       and pg_get_constraintdef(c.oid) ilike '%(balance >= 0)%'
  ),
  'star_sync_wallet 不再截断为 0', (
    select prosrc not like '%greatest(0, balance + v_delta)%'
      from pg_proc where proname = 'star_sync_wallet' limit 1
  ),
  'trg_star_sync_wallet 触发器在', exists (
    select 1 from pg_trigger
     where tgrelid = 'public.student_info'::regclass
       and not tgisinternal and tgname = 'trg_star_sync_wallet'
  ),
  '当前可消费余额为负的学生数', (
    select count(*)::int from public.student_wallet where coalesce(balance, 0) < 0
  )
)) as 检查结果;
