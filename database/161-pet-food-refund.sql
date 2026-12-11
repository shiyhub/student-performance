-- ============================================================
-- 161-pet-food-refund.sql
-- 宠物粮食 · 教师端购买回退（全链路一致）
--
-- 解决的问题：
--   135 号的 refund_shop_order 只懂「衣柜类」商品（头像 / 头像框 / 主题 / 日常卡）。
--   158 号之后粮食、蛋、道具、种子也写 shop_order，但旧回退对它们只会退星光值、
--   不会收回粮食，也不会动宠物成长值 —— 会留下「钱退了、粮还在、等级照旧」的脏账。
--
-- 本脚本：
--   1) 新表 pet_food_refund：每单一行（order_id 唯一）＝ 幂等锚点 + 回退留痕
--   2) pet_food_growth_plan：只读试算「这一单要扣多少余额、要从哪些宠物扣多少成长值」
--   3) pet_food_refund_impact：教师端回退前的影响预览（只读）
--   4) refund_pet_food_order：执行回退（同一事务：扣粮 → 扣成长值 → 退星光值 →
--      改订单 → 写审计 → 读回校验，任何一项不符直接抛异常整单回滚）
--   5) 给 135 的 refund_shop_order / shop_refund_impact 加护栏：宠物类订单一律
--      不走旧回退（reason = use_pet_refund），防止误退
--   6) 给 buy_shop_item 的「单份粮食」分支补上 pet_food_ledger 流水（原来漏写）
--
-- 口径（与 135 / 158 一致）：
--   · 回退 = 把「这一次购买」完整倒回去：星光值退回余额（total_spent 同步减），
--     粮食从余额扣回；余额不够的部分，从宠物已吃掉的粮食里按「最近喂的先扣」扣回，
--     等级 / 本级已喂 / 外观随之回退（外观超过新等级上限时自动降档）
--   · student_info.xp（累计获得）不回退，等级与班级星光值不受影响（与 135 同口径）
--   · 粮食恒等式 balance = total_gained + total_bought − total_fed − total_revoked 始终成立：
--     回退时 total_bought −= qty、total_fed −= 扣回量、balance −= 余额扣回量
--   · 可回收量（余额 + 各宠物已吃粮食）不足时**整单拒绝**，不做部分回退
--   · 同一订单只能回退一次：订单行锁 + pet_lock + pet_food_refund 唯一索引
--   · 支持幂等键：同一 idem_key 重放直接返回首次结果，不重复扣改
--
-- 执行位置：Supabase Dashboard → SQL Editor → 整段粘贴 → Run
-- 前置：135、158、160。幂等，可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 1. 回退留痕表（每单一行）
-- ------------------------------------------------------------
create table if not exists public.pet_food_refund (
  id                  uuid primary key default gen_random_uuid(),
  order_id            uuid not null,
  class               text not null,
  student_name        text not null,
  qty                 int  not null check (qty > 0),
  stars_refunded      int  not null default 0,
  food_from_balance   int  not null default 0,      -- 从粮食余额扣回
  food_from_pets      int  not null default 0,      -- 从宠物成长值扣回
  food_balance_before int  not null default 0,
  food_balance_after  int  not null default 0,
  wallet_before       int  not null default 0,
  wallet_after        int  not null default 0,
  pets                jsonb not null default '[]'::jsonb,   -- 每只受影响宠物的前后对比
  idem_key            text,
  operator            text not null default '',
  reason              text not null default '',
  result              jsonb not null default '{}'::jsonb,   -- 首次返回的完整结果（幂等重放用）
  created_at          timestamptz not null default now()
);

create unique index if not exists uq_pet_food_refund_order on public.pet_food_refund(order_id);
create unique index if not exists uq_pet_food_refund_idem  on public.pet_food_refund(idem_key) where idem_key is not null;
create index if not exists idx_pet_food_refund_stu on public.pet_food_refund(class, student_name, created_at desc);

comment on table public.pet_food_refund is '宠物粮食购买回退留痕：一单一行，幂等锚点 + 成长值/星光值变更明细';

alter table public.pet_food_refund enable row level security;
drop policy if exists p_pet_food_refund_teacher on public.pet_food_refund;
create policy p_pet_food_refund_teacher on public.pet_food_refund
  for all to authenticated using (true) with check (true);

revoke all on public.pet_food_refund from public, anon;
grant select, insert, update, delete on public.pet_food_refund to authenticated;

-- ------------------------------------------------------------
-- 2. 只读试算：这一单要扣多少余额 / 从哪些宠物扣多少成长值
--    扣减顺序：余额先扣；不够的部分按「最近喂过的宠物先扣」逐只倒扣
-- ------------------------------------------------------------
create or replace function public.pet_food_growth_plan(
  p_class text, p_student text, p_qty int
) returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_qty   int  := greatest(0, coalesce(p_qty, 0));
  v_bal   int  := 0;
  v_take  int  := 0;
  v_need  int  := 0;
  v_got   int  := 0;
  v_pets  jsonb := '[]'::jsonb;
  v_count int  := 0;
  r       record;
  v_total int;
  v_claw  int;
  v_left  int;
  v_lv    int;
  v_fed   int;
  v_nf    int;
  v_form  int;
