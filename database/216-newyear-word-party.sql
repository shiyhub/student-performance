-- ============================================================================
-- 216 · 星宠元旦词会（2026-12-31 限时一天）+ 单词消消乐难度放宽
-- ----------------------------------------------------------------------------
-- 一、单词消消乐「温和放宽」（与服务端校验同源）：
--       基础 12 对 / 90 秒（原 17 对 / 60 秒）
--       进阶 18 对 / 120 秒（原 24 对 / 80 秒）
--       挑战 26 对 / 150 秒（原 36 对 / 110 秒）
--     只改数值与说明，不改奖励（2/3/5 星光）与 5 分钟冷却；enabled 原样不动。
--
-- 二、星宠元旦词会（宠物乐园入口 → 公告按钮旁边）：
--       时间：北京时间 2026-12-31 00:00:00 ～ 2027-01-01 00:00:00（限时一天）
--       规则：每人独立计数；10 道中英选择题（5 英译中 + 5 中译英），每题 15 秒；
--       三级奖励每级只发一次，达标即发（一局里可同时拿多档）：
--         答对 >= 3 题：+9 星光
--         答对 >= 6 题：+18 星光
--         全部答对 10 题：三选二（30 星光 / 66 粮食 / 金桂年糕），当场选满 2 项确认
--       金桂年糕已拥有时不可再选（前端置灰 + 服务端校验 bad_choice）；
--       每局结束（含中途退出）进入 3 分钟冷却，按班级+学生记录，服务端校验。
--     到账口径：
--       星光 → star_adjust_xp（xp / 等级 / 钱包余额 / 累计获得 / 班级经验 / 宠物能量同步）
--               + xp_log（source='newyear'，星光账单可查）
--       粮食 → pet_food.balance + total_gained（恒等式保持不变）+ pet_food_ledger
--       年糕 → pet_owned（source='newyear'；乐园有空位自动摆上，满了进背包），
--               已有 pet_owned 记录时商店也会按 owned 拒绝重复购买
--
-- 幂等：可整段重跑。执行位置：Supabase Dashboard → SQL Editor（整段 Run）。
-- ============================================================================

-- 0. 前置检查 ----------------------------------------------------------------
do $$
begin
  if to_regclass('public.challenge_level') is null
     or to_regclass('public.student_info') is null
     or to_regclass('public.pet_owned') is null
     or to_regclass('public.pet_food') is null
     or to_regclass('public.xp_log') is null then
    raise exception '缺少 challenge_level / student_info / pet_owned / pet_food / xp_log 等基础表，请先确认 149 / 158 / 87 已执行';
  end if;
  if to_regprocedure('public.star_adjust_xp(text,text,int)') is null
     or to_regprocedure('public.xp_today()') is null then
    raise exception '缺少 star_adjust_xp / xp_today，请先确认 137 / 208 已执行';
  end if;
  if not exists (select 1 from public.pet_species where pet_key = 'niangao') then
    raise exception '缺少金桂年糕（pet_key = niangao），请先执行 213 号 SQL';
  end if;
end $$;

-- 一、消消乐三档放宽 ----------------------------------------------------------
update public.challenge_level
   set max_n   = 12,
       seconds = 90,
       note    = '12 对 · 90 秒'
 where game_key = 'en_match' and level_key = 'basic';

update public.challenge_level
   set max_n   = 18,
       seconds = 120,
       note    = '18 对 · 120 秒'
 where game_key = 'en_match' and level_key = 'advanced';

update public.challenge_level
   set max_n   = 26,
       seconds = 150,
       note    = '26 对 · 150 秒'
 where game_key = 'en_match' and level_key = 'challenge';

-- 二、活动配置（单行） --------------------------------------------------------
create table if not exists public.newyear_event_config (
  id           int primary key default 1 check (id = 1),
  start_at     timestamptz not null,
  end_at       timestamptz not null,
  cooldown_sec int not null default 180 check (cooldown_sec between 0 and 3600),
  updated_at   timestamptz not null default now(),
  constraint newyear_event_config_window_chk check (end_at > start_at)
);
comment on table public.newyear_event_config is
  '星宠元旦词会配置（216）：单行；窗口用 timestamptz，与数据库时区无关。改窗口时间即可调整活动期';

