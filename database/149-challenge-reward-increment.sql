-- ============================================================
-- 149-challenge-reward-increment.sql
-- 星光挑战：把「发奖额」从「整档累计」改成「本次实际入账」
--
-- 现象
--   圆周率挑战记录里写着 +7，星光值却只涨了 2；老师看星光值日志
--   以为「额外加分没计入、余额没同步」，实际是被 144 的记账方式误导了。
--
-- 原因
--   144 / 145 为了「同一学生同一档位只发一次奖」，把整档累计应得
--   （基础分 + 速度加成，例如 7）全部记在成绩最好的那一条记录上，
--   其余的 reward 归零。但真正加到 student_info.xp 的只是差额：
--     v_reward = 本次应得 − 该档此前已发合计
--   例如该档此前已发 5（基础 4 + 强者 1），这次跑到优秀得 7，
--   实际只补 2。而 xp_log 的触发器读的是 challenge_attempt.reward（=7），
--   于是流水写着 7、余额只涨 2 —— 金额没丢，但账目对不上，
--   按日期核对时还会把 5 点算到今天。
--
-- 本脚本做三件事（不改变任何学生最终拿到的星光值总额）
--   1. submit_challenge 改为「本次实发多少就记多少」：
--      每条 challenge_attempt.reward 都是真实入账额，可以是 0、2、3、5…
--      同一档位累加仍然等于「历史最好应得」，绝不会重复发奖
--   2. challenge_recalc 同步改成按时间顺序补差额，重跑只会得到 0 差异
--   3. 用新的重算函数把历史记录重排一次：每档合计不变，
--      只是把「一条记 7」拆成「5 + 2」，并重建星光挑战流水
--
-- 口径不变
--   · 基础分 = 档位 reward；速度评级 强者 +1 / 优秀 +3 / 驾轻就熟 +5，只取最高档
--   · 同一学生同一档位仍然只按「历史最好应得」结算，总量一分不多
--   · 未完成 / 超时 / 没刷新纪录 = 0，不写流水
--
-- 执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- 前置：143 / 144（修订版）/ 145 已执行
-- 可重复执行：第二次跑差异为 0，不再改动任何数据
-- 已用本地 PostgreSQL（pglite）真实建库跑通：含空库、预览、重复执行
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
do $$
begin
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'challenge_speed_tier') then
    raise exception '缺少 public.challenge_speed_tier()，请先执行修订版 144-star-once-and-xplog.sql';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'challenge_star_label') then
    raise exception '缺少 public.challenge_star_label()，请先执行修订版 144-star-once-and-xplog.sql';
  end if;
  if to_regclass('public.challenge_attempt') is null then
    raise exception '缺少 public.challenge_attempt 表，请先执行 143-star-challenge.sql';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 提交挑战：本次实发多少就记多少（其余逻辑与 144 完全一致）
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
  v_bonus   int := 0;           -- 本次速度加成（0/1/3/5）
  v_score   int := 0;           -- 本次应得 = 档位基础分 + 加成
  v_paid    int := 0;           -- 该档历史已发合计
  v_best_score int := 0;        -- 该档历史最高应得
  v_should  int := 0;           -- 该档应当累计发放（取历史最好应得）
  v_pay_id  uuid;               -- 极少数需要回收时，承载调整额的那条记录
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
    v_should := greatest(v_score, v_best_score);             -- 该档只按历史最好结算
    v_reward := v_should - v_paid;                           -- 本次实际入账 = 与已发的差额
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

  -- 本次实发多少就写多少：每条记录的 reward 都是真实入账，
  -- 星光值日志、教师端挑战记录与钱包余额才能逐笔对得上
  -- （同一档位累加仍等于历史最好应得，不会重复发奖）
  if v_reward > 0 then
    update public.challenge_attempt a
       set reward = v_reward
     where a.id = v_aid;
  elsif v_reward < 0 then
    -- 只在历史账目异常（已发 > 应得）时出现：差额记在成绩最好的那条上，其余归零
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
      -- 历史多发回收：累计获得与班级经验对称回退（余额由触发器扣）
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

