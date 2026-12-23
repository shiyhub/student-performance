-- ============================================================
-- 184-score-ledger-rollback-and-guards.sql
-- 计分记录器（回溯依据）+ 教师回退 + S2/S3 唯一计分 + 教师接口权限收紧
--
-- 规则：
--   1) 同一学生、同一来源、同一任务/槽位、同一等级/档位只计分一次：
--      score_ledger 唯一键 (class, student_name, source_type, source_id, level_key)
--   2) 学生/参与者即时计分（不新增教师审核、确认）；记录器只留痕，不拦正常首次计分
--   3) 教师端只保留“回退”：revoke_score 扣回星光/经验/五维 + 写负向流水 + 标记 revoked
--      回退后记录仍占唯一键，同一任务同一等级不能再次计分
--   4) 教师专属 RPC 收紧为 authenticated（discipline_* 属纪律委员匿名页，保留 anon，
--      属“依赖参与者诚实”的例外，不在此收紧）
-- 可重复执行（幂等）。
-- 执行位置：Supabase Dashboard → SQL Editor → 整段粘贴 → Run
-- ============================================================

-- ------------------------------------------------------------
-- 0. 计分记录器
-- ------------------------------------------------------------
create table if not exists public.score_ledger (
  id            uuid primary key default gen_random_uuid(),
  class         text not null,
  student_name  text not null,
  source_type   text not null,              -- star_game / english_match / english_dict / challenge_task / duty
  source_id     text not null,              -- 游戏key / 单元 / 任务id / 槽位id
  level_key     text not null default '',   -- 档位 / 难度 / 日期 / done
  amount        int  not null check (amount >= 0),
  dim           text,
  label         text not null default '',
  source_ref    uuid,
  status        text not null default 'awarded' check (status in ('awarded', 'revoked')),
  created_at    timestamptz not null default now(),
  revoked_at    timestamptz,
  revoked_by    text,
  revoke_reason text,
  constraint score_ledger_uniq unique (class, student_name, source_type, source_id, level_key)
);

create index if not exists idx_score_ledger_class_time
  on public.score_ledger (class, created_at desc);
create index if not exists idx_score_ledger_student
  on public.score_ledger (class, student_name, created_at desc);

alter table public.score_ledger enable row level security;
revoke all on public.score_ledger from public, anon, authenticated;

comment on table public.score_ledger is
  '星光值计分记录器：同一任务/槽位+等级只计一次；教师可回退（revoked 仍占唯一键）；只留痕，不承担审核或确认';

-- 内部登记函数：唯一键冲突即不新增（返回 false）
create or replace function public.score_ledger_record(
  p_class       text,
  p_student     text,
  p_source_type text,
  p_source_id   text,
  p_level_key   text,
  p_amount      int,
  p_dim         text default null,
  p_label       text default '',
  p_source_ref  uuid default null
)
returns boolean
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if coalesce(p_amount, 0) <= 0 then
    return false;
  end if;
  insert into public.score_ledger
    (class, student_name, source_type, source_id, level_key, amount, dim, label, source_ref)
  values
    (btrim(coalesce(p_class, '')), btrim(coalesce(p_student, '')),
     btrim(coalesce(p_source_type, '')), coalesce(p_source_id, ''),
     coalesce(p_level_key, ''), p_amount, nullif(btrim(coalesce(p_dim, '')), ''),
     coalesce(p_label, ''), p_source_ref)
  on conflict (class, student_name, source_type, source_id, level_key) do nothing;
  return found;
end;
$$;

revoke execute on function public.score_ledger_record(text, text, text, text, text, int, text, text, uuid)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- 1. 自动登记触发器：本就“一次一结算”的来源
-- ------------------------------------------------------------

-- 1.1 英语消消乐：english_match_scored PK (class, student_name, unit, level)
create or replace function public.tg_score_ledger_english_match()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if coalesce(new.reward, 0) > 0 then
    perform public.score_ledger_record(
      new.class, new.student_name, 'english_match', new.unit, new.level,
      new.reward, null,
      '英语消消乐·' || coalesce(new.unit, '') || '·' || coalesce(new.level, ''),
      null
    );
  end if;
  return new;
end;
$$;
drop trigger if exists trg_score_ledger_english_match on public.english_match_scored;
create trigger trg_score_ledger_english_match
after insert on public.english_match_scored
for each row execute function public.tg_score_ledger_english_match();

-- 1.2 英语默写：english_dict_scored PK (class, student_name, day)，每单元每天一次
create or replace function public.tg_score_ledger_english_dict()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if coalesce(new.reward, 0) > 0 then
    perform public.score_ledger_record(
      new.class, new.student_name, 'english_dict', new.unit,
      to_char(new.day, 'YYYY-MM-DD'),
      new.reward, null,
      '英语默写·' || coalesce(new.unit, ''),
      null
    );
  end if;
  return new;
end;
$$;
drop trigger if exists trg_score_ledger_english_dict on public.english_dict_scored;
create trigger trg_score_ledger_english_dict
after insert on public.english_dict_scored
for each row execute function public.tg_score_ledger_english_dict();