insert into public.newyear_event_config(id, start_at, end_at, cooldown_sec)
values (1, '2026-12-31 00:00:00+08', '2027-01-01 00:00:00+08', 180)
on conflict (id) do update
  set start_at     = excluded.start_at,
      end_at       = excluded.end_at,
      cooldown_sec = excluded.cooldown_sec,
      updated_at   = now();

alter table public.newyear_event_config enable row level security;
drop policy if exists p_newyear_event_config_teacher on public.newyear_event_config;
create policy p_newyear_event_config_teacher on public.newyear_event_config
  for all to authenticated using (true) with check (true);
revoke all on public.newyear_event_config from public, anon;
grant select, insert, update, delete on public.newyear_event_config to authenticated;

-- 三、每位学生的活动记录（三级奖励领取 + 三选二 + 冷却） ----------------------
create table if not exists public.newyear_event_player (
  class           text not null,
  student_name    text not null,
  t1_at           timestamptz,             -- 答对 3 题（+9 星光）领取时间
  t2_at           timestamptz,             -- 答对 6 题（+18 星光）领取时间
  t3_at           timestamptz,             -- 全对 10 题（三选二）领取时间
  choice          jsonb,                   -- 三选二选择：["star30","food66"] / ["star30","niangao"] / ...
  last_correct    int,                     -- 最近一局答对题数
  last_played_at  timestamptz,
  cooldown_until  timestamptz,             -- 下次可再挑战时间
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  primary key (class, student_name)
);
comment on table public.newyear_event_player is
  '星宠元旦词会参与记录（216）：每人一行；三级奖励各只发一次，cooldown_until 服务端校验 3 分钟冷却';
create index if not exists idx_newyear_event_player_cd on public.newyear_event_player(cooldown_until);

alter table public.newyear_event_player enable row level security;
drop policy if exists p_newyear_event_player_teacher on public.newyear_event_player;
create policy p_newyear_event_player_teacher on public.newyear_event_player
  for all to authenticated using (true) with check (true);
revoke all on public.newyear_event_player from public, anon;
grant select, insert, update, delete on public.newyear_event_player to authenticated;

-- 四、状态查询 ----------------------------------------------------------------
create or replace function public.newyear_event_status(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_cfg   public.newyear_event_config%rowtype;
  v_p     public.newyear_event_player%rowtype;
  v_now   timestamptz := now();
  v_owns  boolean := false;
  v_xp    int := 0;
  v_food  int := 0;
  v_left  int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_cfg from public.newyear_event_config where id = 1;
  if v_cfg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_config');
  end if;

  select * into v_p from public.newyear_event_player
   where class = v_class and student_name = v_name;

  select exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name and pet_key = 'niangao')
    into v_owns;
  select coalesce(xp, 0) into v_xp from public.student_info
   where class = v_class and student_name = v_name limit 1;
  select coalesce(balance, 0) into v_food from public.pet_food
   where class = v_class and student_name = v_name;

  if v_p.cooldown_until is not null and v_p.cooldown_until > v_now then
    v_left := ceil(extract(epoch from (v_p.cooldown_until - v_now)))::int;
  end if;

  return jsonb_build_object(
    'ok', true,
    'now', v_now,
    'start_at', v_cfg.start_at,
    'end_at', v_cfg.end_at,
    'cooldown_sec', v_cfg.cooldown_sec,
    'open',   (v_now >= v_cfg.start_at and v_now < v_cfg.end_at),
    'before', (v_now < v_cfg.start_at),
    'ended',  (v_now >= v_cfg.end_at),
    'claimed', jsonb_build_object(
      't1', (v_p.t1_at is not null),
      't2', (v_p.t2_at is not null),
      't3', (v_p.t3_at is not null)
    ),
    'choice', coalesce(v_p.choice, '[]'::jsonb),
    'cooldown_until', v_p.cooldown_until,
    'cooldown_left', v_left,
    'owns_niangao', v_owns,
    'xp', v_xp,
    'food', v_food
  );
