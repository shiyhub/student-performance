-- ============================================================================
-- 218 · 星宠元旦词会 2.0（总时长 150 秒 + 速度奖励 + 排行榜 + 延至 1 月 5 日）
-- ----------------------------------------------------------------------------
-- 一、活动时间延长：北京时间 2026-12-31 00:00 ～ 2027-01-06 00:00（1 月 5 日全天可玩）
-- 二、答题节奏：不再限制每题时间，10 题共用 150 秒总时长（前端总倒计时）
-- 三、基础奖励不变：>=3 题 +9 星光；>=6 题 +18 星光；全对 10 题三选二
--     （30 星光 / 66 星晶 / 金桂年糕，每档只发一次）
-- 四、额外速度奖励（全对 10 题才触发）：
--       剩余秒数 = 星光值，只舍不入（floor）
--       多次全对只补差额：本次剩余秒数 > 历史已领秒数时，只发「多出来的秒数」
--       例：第一次剩 40 秒发 40；第二次剩 55 秒补 15；第三次剩 30 秒不补
-- 五、排行榜：newyear_event_leaderboard，按「最佳答对题数 desc → 最佳剩余秒数 desc
--     → 最早达成」排序，过滤测试学生（student_info.is_test）；返回前 N 名与本人名次
-- 六、新列（newyear_event_player）：
--       best_correct   历史最佳答对题数（0..10）
--       best_remaining 取得最佳答对题数时的最大剩余秒数（0..150）
--       bonus_paid     已发速度奖励（= 历史全对最高剩余秒数）
--       best_at        最佳成绩达成时间（榜单同分先到先得）
-- 七、函数签名变化：
--       newyear_event_finish(p_class, p_student, p_correct, p_choice, p_elapsed_ms)
--       旧的 4 参版本会被删除；p_elapsed_ms 默认 150000（不传则剩余 0 秒）
-- 八、幂等：整段可重复执行。执行位置：Supabase Dashboard → SQL Editor（整段 Run）。
-- ============================================================================

-- 0. 前置检查 ----------------------------------------------------------------
do $$
begin
  if to_regclass('public.newyear_event_config') is null
     or to_regclass('public.newyear_event_player') is null then
    raise exception '缺少 newyear_event_config / newyear_event_player，请先执行 216 号 SQL';
  end if;
  if to_regprocedure('public.star_adjust_xp(text,text,int)') is null
     or to_regprocedure('public.xp_today()') is null then
    raise exception '缺少 star_adjust_xp / xp_today，请先确认 137 / 208 已执行';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'student_info' and column_name = 'is_test') then
    raise exception '缺少 student_info.is_test（排行榜需过滤测试学生），请先确认 131 号 SQL 已执行';
  end if;
end $$;

-- 一、活动窗口延长至 1 月 5 日（含） ------------------------------------------
update public.newyear_event_config
   set end_at = '2027-01-06 00:00:00+08',
       updated_at = now()
 where id = 1;

-- 二、参与记录新增：最佳成绩 / 速度奖励已发 / 达成时间 ------------------------
alter table public.newyear_event_player add column if not exists best_correct   int not null default 0;
alter table public.newyear_event_player add column if not exists best_remaining int not null default 0;
alter table public.newyear_event_player add column if not exists bonus_paid     int not null default 0;
alter table public.newyear_event_player add column if not exists best_at        timestamptz;

comment on column public.newyear_event_player.best_correct   is '历史最佳答对题数 0..10（排行榜主排序）';
comment on column public.newyear_event_player.best_remaining is '最佳答对题数那局的最大剩余秒数 0..150（排行榜次排序）';
comment on column public.newyear_event_player.bonus_paid     is '已发放的全对速度奖励星光值（= 历史全对最高剩余秒数；多次只补差额）';
comment on column public.newyear_event_player.best_at        is '最佳成绩达成时间（同分先到先得）';

-- 旧数据回填（216 时期已玩过的记录：最佳答对 = 最近一局；速度为 0）
update public.newyear_event_player
   set best_correct = greatest(coalesce(best_correct, 0), coalesce(last_correct, 0))
 where last_played_at is not null
   and coalesce(last_correct, 0) > coalesce(best_correct, 0);

update public.newyear_event_player
   set best_at = coalesce(best_at, last_played_at, updated_at)
 where last_played_at is not null and best_at is null;

create index if not exists idx_newyear_event_player_rank
  on public.newyear_event_player(best_correct desc, best_remaining desc, best_at asc);

