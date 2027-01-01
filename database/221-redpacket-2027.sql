-- ============================================================================
-- 221 · 2027 新年抢红包（1 月 4 日 00:00 ～ 1 月 7 日 00:00，北京时间）
-- ----------------------------------------------------------------------------
-- 玩法口径（与老师确认）：
--   1) 每个学生一份独立的 6 个红包：5 个普通包 + 1 个面值「2027 星宠能量」的大奖包；
--      普通包面值从吉祥数池（60~88）里各抽 1 个不重复的数，星光值、星晶同数；
--   2) 学生进入自己的主页即弹抢红包界面：先看清 6 个包的面值 → 翻面 → 洗牌 → 选 2 个；
--      确认提交前可以改选，提交后锁死；
--   3) 开奖（服务端提交那一刻一次算清，反复点 / 重进都不重抽）：
--        · 选中的每个包各自独立抽 1% 大奖（每人最多 2 次机会）；
--        · 命中 → 该包发 2027 星宠能量（不再发星光值 / 星晶）；
--        · 未命中 → 面值 2027 的包降级重新随机一个吉祥数（星光值 + 星晶各一份），
--                   普通包按面值发（星光值 + 星晶）；
--   4) 到账口径：
--        星光值   → star_adjust_xp（xp / 等级 / 钱包 / 班级经验 / 能量粮食同步）
--                   + xp_log（source='redpacket'，ref_id=领取记录 id，label='抢红包'）
--        星晶     → pet_food（balance / total_gained 同增，恒等式不变）
--                   + pet_food_ledger（source='redpacket'）
--        星宠能量 → pet_energy_add（student_wallet.energy + pet_energy_ledger，
--                   source='redpacket'）
--   5) 结果只回传学生本人；不做班级播报；1 月 6 日 24 点后未选的自动作废。
--   6) 测试学生（student_info.is_test = true）可以参与，且不受活动时间窗口限制
--      —— 方便老师上线前 / 活动后随时拿测试学生演练验收；真实学生仍严格按
--      1 月 4 日 00:00 ~ 1 月 7 日 00:00（北京时间）执行。
--
-- 幂等：可整段重跑（表 if not exists；函数 create or replace；
--       配置行 on conflict do nothing，不覆盖老师已调过的参数）。
-- 执行位置：Supabase Dashboard → SQL Editor（整段 Run）。
-- ============================================================================

-- 0. 前置检查 ----------------------------------------------------------------
do $$
begin
  if to_regclass('public.student_info') is null
     or to_regclass('public.xp_log') is null
     or to_regclass('public.student_wallet') is null
     or to_regclass('public.pet_food') is null
     or to_regclass('public.pet_food_ledger') is null
     or to_regclass('public.pet_energy_ledger') is null then
    raise exception '缺少 student_info / xp_log / student_wallet / pet_food / pet_food_ledger / pet_energy_ledger 等基础表，请先确认 158 / 166 已执行';
  end if;
  if to_regprocedure('public.star_adjust_xp(text,text,int)') is null
     or to_regprocedure('public.xp_today()') is null
     or to_regprocedure('public.pet_energy_add(text,text,int,text,text,text)') is null then
    raise exception '缺少 star_adjust_xp / xp_today / pet_energy_add，请先确认 137 / 166 / 208 已执行';
  end if;
end $$;

-- 一、活动配置（单行） --------------------------------------------------------
create table if not exists public.redpacket_event (
  id             int primary key default 1 check (id = 1),
  title          text not null default '新年抢红包',
  start_at       timestamptz not null default '2027-01-04 00:00:00+08',
  end_at         timestamptz not null default '2027-01-07 00:00:00+08',
  packet_count   int  not null default 6   check (packet_count between 2 and 12),
  pick_count     int  not null default 2   check (pick_count between 1 and 12),
  jackpot_amount int  not null default 2027 check (jackpot_amount > 0),
  jackpot_rate   numeric(6,4) not null default 0.0100 check (jackpot_rate >= 0 and jackpot_rate <= 1),
  lucky_pool     int[] not null default array[60, 62, 65, 66, 68, 76, 78, 80, 86, 88],
  updated_at     timestamptz not null default now(),
  constraint redpacket_event_window_chk check (end_at > start_at),
  constraint redpacket_event_pick_chk   check (pick_count <= packet_count)
);
comment on table public.redpacket_event is
  '221 新年抢红包配置（单行）：窗口、包数、选几个、大奖面值、大奖概率、吉祥数池';