end;
$$;

-- 五、一局结算（达标档一次发完 + 三选二 + 进入冷却） --------------------------
create or replace function public.newyear_event_finish(
  p_class   text,
  p_student text,
  p_correct int,
  p_choice  text[] default null
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class   text := btrim(coalesce(p_class, ''));
  v_name    text := btrim(coalesce(p_student, ''));
  v_cfg     public.newyear_event_config%rowtype;
  v_p       public.newyear_event_player%rowtype;
  v_now     timestamptz := now();
  v_correct int;
  v_t1      boolean := false;
  v_t2      boolean := false;
  v_t3      boolean := false;
  v_choice  text[] := null;
  v_new     text[] := null;
  v_x       text;
  v_granted jsonb := '[]'::jsonb;
  v_owns    boolean := false;
  v_slot    int;
  v_placed  boolean := false;
  v_used    int := 0;
  v_fb      int := 0;
  v_xp      int := 0;
  v_food    int := 0;
  v_cd      timestamptz;
  v_left    int := 0;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_cfg from public.newyear_event_config where id = 1;
  if v_cfg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_config');
  end if;
  if v_now < v_cfg.start_at then
    return jsonb_build_object('ok', false, 'reason', 'not_started', 'start_at', v_cfg.start_at);
  end if;
  if v_now >= v_cfg.end_at then
    return jsonb_build_object('ok', false, 'reason', 'ended', 'end_at', v_cfg.end_at);
  end if;

  -- 每人一行并加行锁：同一学生并发结算串行化，奖励不会双发
  insert into public.newyear_event_player(class, student_name)
  values (v_class, v_name)
  on conflict (class, student_name) do nothing;

  select * into v_p from public.newyear_event_player
   where class = v_class and student_name = v_name
   for update;

  if v_p.cooldown_until is not null and v_p.cooldown_until > v_now then
    return jsonb_build_object(
      'ok', false, 'reason', 'cooldown',
      'cooldown_until', v_p.cooldown_until,
      'cooldown_left', ceil(extract(epoch from (v_p.cooldown_until - v_now)))::int
    );
  end if;

  v_correct := greatest(0, least(10, coalesce(p_correct, 0)));
  v_t1 := (v_correct >= 3 and v_p.t1_at is null);
  v_t2 := (v_correct >= 6 and v_p.t2_at is null);
  v_t3 := (v_correct >= 10 and v_p.t3_at is null);

  -- 全对当次必须同时提交合法的「三选二」（恰好 2 项、互不重复、只能三选一里选）
  if v_t3 then
    if p_choice is null or coalesce(array_length(p_choice, 1), 0) = 0 then
      return jsonb_build_object('ok', false, 'reason', 'choice_required');
    end if;
    select array_agg(distinct x) into v_choice
      from unnest(p_choice) as x
     where x in ('star30', 'food66', 'niangao');
    if coalesce(array_length(v_choice, 1), 0) <> 2 then
      return jsonb_build_object('ok', false, 'reason', 'bad_choice');
    end if;
  end if;

  select exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name and pet_key = 'niangao')
    into v_owns;

  -- 先做所有校验，再动账（任何一步失败整个函数回滚）
  if v_t3 and v_choice is not null and 'niangao' = any(v_choice) and v_owns then
    return jsonb_build_object('ok', false, 'reason', 'bad_choice', 'detail', 'niangao_owned');
  end if;

  -- ① 答对 3 题：+9 星光
  if v_t1 then
    perform public.star_adjust_xp(v_class, v_name, 9);
    insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
    values (v_class, v_name, 'newyear', null, '星宠元旦词会·答对3题', null, 9, public.xp_today());
    v_granted := v_granted || jsonb_build_array(jsonb_build_object(
      'tier', 1, 'type', 'star', 'amount', 9, 'label', '9 星光值'));
  end if;

  -- ② 答对 6 题：+18 星光
  if v_t2 then
    perform public.star_adjust_xp(v_class, v_name, 18);
    insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
    values (v_class, v_name, 'newyear', null, '星宠元旦词会·答对6题', null, 18, public.xp_today());
    v_granted := v_granted || jsonb_build_array(jsonb_build_object(
      'tier', 2, 'type', 'star', 'amount', 18, 'label', '18 星光值'));
  end if;

  -- ③ 全对 10 题：三选二
  if v_t3 then
    foreach v_x in array v_choice loop
      if v_x = 'star30' then
        perform public.star_adjust_xp(v_class, v_name, 30);
        insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
        values (v_class, v_name, 'newyear', null, '星宠元旦词会·全对奖励', null, 30, public.xp_today());
        v_granted := v_granted || jsonb_build_array(jsonb_build_object(
          'tier', 3, 'type', 'star', 'amount', 30, 'label', '30 星光值'));
      elsif v_x = 'food66' then
        insert into public.pet_food(class, student_name, balance, total_gained, total_bought, total_fed, total_revoked)
        values (v_class, v_name, 66, 66, 0, 0, 0)
        on conflict (class, student_name) do update
          set balance      = public.pet_food.balance + 66,
              total_gained = public.pet_food.total_gained + 66,
              updated_at   = now()
        returning balance into v_fb;
        insert into public.pet_food_ledger(class, student_name, amount, balance_after, source, ref, note)
        values (v_class, v_name, 66, v_fb, 'newyear', 'newyear_event', '星宠元旦词会·全对奖励');
        v_granted := v_granted || jsonb_build_array(jsonb_build_object(
          'tier', 3, 'type', 'food', 'amount', 66, 'label', '66 粮食'));
      elsif v_x = 'niangao' then
        -- 金桂年糕：乐园有空位（< 3）自动摆上，满了先进背包
        insert into public.pet_state(class, student_name)
        values (v_class, v_name)
        on conflict (class, student_name) do nothing;

        select coalesce(max(slot), 0) + 1 into v_slot
          from public.pet_owned
         where class = v_class and student_name = v_name;
        select count(*) into v_used
          from public.pet_owned
         where class = v_class and student_name = v_name and placed;
        v_placed := (v_used < 3);

        insert into public.pet_owned(class, student_name, pet_key, level, food_fed, form, slot, placed, source)
        values (v_class, v_name, 'niangao', 1, 0, 1, v_slot, v_placed, 'newyear');

        update public.pet_state s
           set adopted_at = coalesce(s.adopted_at, v_now),
               active_pet = case
                 when s.active_pet is null
                   or not exists (select 1 from public.pet_owned o
                                   where o.class = s.class and o.student_name = s.student_name
                                     and o.pet_key = s.active_pet and o.placed)
                 then 'niangao'
                 else s.active_pet
               end,
               updated_at = v_now
         where s.class = v_class and s.student_name = v_name;

        v_granted := v_granted || jsonb_build_array(jsonb_build_object(
          'tier', 3, 'type', 'pet', 'pet_key', 'niangao', 'name', '金桂年糕',
          'placed', v_placed, 'label', '金桂年糕'));
      end if;
    end loop;
  end if;

  v_cd := v_now + make_interval(secs => v_cfg.cooldown_sec);
  v_left := v_cfg.cooldown_sec;

  update public.newyear_event_player
     set t1_at = case when v_t1 then v_now else t1_at end,
         t2_at = case when v_t2 then v_now else t2_at end,
         t3_at = case when v_t3 then v_now else t3_at end,
         choice = case when v_t3 then to_jsonb(v_choice) else choice end,
         last_correct = v_correct,
         last_played_at = v_now,
         cooldown_until = v_cd,
         updated_at = v_now
   where class = v_class and student_name = v_name;

  select coalesce(xp, 0) into v_xp from public.student_info
   where class = v_class and student_name = v_name limit 1;
  select coalesce(balance, 0) into v_food from public.pet_food
   where class = v_class and student_name = v_name;
  select exists (select 1 from public.pet_owned
                  where class = v_class and student_name = v_name and pet_key = 'niangao')
    into v_owns;

  return jsonb_build_object(
    'ok', true,
    'correct', v_correct,
    'newly', jsonb_build_object('t1', v_t1, 't2', v_t2, 't3', v_t3),
    'granted', v_granted,
    'claimed', jsonb_build_object(
      't1', (v_p.t1_at is not null or v_t1),
      't2', (v_p.t2_at is not null or v_t2),
      't3', (v_p.t3_at is not null or v_t3)
    ),
    'choice', coalesce(case when v_t3 then to_jsonb(v_choice) else v_p.choice end, '[]'::jsonb),
    'cooldown_until', v_cd,
    'cooldown_left', v_left,
    'owns_niangao', v_owns,
    'xp', v_xp,
    'food', v_food
  );
