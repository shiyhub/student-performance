-- ============================================================
-- 143-star-challenge.sql
-- 星光挑战（速算游戏）· 整体框架 + 第一个游戏「圆周率速算」
--
-- 设计口径
--   · challenge_game   游戏清单（以后加新游戏只插一行）
--   · challenge_level  难度档位：题量 / 时限 / 奖励 / 冷却 全部可配
--   · challenge_attempt 每次挑战一条记录（含未完成），用于冷却、排名、对账
--   · challenge_cooldown 冷却截止时间（一人一游戏一行，教师可一键解除）
--   · 奖励只走 student_info.xp 一个口子：109 号的星_sync_wallet 触发器会
--     同步钱包余额、累计获得、流水与班级星光值，不再另开一条记账通道。
--
-- 为什么冷却单独建表而不是用「上一条记录时间」推算：
--   教师有时需要让全班当场再玩一轮，用一张表才能干净地解除冷却，
--   也不必为了解除冷却去删挑战记录（记录是排名的依据）。
--
-- 防刷口径（服务端校验，不看前端脸色）：
--   · 冷却未结束一律拒绝
--   · 题量以档位配置为准，不信任前端传来的 total
--   · 全部答对 + 用时落在 [题量×0.7秒, 时限+2秒] 才算完成
--   · 排名只取完成记录里每位学生的最快一次，测试学生不计入
--
-- 幂等：全部 create ... if not exists / create or replace，可重复执行。
-- 执行位置：Supabase Dashboard → SQL Editor → 整段粘贴 → Run
-- ============================================================

-- ------------------------------------------------------------
-- 1. 游戏清单
-- ------------------------------------------------------------
create table if not exists public.challenge_game (
  key         text primary key,
  name        text not null,
  icon        text not null default '',      -- 前端图标键（icons.js 里的名字）
  intro       text not null default '',
  enabled     boolean not null default true,
  sort_order  int not null default 0,
  created_at  timestamptz not null default now()
);

-- ------------------------------------------------------------
-- 2. 难度档位
--    max_n      最大倍数（π 到 max_n π），也是题量
--    seconds    限时（秒）
--    reward     完成奖励星光值
--    cooldown_sec 本游戏挑战后的冷却（秒），默认 5 分钟
-- ------------------------------------------------------------
create table if not exists public.challenge_level (
  id           uuid primary key default gen_random_uuid(),
  game_key     text not null references public.challenge_game(key) on delete cascade,
  level_key    text not null,
  name         text not null,
  max_n        int not null default 10,
  seconds      int not null default 120,
  reward       int not null default 2,
  cooldown_sec int not null default 300,
  note         text not null default '',
  enabled      boolean not null default true,
  sort_order   int not null default 0,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  constraint challenge_level_key_uniq unique (game_key, level_key),
  constraint challenge_level_maxn_chk   check (max_n between 2 and 200),
  constraint challenge_level_sec_chk    check (seconds between 20 and 3600),
  constraint challenge_level_reward_chk check (reward between 0 and 50),
  constraint challenge_level_cd_chk     check (cooldown_sec between 0 and 86400)
);

-- ------------------------------------------------------------
-- 3. 挑战记录
-- ------------------------------------------------------------
create table if not exists public.challenge_attempt (
  id           uuid primary key default gen_random_uuid(),
  class        text not null,
  student_name text not null,
  game_key     text not null,
  level_key    text not null,
  level_name   text not null default '',
  total        int  not null default 0,
  correct      int  not null default 0,
  wrong        int  not null default 0,
  done         boolean not null default false,
  used_ms      int  not null default 0,
  reward       int  not null default 0,
  created_at   timestamptz not null default now()
);

create index if not exists challenge_attempt_rank_idx
  on public.challenge_attempt (class, game_key, level_key, used_ms)
  where done;

create index if not exists challenge_attempt_stu_idx
  on public.challenge_attempt (class, student_name, created_at desc);

create index if not exists challenge_attempt_day_idx
  on public.challenge_attempt (class, created_at desc);

-- ------------------------------------------------------------
-- 4. 冷却（一人一游戏一行）
-- ------------------------------------------------------------
create table if not exists public.challenge_cooldown (
  class        text not null,
  student_name text not null,
  game_key     text not null,
  level_key    text not null default '',
  until_at     timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  primary key (class, student_name, game_key)
);