insert into public.redpacket_event(id)
values (1)
on conflict (id) do nothing;

alter table public.redpacket_event enable row level security;
drop policy if exists p_redpacket_event_teacher on public.redpacket_event;
create policy p_redpacket_event_teacher on public.redpacket_event
  for all to authenticated using (true) with check (true);
revoke all on public.redpacket_event from public, anon;
grant select, insert, update, delete on public.redpacket_event to authenticated;

-- 二、每位学生自己的 6 个红包（第一次打开时生成，幂等） ------------------------
create table if not exists public.redpacket_packet (
  id            uuid primary key default gen_random_uuid(),
  event_id      int  not null references public.redpacket_event(id) on delete cascade,
  class         text not null,
  student_name  text not null,
  slot          smallint not null check (slot between 1 and 12),   -- 生成时的槽位（仅用于排序，前端自行洗牌）
  face_star     int  not null default 0 check (face_star >= 0),    -- 面值：星光值
  face_crystal  int  not null default 0 check (face_crystal >= 0), -- 面值：星晶
  jackpot_face  boolean not null default false,                    -- 面值是否为「2027 星宠能量」
  created_at    timestamptz not null default now(),
  unique (event_id, class, student_name, slot)
);
create index if not exists idx_redpacket_packet_owner
  on public.redpacket_packet (event_id, class, student_name);
comment on table public.redpacket_packet is
  '221 抢红包：每个学生独立一份的 6 个红包面值（5 个吉祥数普通包 + 1 个 2027 面值大奖包）';

alter table public.redpacket_packet enable row level security;
drop policy if exists p_redpacket_packet_teacher on public.redpacket_packet;
create policy p_redpacket_packet_teacher on public.redpacket_packet
  for all to authenticated using (true) with check (true);
revoke all on public.redpacket_packet from public, anon;
grant select, insert, update, delete on public.redpacket_packet to authenticated;

-- 三、领取结果（每生一条，提交即锁死，重复提交只回放） ------------------------
create table if not exists public.redpacket_claim (
  id             uuid primary key default gen_random_uuid(),
  event_id       int  not null references public.redpacket_event(id) on delete cascade,
  class          text not null,
  student_name   text not null,
  pick_ids       uuid[] not null,                -- 选中的红包 id（提交顺序）
  result         jsonb  not null default '[]'::jsonb,  -- 逐包开奖明细
  star_total     int  not null default 0 check (star_total >= 0),
  crystal_total  int  not null default 0 check (crystal_total >= 0),
  energy_total   int  not null default 0 check (energy_total >= 0),
  jackpot_hit    boolean not null default false,
  created_at     timestamptz not null default now(),
  unique (event_id, class, student_name)
);
comment on table public.redpacket_claim is
  '221 抢红包：每生一条领取结果；提交那一刻服务端算清并落账，重进/重点只回放不重抽';

alter table public.redpacket_claim enable row level security;
drop policy if exists p_redpacket_claim_teacher on public.redpacket_claim;
create policy p_redpacket_claim_teacher on public.redpacket_claim
  for all to authenticated using (true) with check (true);
revoke all on public.redpacket_claim from public, anon;
grant select, insert, update, delete on public.redpacket_claim to authenticated;