end;
$$;

-- 六、中途退出：不计成绩、不发奖，直接进入冷却 --------------------------------
create or replace function public.newyear_event_quit(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_cfg   public.newyear_event_config%rowtype;
  v_p     public.newyear_event_player%rowtype;
  v_now   timestamptz := now();
  v_cd    timestamptz;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_cfg from public.newyear_event_config where id = 1;
  if v_cfg.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_config');
  end if;

  insert into public.newyear_event_player(class, student_name)
  values (v_class, v_name)
  on conflict (class, student_name) do nothing;
  select * into v_p from public.newyear_event_player
   where class = v_class and student_name = v_name
   for update;

  -- 已经在冷却中：沿用原截止时间，不因为反复点退出而越退越久
  if v_p.cooldown_until is not null and v_p.cooldown_until > v_now then
    v_cd := v_p.cooldown_until;
  elsif v_now >= v_cfg.start_at and v_now < v_cfg.end_at then
    v_cd := v_now + make_interval(secs => v_cfg.cooldown_sec);
    update public.newyear_event_player
       set cooldown_until = v_cd,
           updated_at = v_now
     where class = v_class and student_name = v_name;
  else
    v_cd := v_p.cooldown_until;
  end if;

  return jsonb_build_object(
    'ok', true,
    'cooldown_until', v_cd,
    'cooldown_left', case when v_cd is not null and v_cd > v_now
                          then ceil(extract(epoch from (v_cd - v_now)))::int else 0 end
  );
end;
$$;

revoke all on function public.newyear_event_status(text, text) from public;
revoke all on function public.newyear_event_finish(text, text, int, text[]) from public;
revoke all on function public.newyear_event_quit(text, text) from public;
grant execute on function public.newyear_event_status(text, text) to anon, authenticated;
grant execute on function public.newyear_event_finish(text, text, int, text[]) to anon, authenticated;
grant execute on function public.newyear_event_quit(text, text) to anon, authenticated;

-- 七、PostgREST 重新加载函数缓存 ----------------------------------------------
notify pgrst, 'reload schema';

-- 八、自检：消消乐三档数值 ----------------------------------------------------
do $$
declare
  r record;
  n int := 0;
begin
  for r in
    select level_key, max_n, seconds, note from public.challenge_level
     where game_key = 'en_match' and level_key in ('basic', 'advanced', 'challenge')
     order by level_key
  loop
    if (r.level_key = 'basic' and (r.max_n <> 12 or r.seconds <> 90))
       or (r.level_key = 'advanced' and (r.max_n <> 18 or r.seconds <> 120))
       or (r.level_key = 'challenge' and (r.max_n <> 26 or r.seconds <> 150)) then
      raise exception '216 自检失败：en_match/% 数值不符合预期（max_n=%, seconds=%）', r.level_key, r.max_n, r.seconds;
    end if;
    n := n + 1;
  end loop;
  if n <> 3 then
    raise exception '216 自检失败：en_match 只找到 % 档（应为 3 档）', n;
  end if;
end $$;