create index if not exists challenge_cooldown_until_idx
  on public.challenge_cooldown (until_at);

-- ------------------------------------------------------------
-- 5. 权限：表只给 RPC 用，前端一律走 security definer 函数
-- ------------------------------------------------------------
alter table public.challenge_game     enable row level security;
alter table public.challenge_level    enable row level security;
alter table public.challenge_attempt  enable row level security;
alter table public.challenge_cooldown enable row level security;

revoke all on public.challenge_game     from anon, authenticated;
revoke all on public.challenge_level    from anon, authenticated;
revoke all on public.challenge_attempt  from anon, authenticated;
revoke all on public.challenge_cooldown from anon, authenticated;

-- ------------------------------------------------------------
-- 6. 首页读数：游戏 / 档位 / 冷却 / 我的记录 / 钱包
-- ------------------------------------------------------------
create or replace function public.get_challenge_home(
  p_class text,
  p_student text,
  p_game text default 'pi'
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_stu    text := btrim(coalesce(p_student, ''));
  v_game   text := coalesce(nullif(btrim(p_game), ''), 'pi');
  v_xp     int;
  v_bal    int := 0;
  v_remain int := 0;
  v_until  timestamptz;
  v_levels jsonb;
  v_games  jsonb;
  v_recent jsonb;
  v_my_game jsonb;
  v_best   int;
  v_runs   int := 0;
begin
  if v_class = '' or v_stu = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = v_class and student_name = v_stu
   limit 1;
  if v_xp is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select coalesce(balance, 0) into v_bal
    from public.student_wallet
   where class = v_class and student_name = v_stu;

  select c.until_at into v_until
    from public.challenge_cooldown c
   where c.class = v_class and c.student_name = v_stu and c.game_key = v_game;

  if v_until is not null then
    v_remain := ceil(extract(epoch from (v_until - now())))::int;
    if v_remain < 0 then v_remain := 0; end if;
  end if;

  -- 游戏清单（带档位数量，供「选择游戏」卡片）
  select coalesce(jsonb_agg(jsonb_build_object(
           'key', g.key, 'name', g.name,
           'icon', coalesce(g.icon, ''), 'intro', coalesce(g.intro, ''),
           'levels', coalesce(lv.cnt, 0)
         ) order by g.sort_order, g.key), '[]'::jsonb)
    into v_games
    from public.challenge_game g
    left join (
      select game_key, count(*) filter (where enabled)::int as cnt
        from public.challenge_level
       group by game_key
    ) lv on lv.game_key = g.key
   where g.enabled;

  -- 档位 + 我的最好成绩
  select coalesce(jsonb_agg(jsonb_build_object(
           'level_key', l.level_key, 'name', l.name,
           'max_n', l.max_n, 'seconds', l.seconds, 'reward', l.reward,
           'cooldown_sec', l.cooldown_sec, 'note', coalesce(l.note, ''),
           'enabled', l.enabled,
           'best_ms', s.best_ms,
           'ok_count', coalesce(s.ok_count, 0),
           'try_count', coalesce(s.try_count, 0)
         ) order by l.sort_order, l.created_at), '[]'::jsonb)
    into v_levels
    from public.challenge_level l
    left join (
      select a.level_key,
             min(a.used_ms) filter (where a.done) as best_ms,
             count(*) filter (where a.done) as ok_count,
             count(*) as try_count
        from public.challenge_attempt a
       where a.class = v_class and a.student_name = v_stu and a.game_key = v_game
       group by a.level_key
    ) s on s.level_key = l.level_key
   where l.game_key = v_game;

  -- 我的最近记录
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', t.id, 'level_key', t.level_key, 'level_name', t.level_name,
           'done', t.done, 'used_ms', t.used_ms, 'total', t.total,
           'correct', t.correct, 'wrong', t.wrong, 'reward', t.reward,
           'created_at', t.created_at
         ) order by t.created_at desc), '[]'::jsonb)
    into v_recent
    from (
      select * from public.challenge_attempt
       where class = v_class and student_name = v_stu and game_key = v_game
       order by created_at desc
       limit 5
    ) t;

  select min(a.used_ms) filter (where a.done), count(*)::int
    into v_best, v_runs
    from public.challenge_attempt a
   where a.class = v_class and a.student_name = v_stu and a.game_key = v_game;

  v_my_game := jsonb_build_object(
    'game_key', v_game,
    'best_ms', v_best,
    'runs', coalesce(v_runs, 0),
    'balance', coalesce(v_bal, 0),
    'xp', coalesce(v_xp, 0)
  );

  return jsonb_build_object(
    'ok', true,
    'game', v_game,
    'games', v_games,
    'levels', v_levels,
    'recent', v_recent,
    'mine', v_my_game,
    'cooldown', jsonb_build_object(
      'remain_sec', v_remain,
      'until_at', v_until,
      'total_sec', coalesce((
        select max(l.cooldown_sec) from public.challenge_level l
         where l.game_key = v_game and l.enabled
      ), 300)
    )
  );