-- 四、查询状态：能不能抢 / 已选过没有 / 自己的结果 ----------------------------
create or replace function public.redpacket_status(
  p_class text,
  p_student text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_class   text := btrim(coalesce(p_class, ''));
  v_name    text := btrim(coalesce(p_student, ''));
  v_ev      public.redpacket_event%rowtype;
  v_now     timestamptz := now();
  v_is_test boolean := false;
  v_claim   public.redpacket_claim%rowtype;
  v_has_clm boolean := false;
  v_packets jsonb := '[]'::jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'bad_args', 'msg', '缺少班级或姓名');
  end if;

  select coalesce(is_test, false) into v_is_test
    from public.student_info
   where class = v_class and student_name = v_name
   limit 1;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student', 'msg', '名单里找不到这位同学');
  end if;

  select * into v_ev from public.redpacket_event where id = 1;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_event', 'msg', '红包活动还没配置');
  end if;

  select * into v_claim
    from public.redpacket_claim
   where event_id = 1 and class = v_class and student_name = v_name;
  v_has_clm := found;

  if not v_has_clm then
    select coalesce(jsonb_agg(jsonb_build_object(
             'id',            pk.id,
             'face_star',     pk.face_star,
             'face_crystal',  pk.face_crystal,
             'jackpot_face',  pk.jackpot_face
           ) order by pk.slot), '[]'::jsonb)
      into v_packets
      from public.redpacket_packet pk
     where pk.event_id = 1 and pk.class = v_class and pk.student_name = v_name;
  end if;

  return jsonb_build_object(
    'ok',           true,
    'in_window',    (v_is_test or (v_now >= v_ev.start_at and v_now < v_ev.end_at)),
    'started',      (v_is_test or v_now >= v_ev.start_at),
    'ended',        ((not v_is_test) and v_now >= v_ev.end_at),
    'is_test',      v_is_test,
    'server_now',   v_now,
    'title',        v_ev.title,
    'start_at',     v_ev.start_at,
    'end_at',       v_ev.end_at,
    'packet_count', v_ev.packet_count,
    'pick_count',   v_ev.pick_count,
    'submitted',    v_has_clm,
    'opened',       (v_has_clm or jsonb_array_length(v_packets) > 0),
    'packets',      case when v_has_clm then '[]'::jsonb else v_packets end,
    'claim',        case when v_has_clm then jsonb_build_object(
                              'result',        v_claim.result,
                              'star_total',    v_claim.star_total,
                              'crystal_total', v_claim.crystal_total,
                              'energy_total',  v_claim.energy_total,
                              'jackpot_hit',   v_claim.jackpot_hit,
                              'created_at',    v_claim.created_at
                            ) else null end
  );
end;
$$;

-- 五、打开红包：第一次生成 6 个包，之后重复调用返回同一份 ----------------------
create or replace function public.redpacket_open(
  p_class text,
  p_student text
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_class   text := btrim(coalesce(p_class, ''));
  v_name    text := btrim(coalesce(p_student, ''));
  v_ev      public.redpacket_event%rowtype;
  v_now     timestamptz := now();
  v_is_test boolean := false;
  v_claim   public.redpacket_claim%rowtype;
  v_have    int := 0;
  v_pool    int[];
  v_jslot   int;
  v_i       int;
  v_k       int;
  v_num     int;
  v_packets jsonb := '[]'::jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'bad_args', 'msg', '缺少班级或姓名');
  end if;

  select coalesce(is_test, false) into v_is_test
    from public.student_info
   where class = v_class and student_name = v_name
   limit 1;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student', 'msg', '名单里找不到这位同学');
  end if;

  select * into v_ev from public.redpacket_event where id = 1;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_event', 'msg', '红包活动还没配置');
  end if;

  -- 同一学生的打开 / 提交串行化：避免并发重复生成或重复开奖
  perform pg_advisory_xact_lock(
    hashtextextended('redpacket:' || v_class || '|' || v_name, 0)
  );

  -- 已提交过：无论窗口内外都只回放自己的结果，绝不重开/重抽
  select * into v_claim
    from public.redpacket_claim
   where event_id = 1 and class = v_class and student_name = v_name;
  if found then
    return jsonb_build_object(
      'ok', true, 'submitted', true,
      'claim', jsonb_build_object(
        'result',        v_claim.result,
        'star_total',    v_claim.star_total,
        'crystal_total', v_claim.crystal_total,
        'energy_total',  v_claim.energy_total,
        'jackpot_hit',   v_claim.jackpot_hit,
        'created_at',    v_claim.created_at
      )
    );
  end if;

  -- 真实学生严格按活动窗口；测试学生不受窗口限制（方便老师随时演练验收）
  if (not v_is_test) and v_now < v_ev.start_at then
    return jsonb_build_object('ok', false, 'reason', 'not_started', 'msg', '红包还没到开抢时间',
                              'start_at', v_ev.start_at);
  end if;
  if (not v_is_test) and v_now >= v_ev.end_at then
    return jsonb_build_object('ok', false, 'reason', 'ended', 'msg', '红包活动已经结束',
                              'end_at', v_ev.end_at);
  end if;

  select count(*) into v_have
    from public.redpacket_packet
   where event_id = 1 and class = v_class and student_name = v_name;

  if v_have = 0 then
    if coalesce(array_length(v_ev.lucky_pool, 1), 0) < (v_ev.packet_count - 1) then
      return jsonb_build_object('ok', false, 'reason', 'bad_config', 'msg', '吉祥数池数量不够分');
    end if;

    v_pool  := v_ev.lucky_pool;
    v_jslot := 1 + floor(random() * v_ev.packet_count)::int;

    for v_i in 1..v_ev.packet_count loop
      continue when v_i = v_jslot;
      v_k   := 1 + floor(random() * array_length(v_pool, 1))::int;
      v_num := v_pool[v_k];
      v_pool := array_remove(v_pool, v_num);
      insert into public.redpacket_packet
        (event_id, class, student_name, slot, face_star, face_crystal, jackpot_face)
      values
        (1, v_class, v_name, v_i, v_num, v_num, false)
      on conflict (event_id, class, student_name, slot) do nothing;
    end loop;

    insert into public.redpacket_packet
      (event_id, class, student_name, slot, face_star, face_crystal, jackpot_face)
    values
      (1, v_class, v_name, v_jslot, 0, 0, true)
    on conflict (event_id, class, student_name, slot) do nothing;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id',           pk.id,
           'face_star',    pk.face_star,
           'face_crystal', pk.face_crystal,
           'jackpot_face', pk.jackpot_face
         ) order by pk.slot), '[]'::jsonb)
    into v_packets
    from public.redpacket_packet pk
   where pk.event_id = 1 and pk.class = v_class and pk.student_name = v_name;

  return jsonb_build_object(
    'ok',            true,
    'submitted',     false,
    'packets',       v_packets,
    'packet_count',  v_ev.packet_count,
    'pick_count',    v_ev.pick_count,
    'jackpot_amount', v_ev.jackpot_amount
  );