-- 三、状态查询（补充最佳成绩 / 速度奖励字段 / 总时长 150 秒） ----------------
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
    'total_sec', 150,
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
    'best_correct', coalesce(v_p.best_correct, 0),
    'best_remaining', coalesce(v_p.best_remaining, 0),
    'bonus_paid', coalesce(v_p.bonus_paid, 0),
    'xp', v_xp,
    'food', v_food
  );
end;
$$;

-- 四、一局结算（基础三档 + 全对速度奖励 + 冷却） -----------------------------
-- 删除旧的 4 参版本，避免 PostgREST 同名重载选到没有速度奖励的旧函数
drop function if exists public.newyear_event_finish(text, text, int, text[]);

create or replace function public.newyear_event_finish(
  p_class      text,
  p_student    text,
  p_correct    int,
  p_choice     text[] default null,
  p_elapsed_ms int default 150000
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class      text := btrim(coalesce(p_class, ''));
  v_name       text := btrim(coalesce(p_student, ''));
  v_cfg        public.newyear_event_config%rowtype;
  v_p          public.newyear_event_player%rowtype;
  v_now        timestamptz := now();
  v_correct    int;
  v_elapsed    int;
  v_rem        int := 0;
  v_t1         boolean := false;
  v_t2         boolean := false;
  v_t3         boolean := false;
  v_choice     text[] := null;
  v_new        text[] := null;
  v_x          text;
  v_granted    jsonb := '[]'::jsonb;
  v_owns       boolean := false;
  v_slot       int;
  v_placed     boolean := false;
  v_used       int := 0;
  v_fb         int := 0;
  v_xp         int := 0;
  v_food       int := 0;
  v_cd         timestamptz;
  v_left       int := 0;
  v_bonus_paid int := 0;
  v_bonus_diff int := 0;
  v_new_best   boolean := false;
  v_best_c     int := 0;
  v_best_r     int := 0;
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
  v_elapsed := greatest(0, least(150000, coalesce(p_elapsed_ms, 150000)));
  -- 剩余秒数只舍不入：150000ms - 已用 ms 后整除 1000
  v_rem := (150000 - v_elapsed) / 1000;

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
          'tier', 3, 'type', 'food', 'amount', 66, 'label', '66 星晶'));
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

  -- ④ 全对速度奖励：剩余秒数换星光，只补历史最高差额
  v_bonus_paid := coalesce(v_p.bonus_paid, 0);
  if v_correct = 10 then
    v_bonus_diff := greatest(0, v_rem - v_bonus_paid);
    if v_bonus_diff > 0 then
      perform public.star_adjust_xp(v_class, v_name, v_bonus_diff);
      insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
      values (v_class, v_name, 'newyear', null, '星宠元旦词会·速度奖励', null, v_bonus_diff, public.xp_today());
      v_granted := v_granted || jsonb_build_array(jsonb_build_object(
        'tier', 4, 'type', 'star', 'amount', v_bonus_diff, 'speed', true, 'label', '速度奖励'));
      v_bonus_paid := v_rem;
    end if;
  end if;

  -- 最佳成绩（排行榜）：答对题数优先，同题数比剩余秒数；只升不降
  v_new_best := (v_correct > coalesce(v_p.best_correct, 0))
             or (v_correct = coalesce(v_p.best_correct, 0) and v_rem > coalesce(v_p.best_remaining, 0));
  v_best_c := case when v_new_best then v_correct else coalesce(v_p.best_correct, 0) end;
  v_best_r := case when v_new_best then v_rem     else coalesce(v_p.best_remaining, 0) end;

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
         best_correct = v_best_c,
         best_remaining = v_best_r,
         bonus_paid = v_bonus_paid,
         best_at = case when v_new_best then v_now else best_at end,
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
    'elapsed_ms', v_elapsed,
    'remaining_sec', v_rem,
    'bonus_granted', v_bonus_diff,
    'bonus_total', v_bonus_paid,
    'best_correct', v_best_c,
    'best_remaining', v_best_r,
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

-- 五、排行榜（全校）：按最佳答对题数 → 最佳剩余秒数 → 最早达成；过滤测试学生 --
create or replace function public.newyear_event_leaderboard(
  p_class   text default null,
  p_student text default null,
  p_limit   int default 20
) returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_limit int := greatest(1, least(100, coalesce(p_limit, 20)));
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_rows  jsonb := '[]'::jsonb;
  v_me    jsonb := null;
  v_total int := 0;
  r       record;