-- 1.3 值日完成：duty_done 已保证 (slot_id, student_name) 唯一
create or replace function public.tg_score_ledger_duty()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if coalesce(new.xp, 0) > 0 then
    perform public.score_ledger_record(
      new.class, new.student_name, 'duty', new.slot_id::text, 'done',
      new.xp, new.dim,
      coalesce(nullif(btrim(new.item_name), ''), '值日'),
      new.id
    );
  end if;
  return new;
end;
$$;
drop trigger if exists trg_score_ledger_duty on public.duty_done;
create trigger trg_score_ledger_duty
after insert on public.duty_done
for each row execute function public.tg_score_ledger_duty();

-- 1.4 挑战任务档位：confirm_challenge_levels 写 done_levels 后，新增档位逐档登记；
--     取消填报（档位被移除）时，对应记录标记为 revoked（仍占唯一键，不可再次计分）
create or replace function public.tg_score_ledger_challenge_task()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_lv text;
  v_xp int;
  v_by text;
begin
  -- 被移除的档位 → 标记回退（不重复扣分，扣分由取消填报函数自己完成）
  if tg_op = 'UPDATE' then
    for v_lv in select jsonb_array_elements_text(coalesce(old.done_levels, '[]'::jsonb)) loop
      if not exists (
        select 1 from jsonb_array_elements_text(coalesce(new.done_levels, '[]'::jsonb)) e
         where e = v_lv
      ) then
        v_by := coalesce(
          nullif(btrim(coalesce(
            (coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb) ->> 'email',
            '')), ''),
          'system'
        );
        update public.score_ledger
           set status = 'revoked', revoked_at = now(), revoked_by = v_by,
               revoke_reason = '取消填报'
         where class = new.class and student_name = new.student_name
           and source_type = 'challenge_task' and source_id = new.id::text
           and level_key = v_lv and status = 'awarded';
      end if;
    end loop;
  end if;

  if coalesce(jsonb_typeof(new.done_levels), '') <> 'array' then
    return new;
  end if;
  for v_lv in select jsonb_array_elements_text(new.done_levels) loop
    select coalesce((a ->> 1)::int, 0)
      into v_xp
      from jsonb_array_elements(coalesce(new.levels, '[]'::jsonb)) a
     where (a ->> 0) = v_lv
     limit 1;
    if coalesce(v_xp, 0) > 0 then
      perform public.score_ledger_record(
        new.class, new.student_name, 'challenge_task', new.id::text, v_lv,
        v_xp, new.dim,
        coalesce(nullif(btrim(new.title), ''), '挑战任务') || '·' || v_lv || '档',
        null
      );
    end if;
  end loop;
  return new;
end;
$$;
drop trigger if exists trg_score_ledger_challenge_task on public.challenge_task;
create trigger trg_score_ledger_challenge_task
after update of done_levels on public.challenge_task
for each row execute function public.tg_score_ledger_challenge_task();

-- ------------------------------------------------------------
-- 2. 历史数据回填（只补缺，不改任何学生星光值）
-- ------------------------------------------------------------
insert into public.score_ledger
  (class, student_name, source_type, source_id, level_key, amount, dim, label, source_ref)
select em.class, em.student_name, 'english_match', em.unit, em.level,
       em.reward, null,
       '英语消消乐·' || coalesce(em.unit, '') || '·' || coalesce(em.level, ''),
       null
  from public.english_match_scored em
 where coalesce(em.reward, 0) > 0
on conflict (class, student_name, source_type, source_id, level_key) do nothing;

insert into public.score_ledger
  (class, student_name, source_type, source_id, level_key, amount, dim, label, source_ref)
select ed.class, ed.student_name, 'english_dict', ed.unit,
       to_char(ed.day, 'YYYY-MM-DD'),
       ed.reward, null,
       '英语默写·' || coalesce(ed.unit, ''),
       null
  from public.english_dict_scored ed
 where coalesce(ed.reward, 0) > 0
on conflict (class, student_name, source_type, source_id, level_key) do nothing;

insert into public.score_ledger
  (class, student_name, source_type, source_id, level_key, amount, dim, label, source_ref)
select dd.class, dd.student_name, 'duty', dd.slot_id::text, 'done',
       dd.xp, dd.dim,
       coalesce(nullif(btrim(dd.item_name), ''), '值日'),
       dd.id
  from public.duty_done dd
 where coalesce(dd.xp, 0) > 0
on conflict (class, student_name, source_type, source_id, level_key) do nothing;

insert into public.score_ledger
  (class, student_name, source_type, source_id, level_key, amount, dim, label, source_ref)
select ct.class, ct.student_name, 'challenge_task', ct.id::text, lv.lv,
       x.xp, ct.dim,
       coalesce(nullif(btrim(ct.title), ''), '挑战任务') || '·' || lv.lv || '档',
       null
  from public.challenge_task ct
  cross join lateral jsonb_array_elements_text(coalesce(ct.done_levels, '[]'::jsonb)) lv(lv)
  cross join lateral (
    select coalesce((a ->> 1)::int, 0) as xp
      from jsonb_array_elements(coalesce(ct.levels, '[]'::jsonb)) a
     where (a ->> 0) = lv.lv
     limit 1
  ) x
 where coalesce(x.xp, 0) > 0