-- ------------------------------------------------------------
-- 2. 重算函数改成「按时间顺序补差额」
--    与 145 的唯一区别在 2.2：不再把整档合计压到一条记录上，
--    而是每条记录只记它当次带来的增量（累加仍等于历史最好应得）
-- ------------------------------------------------------------
create or replace function public.challenge_recalc(p_apply boolean default false)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_apply     boolean := coalesce(p_apply, false);
  v_run       uuid := gen_random_uuid();
  v_changed   int := 0;
  v_preview   int := 0;
  v_students  int := 0;
  v_up        int := 0;
  v_down      int := 0;
  v_delta     int := 0;
  v_reclaimed int := 0;
  v_granted   int := 0;
  v_rec       record;
  v_xp_before int;
  v_xp_after  int;
  v_real      int;
  v_rate      int := 1;
  v_detail    jsonb;
begin
  -- 2.1 逐条记录算新应得（只进临时表，不动业务表）
  drop table if exists _ch_recalc;
  create temp table _ch_recalc (
    id           uuid primary key,
    class        text,
    student_name text,
    game_key     text,
    level_key    text,
    level_name   text,
    seconds      int,
    base_reward  int,
    done         boolean,
    used_ms      int,
    total        int,
    created_at   timestamptz,
    old_reward   int,
    old_score    int,
    new_score    int,
    new_bonus    int,
    new_tier     text,
    keep         boolean,
    new_reward   int
  ) on commit drop;

  insert into _ch_recalc (
    id, class, student_name, game_key, level_key, level_name,
    seconds, base_reward, done, used_ms, total, created_at,
    old_reward, old_score, new_score, new_bonus, new_tier, keep, new_reward
  )
  select a.id, a.class, a.student_name, a.game_key, a.level_key, a.level_name,
         coalesce(l.seconds, 0), coalesce(l.reward, 0),
         a.done, a.used_ms, a.total, a.created_at,
         coalesce(a.reward, 0), coalesce(a.score, 0),
         case when x.ok then coalesce(l.reward, 0) + b.bonus else 0 end,
         case when x.ok then b.bonus else 0 end,
         case when x.ok then b.tier  else '' end,
         false, 0
    from public.challenge_attempt a
    left join public.challenge_level l
           on l.game_key = a.game_key and l.level_key = a.level_key
    cross join lateral (
      select (a.done
              and coalesce(a.total, 0) > 0
              and coalesce(a.correct, 0) >= a.total
              and a.used_ms >= greatest(2000, a.total * 700)
              and a.used_ms <= coalesce(l.seconds, 0) * 1000 + 2000) as ok,
             public.challenge_speed_tier(coalesce(l.seconds, 0), a.used_ms) as j
    ) x
    cross join lateral (
      select coalesce((x.j ->> 'bonus')::int, 0) as bonus,
             coalesce(x.j ->> 'tier', '')        as tier
    ) b;

  -- 2.2 同一学生同一档位只结算一次：按时间顺序，本条实发 = 截至本条的最高应得 − 此前已发
  --     这样每条记录都是一笔真实入账，同一档位累加恰好等于历史最好应得
  with run as (
    select c.id, c.class, c.student_name, c.game_key, c.level_key, c.created_at,
           max(c.new_score) over (
             partition by c.class, c.student_name, c.game_key, c.level_key
             order by c.created_at, c.id
             rows between unbounded preceding and current row
           ) as runmax
      from _ch_recalc c
  ), inc as (
    select r.id,
           r.runmax - coalesce(lag(r.runmax) over (
             partition by r.class, r.student_name, r.game_key, r.level_key
             order by r.created_at, r.id
           ), 0) as inc
      from run r
  )
  update _ch_recalc c
     set new_reward = greatest(0, i.inc),
         keep       = (i.inc > 0)
    from inc i
   where i.id = c.id;

  -- 2.3 汇总影响面
  select count(*)::int,
         coalesce(sum(c.new_reward - c.old_reward), 0)::int,
         coalesce(sum(greatest(0, c.old_reward - c.new_reward)), 0)::int,
         coalesce(sum(greatest(0, c.new_reward - c.old_reward)), 0)::int
    into v_changed, v_delta, v_reclaimed, v_granted
    from _ch_recalc c
   where c.new_reward <> c.old_reward;

  -- 预览：只汇报，不改任何数据
  if not v_apply then
    select count(*)::int,
           coalesce(jsonb_agg(jsonb_build_object(
             'class',        t.class,
             'student_name', t.student_name,
             'level_key',    t.level_key,
             'level_name',   t.level_name,
             'old_reward',   t.old_reward,
             'new_reward',   t.new_reward,
             'new_score',    t.new_score,
             'bonus',        t.new_bonus,
             'tier',         t.new_tier,
             'used_ms',      t.used_ms
           ) order by t.delta asc, t.student_name), '[]'::jsonb)
      into v_preview, v_detail
      from (
        select c.class, c.student_name, c.level_key, c.level_name,
               c.old_reward, c.new_reward, c.new_score, c.new_bonus, c.new_tier,
               c.used_ms, (c.new_reward - c.old_reward) as delta
          from _ch_recalc c
         where c.new_reward <> c.old_reward
         order by (c.new_reward - c.old_reward) asc, c.student_name
         limit 300
      ) t;

    return jsonb_build_object(
      'ok', true, 'applied', false, 'run_id', v_run,
      'changed_rows', v_changed, 'preview_rows', v_preview,
      'delta_xp', v_delta, 'reclaim', v_reclaimed, 'grant', v_granted,
      'detail', v_detail,
      'hint', '这是预览，没有改任何数据。确认无误后执行 select public.challenge_recalc(true);'
    );
  end if;

  -- 执行：记录 → 星光值 → 班级经验 → 流水
  -- 3.1 挑战记录：score / bonus / tier / reward 落到新口径
  update public.challenge_attempt a
     set score  = c.new_score,
         bonus  = c.new_bonus,
         tier   = c.new_tier,
         reward = c.new_reward
    from _ch_recalc c
   where c.id = a.id
     and (a.score  is distinct from c.new_score
       or a.bonus  is distinct from c.new_bonus
       or a.tier   is distinct from c.new_tier
       or a.reward is distinct from c.new_reward);

  -- 3.2 按学生修正星光值
  for v_rec in
    select c.class, c.student_name,
           sum(c.new_reward - c.old_reward)::int as delta,
           jsonb_agg(jsonb_build_object(
             'level_key',  c.level_key,
             'level_name', c.level_name,
             'used_ms',    c.used_ms,
             'tier',       c.new_tier,
             'bonus',      c.new_bonus,
             'new_score',  c.new_score,
             'old_reward', c.old_reward,
             'new_reward', c.new_reward
           ) order by c.level_key) as detail
      from _ch_recalc c
     group by c.class, c.student_name
    having sum(c.new_reward - c.old_reward) <> 0
  loop
    select coalesce(xp, 0) into v_xp_before
      from public.student_info
     where class = v_rec.class and student_name = v_rec.student_name
     for update;

    if not found then
      continue;
    end if;

    v_xp_after := greatest(0, v_xp_before + v_rec.delta);
    v_real     := v_xp_after - v_xp_before;

    update public.student_info
       set xp = v_xp_after,
           level = public.level_from_xp(v_xp_after)
     where class = v_rec.class and student_name = v_rec.student_name;

    if v_real < 0 then
      update public.student_wallet
         set total_earned = greatest(0, total_earned + v_real),
             updated_at   = now()
       where class = v_rec.class and student_name = v_rec.student_name;

      select coalesce(value, 1)::int into v_rate
        from public.star_config where key = 'star_to_class_xp';
      if coalesce(v_rate, 0) > 0 then
        perform public.class_add_xp(v_rec.class, v_real * v_rate);
      end if;
      update public.class_progress
         set level = public.class_level_of(xp),
             updated_at = now()
       where class = v_rec.class;
    end if;

    insert into public.challenge_recalc_log(
      run_id, class, student_name, xp_before, xp_after, delta, detail, applied
    ) values (
      v_run, v_rec.class, v_rec.student_name,
      v_xp_before, v_xp_after, v_real, v_rec.detail, true
    );

    v_students := v_students + 1;
    if v_real > 0 then v_up := v_up + 1;
    elsif v_real < 0 then v_down := v_down + 1;
    end if;
  end loop;

  -- 3.3 重建「星光挑战」流水：一条实发记录一行，label 与实时触发器完全一致
  delete from public.xp_log where source = 'star_game';
  insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
  select a.class, a.student_name, 'star_game',
         public.xplog_ref_uuid('star_game', a.id::text),
         coalesce(g.name, '星光挑战') || '·' ||
         public.challenge_star_label(a.level_name, a.level_key, a.bonus, a.tier),
         null, a.reward, (a.created_at at time zone 'Asia/Shanghai')::date
    from public.challenge_attempt a
    left join public.challenge_game g on g.key = a.game_key
   where coalesce(a.reward, 0) > 0;

  insert into public.challenge_recalc_run(
    run_id, changed, students, up_cnt, down_cnt, delta_xp, reclaimed, granted
  ) values (
    v_run, v_changed, v_students, v_up, v_down, v_delta, v_reclaimed, v_granted
  );

  return jsonb_build_object(
    'ok', true, 'applied', true, 'run_id', v_run,
    'changed_rows', v_changed, 'students', v_students,
    'up', v_up, 'down', v_down,
    'delta_xp', v_delta, 'reclaim', v_reclaimed, 'grant', v_granted,
    'hint', '已按「本次实发」重排历史；每档合计不变，星光值总额不变'
  );