end;
$$;

-- ------------------------------------------------------------
-- 7. 排名：每位学生取最快的一次完成记录
--    测试学生不参与排名（与星光榜 / 挑战榜口径一致）
-- ------------------------------------------------------------
create or replace function public.get_challenge_rank(
  p_class text,
  p_game text,
  p_level text,
  p_student text default '',
  p_limit int default 20
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_game  text := coalesce(nullif(btrim(p_game), ''), 'pi');
  v_level text := btrim(coalesce(p_level, 'basic'));
  v_stu   text := btrim(coalesce(p_student, ''));
  v_limit int  := least(100, greatest(1, coalesce(p_limit, 20)));
  v_rows  jsonb;
  v_me    jsonb;
  v_cnt   int := 0;
begin
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_class');
  end if;

  with best as (
    select distinct on (a.student_name)
           a.student_name, a.used_ms, a.wrong, a.created_at
      from public.challenge_attempt a
      join public.student_info si
        on si.class = a.class and si.student_name = a.student_name
     where a.class = v_class
       and a.game_key = v_game
       and a.level_key = v_level
       and a.done
       and coalesce(si.is_test, false) = false
     order by a.student_name, a.used_ms asc, a.created_at asc
  ), ranked as (
    select b.*, row_number() over (order by b.used_ms asc, b.created_at asc) as rn
      from best b
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'rank', r.rn, 'name', r.student_name,
           'used_ms', r.used_ms, 'wrong', r.wrong, 'at', r.created_at
         ) order by r.rn), '[]'::jsonb),
         count(*)::int
    into v_rows, v_cnt
    from ranked r
   where r.rn <= v_limit;

  if v_stu <> '' then
    with best as (
      select distinct on (a.student_name)
             a.student_name, a.used_ms, a.created_at
        from public.challenge_attempt a
        join public.student_info si
          on si.class = a.class and si.student_name = a.student_name
       where a.class = v_class
         and a.game_key = v_game
         and a.level_key = v_level
         and a.done
         and coalesce(si.is_test, false) = false
       order by a.student_name, a.used_ms asc, a.created_at asc
    ), ranked as (
      select b.*, row_number() over (order by b.used_ms asc, b.created_at asc) as rn
        from best b
    )
    select jsonb_build_object('rank', r.rn, 'used_ms', r.used_ms)
      into v_me
      from ranked r
     where r.student_name = v_stu;
  end if;

  return jsonb_build_object(
    'ok', true, 'game', v_game, 'level', v_level,
    'rows', v_rows, 'count', v_cnt, 'me', v_me
  );
end;
$$;