begin
  select count(*)::int into v_total
    from public.newyear_event_player p
    join public.student_info si on si.class = p.class and si.student_name = p.student_name
   where p.last_played_at is not null
     and coalesce(si.is_test, false) = false;

  for r in
    select q.class, q.student_name, q.best_correct, q.best_remaining, q.bonus_paid, q.rn
      from (
        select p.class, p.student_name, p.best_correct, p.best_remaining, p.bonus_paid,
               row_number() over (
                 order by p.best_correct desc, p.best_remaining desc, p.best_at asc nulls last,
                          p.class asc, p.student_name asc
               ) as rn
          from public.newyear_event_player p
          join public.student_info si on si.class = p.class and si.student_name = p.student_name
         where p.last_played_at is not null
           and coalesce(si.is_test, false) = false
      ) q
     where q.rn <= v_limit
     order by q.rn
  loop
    v_rows := v_rows || jsonb_build_array(jsonb_build_object(
      'rank', r.rn,
      'class', r.class,
      'student_name', r.student_name,
      'correct', r.best_correct,
      'remaining_sec', r.best_remaining,
      'bonus_total', r.bonus_paid,
      'is_me', (r.class = v_class and r.student_name = v_name)
    ));
  end loop;

  if v_class <> '' and v_name <> '' then
    for r in
      select q.class, q.student_name, q.best_correct, q.best_remaining, q.bonus_paid, q.rn
        from (
          select p.class, p.student_name, p.best_correct, p.best_remaining, p.bonus_paid,
                 row_number() over (
                   order by p.best_correct desc, p.best_remaining desc, p.best_at asc nulls last,
                            p.class asc, p.student_name asc
                 ) as rn
            from public.newyear_event_player p
            join public.student_info si on si.class = p.class and si.student_name = p.student_name
           where p.last_played_at is not null
             and coalesce(si.is_test, false) = false
        ) q
       where q.class = v_class and q.student_name = v_name
    loop
      v_me := jsonb_build_object(
        'rank', r.rn,
        'class', r.class,
        'student_name', r.student_name,
        'correct', r.best_correct,
        'remaining_sec', r.best_remaining,
        'bonus_total', r.bonus_paid,
        'is_me', true
      );
    end loop;
  end if;

  return jsonb_build_object('ok', true, 'total', v_total, 'rows', v_rows, 'me', v_me);
end;
$$;

-- 六、权限 --------------------------------------------------------------------
revoke all on function public.newyear_event_status(text, text) from public;
grant execute on function public.newyear_event_status(text, text) to anon, authenticated;

revoke all on function public.newyear_event_finish(text, text, int, text[], int) from public;
grant execute on function public.newyear_event_finish(text, text, int, text[], int) to anon, authenticated;

revoke all on function public.newyear_event_leaderboard(text, text, int) from public;
grant execute on function public.newyear_event_leaderboard(text, text, int) to anon, authenticated;

-- 七、PostgREST 重新加载函数缓存 ----------------------------------------------
notify pgrst, 'reload schema';

-- 八、自检 --------------------------------------------------------------------
do $$
declare
  c public.newyear_event_config%rowtype;
  n int := 0;
begin
  select * into c from public.newyear_event_config where id = 1;
  if c.id is null then
    raise exception '218 自检失败：newyear_event_config 缺少 id=1 行（请先执行 216）';
  end if;
  if c.end_at <> '2027-01-06 00:00:00+08'::timestamptz then
    raise exception '218 自检失败：活动结束时间应为 2027-01-06 00:00+08，实际为 %', c.end_at;
  end if;

  select count(*) into n
    from information_schema.columns
   where table_schema = 'public' and table_name = 'newyear_event_player'
     and column_name in ('best_correct', 'best_remaining', 'bonus_paid', 'best_at');
  if n <> 4 then
    raise exception '218 自检失败：newyear_event_player 新列只找到 % / 4', n;
  end if;

  if to_regprocedure('public.newyear_event_finish(text,text,int,text[],int)') is null then
    raise exception '218 自检失败：缺少 5 参 newyear_event_finish';
  end if;
  if to_regprocedure('public.newyear_event_finish(text,text,int,text[])') is not null then
    raise exception '218 自检失败：旧的 4 参 newyear_event_finish 仍存在（会导致重载冲突）';
  end if;
  if to_regprocedure('public.newyear_event_leaderboard(text,text,int)') is null then
    raise exception '218 自检失败：缺少 newyear_event_leaderboard';
  end if;
end $$;