begin
  select coalesce(balance, 0) into v_bal
    from public.pet_food
   where class = v_class and student_name = v_name;
  v_bal  := coalesce(v_bal, 0);
  v_take := least(v_bal, v_qty);
  v_need := v_qty - v_take;

  for r in
    select o.pet_key, o.level, o.food_fed, o.form, o.acquired_at,
           s.name, coalesce(s.tier, 'normal') as tier,
           coalesce((select max(l.created_at) from public.pet_food_ledger l
                      where l.class = v_class and l.student_name = v_name
                        and l.source = 'feed' and l.ref = o.pet_key),
                    o.acquired_at) as last_feed
      from public.pet_owned o
      left join public.pet_species s on s.pet_key = o.pet_key
     where o.class = v_class and o.student_name = v_name
     order by last_feed desc, o.acquired_at desc, o.pet_key
  loop
    v_count := v_count + 1;

    -- 这只宠物一共吃掉的粮食 = 已满级的 need_food 之和 + 本级已喂
    v_total := r.food_fed + coalesce((
      select sum(need_food) from public.pet_level_rule
       where tier = r.tier and level < r.level), 0);

    v_claw := least(v_total, v_need - v_got);

    v_lv   := r.level;
    v_fed  := r.food_fed;
    v_left := v_claw;
    while v_left > 0 loop
      if v_fed >= v_left then
        v_fed  := v_fed - v_left;
        v_left := 0;
      else
        v_left := v_left - v_fed;
        v_lv   := v_lv - 1;
        if v_lv < 1 then
          v_lv := 1; v_fed := 0; v_left := 0;
          exit;
        end if;
        select need_food into v_nf from public.pet_level_rule
         where tier = r.tier and level = v_lv;
        v_fed := coalesce(v_nf, 0);
      end if;
    end loop;

    -- 外观不能超过新等级解锁的上限
    select greatest(1, coalesce(max(form), 1)) into v_form
      from public.pet_form_rule where unlock_level <= v_lv;
    if r.form < v_form then v_form := r.form; end if;

    if v_claw > 0 then
      v_pets := v_pets || jsonb_build_array(jsonb_build_object(
        'pet_key',        r.pet_key,
        'name',           r.name,
        'tier',           r.tier,
        'level_before',   r.level,
        'food_fed_before', r.food_fed,
        'form_before',    r.form,
        'food_clawback',  v_claw,
        'level_after',    v_lv,
        'food_fed_after', v_fed,
        'form_after',     v_form));
    end if;

    v_got := v_got + v_claw;
  end loop;

  return jsonb_build_object(
    'qty',                v_qty,
    'food_balance',       v_bal,
    'food_from_balance',  v_take,
    'food_need_from_pets', v_need,
    'food_from_pets',     v_got,
    'shortfall',          greatest(0, v_need - v_got),
    'feasible',           (v_need - v_got) <= 0,
    'pets_checked',       v_count,
    'pets',               v_pets);
end;
$$;

revoke execute on function public.pet_food_growth_plan(text, text, int) from public, anon;