-- ------------------------------------------------------------
-- 8. 提交挑战结果
--    返回：是否完成 / 奖励 / 余额 / 最好成绩 / 名次 / 冷却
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

  select c.until_at into v_until
    from public.challenge_cooldown c
   where c.class = v_class and c.student_name = v_stu and c.game_key = v_game;

  if v_until is not null and v_until > now() then
    v_remain := ceil(extract(epoch from (v_until - now())))::int;
    return jsonb_build_object('ok', false, 'reason', 'cooldown',
                              'remain_sec', v_remain, 'until_at', v_until);
  end if;

  v_total   := v_lv.max_n;                                  -- 题量以配置为准
  v_used    := greatest(0, coalesce(p_used_ms, 0));
  v_correct := least(v_total, greatest(0, coalesce(p_correct, 0)));
  v_wrong   := greatest(0, coalesce(p_wrong, 0));
  v_min_ms  := greatest(2000, v_total * 700);               -- 反刷：至少 0.7 秒/题

  v_done := coalesce(p_done, false)
            and v_correct >= v_total
            and v_used >= v_min_ms
            and v_used <= v_lv.seconds * 1000 + 2000;

  v_reward := case when v_done then v_lv.reward else 0 end;
  v_cd     := coalesce(v_lv.cooldown_sec, 300);

  insert into public.challenge_attempt(
    class, student_name, game_key, level_key, level_name,
    total, correct, wrong, done, used_ms, reward
  ) values (
    v_class, v_stu, v_game, v_lv.level_key, v_lv.name,
    v_total, v_correct, v_wrong, v_done, v_used, v_reward
  ) returning id into v_aid;

  -- 每次挑战都进冷却（含未完成 / 超时），换同学来玩
  insert into public.challenge_cooldown(class, student_name, game_key, level_key, until_at)
  values (v_class, v_stu, v_game, v_lv.level_key, now() + make_interval(secs => v_cd))
  on conflict (class, student_name, game_key) do update
    set level_key  = excluded.level_key,
        until_at   = excluded.until_at,
        updated_at = now();

  if v_reward > 0 then
    -- 只改 xp：star_sync_wallet 触发器会同步钱包、累计获得、流水与班级星光值
    update public.student_info
       set xp    = greatest(0, coalesce(xp, 0) + v_reward),
           level = public.level_from_xp(greatest(0, coalesce(xp, 0) + v_reward))
     where class = v_class and student_name = v_stu
    returning xp into v_xp;

    -- 触发器写入的流水理由统一是「在校表现获得」，这里补成挑战来源，便于教师对账
    update public.star_ledger
       set reason = '星光挑战·' || v_lv.name
     where id = (
       select l.id from public.star_ledger l
        where l.class = v_class and l.student_name = v_stu
          and l.source = 'earn' and l.amount = v_reward
          and l.created_at >= now() - interval '30 seconds'
        order by l.created_at desc
        limit 1
     );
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
    'xp', coalesce(v_xp, 0),
    'balance', coalesce(v_bal, 0),
    'best_ms', v_best,
    'rank', v_rank,
    'total', v_total,
    'correct', v_correct,
    'wrong', v_wrong,
    'used_ms', v_used,
    'level_key', v_lv.level_key,
    'level_name', v_lv.name,
    'attempt_id', v_aid,
    'cooldown_sec', v_cd,
    'remain_sec', v_cd
  );
end;
$$;