end;
$$;

revoke execute on function public.challenge_recalc(boolean) from public, anon;
grant  execute on function public.challenge_recalc(boolean) to authenticated;

-- ------------------------------------------------------------
-- 3. 历史重排：每档合计不变，只把「一条记 7」拆成「5 + 2」
--    差异应当全部为 0（差额口径没变），所以学生星光值不会有任何变化
-- ------------------------------------------------------------
select public.challenge_recalc(true) as 重排结果;

-- ------------------------------------------------------------
-- 4. 自检（最后一条结果，看这一张表就够了）
--    · 分档合计不等于最好应得 → 必须是 0
--    · 学生记录与流水不符 → 必须是 0
--    · 最近重算星光净变化 → 必须是 0
-- ------------------------------------------------------------
with lv as (
  select class, student_name, game_key, level_key,
         sum(coalesce(reward, 0)) as paid,
         max(coalesce(score, 0))  as best
    from public.challenge_attempt
   group by 1, 2, 3, 4
), per_student as (
  select class, student_name, sum(coalesce(reward, 0)) as rec_sum
    from public.challenge_attempt
   group by 1, 2
), log_sum as (
  select class, student_name, sum(xp) as log_sum
    from public.xp_log
   where source = 'star_game'
   group by 1, 2
)
select
  (select count(*) from public.challenge_attempt)                          as "挑战记录数",
  (select count(*) from lv where paid <> best)                             as "分档合计异常",
  (select count(*) from per_student p
     left join log_sum g
       on g.class = p.class and g.student_name = p.student_name
    where coalesce(p.rec_sum, 0) <> coalesce(g.log_sum, 0))                as "记录与流水不符",
  (select coalesce(sum(reward), 0) from public.challenge_attempt)          as "记录实发合计",
  (select coalesce(sum(xp), 0) from public.xp_log where source = 'star_game') as "挑战流水合计",
  (select delta_xp from public.challenge_recalc_run
    order by run_at desc limit 1)                                          as "本次星光净变化",
  (select coalesce(sum(xp), 0) from public.student_info)                   as "全校星光值合计";
