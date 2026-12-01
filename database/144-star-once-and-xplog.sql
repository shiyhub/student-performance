-- ============================================================
-- 144-star-once-and-xplog.sql
-- 星光挑战「按速度评级 · 每档只结算一次」+ 教师端流水补齐
--
-- 本次做四件事：
--   A. 圆周率挑战按「用时 / 基准时间」分级发星，同一档位只结算一次、不重复累计：
--        用时 ≤ 100%……不加
--        用时 ≤ 50% 基准时间 → 强者   +1
--        用时 ≤ 40% 基准时间 → 优秀   +3
--        用时 ≤ 30% 基准时间 → 驾轻就熟 +5
--      同时满足多档只取最高档（不叠加），最终 = 档位基础分 + 速度加成。
--      基准时间 = 该档位配置的限时 seconds；基础分 = 该档位配置的 reward。
--   B. 每个难度档位（基础 / 挑战 / 最高）**每人每档只结算一次**：
--      结算额按该档历史最快成绩评级，之后跑得更快只补差额，绝不重复累加；
--      没刷新纪录就只记成绩、进排名、走冷却，不再加星。
--      同时加事务级咨询锁，堵住「冷却先查后写」在并发下被穿透的问题。
--   C. 教师端「星光值日志 / 流水明细」此前只覆盖了部分来源：
--        有实时流水：日常表现标签、挑战任务、考试成绩、教师手动调整
--        缺实时流水：班级打卡、星光挑战（速算游戏）、自动奖励、
--                    每日任务、个人任务、手动分配任务
--      缺的六条会直接导致「流水合计」偏低、差额被误判成「加分链路异常」。
--      本脚本用触发器把这六条链路全部补进 xp_log，并回填历史。
--   D. 全部可重复执行；只新增列（带 if not exists）、函数与触发器，
--      不回退任何已发分值（历史重复发放的清理在 145 号脚本里做）。
--
-- 修订：v2 修复「column ref_id is of type uuid but expression is of type bigint」
--   xp_log.ref_id 是 uuid，而线上 auto_bonus_log.id 等历史表不一定是 uuid。
--   现统一用 xplog_ref_uuid() 把任意来源主键转成稳定 uuid（uuid 原样保留，
--   其它类型取 md5 派生），保证同一条记录永远得到同一个 ref_id，幂等不破。
--
-- 执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- 前置：143-star-challenge.sql 已执行
-- 后置：执行完本脚本，再执行 145-challenge-recalc.sql 重算历史
-- ============================================================

-- ------------------------------------------------------------
-- 0. 评级与登记列
-- ------------------------------------------------------------
-- 0.1 速度评级：用时相对基准时间（档位限时）的百分比
--     返回 {'tier','name','bonus','pct'}；未完成 / 数据异常返回 bonus 0
create or replace function public.challenge_speed_tier(
  p_seconds int,
  p_used_ms int
)
returns jsonb
language sql
immutable
as $$
  select case
    when coalesce(p_seconds, 0) <= 0 or coalesce(p_used_ms, 0) <= 0
      then jsonb_build_object('tier', '', 'name', '', 'bonus', 0, 'pct', null)
    when p_used_ms <= (p_seconds::bigint * 300)          -- 30%
      then jsonb_build_object('tier', 'master', 'name', '驾轻就熟', 'bonus', 5, 'pct', 30)
    when p_used_ms <= (p_seconds::bigint * 400)          -- 40%
      then jsonb_build_object('tier', 'great',  'name', '优秀',     'bonus', 3, 'pct', 40)
    when p_used_ms <= (p_seconds::bigint * 500)          -- 50%
      then jsonb_build_object('tier', 'good',   'name', '强者',     'bonus', 1, 'pct', 50)
    else jsonb_build_object('tier', '', 'name', '', 'bonus', 0, 'pct', null)
  end;
$$;

-- 0.2 流水说明文案：档位名 + 评级（基础·驾轻就熟）
--     触发器和历史重建都调这一个函数，保证两处 label 完全一致
create or replace function public.challenge_star_label(
  p_level_name text,
  p_level_key text,
  p_bonus int,
  p_tier text
)
returns text
language sql
immutable
as $$
  select coalesce(nullif(btrim(p_level_name), ''), nullif(btrim(p_level_key), ''), '星光挑战')
         || case when coalesce(p_bonus, 0) > 0
                  and coalesce(nullif(btrim(p_tier), ''), '') <> ''
                 then '·' || case p_tier
                              when 'master' then '驾轻就熟'
                              when 'great'  then '优秀'
                              when 'good'   then '强者'
                              else p_tier end
                 else '' end;