-- ------------------------------------------------------------
-- 9. 教师端：档位配置（题量 / 限时 / 奖励 / 冷却）
-- ------------------------------------------------------------
create or replace function public.save_challenge_level(p_item jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g    jsonb := public.shop_admin_guard();
  v_id   uuid;
  v_game text := coalesce(nullif(btrim(p_item ->> 'game_key'), ''), 'pi');
  v_key  text := lower(btrim(coalesce(p_item ->> 'level_key', '')));
  v_name text := btrim(coalesce(p_item ->> 'name', ''));
  v_maxn int  := coalesce((p_item ->> 'max_n')::int, 10);
  v_sec  int  := coalesce((p_item ->> 'seconds')::int, 120);
  v_rew  int  := coalesce((p_item ->> 'reward')::int, 2);
  v_cd   int  := coalesce((p_item ->> 'cooldown_sec')::int, 300);
  v_note text := coalesce(p_item ->> 'note', '');
  v_en   boolean := coalesce((p_item ->> 'enabled')::boolean, true);
  v_sort int  := coalesce((p_item ->> 'sort_order')::int, 0);
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;
  if v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_name');
  end if;
  if v_maxn < 2 or v_maxn > 200 then
    return jsonb_build_object('ok', false, 'reason', 'bad_max_n');
  end if;
  if v_sec < 20 or v_sec > 3600 then
    return jsonb_build_object('ok', false, 'reason', 'bad_seconds');
  end if;
  if v_rew < 0 or v_rew > 50 then
    return jsonb_build_object('ok', false, 'reason', 'bad_reward');
  end if;
  if v_cd < 0 or v_cd > 86400 then
    return jsonb_build_object('ok', false, 'reason', 'bad_cooldown');
  end if;

  if p_item ? 'id' and (p_item ->> 'id') <> '' then
    v_id := (p_item ->> 'id')::uuid;
    update public.challenge_level
       set name = v_name, max_n = v_maxn, seconds = v_sec, reward = v_rew,
           cooldown_sec = v_cd, note = v_note, enabled = v_en,
           sort_order = v_sort, updated_at = now()
     where id = v_id;
    if not found then
      return jsonb_build_object('ok', false, 'reason', 'no_level');
    end if;
  elsif v_key <> '' then
    insert into public.challenge_level(
      game_key, level_key, name, max_n, seconds, reward, cooldown_sec, note, enabled, sort_order
    ) values (
      v_game, v_key, v_name, v_maxn, v_sec, v_rew, v_cd, v_note, v_en, v_sort
    )
    on conflict (game_key, level_key) do update
      set name = excluded.name, max_n = excluded.max_n, seconds = excluded.seconds,
          reward = excluded.reward, cooldown_sec = excluded.cooldown_sec,
          note = excluded.note, enabled = excluded.enabled,
          sort_order = excluded.sort_order, updated_at = now()
    returning id into v_id;
  else
    return jsonb_build_object('ok', false, 'reason', 'no_key');
  end if;

  return jsonb_build_object('ok', true, 'id', v_id);
end;
$$;

-- ------------------------------------------------------------
-- 11. 教师端：游戏 + 档位配置读取（含停用项）
-- ------------------------------------------------------------
create or replace function public.get_challenge_admin_config()
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_g      jsonb := public.shop_admin_guard();
  v_games  jsonb;
  v_levels jsonb;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select coalesce(jsonb_agg(x order by x_sort, x_key), '[]'::jsonb)
    into v_games
    from (
      select jsonb_build_object(
               'key', g.key, 'name', g.name,
               'icon', coalesce(g.icon, ''), 'intro', coalesce(g.intro, ''),
               'enabled', g.enabled, 'sort_order', g.sort_order
             ) as x,
             g.sort_order as x_sort, g.key as x_key
        from public.challenge_game g
    ) s;

  select coalesce(jsonb_agg(x order by x_sort, x_key), '[]'::jsonb)
    into v_levels
    from (
      select jsonb_build_object(
               'id', l.id, 'game_key', l.game_key, 'level_key', l.level_key,
               'name', l.name, 'max_n', l.max_n, 'seconds', l.seconds,
               'reward', l.reward, 'cooldown_sec', l.cooldown_sec,
               'note', coalesce(l.note, ''), 'enabled', l.enabled,
               'sort_order', l.sort_order,
               'try_count', (select count(*)::int from public.challenge_attempt a
                              where a.game_key = l.game_key and a.level_key = l.level_key),
               'ok_count',  (select count(*)::int from public.challenge_attempt a
                              where a.game_key = l.game_key and a.level_key = l.level_key and a.done)
             ) as x,
             l.sort_order as x_sort, l.level_key as x_key
        from public.challenge_level l
    ) s;

  return jsonb_build_object('ok', true, 'games', v_games, 'levels', v_levels);
end;
$$;

-- ------------------------------------------------------------
-- 12. 教师端：挑战记录
-- ------------------------------------------------------------
create or replace function public.get_challenge_log(
  p_class text,
  p_days int default 7,
  p_limit int default 120
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_g     jsonb := public.shop_admin_guard();
  v_class text := btrim(coalesce(p_class, ''));
  v_days  int  := least(180, greatest(1, coalesce(p_days, 7)));
  v_limit int  := least(500, greatest(1, coalesce(p_limit, 120)));
  v_rows  jsonb;
  v_sum   jsonb;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_class');
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', t.id, 'student_name', t.student_name, 'level_name', t.level_name,
           'level_key', t.level_key, 'done', t.done, 'used_ms', t.used_ms,
           'total', t.total, 'correct', t.correct, 'wrong', t.wrong,
           'reward', t.reward, 'created_at', t.created_at
         ) order by t.created_at desc), '[]'::jsonb)
    into v_rows
    from (
      select * from public.challenge_attempt
       where class = v_class
         and created_at >= now() - make_interval(days => v_days)
       order by created_at desc
       limit v_limit
    ) t;

  select jsonb_build_object(
           'attempts', count(*)::int,
           'done', count(*) filter (where done)::int,
           'players', count(distinct student_name)::int,
           'reward', coalesce(sum(reward), 0)::int
         )
    into v_sum
    from public.challenge_attempt
   where class = v_class
     and created_at >= now() - make_interval(days => v_days);

  return jsonb_build_object('ok', true, 'class', v_class, 'days', v_days,
                            'summary', v_sum, 'rows', v_rows);