on conflict (class, student_name, source_type, source_id, level_key) do nothing;

-- 星光挑战（圆周率速算）历史：同一学生同一游戏同一档位合并为一条已计分记录
insert into public.score_ledger
  (class, student_name, source_type, source_id, level_key, amount, dim, label, source_ref)
select a.class, a.student_name, 'star_game', a.game_key, a.level_key,
       sum(a.reward)::int, null,
       max(coalesce(nullif(btrim(a.level_name), ''), '星光挑战')),
       null
  from public.challenge_attempt a
 where coalesce(a.reward, 0) > 0
 group by a.class, a.student_name, a.game_key, a.level_key
on conflict (class, student_name, source_type, source_id, level_key) do nothing;

-- ------------------------------------------------------------
-- 2.5 挑战核心：记录器已登记的档位（已计分/已回退）→ 只记成绩与排名，不再发奖
--     函数体同 149 号（157 号重命名为 submit_challenge_core），仅增加 ledger 判重，
--     避免旧版「先发后扣」造成流水噪音与瞬时班级抽奖机会
-- ------------------------------------------------------------
create or replace function public.submit_challenge_core(
  p_class text,
  p_student text,
  p_game text,
  p_level text,
  p_done boolean,
  p_used_ms int,
  p_correct int,
  p_wrong int,
  p_total int default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_stu    text := btrim(coalesce(p_student, ''));
  v_game   text := coalesce(nullif(btrim(p_game), ''), 'pi');
  v_levelk text := btrim(coalesce(p_level, ''));
  v_lv     public.challenge_level%rowtype;
  v_until  timestamptz;
  v_remain int := 0;
  v_cd     int := 300;
  v_total  int;
  v_correct int;
  v_wrong  int;
  v_used   int;
  v_done   boolean := false;
  v_reward int := 0;
  v_xp     int;
  v_bal    int := 0;
  v_best   int;
  v_rank   int;
  v_aid    uuid;
  v_min_ms int;
  v_tier    jsonb;
  v_bonus   int := 0;
  v_score   int := 0;
  v_paid    int := 0;
  v_best_score int := 0;
  v_should  int := 0;
  v_pay_id  uuid;
  v_claimed boolean := false;
  v_force_zero boolean := false;   -- 184：记录器已有该档位 → 本次不发奖
begin
  if v_class = '' or v_stu = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  if not exists (
    select 1 from public.student_info
     where class = v_class and student_name = v_stu
  ) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_lv
    from public.challenge_level
   where game_key = v_game and level_key = v_levelk;

  if v_lv.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_level');
  end if;
  if not v_lv.enabled then
    return jsonb_build_object('ok', false, 'reason', 'level_disabled');
  end if;

  -- 同一学生的同一游戏提交串行化：冷却「先查后写」在并发下会被穿透
  perform pg_advisory_xact_lock(hashtext(v_class || '|' || v_stu || '|' || v_game));

  select c.until_at into v_until
    from public.challenge_cooldown c
   where c.class = v_class and c.student_name = v_stu and c.game_key = v_game;

  if v_until is not null and v_until > now() then
    v_remain := ceil(extract(epoch from (v_until - now())))::int;
    return jsonb_build_object('ok', false, 'reason', 'cooldown',
                              'remain_sec', v_remain, 'until_at', v_until);
  end if;

  -- 该档此前已发合计、历史最高应得
  select coalesce(sum(a.reward), 0), coalesce(max(a.score), 0)
    into v_paid, v_best_score
    from public.challenge_attempt a
   where a.class = v_class and a.student_name = v_stu
     and a.game_key = v_game and a.level_key = v_lv.level_key;
  v_claimed := coalesce(v_paid, 0) > 0;

  -- 184：计分记录器已有该档位（已计分或已回退）→ 本次只记成绩/排名，不再发奖
  if exists (
    select 1 from public.score_ledger l
     where l.class = v_class and l.student_name = v_stu
       and l.source_type = 'star_game' and l.source_id = v_game
       and l.level_key = v_levelk
  ) then
    v_force_zero := true;
    v_claimed := true;
  end if;

  v_total   := v_lv.max_n;
  v_used    := greatest(0, coalesce(p_used_ms, 0));
  v_correct := least(v_total, greatest(0, coalesce(p_correct, 0)));
  v_wrong   := greatest(0, coalesce(p_wrong, 0));
  v_min_ms  := greatest(2000, v_total * 700);

  v_done := coalesce(p_done, false)
            and v_correct >= v_total
            and v_used >= v_min_ms
            and v_used <= v_lv.seconds * 1000 + 2000;

  -- 速度评级：≤50% 强者 +1，≤40% 优秀 +3，≤30% 驾轻就熟 +5，同时满足只取最高档
  if v_done then
    v_tier  := public.challenge_speed_tier(v_lv.seconds, v_used);
    v_bonus := coalesce((v_tier ->> 'bonus')::int, 0);
    v_score := coalesce(v_lv.reward, 0) + v_bonus;
    v_should := greatest(v_score, v_best_score);
    v_reward := v_should - v_paid;
  else
    v_tier  := jsonb_build_object('tier', '', 'name', '', 'bonus', 0, 'pct', null);
    v_score := 0;
    v_reward := 0;
  end if;
  if v_force_zero then
    v_reward := 0;
  end if;
  v_cd := coalesce(v_lv.cooldown_sec, 300);

  insert into public.challenge_attempt(
    class, student_name, game_key, level_key, level_name,
    total, correct, wrong, done, used_ms, reward, score, bonus, tier
  ) values (
    v_class, v_stu, v_game, v_lv.level_key, v_lv.name,
    v_total, v_correct, v_wrong, v_done, v_used, 0, v_score, v_bonus,
    coalesce(v_tier ->> 'tier', '')
  ) returning id into v_aid;

  if v_reward > 0 then
    update public.challenge_attempt a
       set reward = v_reward
     where a.id = v_aid;
  elsif v_reward < 0 then
    select a.id into v_pay_id
      from public.challenge_attempt a
     where a.class = v_class and a.student_name = v_stu
       and a.game_key = v_game and a.level_key = v_lv.level_key
       and a.id <> v_aid
     order by coalesce(a.score, 0) desc, a.done desc, a.used_ms asc, a.created_at asc
     limit 1;

    update public.challenge_attempt a
       set reward = 0
     where a.class = v_class and a.student_name = v_stu
       and a.game_key = v_game and a.level_key = v_lv.level_key
       and a.id <> v_pay_id and coalesce(a.reward, 0) <> 0;

    update public.challenge_attempt a
       set reward = v_should
     where a.id = v_pay_id and coalesce(a.reward, 0) <> v_should;
  end if;

  -- 每次挑战都进冷却（含未完成 / 超时），换同学来玩
  insert into public.challenge_cooldown(class, student_name, game_key, level_key, until_at)
  values (v_class, v_stu, v_game, v_lv.level_key, now() + make_interval(secs => v_cd))
  on conflict (class, student_name, game_key) do update
    set level_key  = excluded.level_key,
        until_at   = excluded.until_at,
        updated_at = now();

  if v_reward <> 0 then
    update public.student_info
       set xp    = greatest(0, coalesce(xp, 0) + v_reward),
           level = public.level_from_xp(greatest(0, coalesce(xp, 0) + v_reward))
     where class = v_class and student_name = v_stu
    returning xp into v_xp;

    if v_reward > 0 then
      update public.star_ledger
         set reason = '星光挑战·' || v_lv.name
                      || case when v_bonus > 0
                              then '·' || coalesce(v_tier ->> 'name', '')
                              else '' end
       where id = (
         select l.id from public.star_ledger l
          where l.class = v_class and l.student_name = v_stu
            and l.source = 'earn' and l.amount = v_reward
            and l.reason = '在校表现获得' and l.ref_id is null
            and l.created_at >= now() - interval '30 seconds'
          order by l.created_at desc
          limit 1
       );
    else
      update public.student_wallet
         set total_earned = greatest(0, total_earned + v_reward),
             updated_at   = now()
       where class = v_class and student_name = v_stu;
      perform public.class_add_xp(v_class, v_reward);
      update public.class_progress
         set level = public.class_level_of(xp), updated_at = now()
       where class = v_class;
    end if;
  else
    select coalesce(xp, 0) into v_xp
      from public.student_info
     where class = v_class and student_name = v_stu;
  end if;

  select coalesce(balance, 0) into v_bal
    from public.student_wallet
   where class = v_class and student_name = v_stu;

  select min(a.used_ms) into v_best
    from public.challenge_attempt a
   where a.class = v_class and a.student_name = v_stu
     and a.game_key = v_game and a.level_key = v_lv.level_key and a.done;

  if v_done then
    select 1 + count(*) into v_rank
      from (
        select a.student_name, min(a.used_ms) as best
          from public.challenge_attempt a
          join public.student_info si
            on si.class = a.class and si.student_name = a.student_name
         where a.class = v_class and a.game_key = v_game
           and a.level_key = v_lv.level_key and a.done
           and a.student_name <> v_stu
           and coalesce(si.is_test, false) = false
         group by a.student_name
      ) b
     where b.best < coalesce(v_best, v_used);
  end if;

  return jsonb_build_object(
    'ok', true,
    'done', v_done,
    'reward', v_reward,
    'reward_claimed', v_claimed,
    'xp', coalesce(v_xp, 0),
    'balance', coalesce(v_bal, 0),
    'best_ms', v_best,
    'rank', v_rank,
    'total', v_total,
    'correct', v_correct,
    'wrong', v_wrong,
    'used_ms', v_used,
    'tier', coalesce(v_tier ->> 'tier', ''),
    'tier_name', coalesce(v_tier ->> 'name', ''),
    'bonus', v_bonus,
    'score', v_score,
    'score_best', v_should,
    'paid', v_paid,
    'base_reward', v_lv.reward,
    'level_key', v_lv.level_key,
    'level_name', v_lv.name,
    'attempt_id', v_aid,
    'cooldown_sec', v_cd,
    'remain_sec', v_cd
  );
end;
$$;
revoke execute on function public.submit_challenge_core(text, text, text, text, boolean, int, int, int, int)
  from public, anon, authenticated;
-- 157 号 rename 核心函数时旧授权（anon/authenticated）仍留在 core 上，这里一并收回：
-- 外部只能走带合理性下限的外层入口，不能直接调用 core 绕过校验
do $$
begin
  if to_regprocedure('public.submit_english_match_core(text,text,text,text,boolean,integer,integer,integer,integer)') is not null then
    execute 'revoke execute on function public.submit_english_match_core(text,text,text,text,boolean,integer,integer,integer,integer) from public, anon, authenticated';
  end if;
  if to_regprocedure('public.english_dict_finish_core(text,text,text,integer,integer,boolean,boolean)') is not null then
    execute 'revoke execute on function public.english_dict_finish_core(text,text,text,integer,integer,boolean,boolean) from public, anon, authenticated';
  end if;
end $$;

-- ------------------------------------------------------------
-- 3. 星光挑战提交：首次计分，之后同一游戏同一档位不再加分
--    （保留 157 号合理性下限；核心计算走 2.5 的 submit_challenge_core；
--     末尾的回退分支仅作极端并发兜底）
-- ------------------------------------------------------------
create or replace function public.submit_challenge(
  p_class text,
  p_student text,
  p_game text,
  p_level text,
  p_done boolean,
  p_used_ms int,
  p_correct int,
  p_wrong int,
  p_total int default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_stu    text := btrim(coalesce(p_student, ''));
  v_game   text := coalesce(nullif(btrim(p_game), ''), 'pi');
  v_level  text := btrim(coalesce(p_level, ''));
  v_max    int;
  v_sec    int;
  v_total  int;
  v_res    jsonb;
  v_lid    uuid;
  v_xp0    int;
  v_xp1    int;
  v_delta  int;
  v_rate   int := 1;
  v_bal    int := 0;
  v_attempt uuid;
  v_label  text;
begin
  select l.max_n, l.seconds into v_max, v_sec
    from public.challenge_level l
   where l.game_key = v_game and l.level_key = v_level
   limit 1;

  v_total := coalesce(v_max, p_total, 0);

  if v_total > 0 and coalesce(p_correct, 0) > v_total then
    return jsonb_build_object('ok', false, 'reason', 'invalid_result',
      'message', '答对题数超过本档题量，成绩无效');
  end if;
  if coalesce(p_correct, 0) < 0 or coalesce(p_wrong, 0) < 0 then
    return jsonb_build_object('ok', false, 'reason', 'invalid_result',
      'message', '成绩数据异常');
  end if;
  if v_total > 0 and coalesce(p_used_ms, 0) < v_total * 200 then
    return jsonb_build_object('ok', false, 'reason', 'too_fast',
      'message', '用时过短，成绩无效');
  end if;
  if v_sec is not null and coalesce(p_used_ms, 0) > (v_sec + 120) * 1000 then
    return jsonb_build_object('ok', false, 'reason', 'too_slow',
      'message', '超过本档时限，成绩无效');
  end if;
  if coalesce(p_done, false) and v_total > 0 and coalesce(p_correct, 0) < v_total then
    return jsonb_build_object('ok', false, 'reason', 'incomplete',
      'message', '没有全部答对，不算完成');
  end if;

  -- 串行化同一学生（与学生信息行锁配合）
  select coalesce(xp, 0) into v_xp0
    from public.student_info
   where class = v_class and student_name = v_stu
   for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  v_res := public.submit_challenge_core(
    p_class, p_student, p_game, p_level, p_done, p_used_ms, p_correct, p_wrong, p_total
  );
  if coalesce((v_res ->> 'ok')::boolean, false) is not true then
    return v_res;
  end if;

  select l.id into v_lid
    from public.score_ledger l
   where l.class = v_class and l.student_name = v_stu
     and l.source_type = 'star_game'
     and l.source_id = v_game and l.level_key = v_level
   limit 1;

  select coalesce(xp, 0) into v_xp1
    from public.student_info
   where class = v_class and student_name = v_stu;
  v_delta := coalesce(v_xp1, 0) - coalesce(v_xp0, 0);

  if v_lid is null then
    if v_delta > 0 then
      v_label := coalesce(nullif(v_res ->> 'level_name', ''), '星光挑战')
                 || case when coalesce(v_res ->> 'tier_name', '') <> ''
                         then '·' || (v_res ->> 'tier_name') else '' end;
      if public.score_ledger_record(
           v_class, v_stu, 'star_game', v_game, v_level, v_delta, null, v_label,
           nullif(v_res ->> 'attempt_id', '')::uuid
         ) then
        return v_res;
      end if;
      -- 并发冲突：按已计分处理，落到下面的回退逻辑
    else
      return v_res;
    end if;
  end if;

  -- 已计分或已回退：本次新增星光值全部回退，保证同一游戏同档只计一次
  if v_delta > 0 then
    update public.student_info
       set xp = greatest(0, coalesce(xp, 0) - v_delta),
           level = public.level_from_xp(greatest(0, coalesce(xp, 0) - v_delta))
     where class = v_class and student_name = v_stu
     returning xp into v_xp1;

    update public.student_wallet
       set total_earned = greatest(0, coalesce(total_earned, 0) - v_delta),
           updated_at = now()
     where class = v_class and student_name = v_stu;

    -- 给刚写入的一正一负两条钱包流水打上「重复档位退回」标记，避免教师对账误读
    update public.star_ledger
       set reason = '星光挑战·已计分档位退回'
     where id = (
       select l.id from public.star_ledger l
        where l.class = v_class and l.student_name = v_stu
          and l.source = 'earn' and l.amount = v_delta
          and l.reason = '在校表现获得' and l.ref_id is null
          and l.created_at >= now() - interval '30 seconds'
        order by l.created_at desc
        limit 1
     );
    update public.star_ledger
       set reason = '星光挑战·已计分档位退回'
     where id = (
       select l.id from public.star_ledger l
        where l.class = v_class and l.student_name = v_stu
          and l.source = 'adjust' and l.amount = -v_delta
          and l.reason = '记录调整扣减'
          and l.created_at >= now() - interval '30 seconds'
        order by l.created_at desc
        limit 1
     );

    select coalesce(value, 1)::int into v_rate
      from public.star_config where key = 'star_to_class_xp';
    if coalesce(v_rate, 0) > 0 then
      perform public.class_add_xp(v_class, -v_delta * v_rate);
    end if;

    v_attempt := nullif(v_res ->> 'attempt_id', '')::uuid;
    if v_attempt is not null then
      update public.challenge_attempt set reward = 0 where id = v_attempt;
    end if;

    select coalesce(balance, 0) into v_bal
      from public.student_wallet
     where class = v_class and student_name = v_stu;

    v_res := jsonb_set(v_res, '{reward}', '0'::jsonb);
    v_res := jsonb_set(v_res, '{xp}', to_jsonb(coalesce(v_xp1, 0)));
    v_res := jsonb_set(v_res, '{balance}', to_jsonb(coalesce(v_bal, 0)));
    v_res := jsonb_set(v_res, '{reward_claimed}', 'true'::jsonb);
  end if;

  return v_res;
end;
$$;

revoke execute on function public.submit_challenge(text, text, text, text, boolean, int, int, int, int)
  from public;
grant execute on function public.submit_challenge(text, text, text, text, boolean, int, int, int, int)
  to anon, authenticated;

-- ------------------------------------------------------------
-- 3.5 挑战任务提交（学生匿名入口，S2 即时计分，不新增教师审核/确认）
--     与 93 号逻辑一致；新增：score_ledger 已有该档位（已计分或已回退）时
--     跳过计分，保证「同一任务同一等级只计分一次」。
-- ------------------------------------------------------------
create or replace function public.confirm_challenge_levels(p_task_id uuid, p_levels jsonb)
returns jsonb
language plpgsql security definer set search_path = 'public'
as $$
declare
  v_t        public.challenge_task%rowtype;
  v_done     int[] := '{}';
  v_new      int[] := '{}';
  v_item     jsonb;
  v_lv_num   int;
  v_found    boolean;
  v_scored   boolean;
  v_xp_one   int;
  v_xp_earn  int := 0;
  v_xp_cur   int;
  v_lv       int;
  v_col      text;
  v_done_cnt int;
  v_total    int;
  v_row_ex   boolean;
  v_sub_id   uuid;
begin
  -- 加行锁：同一挑战任务并发提交串行化
  select * into v_t from public.challenge_task where id = p_task_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '挑战不存在或已取消');
  end if;
  if v_t.status = 'done' then
    return jsonb_build_object('ok', false, 'reason', '该挑战已全部达成');
  end if;
  if jsonb_typeof(p_levels) <> 'array' or jsonb_array_length(p_levels) = 0 then
    return jsonb_build_object('ok', false, 'reason', '请先勾选本次达成的档位');
  end if;

  select coalesce(array_agg((e#>>'{}')::int), '{}')
    into v_done
    from jsonb_array_elements(coalesce(v_t.done_levels, '[]'::jsonb)) e
   where (e#>>'{}') ~ '^-?[0-9]+$';

  for v_item in select * from jsonb_array_elements(p_levels)
  loop
    if (v_item#>>'{}') ~ '^-?[0-9]+$' then
      v_lv_num := (v_item#>>'{}')::int;
    else
      continue;
    end if;
    if v_lv_num = any(v_done) then continue; end if;
    -- 计分记录器已有该档位（已计分或已回退）：不再重复计分
    select exists(
      select 1 from public.score_ledger l
       where l.class = v_t.class and l.student_name = v_t.student_name
         and l.source_type = 'challenge_task' and l.source_id = v_t.id::text
         and l.level_key = v_lv_num::text
    ) into v_scored;
    if v_scored then continue; end if;
    select exists(
      select 1 from jsonb_array_elements(coalesce(v_t.levels, '[]'::jsonb)) a
       where (a->>0)::int = v_lv_num
    ) into v_found;
    if not v_found then continue; end if;
    v_new := array_append(v_new, v_lv_num);
    select coalesce((a->>1)::int, 0)
      into v_xp_one
      from jsonb_array_elements(coalesce(v_t.levels, '[]'::jsonb)) a
     where (a->>0)::int = v_lv_num
     limit 1;
    v_xp_earn := v_xp_earn + coalesce(v_xp_one, 0);
  end loop;

  if array_length(v_new, 1) is null then
    return jsonb_build_object('ok', false, 'reason', '没有可新增的达成档位（请勿重复提交）');
  end if;

  select exists(
    select 1 from public.student_info
     where class = v_t.class and student_name = v_t.student_name
  ) into v_row_ex;
  if not v_row_ex then
    return jsonb_build_object('ok', false, 'reason', '名单中未找到该学生，请联系老师');
  end if;

  v_col := case v_t.dim
             when 'de'  then 'xp_de'
             when 'zhi' then 'xp_zhi'
             when 'ti'  then 'xp_ti'
             when 'mei' then 'xp_mei'
             when 'lao' then 'xp_lao'
             else 'xp_zhi'
           end;
  execute format('update public.student_info set %I = greatest(0, coalesce(%I, 0) + $1) where class = $2 and student_name = $3',
                 v_col, v_col) using v_xp_earn, v_t.class, v_t.student_name;
  update public.student_info
     set xp = greatest(0, coalesce(xp, 0) + v_xp_earn)
   where class = v_t.class and student_name = v_t.student_name
   returning xp into v_xp_cur;
  if found then
    update public.student_info
       set level = public.level_from_xp(v_xp_cur)
     where class = v_t.class and student_name = v_t.student_name;
    select level into v_lv from public.student_info
     where class = v_t.class and student_name = v_t.student_name;
  end if;

  v_done := array(select distinct x from unnest(v_done || v_new) x order by 1);
  v_done_cnt := cardinality(v_done);
  v_total := (select count(*)::int from jsonb_array_elements(coalesce(v_t.levels, '[]'::jsonb)));

  -- 写 done_levels → 触发器 tg_score_ledger_challenge_task 写入计分记录器
  update public.challenge_task
     set status = case when v_done_cnt >= v_total then 'done' else 'pending' end,
         max_level = (select max(x) from unnest(v_done) x),
         done_levels = to_jsonb(v_done),
         confirm_at = now(),
         filled_by = 'student'
   where id = p_task_id;

  -- 填报记录（单次可取消）
  insert into public.challenge_submission (challenge_id, class, student_name, dim, levels, xp, status)
  values (v_t.id, v_t.class, v_t.student_name, v_t.dim, to_jsonb(v_new), v_xp_earn, 'active')
  returning id into v_sub_id;

  -- 实时流水（幂等；取消回退由 cancel_challenge_submission 与记录器标记同步维护）
  if v_xp_earn > 0 then
    insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
    values (v_t.class, v_t.student_name, 'challenge', v_sub_id,
            v_t.title || '（' || array_to_string(v_new, '/') || '档）', v_t.dim, v_xp_earn, public.xp_today())
    on conflict (source, ref_id, label) do nothing;
  end if;

  return jsonb_build_object(
    'ok', true,
    'xp_delta', v_xp_earn,
    'level', v_lv,
    'new_levels', to_jsonb(v_new),
    'done_count', v_done_cnt,
    'total_count', v_total,
    'status', case when v_done_cnt >= v_total then 'done' else 'pending' end
  );
end;
$$;

revoke execute on function public.confirm_challenge_levels(uuid, jsonb) from public;
grant execute on function public.confirm_challenge_levels(uuid, jsonb) to anon, authenticated;

-- 学生端「个人任务确认」同为匿名入口（93 号曾收回 anon，这里恢复；函数不存在时跳过）
do $$
begin
  if to_regprocedure('public.confirm_personal_task(uuid)') is not null then
    revoke execute on function public.confirm_personal_task(uuid) from public;
    grant execute on function public.confirm_personal_task(uuid) to anon, authenticated;
  end if;
end $$;

-- ------------------------------------------------------------
-- 4. 教师回退（仅 authenticated）
-- ------------------------------------------------------------
create or replace function public.revoke_score(
  p_ledger_id uuid,
  p_reason text default ''
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_l      public.score_ledger%rowtype;
  v_real   int := 0;
  v_xp     int := 0;
  v_bal    int := 0;
  v_by     text;
  v_src    text;
  v_claims jsonb;
begin
  if auth.role() <> 'authenticated' then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into v_l from public.score_ledger where id = p_ledger_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;
  if v_l.status <> 'awarded' then
    return jsonb_build_object('ok', false, 'reason', 'already_revoked');
  end if;

  v_claims := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb);
  v_by := coalesce(nullif(btrim(v_claims ->> 'email'), ''), 'teacher');

  if coalesce(v_l.amount, 0) > 0 then
    -- 155 号统一扣分：扣星光值（余额由 star_sync_wallet 触发器扣）、累计获得、班级经验
    v_real := public.star_adjust_xp(v_l.class, v_l.student_name, -v_l.amount);

    if coalesce(v_real, 0) < 0 then
      -- 五维同步扣回（不截断为负）
      if v_l.dim in ('de', 'zhi', 'ti', 'mei', 'lao') then
        execute format(
          'update public.student_info set %I = greatest(0, coalesce(%I, 0) + $1) where class = $2 and student_name = $3',
          'xp_' || v_l.dim, 'xp_' || v_l.dim
        ) using v_real, v_l.class, v_l.student_name;
      end if;

      -- 负向流水（回溯依据，与原正向流水并存，来源与既有渠道名对齐）
      v_src := case v_l.source_type
                 when 'challenge_task' then 'challenge'
                 when 'english_match'  then 'english_match'
                 when 'english_dict'   then 'english_dict'
                 when 'duty'           then 'duty'
                 else v_l.source_type
               end;
      insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
      values (
        v_l.class, v_l.student_name, v_src, v_l.id,
        '回退·' || coalesce(nullif(v_l.label, ''), v_l.source_type),
        v_l.dim, v_real, public.xp_today()
      )
      on conflict (source, ref_id, label) do nothing;
    end if;
  end if;

  -- 标记已回退：仍占唯一键，同一任务/档位不可再次计分
  update public.score_ledger
     set status = 'revoked', revoked_at = now(), revoked_by = v_by,
         revoke_reason = coalesce(nullif(btrim(coalesce(p_reason, '')), ''), '教师回退')
   where id = v_l.id;

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = v_l.class and student_name = v_l.student_name;
  select coalesce(balance, 0) into v_bal
    from public.student_wallet
   where class = v_l.class and student_name = v_l.student_name;

  return jsonb_build_object(
    'ok', true, 'amount', coalesce(v_l.amount, 0),
    'refunded', abs(coalesce(v_real, 0)),
    'xp', coalesce(v_xp, 0), 'balance', coalesce(v_bal, 0)
  );
end;
$$;

revoke execute on function public.revoke_score(uuid, text) from public, anon;
grant execute on function public.revoke_score(uuid, text) to authenticated;

create or replace function public.get_score_ledger(
  p_class text default '',
  p_limit int default 100,
  p_student text default ''
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_cls   text := btrim(coalesce(p_class, ''));
  v_stu   text := btrim(coalesce(p_student, ''));
  v_limit int  := least(300, greatest(1, coalesce(p_limit, 100)));
  v_rows  jsonb;
begin
  if auth.role() <> 'authenticated' then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at desc), '[]'::jsonb)
    into v_rows
    from (
      select l.id, l.class, l.student_name, l.source_type, l.source_id,
             l.level_key, l.amount, l.dim, l.label, l.status,
             l.created_at, l.revoked_at, l.revoked_by, l.revoke_reason
        from public.score_ledger l
       where (v_cls = '' or l.class = v_cls)
         and (v_stu = '' or l.student_name = v_stu)
       order by l.created_at desc
       limit v_limit
    ) t;

  return jsonb_build_object('ok', true, 'rows', v_rows);
end;
$$;

revoke execute on function public.get_score_ledger(text, int, text) from public, anon;
grant execute on function public.get_score_ledger(text, int, text) to authenticated;

-- ------------------------------------------------------------
-- 5. 教师专属 RPC 权限收紧（对外匿名可调 → 仅 authenticated）
--    例外：discipline_* 供纪律委员匿名页（discipline.html）使用，
--          依“参与者诚实”原则保留 anon，不在此收紧。
-- ------------------------------------------------------------
do $$
declare
  v_sig text;
  v_list text[] := array[
    'public.batch_award_tag(text,date[],text[],uuid,text)',
    'public.create_challenge_tasks(text,text,text,date,jsonb,jsonb)',
    'public.delete_challenge_task(uuid)',
    'public.create_manual_tasks(text,uuid,date,jsonb)',
    'public.delete_manual_task(uuid)',
    'public.delete_personal_task(uuid)',
    'public.delete_personal_tasks(jsonb)',
    'public.delete_challenge_tasks(jsonb)',
    'public.cancel_challenge_submission(uuid)',
    'public.get_xp_log(text,text)'
  ];
begin
  foreach v_sig in array v_list loop
    if to_regprocedure(v_sig) is not null then
      execute 'revoke execute on function ' || v_sig || ' from public, anon';
      execute 'grant execute on function ' || v_sig || ' to authenticated';
    end if;
  end loop;
end $$;

notify pgrst, 'reload schema';