$$;

-- 0.3 记录本次评级与应得分（score=基础分+加成，reward=本次实际发放的差额）
alter table public.challenge_attempt add column if not exists score int  not null default 0;
alter table public.challenge_attempt add column if not exists bonus int  not null default 0;
alter table public.challenge_attempt add column if not exists tier  text not null default '';

comment on column public.challenge_attempt.score is '本次应得星光值（档位基础分 + 速度加成）';
comment on column public.challenge_attempt.bonus is '本次速度加成（0/1/3/5）';
comment on column public.challenge_attempt.tier  is '本次速度评级 good/great/master，空为无加成';
comment on column public.challenge_attempt.reward is '本次实际发放的星光值（同一档位只发一次，刷新纪录只补差额）';

-- ------------------------------------------------------------
-- 1. 首页读数：档位增加「是否已领过奖」+ 评级上限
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
           'bonus_max', 5, 'score_max', l.reward + 5,
           'cooldown_sec', l.cooldown_sec, 'note', coalesce(l.note, ''),
           'enabled', l.enabled,
           'best_ms', s.best_ms,
           'ok_count', coalesce(s.ok_count, 0),
           'try_count', coalesce(s.try_count, 0),
           'claimed', coalesce(s.claimed, false)
         ) order by l.sort_order, l.created_at), '[]'::jsonb)
    into v_levels
    from public.challenge_level l
    left join (
      select a.level_key,
             min(a.used_ms) filter (where a.done) as best_ms,
             count(*) filter (where a.done) as ok_count,
             count(*) as try_count,
             bool_or(a.reward > 0) as claimed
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
           'score', t.score, 'bonus', t.bonus, 'tier', t.tier,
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
-- 1.2 教师端：挑战日志带上评级与应得分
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
           'reward', t.reward, 'score', t.score, 'bonus', t.bonus, 'tier', t.tier,
           'created_at', t.created_at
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
-- 2. 提交挑战：每档只发一次 + 并发锁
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
  v_tier    jsonb;              -- 本次速度评级
  v_bonus   int := 0;           -- 本次速度加成
  v_score   int := 0;           -- 本次应得 = 基础分 + 加成
  v_paid    int := 0;           -- 该档历史已发合计
  v_best_score int := 0;        -- 该档历史最高应得
  v_should  int := 0;           -- 该档应当累计发放（取历史最高应得）
  v_pay_id  uuid;               -- 该档承载发奖额的那一条记录（成绩最好的）
  v_claimed boolean := false;   -- 本档奖励此前是否已经领过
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
  -- （双击 / 两个设备 / 超时重试），加事务级咨询锁后只会有一个能进来
  perform pg_advisory_xact_lock(hashtext(v_class || '|' || v_stu || '|' || v_game));

  select c.until_at into v_until
    from public.challenge_cooldown c
   where c.class = v_class and c.student_name = v_stu and c.game_key = v_game;

  if v_until is not null and v_until > now() then
    v_remain := ceil(extract(epoch from (v_until - now())))::int;
    return jsonb_build_object('ok', false, 'reason', 'cooldown',
                              'remain_sec', v_remain, 'until_at', v_until);
  end if;

  -- 该档历史已发合计、历史最高应得、成绩最好的那条：同一档位只结算一次
  select coalesce(sum(a.reward), 0), coalesce(max(a.score), 0)
    into v_paid, v_best_score
    from public.challenge_attempt a
   where a.class = v_class and a.student_name = v_stu
     and a.game_key = v_game and a.level_key = v_lv.level_key;
  v_claimed := coalesce(v_paid, 0) > 0;

  select a.id into v_pay_id
    from public.challenge_attempt a
   where a.class = v_class and a.student_name = v_stu
     and a.game_key = v_game and a.level_key = v_lv.level_key
   order by coalesce(a.score, 0) desc, a.done desc, a.used_ms asc, a.created_at asc
   limit 1;

  v_total   := v_lv.max_n;                                  -- 题量以配置为准
  v_used    := greatest(0, coalesce(p_used_ms, 0));
  v_correct := least(v_total, greatest(0, coalesce(p_correct, 0)));
  v_wrong   := greatest(0, coalesce(p_wrong, 0));
  v_min_ms  := greatest(2000, v_total * 700);               -- 反刷：至少 0.7 秒/题

  v_done := coalesce(p_done, false)
            and v_correct >= v_total
            and v_used >= v_min_ms
            and v_used <= v_lv.seconds * 1000 + 2000;

  -- 速度评级：≤50% 强者 +1，≤40% 优秀 +3，≤30% 驾轻就熟 +5，同时满足只取最高档
  if v_done then
    v_tier  := public.challenge_speed_tier(v_lv.seconds, v_used);
    v_bonus := coalesce((v_tier ->> 'bonus')::int, 0);
    v_score := coalesce(v_lv.reward, 0) + v_bonus;
    v_should := greatest(v_score, v_best_score);             -- 只按历史最好成绩结算一次
    v_reward := v_should - v_paid;                           -- 差额：正=补发，负=历史重复发放的回收
  else
    v_tier  := jsonb_build_object('tier', '', 'name', '', 'bonus', 0, 'pct', null);
    v_score := 0;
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

  -- 一个档位只留一条「承载发奖额」的记录：成绩最好的那条记累计应得，其余归零
  -- 这样「同一学生同一档位」永远只有一处星光值，不会重复累计
  if v_should > 0 then
    if v_score >= v_best_score then
      v_pay_id := v_aid;                                  -- 本次刷新了最好成绩
    end if;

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
    -- 只改 xp：star_sync_wallet 触发器会同步钱包、累计获得、流水与班级星光值
    update public.student_info
       set xp    = greatest(0, coalesce(xp, 0) + v_reward),
           level = public.level_from_xp(greatest(0, coalesce(xp, 0) + v_reward))
     where class = v_class and student_name = v_stu
    returning xp into v_xp;

    if v_reward > 0 then
      -- 触发器写入的流水理由统一是「在校表现获得」，这里补成挑战来源，便于教师对账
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
      -- 历史重复发放的回收：累计获得与班级经验对称回退（余额由触发器扣）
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
revoke execute on function public.submit_challenge(text, text, text, text, boolean, int, int, int, int) from public;
grant  execute on function public.submit_challenge(text, text, text, text, boolean, int, int, int, int) to anon, authenticated;
revoke execute on function public.get_challenge_home(text, text, text) from public;
grant  execute on function public.get_challenge_home(text, text, text) to anon, authenticated;
grant  execute on function public.get_challenge_log(text, int, int) to authenticated;

-- ------------------------------------------------------------
-- 3. 流水补齐：六条链路 → xp_log
--    用触发器而不是改六支长函数，好处是：
--      · 任何写入路径（学生端、教师端、SQL 手改）都会自动记流水
--      · 撤销 / 删除时自动清掉对应流水，「应得」始终与「当前星光值」对得上
--      · 与 inject_xp_log() 靠唯一键 (source, ref_id, label) 幂等，不会双写
--    触发器内部一律吞掉异常：流水记漏最多是差额对不上，
--    绝不能反过来让学生的打卡 / 交任务失败。
-- ------------------------------------------------------------

-- 3.0 共用小工具
--     来源主键统一转 uuid：xp_log.ref_id 是 uuid，而各来源表的主键类型并不统一
--     （checkin_log / challenge_attempt 是 uuid，线上部分历史表是 bigint）。
--     uuid 原样保留，其它类型用 md5(来源:主键) 派生稳定 uuid，
--     同一条记录永远得到同一个 ref_id，唯一键幂等不会被破坏。
create or replace function public.xplog_ref_uuid(p_source text, p_ref text)
returns uuid
language sql
immutable
as $$
  select case
    when coalesce(btrim(p_ref), '') = '' then null
    when btrim(p_ref) ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      then btrim(p_ref)::uuid
    else md5(coalesce(p_source, '') || ':' || btrim(p_ref))::uuid
  end;
$$;

drop function if exists public.xplog_put(text, text, text, uuid, text, text, int, date);

create or replace function public.xplog_put(
  p_class text, p_student text, p_source text, p_ref text,
  p_label text, p_dim text, p_xp int, p_date date
)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_ref uuid := public.xplog_ref_uuid(p_source, p_ref);
begin
  if coalesce(p_xp, 0) <= 0 or v_ref is null then
    return;
  end if;
  insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
  values (btrim(p_class), btrim(p_student), p_source, v_ref,
          coalesce(nullif(btrim(p_label), ''), p_source),
          p_dim, p_xp, coalesce(p_date, public.xp_today()))
  on conflict (source, ref_id, label) do nothing;
end;
$$;

drop function if exists public.xplog_drop(text, uuid);

create or replace function public.xplog_drop(p_source text, p_ref text)
returns void
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_ref uuid := public.xplog_ref_uuid(p_source, p_ref);
begin
  if v_ref is null then
    return;
  end if;
  delete from public.xp_log where source = p_source and ref_id = v_ref;
end;
$$;

-- 3.1 班级打卡
create or replace function public.tg_checkin_xplog()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('checkin', new.id::text);
    perform public.xplog_put(new.class, new.student_name, 'checkin', new.id::text,
                              coalesce(new.item_name, '班级打卡'),
                              new.dim, new.xp, new.record_date);
  exception when others then null;
  end;
  return new;
end;
$$;

create or replace function public.tg_checkin_xplog_del()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('checkin', old.id::text);
  exception when others then null;
  end;
  return old;
end;
$$;

drop trigger if exists trg_checkin_xplog on public.checkin_log;
create trigger trg_checkin_xplog
after insert or update of xp, dim, item_name on public.checkin_log
for each row execute function public.tg_checkin_xplog();

drop trigger if exists trg_checkin_xplog_del on public.checkin_log;
create trigger trg_checkin_xplog_del
after delete on public.checkin_log
for each row execute function public.tg_checkin_xplog_del();

-- 3.2 星光挑战（圆周率速算）
create or replace function public.tg_star_game_xplog()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_gname text;
begin
  begin
    perform public.xplog_drop('star_game', new.id::text);
    if coalesce(new.reward, 0) > 0 then
      select g.name into v_gname from public.challenge_game g where g.key = new.game_key;
      perform public.xplog_put(new.class, new.student_name, 'star_game', new.id::text,
                                coalesce(v_gname, '星光挑战') || '·' ||
                                public.challenge_star_label(new.level_name, new.level_key, new.bonus, new.tier),
                                null, new.reward,
                                (new.created_at at time zone 'Asia/Shanghai')::date);
    end if;
  exception when others then null;
  end;
  return new;
end;
$$;

create or replace function public.tg_star_game_xplog_del()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('star_game', old.id::text);
  exception when others then null;
  end;
  return old;
end;
$$;

drop trigger if exists trg_star_game_xplog on public.challenge_attempt;
create trigger trg_star_game_xplog
after insert or update of reward, level_name, bonus, tier on public.challenge_attempt
for each row execute function public.tg_star_game_xplog();

drop trigger if exists trg_star_game_xplog_del on public.challenge_attempt;
create trigger trg_star_game_xplog_del
after delete on public.challenge_attempt
for each row execute function public.tg_star_game_xplog_del();

-- 3.3 自动奖励（自动规则结算）
create or replace function public.tg_auto_bonus_xplog()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('auto', new.id::text);
    perform public.xplog_put(new.class, new.student_name, 'auto', new.id::text,
                              '自动奖励', new.dim, new.xp_value, new.bonus_date);
  exception when others then null;
  end;
  return new;
end;
$$;

create or replace function public.tg_auto_bonus_xplog_del()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('auto', old.id::text);
  exception when others then null;
  end;
  return old;
end;
$$;

drop trigger if exists trg_auto_bonus_xplog on public.auto_bonus_log;
create trigger trg_auto_bonus_xplog
after insert or update of xp_value on public.auto_bonus_log
for each row execute function public.tg_auto_bonus_xplog();

drop trigger if exists trg_auto_bonus_xplog_del on public.auto_bonus_log;
create trigger trg_auto_bonus_xplog_del
after delete on public.auto_bonus_log
for each row execute function public.tg_auto_bonus_xplog_del();

-- 3.4 每日任务（按 xp_awarded 净值，只进总经验、不进五维）
create or replace function public.tg_task_xplog()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_title text;
  v_date  date;
begin
  begin
    perform public.xplog_drop('task', new.id::text);
    if coalesce(new.xp_awarded, 0) > 0 then
      select coalesce(dt.title, '每日任务'), dt.task_date
        into v_title, v_date
        from public.daily_task dt where dt.id = new.task_id;
      perform public.xplog_put(new.class, new.student_name, 'task', new.id::text,
                                v_title, null, new.xp_awarded,
                                coalesce(v_date, public.xp_today()));
    end if;
  exception when others then null;
  end;
  return new;
end;
$$;

create or replace function public.tg_task_xplog_del()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('task', old.id::text);
  exception when others then null;
  end;
  return old;
end;
$$;

drop trigger if exists trg_task_xplog on public.task_submission;
create trigger trg_task_xplog
after insert or update of xp_awarded on public.task_submission
for each row execute function public.tg_task_xplog();

drop trigger if exists trg_task_xplog_del on public.task_submission;
create trigger trg_task_xplog_del
after delete on public.task_submission
for each row execute function public.tg_task_xplog_del();

-- 3.5 个人任务（只有 status='done' 才算完成发星）
create or replace function public.tg_personal_xplog()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('personal', new.id::text);
    if new.status = 'done' and coalesce(new.xp_value, 0) > 0 then
      perform public.xplog_put(new.class, new.student_name, 'personal', new.id::text,
                                new.content, coalesce(nullif(new.dim, ''), 'zhi'),
                                new.xp_value, new.task_date);
    end if;
  exception when others then null;
  end;
  return new;
end;
$$;

create or replace function public.tg_personal_xplog_del()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('personal', old.id::text);
  exception when others then null;
  end;
  return old;
end;
$$;

drop trigger if exists trg_personal_xplog on public.personal_task;
create trigger trg_personal_xplog
after insert or update of status, xp_value on public.personal_task
for each row execute function public.tg_personal_xplog();

drop trigger if exists trg_personal_xplog_del on public.personal_task;
create trigger trg_personal_xplog_del
after delete on public.personal_task
for each row execute function public.tg_personal_xplog_del();

-- 3.6 手动分配任务（分值取自标签当前配置）
create or replace function public.tg_manual_xplog()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_label text;
  v_xp    int;
  v_dim   text;
begin
  begin
    perform public.xplog_drop('manual', new.id::text);
    if new.status = 'done' then
      select bt.label, bt.xp_value, coalesce(nullif(bt.dim, ''), 'zhi')
        into v_label, v_xp, v_dim
        from public.behavior_tags bt where bt.id = new.tag_id;
      perform public.xplog_put(new.class, new.student_name, 'manual', new.id::text,
                                v_label, v_dim, v_xp, new.task_date);
    end if;
  exception when others then null;
  end;
  return new;
end;
$$;

create or replace function public.tg_manual_xplog_del()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  begin
    perform public.xplog_drop('manual', old.id::text);
  exception when others then null;
  end;
  return old;
end;
$$;

drop trigger if exists trg_manual_xplog on public.manual_task;
create trigger trg_manual_xplog
after insert or update of status on public.manual_task
for each row execute function public.tg_manual_xplog();

drop trigger if exists trg_manual_xplog_del on public.manual_task;
create trigger trg_manual_xplog_del
after delete on public.manual_task
for each row execute function public.tg_manual_xplog_del();

revoke execute on function public.xplog_put(text, text, text, text, text, text, int, date) from public, anon, authenticated;
revoke execute on function public.xplog_drop(text, text) from public, anon, authenticated;

-- ------------------------------------------------------------
-- 4. 历史回填（只补缺的，已有流水不动）
-- ------------------------------------------------------------
-- 4.0 先按新规则回填每条记录的评级与应得分（只算 score / bonus / tier，
--     不动 reward、不动星光值；重复发奖的清理交给 145 号）
update public.challenge_attempt a
   set score = c.new_score,
       bonus = c.new_bonus,
       tier  = c.new_tier
  from (
    select a2.id,
           case when x.ok then coalesce(l.reward, 0) + b.bonus else 0 end as new_score,
           case when x.ok then b.bonus else 0 end                       as new_bonus,
           case when x.ok then b.tier  else '' end                      as new_tier
      from public.challenge_attempt a2
      left join public.challenge_level l
             on l.game_key = a2.game_key and l.level_key = a2.level_key
      cross join lateral (
        select (a2.done
                and coalesce(a2.total, 0) > 0
                and coalesce(a2.correct, 0) >= a2.total
                and a2.used_ms >= greatest(2000, a2.total * 700)
                and a2.used_ms <= coalesce(l.seconds, 0) * 1000 + 2000) as ok,
               public.challenge_speed_tier(coalesce(l.seconds, 0), a2.used_ms) as j
      ) x
      cross join lateral (
        select coalesce((x.j ->> 'bonus')::int, 0) as bonus,
               coalesce(x.j ->> 'tier', '')        as tier
      ) b
  ) c
 where c.id = a.id
   and (a.score is distinct from c.new_score
     or a.bonus is distinct from c.new_bonus
     or a.tier  is distinct from c.new_tier);

insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
select c.class, c.student_name, 'checkin', public.xplog_ref_uuid('checkin', c.id::text),
       coalesce(nullif(btrim(c.item_name), ''), '班级打卡'),
       c.dim, c.xp, c.record_date
  from public.checkin_log c
 where coalesce(c.xp, 0) > 0
on conflict (source, ref_id, label) do nothing;

-- 4.2 星光挑战流水：按当前记录重建（label 带评级，与实时触发器完全一致）
delete from public.xp_log where source = 'star_game';

insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
select a.class, a.student_name, 'star_game', public.xplog_ref_uuid('star_game', a.id::text),
       coalesce(g.name, '星光挑战') || '·' ||
       public.challenge_star_label(a.level_name, a.level_key, a.bonus, a.tier),
       null, a.reward, (a.created_at at time zone 'Asia/Shanghai')::date
  from public.challenge_attempt a
  left join public.challenge_game g on g.key = a.game_key
 where coalesce(a.reward, 0) > 0
on conflict (source, ref_id, label) do nothing;

insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
select b.class, b.student_name, 'auto', public.xplog_ref_uuid('auto', b.id::text),
       '自动奖励', b.dim, b.xp_value, b.bonus_date
  from public.auto_bonus_log b
 where coalesce(b.xp_value, 0) > 0
on conflict (source, ref_id, label) do nothing;

-- 任务类（每日 / 个人 / 挑战 / 手动）与日常标签用现成的注入函数补齐，
-- 它按唯一键幂等，重复执行不会双写
select public.inject_xp_log() as 任务类流水补写;

-- ------------------------------------------------------------
-- 5. 自检
-- ------------------------------------------------------------
-- 5.1 流水按来源汇总（应能看到 checkin / star_game / auto / task / personal / manual）
select source as 来源, count(*)::text as 条数, sum(xp)::text as 星光合计
  from public.xp_log
 group by source
 order by source;

-- 5.2 差额最大的 20 名学生（把 '六年级一班' 换成你的班）
select s.student_name as 学生, s.xp as 当前星光值,
       coalesce(sum(l.xp), 0)::int as 流水合计,
       (s.xp - coalesce(sum(l.xp), 0))::int as 差额
  from public.student_info s
  left join public.xp_log l on l.class = s.class and l.student_name = s.student_name
 where s.class = '六年级一班'
 group by s.student_name, s.xp
 order by abs(s.xp - coalesce(sum(l.xp), 0)) desc
 limit 20;

-- 5.3 历史上是否存在「同一学生同一档位重复发奖」（本脚本只列出来，收回在 145 号）
select a.class as 班级, a.student_name as 学生, a.level_key as 档位,
       count(*)::text as 已发奖次数, sum(a.reward)::text as 星光合计
  from public.challenge_attempt a
 where coalesce(a.reward, 0) > 0
 group by a.class, a.student_name, a.level_key
having count(*) > 1
 order by count(*) desc;

-- 5.4 评级函数自检：同一档位（120 秒）在不同用时下的评级
select t.ms as 用时毫秒, public.challenge_speed_tier(120, t.ms) as 评级
  from (values (36000), (48000), (60000), (61000)) as t(ms);

-- 期望：5.1 六个来源都有数；5.2 差额基本为 0；
--       5.3 列出的是历史上重复发过奖的组合 —— 跑完 145 号脚本会自动收回
--           （同一学生同一档位只保留最高评级那一次的星，其它归零）；
--       5.4 依次为 驾轻就熟(+5) / 优秀(+3) / 强者(+1) / 无加成(0)