end;
$$;

-- ------------------------------------------------------------
-- 13. 教师端：解除冷却（p_student 为空 = 全班解除）
-- ------------------------------------------------------------
create or replace function public.clear_challenge_cooldown(
  p_class text,
  p_student text default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g     jsonb := public.shop_admin_guard();
  v_class text := btrim(coalesce(p_class, ''));
  v_stu   text := btrim(coalesce(p_student, ''));
  v_n     int := 0;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_class');
  end if;

  delete from public.challenge_cooldown
   where class = v_class
     and (v_stu = '' or student_name = v_stu);
  get diagnostics v_n = row_count;

  return jsonb_build_object('ok', true, 'cleared', v_n);
end;
$$;

-- ------------------------------------------------------------
-- 14. 授权
-- ------------------------------------------------------------
revoke execute on function public.get_challenge_home(text, text, text) from public;
revoke execute on function public.get_challenge_rank(text, text, text, text, int) from public;
revoke execute on function public.submit_challenge(text, text, text, text, boolean, int, int, int, int) from public;
revoke execute on function public.save_challenge_level(jsonb) from public, anon;
revoke execute on function public.get_challenge_admin_config() from public, anon;
revoke execute on function public.get_challenge_log(text, int, int) from public, anon;
revoke execute on function public.clear_challenge_cooldown(text, text) from public, anon;

grant execute on function public.get_challenge_home(text, text, text) to anon, authenticated;
grant execute on function public.get_challenge_rank(text, text, text, text, int) to anon, authenticated;
grant execute on function public.submit_challenge(text, text, text, text, boolean, int, int, int, int) to anon, authenticated;
grant execute on function public.save_challenge_level(jsonb) to authenticated;
grant execute on function public.get_challenge_admin_config() to authenticated;
grant execute on function public.get_challenge_log(text, int, int) to authenticated;
grant execute on function public.clear_challenge_cooldown(text, text) to authenticated;

-- ------------------------------------------------------------
-- 15. 种子：圆周率速算 + 三个难度
--     奖励要改直接改 reward 列，或在教师端「挑战管理」里改
-- ------------------------------------------------------------
insert into public.challenge_game(key, name, icon, intro, enabled, sort_order) values
  ('pi', '圆周率速算', 'gamepad', '看题算 π 的倍数，越快越准越厉害', true, 10)
on conflict (key) do nothing;

insert into public.challenge_level(
  game_key, level_key, name, max_n, seconds, reward, cooldown_sec, note, enabled, sort_order
) values
  ('pi', 'basic',     '基础', 10, 120, 2, 300, 'π ~ 10π，限时 2 分钟',  true, 10),
  ('pi', 'challenge', '挑战', 20, 240, 4, 300, 'π ~ 20π，限时 4 分钟',  true, 20),
  ('pi', 'master',    '最高', 40, 480, 8, 300, 'π ~ 40π，限时 8 分钟',  true, 30)
on conflict (game_key, level_key) do nothing;

-- ------------------------------------------------------------
-- 16. 自检
-- ------------------------------------------------------------
select '游戏' as 项目, count(*)::text as 数量 from public.challenge_game
union all
select '难度档位', count(*)::text from public.challenge_level
union all
select '挑战记录', count(*)::text from public.challenge_attempt
union all
select '冷却中', count(*)::text from public.challenge_cooldown where until_at > now();

-- 期望：游戏 1，难度档位 3，挑战记录 0（首次），冷却中 0
-- 档位自查：
--   select level_key, name, max_n, seconds, reward, cooldown_sec, enabled
--     from public.challenge_level where game_key = 'pi' order by sort_order;
-- 首页读数自查（换成你的班级/学生）：
--   select public.get_challenge_home('六年级一班', '王玥');
-- 排名自查：
--   select public.get_challenge_rank('六年级一班', 'pi', 'basic');