-- ------------------------------------------------------------
-- 3. 回退影响预览（只读）
-- ------------------------------------------------------------
create or replace function public.pet_food_refund_impact(p_order_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  o        record;
  v_bal    int := 0;
  v_spent  int := 0;
  v_bought int := 0;
  v_plan   jsonb;
  v_block  text := '';
begin
  if (public.shop_admin_guard()->>'ok')::boolean is not true then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into o from public.shop_order where id = p_order_id;
  if o.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_order');
  end if;
  if o.item_type <> 'pet_food' then
    return jsonb_build_object('ok', false, 'reason', 'not_pet_food');
  end if;

  select coalesce(balance, 0), coalesce(total_spent, 0) into v_bal, v_spent
    from public.student_wallet
   where btrim(class) = btrim(o.class) and student_name = o.student_name;
  v_bal   := coalesce(v_bal, 0);
  v_spent := coalesce(v_spent, 0);

  select coalesce(total_bought, 0) into v_bought
    from public.pet_food
   where class = btrim(o.class) and student_name = o.student_name;
  v_bought := coalesce(v_bought, 0);

  v_plan := public.pet_food_growth_plan(btrim(o.class), o.student_name, o.qty);

  if o.status = 'refunded' then
    v_block := 'already_refunded';
  elsif o.status <> 'active' then
    v_block := 'order_not_active';
  elsif v_bought < o.qty then
    v_block := 'ledger_mismatch';
  elsif not coalesce((v_plan->>'feasible')::boolean, false) then
    v_block := 'food_used';
  end if;

  return jsonb_build_object(
    'ok', true,
    'order', jsonb_build_object(
      'id', o.id, 'class', o.class, 'student_name', o.student_name,
      'item_key', o.item_key, 'item_type', o.item_type, 'item_name', o.item_name,
      'qty', o.qty, 'unit_price', o.unit_price, 'star_spent', o.star_spent,
      'status', o.status, 'refund_status', o.refund_status,
      'source', o.source, 'created_at', o.created_at,
      'refunded_at', o.refunded_at, 'refunded_by', o.refunded_by,
      'refund_reason', o.refund_reason),
    'refundable', (v_block = ''),
    'block_reason', v_block,
    'stars', o.star_spent,
    'balance_before', v_bal,
    'balance_after', v_bal + o.star_spent,
    'total_spent_before', v_spent,
    'total_spent_after', greatest(0, v_spent - o.star_spent),
    'total_bought', v_bought,
    'plan', v_plan);
end;
$$;

revoke execute on function public.pet_food_refund_impact(uuid) from public, anon;
grant  execute on function public.pet_food_refund_impact(uuid) to authenticated;

-- ------------------------------------------------------------
-- 4. 执行回退
--    同一事务内：锁单 → 试算 → 扣成长值 → 扣粮食 → 退星光值 → 改订单 → 写审计 →
--    读回校验；任何一步校验不过直接 raise exception，整个事务回滚
-- ------------------------------------------------------------
create or replace function public.refund_pet_food_order(
  p_order_id uuid,
  p_operator text default null,
  p_reason   text default null,
  p_idem_key text default null
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_guard   jsonb := public.shop_admin_guard();
  o         record;
  v_op      text;
  v_reason  text := btrim(coalesce(p_reason, ''));
  v_idem    text := nullif(btrim(coalesce(p_idem_key, '')), '');
  v_done    record;
  v_food    record;
  v_food2   record;
  v_wal_b   int := 0;
  v_wal_a   int := 0;
  v_spent_b int := 0;
  v_spent_a int := 0;
  v_take    int := 0;
  v_claw    int := 0;
  v_food_b  int := 0;
  v_food_a  int := 0;
  v_os      text;
  v_ors     text;
  v_plan    jsonb;
  v_ledger  uuid;
  v_res     jsonb;
  v_checks  jsonb := '{}'::jsonb;
  p         record;
  v_po      record;
  v_maxform int;
  v_need    int;
begin
  if coalesce((v_guard->>'ok')::boolean, false) is not true then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  -- 操作人：优先取登录邮箱，其次调用方传入，兜底「教师」
  v_op := nullif(btrim(coalesce(p_operator, '')), '');
  if v_op is null then
    begin
      v_op := nullif(btrim(coalesce(current_setting('request.jwt.claims', true), '')::jsonb ->> 'email'), '');
    exception when others then
      v_op := null;
    end;
  end if;
  v_op := coalesce(v_op, '教师');

  if v_reason = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_reason');
  end if;

  -- ① 幂等：同一个 idem_key 重放 → 直接返回首次结果
  if v_idem is not null then
    select * into v_done from public.pet_food_refund where idem_key = v_idem;
    if v_done.id is not null then
      if v_done.order_id <> p_order_id then
        return jsonb_build_object('ok', false, 'reason', 'idem_conflict');
      end if;
      return v_done.result || jsonb_build_object('idempotent', true, 'replayed', true);
    end if;
  end if;

  -- ② 订单行锁
  select * into o from public.shop_order where id = p_order_id for update;
  if o.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_order');
  end if;
  if o.item_type <> 'pet_food' then
    return jsonb_build_object('ok', false, 'reason', 'not_pet_food');
  end if;
  if o.status = 'refunded' then
    return jsonb_build_object('ok', false, 'reason', 'already_refunded');
  end if;
  if o.status <> 'active' then
    return jsonb_build_object('ok', false, 'reason', 'order_not_active');
  end if;

  -- ③ 与喂养 / 买粮 / 开蛋串行
  perform public.pet_lock(btrim(o.class), o.student_name);

  -- ④ 粮食行锁
  select * into v_food from public.pet_food
   where class = btrim(o.class) and student_name = o.student_name
   for update;
  if v_food.class is null then
    return jsonb_build_object('ok', false, 'reason', 'no_food_row');
  end if;
  if v_food.total_bought < o.qty then
    return jsonb_build_object('ok', false, 'reason', 'ledger_mismatch',
                              'total_bought', v_food.total_bought, 'qty', o.qty);
  end if;

  -- ⑤ 宠物行锁
  perform 1 from public.pet_owned
   where class = btrim(o.class) and student_name = o.student_name
   for update;

  -- ⑥ 钱包行锁（没有就建）
  select coalesce(balance, 0), coalesce(total_spent, 0) into v_wal_b, v_spent_b
    from public.student_wallet
   where btrim(class) = btrim(o.class) and student_name = o.student_name
   for update;
  if v_wal_b is null then
    insert into public.student_wallet(class, student_name, balance, total_earned, total_spent)
    values (btrim(o.class), o.student_name, 0, 0, 0)
    on conflict (class, student_name) do nothing;
    v_wal_b := 0; v_spent_b := 0;
  end if;

  -- ⑦ 锁内重新试算（不信任预览）
  v_plan := public.pet_food_growth_plan(btrim(o.class), o.student_name, o.qty);
  if not coalesce((v_plan->>'feasible')::boolean, false) then
    return jsonb_build_object('ok', false, 'reason', 'food_used', 'plan', v_plan);
  end if;
  v_take := (v_plan->>'food_from_balance')::int;
  v_claw := (v_plan->>'food_from_pets')::int;

  -- ⑧ 扣回宠物成长值
  for p in
    select * from jsonb_to_recordset(coalesce(v_plan->'pets', '[]'::jsonb))
      as x(pet_key text, level_after int, food_fed_after int, form_after int, food_clawback int)
  loop
    update public.pet_owned
       set level = p.level_after, food_fed = p.food_fed_after, form = p.form_after
     where class = btrim(o.class) and student_name = o.student_name and pet_key = p.pet_key;
  end loop;

  -- ⑨ 扣回粮食（恒等式：balance = gained + bought − fed − revoked）
  v_food_b := v_food.balance;
  update public.pet_food
     set balance      = balance - v_take,
         total_bought = total_bought - o.qty,
         total_fed    = total_fed - v_claw,
         updated_at   = now()
   where class = btrim(o.class) and student_name = o.student_name
  returning balance into v_food_a;

  insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
  values (btrim(o.class), o.student_name, -o.qty, v_food_a, 'revoke', o.id::text,
          '教师回退：粮食 ×' || o.qty || '（余额扣回 ' || v_take || '，宠物成长扣回 ' || v_claw || '）');

  for p in
    select * from jsonb_to_recordset(coalesce(v_plan->'pets', '[]'::jsonb))
      as x(pet_key text, name text, food_clawback int)
  loop
    insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
    values (btrim(o.class), o.student_name, 0, v_food_a, 'unfeed', p.pet_key,
            '回退扣减「' || coalesce(p.name, p.pet_key) || '」成长值 ' || p.food_clawback || ' 份粮食');
  end loop;

  -- ⑩ 退星光值（累计获得 xp 不动）
  update public.student_wallet
     set balance     = balance + o.star_spent,
         total_spent = greatest(0, total_spent - o.star_spent),
         updated_at  = now()
   where btrim(class) = btrim(o.class) and student_name = o.student_name
  returning balance, total_spent into v_wal_a, v_spent_a;

  if o.star_spent > 0 then
    insert into public.star_ledger(class, student_name, amount, balance_after, reason, source, ref_table, ref_id)
    values (btrim(o.class), o.student_name, o.star_spent, coalesce(v_wal_a, 0),
            '回退：' || coalesce(nullif(o.item_name, ''), o.item_key) || '（' || v_reason || '）',
            'refund', 'shop_order', o.id)
    returning id into v_ledger;
  end if;

  -- ⑪ 订单状态
  update public.shop_order
     set status        = 'refunded',
         refund_status = 'refunded',
         refunded_at   = now(),
         refunded_by   = v_op,
         refund_reason = v_reason
   where id = o.id;

  -- ⑫ 审计（复用 135 的回退审计表）
  insert into public.shop_refund_audit(
    order_id, action, class, student_name, item_key, item_name, item_type, qty,
    stars_refunded, balance_before, balance_after, status_before, status_after,
    equip_action, inventory_action, coupon_action, ledger_id, operator, reason, detail)
  values (
    o.id, 'refund', btrim(o.class), o.student_name, o.item_key, o.item_name, o.item_type, o.qty,
    o.star_spent, v_wal_b, coalesce(v_wal_a, 0), o.status, 'refunded',
    '', '', '', v_ledger, v_op, v_reason,
    jsonb_build_object(
      'kind', 'pet_food',
      'food_from_balance', v_take,
      'food_from_pets', v_claw,
      'food_balance_before', v_food_b,
      'food_balance_after', v_food_a,
      'pets', coalesce(v_plan->'pets', '[]'::jsonb)));

  v_res := jsonb_build_object(
    'ok', true,
    'order_id', o.id,
    'class', btrim(o.class),
    'student_name', o.student_name,
    'item_name', o.item_name,
    'qty', o.qty,
    'stars_refunded', o.star_spent,
    'balance_before', v_wal_b,
    'balance_after', coalesce(v_wal_a, 0),
    'total_spent_before', v_spent_b,
    'total_spent_after', coalesce(v_spent_a, 0),
    'food_from_balance', v_take,
    'food_from_pets', v_claw,
    'food_balance_after', v_food_a,
    'pets', coalesce(v_plan->'pets', '[]'::jsonb),
    'operator', v_op,
    'reason', v_reason,
    'refunded_at', now());

  -- ⑬ 留痕（order_id 唯一：并发下第二个事务会在这里撞唯一索引并整体回滚）
  insert into public.pet_food_refund(
    order_id, class, student_name, qty, stars_refunded,
    food_from_balance, food_from_pets, food_balance_before, food_balance_after,
    wallet_before, wallet_after, pets, idem_key, operator, reason, result)
  values (
    o.id, btrim(o.class), o.student_name, o.qty, o.star_spent,
    v_take, v_claw, v_food_b, v_food_a,
    v_wal_b, coalesce(v_wal_a, 0), coalesce(v_plan->'pets', '[]'::jsonb),
    v_idem, v_op, v_reason, v_res);

  -- ⑭ 读回校验：任何一项不符 → 抛异常 → 整单回滚
  select balance, total_gained, total_bought, total_fed, total_revoked
    into v_food2 from public.pet_food
   where class = btrim(o.class) and student_name = o.student_name;
  if v_food2.balance <> v_food_a then
    raise exception 'pet_food_refund: 粮食余额校验失败（% ≠ %）', v_food2.balance, v_food_a;
  end if;
  if v_food2.balance <> v_food2.total_gained + v_food2.total_bought - v_food2.total_fed - v_food2.total_revoked then
    raise exception 'pet_food_refund: 粮食恒等式被破坏（余额 %）', v_food2.balance;
  end if;
  if v_food2.total_bought <> v_food.total_bought - o.qty then
    raise exception 'pet_food_refund: 累计购买校验失败';
  end if;
  if v_food2.total_fed <> v_food.total_fed - v_claw then
    raise exception 'pet_food_refund: 累计喂养校验失败';
  end if;

  select balance, total_spent into v_wal_a, v_spent_a
    from public.student_wallet
   where btrim(class) = btrim(o.class) and student_name = o.student_name;
  if v_wal_a <> v_wal_b + o.star_spent then
    raise exception 'pet_food_refund: 星光值余额校验失败（% ≠ %）', v_wal_a, v_wal_b + o.star_spent;
  end if;
  if v_spent_a <> greatest(0, v_spent_b - o.star_spent) then
    raise exception 'pet_food_refund: 累计消费校验失败';
  end if;

  select status, refund_status into v_os, v_ors
    from public.shop_order where id = o.id;
  if v_os <> 'refunded' or v_ors <> 'refunded' then
    raise exception 'pet_food_refund: 订单状态校验失败';
  end if;

  for p in
    select * from jsonb_to_recordset(coalesce(v_plan->'pets', '[]'::jsonb))
      as x(pet_key text, tier text, level_after int, food_fed_after int, form_after int, food_clawback int)
  loop
    select level, food_fed, form into v_po from public.pet_owned
     where class = btrim(o.class) and student_name = o.student_name and pet_key = p.pet_key;
    if v_po.level is null then
      raise exception 'pet_food_refund: 宠物 % 不存在', p.pet_key;
    end if;
    if v_po.level <> p.level_after or v_po.food_fed <> p.food_fed_after or v_po.form <> p.form_after then
      raise exception 'pet_food_refund: 宠物 % 成长值校验失败', p.pet_key;
    end if;
    if v_po.level < 5 then
      select need_food into v_need from public.pet_level_rule
       where tier = coalesce(p.tier, 'normal') and level = v_po.level;
      if v_need is not null and v_need > 0 and v_po.food_fed >= v_need then
        raise exception 'pet_food_refund: 宠物 % 本级已喂越界', p.pet_key;
      end if;
    end if;
    select greatest(1, coalesce(max(form), 1)) into v_maxform
      from public.pet_form_rule where unlock_level <= v_po.level;
    if v_po.form > v_maxform then
      raise exception 'pet_food_refund: 宠物 % 外观超过等级上限', p.pet_key;
    end if;
  end loop;

  if o.star_spent > 0 and not exists (
       select 1 from public.star_ledger
        where ref_table = 'shop_order' and ref_id = p_order_id and source = 'refund') then
    raise exception 'pet_food_refund: 缺少星光回退流水';
  end if;
  if not exists (select 1 from public.shop_refund_audit where order_id = p_order_id) then
    raise exception 'pet_food_refund: 缺少回退审计记录';
  end if;

  v_checks := jsonb_build_object(
    'food_balance', true, 'food_identity', true, 'total_bought', true, 'total_fed', true,
    'wallet_balance', true, 'wallet_total_spent', true, 'order_status', true,
    'pets_growth', true, 'pets_form', true, 'star_ledger', true, 'audit', true);
  v_res := v_res || jsonb_build_object('verified', true, 'checks', v_checks,
                                      'idempotent', false, 'replayed', false);

  update public.pet_food_refund set result = v_res where order_id = o.id;

  return v_res;
end;
$$;

revoke execute on function public.refund_pet_food_order(uuid, text, text, text) from public, anon;
grant  execute on function public.refund_pet_food_order(uuid, text, text, text) to authenticated;

-- ------------------------------------------------------------
-- 5. 护栏：宠物类订单一律不走 135 的旧回退
--    （旧回退只会退星光值，不会收粮 / 收蛋 / 收道具 / 收种子）
-- ------------------------------------------------------------
create or replace function public.shop_refund_impact(p_order_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  o        record;
  v_bal    int := 0;
  v_earned int := 0;
  v_spent  int := 0;
  v_av     text;
  v_fr     text;
  v_ct     text;
  v_coupon_id     uuid;
  v_coupon_status text := '';
  v_equip  text := '';
  v_equip_to text := '';
  v_block  text := '';
  v_inv    boolean := false;
begin
  if (public.shop_admin_guard()->>'ok')::boolean is not true then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into o from public.shop_order where id = p_order_id;
  if o.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_order');
  end if;

  select coalesce(balance, 0), coalesce(total_earned, 0), coalesce(total_spent, 0)
    into v_bal, v_earned, v_spent
    from public.student_wallet
   where btrim(class) = btrim(o.class) and student_name = o.student_name;

  v_bal   := coalesce(v_bal, 0);
  v_earned := coalesce(v_earned, 0);
  v_spent := coalesce(v_spent, 0);

  select avatar, coalesce(frame, 'none'), coalesce(card_theme, '')
    into v_av, v_fr, v_ct
    from public.student_info
   where btrim(class) = btrim(o.class) and student_name = o.student_name
   limit 1;

  v_inv := exists (
    select 1 from public.student_inventory iv
     where btrim(iv.class) = btrim(o.class) and iv.student_name = o.student_name
       and iv.item_type = o.item_type and iv.item_key = o.item_key);

  if o.coupon_id is not null then
    select c.id, c.status into v_coupon_id, v_coupon_status
      from public.student_coupon c where c.id = o.coupon_id;
  elsif o.item_type = 'daily' then
    select c.id, c.status into v_coupon_id, v_coupon_status
      from public.student_coupon c
     where btrim(c.class) = btrim(o.class) and c.student_name = o.student_name
       and c.item_key = o.item_key and c.status = 'unused'
     order by c.issued_at desc limit 1;
  end if;

  if o.item_type = 'avatar' and coalesce(v_av, '') = o.item_key then
    v_equip := 'avatar'; v_equip_to := '回落到按姓名自动分配的头像';
  elsif o.item_type = 'frame' and coalesce(v_fr, 'none') = o.item_key then
    v_equip := 'frame'; v_equip_to := '取下头像框';
  elsif o.item_type = 'theme' and coalesce(v_ct, '') = o.item_key then
    v_equip := 'theme'; v_equip_to := '清空卡片主题';
  end if;

  if o.status = 'refunded' then
    v_block := 'already_refunded';
  elsif o.status <> 'active' then
    v_block := 'order_not_active';
  elsif o.item_type = 'daily' and v_coupon_id is not null and coalesce(v_coupon_status, '') = 'used' then
    v_block := 'coupon_used';
  elsif o.item_type in ('pet_food', 'pet_egg', 'pet_tool', 'plant_seed') then
    v_block := 'use_pet_refund';   -- 宠物类订单走 161 的专用回退
  end if;

  return jsonb_build_object(
    'ok', true,
    'order', jsonb_build_object(
      'id', o.id, 'class', o.class, 'student_name', o.student_name,
      'item_key', o.item_key, 'item_type', o.item_type, 'item_name', o.item_name,
      'qty', o.qty, 'unit_price', o.unit_price, 'star_spent', o.star_spent,
      'status', o.status, 'refund_status', o.refund_status,
      'source', o.source, 'created_at', o.created_at,
      'refunded_at', o.refunded_at, 'refunded_by', o.refunded_by,
      'refund_reason', o.refund_reason),
    'refundable', (v_block = ''),
    'block_reason', v_block,
    'stars', o.star_spent,
    'balance_before', v_bal,
    'balance_after', v_bal + o.star_spent,
    'total_earned', v_earned,
    'total_spent_before', v_spent,
    'total_spent_after', greatest(0, v_spent - o.star_spent),
    'in_inventory', v_inv,
    'inventory_action', case when v_inv then 'removed' else '' end,
    'equip_action', case when v_equip = '' then '' else 'unequip_' || v_equip end,
    'equip_field', v_equip,
    'equip_current', case when v_equip = 'avatar' then coalesce(v_av, '')
                          when v_equip = 'frame'  then coalesce(v_fr, '')
                          when v_equip = 'theme'  then coalesce(v_ct, '')
                          else '' end,
    'equip_reset_to', v_equip_to,
    'coupon_status', coalesce(v_coupon_status, ''),
    'coupon_action', case when o.item_type = 'daily' and v_coupon_id is not null
                           and coalesce(v_coupon_status, '') = 'unused' then 'removed' else '' end,
    'ledger_action', case when o.star_spent > 0 then 'add' else '' end
  );
end;
$$;

create or replace function public.refund_shop_order(
  p_order_id uuid,
  p_operator text default null,
  p_reason   text default null
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  o         record;
  v_guard   jsonb := public.shop_admin_guard();
  v_op      text;
  v_reason  text := btrim(coalesce(p_reason, ''));
  v_bal     int := 0;
  v_before  int := 0;
  v_spent   int := 0;
  v_coupon_id     uuid;
  v_coupon_status text := '';
  v_av      text;
  v_fr      text;
  v_ct      text;
  v_equip   text := '';
  v_inv     text := '';
  v_cpn     text := '';
  v_ledger  uuid;
  v_sid     uuid;
begin
  if coalesce((v_guard->>'ok')::boolean, false) is not true then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  -- 操作人：优先取登录邮箱，其次取调用方传入，最后兜底为"教师"
  v_op := nullif(btrim(coalesce(p_operator, '')), '');
  if v_op is null then
    begin
      v_op := nullif(btrim(coalesce(current_setting('request.jwt.claims', true), '')::jsonb ->> 'email'), '');
    exception when others then
      v_op := null;
    end;
  end if;
  v_op := coalesce(v_op, '教师');

  if v_reason = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_reason');
  end if;

  -- 行锁：同一订单并发回退只会成功一次
  select * into o from public.shop_order where id = p_order_id for update;
  if o.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_order');
  end if;
  if o.status = 'refunded' then
    return jsonb_build_object('ok', false, 'reason', 'already_refunded');
  end if;
  if o.status <> 'active' then
    return jsonb_build_object('ok', false, 'reason', 'order_not_active');
  end if;
  -- 宠物类订单（粮食 / 蛋 / 道具 / 种子）必须走 161 的专用回退：
  -- 旧回退只会退星光值，不会收回粮食、蛋、道具和种子
  if o.item_type in ('pet_food', 'pet_egg', 'pet_tool', 'plant_seed') then
    return jsonb_build_object('ok', false, 'reason', 'use_pet_refund');
  end if;

  -- 日常卡：已使用不允许回退
  if o.coupon_id is not null then
    select c.id, c.status into v_coupon_id, v_coupon_status
      from public.student_coupon c where c.id = o.coupon_id for update;
  elsif o.item_type = 'daily' then
    select c.id, c.status into v_coupon_id, v_coupon_status
      from public.student_coupon c
     where btrim(c.class) = btrim(o.class) and c.student_name = o.student_name
       and c.item_key = o.item_key and c.status = 'unused'
     order by c.issued_at desc limit 1
     for update;
  end if;

  if o.item_type = 'daily' and v_coupon_id is not null and coalesce(v_coupon_status, '') = 'used' then
    return jsonb_build_object('ok', false, 'reason', 'coupon_used');
  end if;

  -- 钱包行锁（没有则先建）
  select coalesce(balance, 0), coalesce(total_spent, 0)
    into v_bal, v_spent
    from public.student_wallet
   where btrim(class) = btrim(o.class) and student_name = o.student_name
   for update;

  if v_bal is null then
    insert into public.student_wallet(class, student_name, balance, total_earned, total_spent)
    values (btrim(o.class), o.student_name, 0, 0, 0)
    on conflict (class, student_name) do nothing;
    v_bal := 0; v_spent := 0;
  end if;

  v_before := coalesce(v_bal, 0);

  -- ① 星光值退回余额（累计获得 xp 不回退）
  update public.student_wallet
     set balance     = balance + o.star_spent,
         total_spent = greatest(0, total_spent - o.star_spent),
         updated_at  = now()
   where btrim(class) = btrim(o.class) and student_name = o.student_name
  returning balance into v_bal;

  if o.star_spent > 0 then
    insert into public.star_ledger(class, student_name, amount, balance_after, reason, source, ref_table, ref_id)
    values (btrim(o.class), o.student_name, o.star_spent, coalesce(v_bal, 0),
            '回退：' || coalesce(nullif(o.item_name, ''), o.item_key) || '（' || v_reason || '）',
            'refund', 'shop_order', o.id)
    returning id into v_ledger;
  end if;

  -- ② 移出衣柜 / 收回日常卡
  if o.item_type <> 'daily' then
    delete from public.student_inventory
     where btrim(class) = btrim(o.class) and student_name = o.student_name
       and item_type = o.item_type and item_key = o.item_key;
    if found then v_inv := 'removed'; end if;
  else
    if v_coupon_id is not null and coalesce(v_coupon_status, '') = 'unused' then
      delete from public.student_coupon where id = v_coupon_id;
      v_cpn := 'removed';
    end if;
  end if;

  -- ③ 正在佩戴则卸下
  select avatar, coalesce(frame, 'none'), coalesce(card_theme, '')
    into v_av, v_fr, v_ct
    from public.student_info
   where btrim(class) = btrim(o.class) and student_name = o.student_name
   limit 1;

  if o.item_type = 'avatar' and coalesce(v_av, '') = o.item_key then
    v_equip := 'unequip_avatar';
    update public.student_info set avatar = null
     where btrim(class) = btrim(o.class) and student_name = o.student_name;
  elsif o.item_type = 'frame' and coalesce(v_fr, 'none') = o.item_key then
    v_equip := 'unequip_frame';
    update public.student_info set frame = 'none'
     where btrim(class) = btrim(o.class) and student_name = o.student_name;
  elsif o.item_type = 'theme' and coalesce(v_ct, '') = o.item_key then
    v_equip := 'unequip_theme';
    update public.student_info set card_theme = null
     where btrim(class) = btrim(o.class) and student_name = o.student_name;
  end if;

  -- ④ 订单状态
  update public.shop_order
     set status        = 'refunded',
         refund_status = 'refunded',
         refunded_at   = now(),
         refunded_by   = v_op,
         refund_reason = v_reason
   where id = o.id;

  -- ⑤ 审计日志
  insert into public.shop_refund_audit(
    order_id, action, class, student_name, item_key, item_name, item_type, qty,
    stars_refunded, balance_before, balance_after, status_before, status_after,
    equip_action, inventory_action, coupon_action, ledger_id, operator, reason, detail)
  values (
    o.id, 'refund', btrim(o.class), o.student_name, o.item_key, o.item_name, o.item_type, o.qty,
    o.star_spent, v_before, coalesce(v_bal, 0), o.status, 'refunded',
    v_equip, v_inv, v_cpn, v_ledger, v_op, v_reason,
    jsonb_build_object(
      'order', to_jsonb(o),
      'balance_before', v_before,
      'balance_after', v_bal,
      'total_spent_after', greatest(0, v_spent - o.star_spent),
      'equip_action', v_equip,
      'inventory_action', v_inv,
      'coupon_action', v_cpn));

  return jsonb_build_object(
    'ok', true,
    'order_id', o.id,
    'student_name', o.student_name,
    'class', btrim(o.class),
    'item_name', o.item_name,
    'stars_refunded', o.star_spent,
    'balance_before', v_before,
    'balance_after', coalesce(v_bal, 0),
    'equip_action', v_equip,
    'inventory_action', v_inv,
    'coupon_action', v_cpn,
    'operator', v_op,
    'reason', v_reason,
    'refunded_at', now()
  );
end;
$$;

-- ------------------------------------------------------------
-- 6. 补漏：buy_shop_item 的「单份粮食」分支原来没写粮食流水
-- ------------------------------------------------------------
create or replace function public.buy_shop_item(p_class text, p_student text, p_item_key text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  it      record;
  v_sp    jsonb;
  v_pay   int;
  v_disc  int;
  v_first boolean;
  v_held  int;
  v_cid   uuid;
  v_oid   uuid;
  v_eid   uuid;
  v_tool  text;
  v_seed  text;
  v_qty   int;
  v_last  timestamptz;
  v_bal   int;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 串行化同一学生的并发兑换，避免首次半价被重复使用
  perform 1 from public.student_wallet
   where class = v_class and student_name = v_name
   for update;

  select * into it from public.shop_item where item_key = btrim(p_item_key) and enabled;
  if it.item_key is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_item');
  end if;

  -- 首次购买：从未有过「付过钱」的兑换，也没买过日常卡
  v_first := not exists (
               select 1 from public.student_inventory
                where class = v_class and student_name = v_name
                  and source = 'purchase' and price_paid > 0)
             and not exists (
               select 1 from public.student_coupon
                where class = v_class and student_name = v_name);

  -- 班级等级折扣：原价 > 10 才打折，折上折，四舍五入取整（见 0b 段）
  v_disc := public.shop_price_of(v_class, it.price);

  -- 宠物类商品不参与首次半价；首次半价与班级折扣不叠加，取更低的一个
  v_pay := case when v_first and it.price > 0
                  and it.item_type not in ('pet_food', 'pet_egg', 'pet_tool', 'plant_seed')
                then least(ceil(it.price / 2.0)::int, v_disc)
                else v_disc end;

  -- 日常卡：14 天冷却，冷却期内不允许购买
  if it.item_type = 'daily' then
    select max(c.issued_at) into v_last
      from public.student_coupon c
     where btrim(c.class) = v_class and btrim(c.student_name) = v_name
       and c.item_key = it.item_key;

    if v_last is not null and v_last > now() - interval '14 days' then
      return jsonb_build_object(
        'ok', false,
        'reason', 'cooldown',
        'days_left', ceil(extract(epoch from (v_last + interval '14 days' - now())) / 86400.0)::int,
        'cooldown_until', v_last + interval '14 days'
      );
    end if;
  end if;

  -- 宠物粮食：单份购买走这里（批量走 pet_buy_food）
  if it.item_type = 'pet_food' then
    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
    values (v_class, v_name, 1, 0, 1, 0, 0)
    on conflict (class, student_name) do update
      set balance      = public.pet_food.balance + 1,
          total_bought = public.pet_food.total_bought + 1,
          updated_at   = now()
    returning balance into v_bal;

    -- 161 补漏：单份购买原来没写粮食流水，回退时无法从流水核对
    insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
    values (v_class, v_name, 1, coalesce(v_bal, 1), 'buy', 'pet_food', '商店购买 ×1');

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
    returning id into v_oid;

    return jsonb_build_object('ok', true, 'order_id', v_oid, 'item_key', it.item_key,
                              'item_type', it.item_type, 'name', it.name, 'price', v_pay,
                              'balance', case when v_sp is null then null else (v_sp->>'balance')::int end);
  end if;

  -- 宠物蛋：**不再当场开**，扣星光值后把蛋放进背包
  --     · 盲盒蛋：开始 6 小时孵化（hatch_at = now() + 6 小时）
  --     · 指定蛋：hatch_at 为 null，在背包里用小型孵蛋器直接打开
  if it.item_type = 'pet_egg' then
    -- 指定蛋：已拥有该伙伴，或背包里已经有同一颗蛋 → 不卖
    if it.item_key <> 'egg:blind' then
      if exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name
                    and pet_key = replace(it.item_key, 'egg:', '')) then
        return jsonb_build_object('ok', false, 'reason', 'owned');
      end if;
      if exists (select 1 from public.pet_egg_item
                  where class = v_class and student_name = v_name
                    and egg_key = it.item_key and status = 'waiting') then
        return jsonb_build_object('ok', false, 'reason', 'in_bag');
      end if;
    end if;

    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_egg_item(class, student_name, egg_key, is_blind, hatch_at, cost)
    values (v_class, v_name, it.item_key, it.item_key = 'egg:blind',
            case when it.item_key = 'egg:blind' then now() + interval '6 hours' else null end,
            v_pay)
    returning id into v_eid;

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
    returning id into v_oid;

    return jsonb_build_object('ok', true, 'order_id', v_oid, 'item_key', it.item_key,
                              'item_type', it.item_type, 'name', it.name, 'price', v_pay,
                              'balance', case when v_sp is null then null else (v_sp->>'balance')::int end,
                              'egg_id', v_eid,
                              'is_blind', it.item_key = 'egg:blind',
                              'hatch_at', case when it.item_key = 'egg:blind'
                                               then now() + interval '6 hours' else null end);
  end if;

  -- 孵化道具：时空孵化箱 / 镊子（各加速 3 小时，可重复购买，叠加数量）
  if it.item_type = 'pet_tool' then
    v_tool := replace(it.item_key, 'tool:', '');
    if v_tool not in ('timebox', 'tweezers') then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;

    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_bag_item(class, student_name, item_key, qty)
    values (v_class, v_name, v_tool, 1)
    on conflict (class, student_name, item_key) do update
      set qty        = public.pet_bag_item.qty + 1,
          updated_at = now()
    returning qty into v_qty;

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
    returning id into v_oid;

    return jsonb_build_object('ok', true, 'order_id', v_oid, 'item_key', it.item_key,
                              'item_type', it.item_type, 'name', it.name, 'price', v_pay,
                              'balance', case when v_sp is null then null else (v_sp->>'balance')::int end,
                              'tool', v_tool, 'held', v_qty);
  end if;

  -- 植物种子：可重复购买，数量累计在背包里（不参与首次半价 / 班级折扣）
  if it.item_type = 'plant_seed' then
    v_seed := replace(it.item_key, 'seed:', '');
    if not exists (select 1 from public.plant_species
                    where seed_key = v_seed and enabled) then
      return jsonb_build_object('ok', false, 'reason', 'bad_item');
    end if;

    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.pet_seed_item(class, student_name, seed_key, qty)
    values (v_class, v_name, v_seed, 1)
    on conflict (class, student_name, seed_key) do update
      set qty        = public.pet_seed_item.qty + 1,
          updated_at = now()
    returning qty into v_qty;

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status, source, ref_key)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none', 'purchase', 'buy:' || gen_random_uuid()::text)
    returning id into v_oid;

    return jsonb_build_object('ok', true, 'order_id', v_oid, 'item_key', it.item_key,
                              'item_type', it.item_type, 'name', it.name, 'price', v_pay,
                              'balance', case when v_sp is null then null else (v_sp->>'balance')::int end,
                              'seed', v_seed, 'held', v_qty);
  end if;

  -- 日常卡：可重复购买，不进库存表
  if it.item_type = 'daily' then
    if v_pay > 0 then
      v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
      if not coalesce((v_sp->>'ok')::boolean, false) then
        return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                  'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
      end if;
    end if;

    insert into public.student_coupon(class, student_name, item_key, name, price_paid)
    values (v_class, v_name, it.item_key, it.name, v_pay)
    returning id into v_cid;

    insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                  qty, unit_price, star_spent, status, refund_status,
                                  source, ref_key, coupon_id)
    values (v_class, v_name, it.item_key, it.item_type, it.name,
            1, v_pay, v_pay, 'active', 'none',
            'purchase', 'buy:' || gen_random_uuid()::text, v_cid)
    returning id into v_oid;

    select count(*) into v_held from public.student_coupon
     where class = v_class and student_name = v_name
       and item_key = it.item_key and status = 'unused';

    return jsonb_build_object(
      'ok', true,
      'order_id', v_oid,
      'item_key', it.item_key,
      'item_type', it.item_type,
      'name', it.name,
      'price', v_pay,
      'first_discount_used', v_first,
      'held', v_held,
      'balance', case when v_sp is null then null else (v_sp->>'balance')::int end
    );
  end if;

  if exists (select 1 from public.student_inventory
              where class = v_class and student_name = v_name
                and item_type = it.item_type and item_key = it.item_key) then
    return jsonb_build_object('ok', false, 'reason', 'owned');
  end if;

  if v_pay > 0 then
    v_sp := public.star_spend(v_class, v_name, v_pay, '兑换：' || it.name, 'spend');
    if not coalesce((v_sp->>'ok')::boolean, false) then
      return jsonb_build_object('ok', false, 'reason', 'not_enough',
                                'balance', coalesce((v_sp->>'balance')::int, 0), 'price', v_pay);
    end if;
  end if;

  insert into public.student_inventory(class, student_name, item_type, item_key, price_paid, source)
  values (v_class, v_name, it.item_type, it.item_key, v_pay, 'purchase')
  on conflict do nothing;

  insert into public.shop_order(class, student_name, item_key, item_type, item_name,
                                qty, unit_price, star_spent, status, refund_status,
                                source, ref_key, coupon_id)
  values (v_class, v_name, it.item_key, it.item_type, it.name,
          1, v_pay, v_pay, 'active', 'none',
          'purchase', 'buy:' || gen_random_uuid()::text, null)
  returning id into v_oid;

  return jsonb_build_object(
    'ok', true,
    'order_id', v_oid,
    'item_key', it.item_key,
    'item_type', it.item_type,
    'name', it.name,
    'price', v_pay,
    'first_discount_used', v_first,
    'balance', case when v_sp is null then null else (v_sp->>'balance')::int end
  );
end;
$$;

-- ------------------------------------------------------------
-- 7. 自查
-- ------------------------------------------------------------
select count(*) as 粮食订单数,
       count(*) filter (where status = 'active')   as 可回退,
       count(*) filter (where status = 'refunded') as 已回退
  from public.shop_order where item_type = 'pet_food';

select count(*) as 粮食回退留痕 from public.pet_food_refund;

-- 粮食恒等式自检（应为 0 行）
select class, student_name, balance, total_gained, total_bought, total_fed, total_revoked
  from public.pet_food
 where balance <> total_gained + total_bought - total_fed - total_revoked;

notify pgrst, 'reload schema';