end;
$$;

-- 六、提交开奖：一次锁定，逐包抽 1%，当场落三本账 ------------------------------
create or replace function public.redpacket_submit(
  p_class text,
  p_student text,
  p_ids uuid[]
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_class   text := btrim(coalesce(p_class, ''));
  v_name    text := btrim(coalesce(p_student, ''));
  v_ev      public.redpacket_event%rowtype;
  v_now     timestamptz := now();
  v_is_test boolean := false;
  v_claim   public.redpacket_claim%rowtype;
  v_new_id  uuid := gen_random_uuid();
  v_lucky   int[];
  v_ids     uuid[];
  v_n       int := 0;
  v_i       int;
  v_pk      public.redpacket_packet%rowtype;
  v_hit     boolean;
  v_kind    text;
  v_num     int;
  v_star    int;
  v_crystal int;
  v_energy  int;
  v_star_total    int := 0;
  v_crystal_total int := 0;
  v_energy_total  int := 0;
  v_any_jackpot   boolean := false;
  v_result        jsonb := '[]'::jsonb;
  v_fb            int := 0;
  v_inserted      int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'bad_args', 'msg', '缺少班级或姓名');
  end if;

  select coalesce(is_test, false) into v_is_test
    from public.student_info
   where class = v_class and student_name = v_name
   limit 1;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student', 'msg', '名单里找不到这位同学');
  end if;

  select * into v_ev from public.redpacket_event where id = 1;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_event', 'msg', '红包活动还没配置');
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('redpacket:' || v_class || '|' || v_name, 0)
  );

  -- 已提交过：原样回放，绝不重抽（反复点确认不会刷新结果）
  select * into v_claim
    from public.redpacket_claim
   where event_id = 1 and class = v_class and student_name = v_name;
  if found then
    return jsonb_build_object(
      'ok', true, 'submitted', true, 'replay', true,
      'claim', jsonb_build_object(
        'result',        v_claim.result,
        'star_total',    v_claim.star_total,
        'crystal_total', v_claim.crystal_total,
        'energy_total',  v_claim.energy_total,
        'jackpot_hit',   v_claim.jackpot_hit,
        'created_at',    v_claim.created_at
      )
    );
  end if;

  -- 真实学生严格按活动窗口；测试学生不受窗口限制（方便老师随时演练验收）
  if (not v_is_test) and v_now < v_ev.start_at then
    return jsonb_build_object('ok', false, 'reason', 'not_started', 'msg', '红包还没到开抢时间',
                              'start_at', v_ev.start_at);
  end if;
  if (not v_is_test) and v_now >= v_ev.end_at then
    return jsonb_build_object('ok', false, 'reason', 'ended', 'msg', '红包活动已经结束',
                              'end_at', v_ev.end_at);
  end if;

  -- 校验：恰好选 pick_count 个、不重复、全部是本人这次活动的红包
  if p_ids is null or coalesce(array_length(p_ids, 1), 0) <> v_ev.pick_count then
    return jsonb_build_object('ok', false, 'reason', 'bad_pick',
                              'msg', '要选 ' || v_ev.pick_count || ' 个红包');
  end if;

  select array_agg(distinct x) into v_ids from unnest(p_ids) as x;
  if coalesce(array_length(v_ids, 1), 0) <> v_ev.pick_count then
    return jsonb_build_object('ok', false, 'reason', 'bad_pick', 'msg', '不能重复选同一个红包');
  end if;

  select count(*) into v_n
    from public.redpacket_packet pk
   where pk.event_id = 1
     and pk.class = v_class
     and pk.student_name = v_name
     and pk.id = any(v_ids);
  if v_n <> v_ev.pick_count then
    return jsonb_build_object('ok', false, 'reason', 'bad_pick', 'msg', '红包不属于你，请重新打开');
  end if;

  -- 逐包开奖
  for v_i in 1..array_length(p_ids, 1) loop
    select * into v_pk
      from public.redpacket_packet pk
     where pk.id = p_ids[v_i]
       and pk.event_id = 1
       and pk.class = v_class
       and pk.student_name = v_name;

    v_star := 0; v_crystal := 0; v_energy := 0;
    v_hit := random() < v_ev.jackpot_rate;

    if v_hit then
      -- 命中大奖：只发 2027 星宠能量（不再发星光 / 星晶）
      v_energy := v_ev.jackpot_amount;
      v_kind   := 'jackpot';
      v_any_jackpot := true;
    elsif v_pk.jackpot_face then
      -- 面值 2027 的包没中奖：降级成普通包，当场重新随机一个吉祥数（星光 + 星晶同数）
      v_lucky   := v_ev.lucky_pool;
      v_num     := v_lucky[1 + floor(random() * array_length(v_lucky, 1))::int];
      v_star    := v_num;
      v_crystal := v_num;
      v_kind    := 'normal';
    else
      v_star    := v_pk.face_star;
      v_crystal := v_pk.face_crystal;
      v_kind    := 'normal';
    end if;

    v_star_total    := v_star_total + v_star;
    v_crystal_total := v_crystal_total + v_crystal;
    v_energy_total  := v_energy_total + v_energy;

    v_result := v_result || jsonb_build_array(jsonb_build_object(
      'id',           v_pk.id,
      'kind',         v_kind,
      'star',         v_star,
      'crystal',      v_crystal,
      'energy',       v_energy,
      'jackpot_face', v_pk.jackpot_face
    ));
  end loop;

  -- 先落领取记录（唯一键兜底并发）：插不到就是已被提交过，回放已有结果，不重复发奖
  insert into public.redpacket_claim
    (id, event_id, class, student_name, pick_ids, result,
     star_total, crystal_total, energy_total, jackpot_hit)
  values
    (v_new_id, 1, v_class, v_name, p_ids, v_result,
     v_star_total, v_crystal_total, v_energy_total, v_any_jackpot)
  on conflict (event_id, class, student_name) do nothing;
  get diagnostics v_inserted = row_count;

  if v_inserted = 0 then
    select * into v_claim
      from public.redpacket_claim
     where event_id = 1 and class = v_class and student_name = v_name;
    return jsonb_build_object(
      'ok', true, 'submitted', true, 'replay', true,
      'claim', jsonb_build_object(
        'result',        v_claim.result,
        'star_total',    v_claim.star_total,
        'crystal_total', v_claim.crystal_total,
        'energy_total',  v_claim.energy_total,
        'jackpot_hit',   v_claim.jackpot_hit,
        'created_at',    v_claim.created_at
      )
    );
  end if;

  -- 账一：星光值（star_adjust_xp 统一入口 + 星光流水，ref_id = 领取记录 id，幂等）
  if v_star_total > 0 then
    perform public.star_adjust_xp(v_class, v_name, v_star_total);
    insert into public.xp_log
      (class, student_name, source, ref_id, label, dim, xp, record_date, note)
    values
      (v_class, v_name, 'redpacket', v_new_id, '抢红包', null, v_star_total, public.xp_today(), '2027 新年抢红包')
    on conflict (source, ref_id, label) do nothing;
  end if;

  -- 账二：星晶（pet_food 余额 + 累计获得同增，恒等式保持；写 pet_food_ledger）
  if v_crystal_total > 0 then
    insert into public.pet_food
      (class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
    values
      (v_class, v_name, v_crystal_total, v_crystal_total, 0, 0, 0)
    on conflict (class, student_name) do update
      set balance      = public.pet_food.balance + v_crystal_total,
          total_gained = public.pet_food.total_gained + v_crystal_total,
          updated_at   = now()
    returning balance into v_fb;

    insert into public.pet_food_ledger
      (class, student_name, amount, balance_after, source, ref, note)
    values
      (v_class, v_name, v_crystal_total, v_fb, 'redpacket', v_new_id::text, '2027 新年抢红包');
  end if;

  -- 账三：星宠能量（2027 终极大奖；student_wallet.energy + pet_energy_ledger）
  if v_energy_total > 0 then
    perform public.pet_energy_add(
      v_class, v_name, v_energy_total, 'redpacket', v_new_id::text, '2027 新年抢红包·终极大奖'
    );
  end if;

  return jsonb_build_object(
    'ok', true, 'submitted', true, 'replay', false,
    'claim', jsonb_build_object(
      'result',        v_result,
      'star_total',    v_star_total,
      'crystal_total', v_crystal_total,
      'energy_total',  v_energy_total,
      'jackpot_hit',   v_any_jackpot,
      'created_at',    v_now
    )
  );
end;
$$;

-- 七、授权（与现有学生端 RPC 一致：anon + authenticated 可调，表本身不开给 anon） ---
revoke all on function public.redpacket_status(text, text) from public;
revoke all on function public.redpacket_open(text, text) from public;
revoke all on function public.redpacket_submit(text, text, uuid[]) from public;
grant execute on function public.redpacket_status(text, text) to anon, authenticated;
grant execute on function public.redpacket_open(text, text) to anon, authenticated;
grant execute on function public.redpacket_submit(text, text, uuid[]) to anon, authenticated;

-- 八、PostgREST 重新加载 schema / 函数缓存 --------------------------------------
notify pgrst, 'reload schema';

-- 九、自检 --------------------------------------------------------------------
do $$
declare
  v_ev  public.redpacket_event%rowtype;
  v_cnt int := 0;
begin
  if to_regclass('public.redpacket_event') is null
     or to_regclass('public.redpacket_packet') is null
     or to_regclass('public.redpacket_claim') is null then
    raise exception '221 自检失败：红包三张表不齐';
  end if;

  select * into v_ev from public.redpacket_event where id = 1;
  if not found then
    raise exception '221 自检失败：缺 redpacket_event 配置行';
  end if;
  if v_ev.packet_count <> 6 or v_ev.pick_count <> 2
     or coalesce(array_length(v_ev.lucky_pool, 1), 0) < (v_ev.packet_count - 1) then
    raise exception '221 自检失败：配置不符合口径（packet_count=%, pick_count=%, pool=%）',
      v_ev.packet_count, v_ev.pick_count, v_ev.lucky_pool;
  end if;
  if v_ev.jackpot_rate <= 0 or v_ev.jackpot_rate > 1 or v_ev.jackpot_amount <= 0 then
    raise exception '221 自检失败：大奖参数不合法';
  end if;

  select count(*) into v_cnt
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in ('redpacket_status', 'redpacket_open', 'redpacket_submit')
     and p.prosecdef;
  if v_cnt <> 3 then
    raise exception '221 自检失败：三个 RPC 缺失或不是 security definer（找到 % 个）', v_cnt;
  end if;

  if not has_function_privilege('anon', 'public.redpacket_status(text,text)', 'execute')
     or not has_function_privilege('anon', 'public.redpacket_open(text,text)', 'execute')
     or not has_function_privilege('anon', 'public.redpacket_submit(text,text,uuid[])', 'execute') then
    raise exception '221 自检失败：anon 无执行权限';
  end if;

  raise notice '221 自检通过：抢红包窗口 % ~ %，% 个包选 % 个，大奖 % 星宠能量，每包中奖率 %',
    v_ev.start_at, v_ev.end_at, v_ev.packet_count, v_ev.pick_count,
    v_ev.jackpot_amount, v_ev.jackpot_rate;
end $$;
