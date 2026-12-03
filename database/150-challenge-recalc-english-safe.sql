-- ============================================================
-- 150-challenge-recalc-english-safe.sql
-- 修复：重算脚本误伤英语挑战（单词消消乐 / 单词默写）
--
-- 现象
--   1. 谭欣龙 12-03 07:50 通关「单词消消乐·Unit 1·进阶级」（24/24，用时 70 秒），
--      记录里 reward 变成 0，星光值从 372 掉到 369；
--   2. 教师端「星光值日志」里一条英语挑战的流水都没有；
--   3. english_match_scored 里却记着这一档「已领过奖」，学生再通关也不会补发。
--
-- 原因
--   149 号重算函数 challenge_recalc 把 challenge_attempt 的**所有**记录
--   都按圆周率的档位规则重算：
--     left join challenge_level on game_key = a.game_key and level_key = a.level_key
--   英语记录的 level_key 是「u1:advanced」（单元:级别），档位表里只有 basic /
--   advanced / challenge，匹配不上 → 限时按 0 秒算 → 判定「未完成」→ 应得 0，
--   于是把已发的 2/3/5 全部清零，并从学生星光值里扣掉。
--
--   更麻烦的是：清零后重建 star_game 流水时只保留 reward > 0 的记录，
--   英语那一笔流水就彻底消失了（教师端自然看不到）。
--
-- 本脚本做四件事
--   1. challenge_recalc 只重算圆周率（game_key = 'pi'），英语/其它游戏永不参与；
--   2. 按 english_match_scored / english_dict_scored 把被清零的英语奖励补回
--      （每档/每天只补一次，补到最早那条通关记录上，绝不重复发奖）；
--   3. 按补回金额同步学生星光值、班级经验（累计获得不重复累加）；
--   4. 重建「星光挑战」流水：圆周率 + 单词消消乐 + 单词默写，一条实发一行。
--
-- 不改动
--   · 圆周率的分数、评级、流水（149 已经排好的逐笔实发保持原样）
--   · 任何奖励规则 / 档位配置 / 冷却时间
--   · 单词 PK 不计分，跳过
--
-- 执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- 前置：143 / 144 / 145 / 149-challenge-reward-increment / 149-english-challenge
-- 可重复执行：第二次跑差异为 0，不再改动任何数据
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.challenge_attempt') is null then
    raise exception '缺少 public.challenge_attempt，请先执行 143-star-challenge.sql';
  end if;
  if to_regclass('public.english_match_scored') is null
     or to_regclass('public.english_dict_scored') is null then
    raise exception '缺少英语挑战计分表，请先执行 149-english-challenge.sql';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                  where n.nspname = 'public' and p.proname = 'xplog_ref_uuid') then
    raise exception '缺少 public.xplog_ref_uuid()，请先执行 144-star-once-and-xplog.sql';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 重算函数：只处理圆周率
--    与 149 版唯一的逻辑差异在 1.2 的 where a.game_key = 'pi'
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
  -- 1.1 逐条记录算新应得（只进临时表，不动业务表）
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

  -- 1.2 只取圆周率：英语的 level_key 是「单元:级别」，套不进档位表，
  --     若参与重算会被判 0 分并扣星；它们由 english_*_scored 各自结算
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
    ) b
   where a.game_key = 'pi';

  -- 1.3 同一学生同一档位只结算一次：按时间顺序，本条实发 = 截至本条的最高应得 − 此前已发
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

  -- 1.4 汇总影响面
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

  -- 1.5 执行：记录 → 星光值 → 班级经验 → 流水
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

  -- 1.6 重建「星光挑战」流水：所有游戏，一条实发记录一行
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
    'hint', '已按「本次实发」重排圆周率历史；英语挑战不参与重算'
  );
end;
$$;

revoke execute on function public.challenge_recalc(boolean) from public, anon;
grant  execute on function public.challenge_recalc(boolean) to authenticated;

-- ------------------------------------------------------------
-- 2. 补回被清零的英语奖励
-- ------------------------------------------------------------
-- 2.1 审计表：每补一名学生记一行，便于核对与回滚
create table if not exists public.challenge_restore_log (
  id         bigserial primary key,
  run_at     timestamptz not null default now(),
  class      text not null,
  student_name text not null,
  delta      int  not null,
  should_sum int  not null default 0,
  before_sum int  not null default 0,
  after_sum  int  not null default 0,
  detail     jsonb not null default '[]'::jsonb
);
alter table public.challenge_restore_log enable row level security;
revoke all on public.challenge_restore_log from anon, authenticated;

-- 2.2 整个过程放在一个 do 块里：快照 → 清零 → 逐档补回 → 同步星光值
--     不用临时表：临时表只在当前会话当前事务里有效，SQL Editor 里
--     分段执行 / 连接被回收时会报 relation "_en_fix" does not exist
do $$
declare
  v_snap jsonb;
  v_rate int := 1;
  v_rec  record;
  v_xp0  int;
  v_xp1  int;
  v_real int;
begin
  select coalesce(value, 1)::int into v_rate
    from public.star_config where key = 'star_to_class_xp';

  -- 快照：应发（scored 表）/ 补回前实发（attempt）
  select coalesce(jsonb_agg(jsonb_build_object(
           'class', x.c, 'student_name', x.n,
           'should_sum', x.sr, 'before_sum', x.hr)), '[]'::jsonb)
    into v_snap
    from (
  with should as (
    select class, student_name, sum(reward)::int as r from (
      select class, student_name, reward from public.english_match_scored
      union all
      select class, student_name, reward from public.english_dict_scored where reward > 0
    ) t
    group by class, student_name
  ), has as (
    select class, student_name, sum(coalesce(reward, 0))::int as r
      from public.challenge_attempt
     where game_key in ('en_match', 'en_dict')
     group by class, student_name
  )
  select coalesce(s.class, h.class)               as c,
         coalesce(s.student_name, h.student_name) as n,
         coalesce(s.r, 0)                         as sr,
         coalesce(h.r, 0)                         as hr
    from should s
    full join has h
      on h.class = s.class and h.student_name = s.student_name
  ) x;

    -- 2.3 先把英语记录的 reward 归零，再按 scored 表逐档补到最早那条通关记录
    --     （先清后补，保证「每档/每天恰好一条承载发奖额」，重复执行也不会叠加）
    update public.challenge_attempt
     set reward = 0
   where game_key in ('en_match', 'en_dict')
     and coalesce(reward, 0) <> 0;

  -- 单词消消乐：每个 (单元, 级别) 只补一次，补到最早的通关记录
  with pick as (
    select s.class, s.student_name, s.unit, s.level, s.reward,
           (select a.id from public.challenge_attempt a
             where a.class = s.class and a.student_name = s.student_name
               and a.game_key = 'en_match'
               and a.level_key = s.unit || ':' || s.level
               and a.done
             order by a.created_at asc, a.id asc
             limit 1) as aid
      from public.english_match_scored s
     where s.reward > 0
  )
  update public.challenge_attempt a
     set reward = p.reward
    from pick p
   where a.id = p.aid;

  -- 单词默写：每天只补一次，补到当天最早的通关记录
  with pick as (
    select s.class, s.student_name, s.day, s.reward,
           (select a.id from public.challenge_attempt a
             where a.class = s.class and a.student_name = s.student_name
               and a.game_key = 'en_dict'
               and a.done
               and (a.created_at at time zone 'Asia/Shanghai')::date = s.day
             order by a.created_at asc, a.id asc
             limit 1) as aid
      from public.english_dict_scored s
     where s.reward > 0
  )
  update public.challenge_attempt a
     set reward = p.reward
    from pick p
   where a.id = p.aid;

  -- 2.4 同步星光值：只处理「补回后与应发完全一致」的学生
  --     补不上的（历史记录被删）留给自检报警，不擅自加分
  for v_rec in
    select b.class, b.student_name, b.should_sum, b.before_sum,
           coalesce((select sum(coalesce(a.reward, 0))::int
                       from public.challenge_attempt a
                      where a.class = b.class
                        and a.student_name = b.student_name
                        and a.game_key in ('en_match', 'en_dict')), 0) as after_sum
      from (
        select (e ->> 'class')           as class,
               (e ->> 'student_name')    as student_name,
               (e ->> 'should_sum')::int as should_sum,
               (e ->> 'before_sum')::int as before_sum
          from jsonb_array_elements(v_snap) e
      ) b
     order by b.class, b.student_name
  loop
    continue when v_rec.after_sum <> v_rec.should_sum;
    continue when v_rec.after_sum = v_rec.before_sum;

    select coalesce(xp, 0) into v_xp0
      from public.student_info
     where class = v_rec.class and student_name = v_rec.student_name
     for update;
    if not found then
      continue;
    end if;

    v_xp1  := greatest(0, v_xp0 + (v_rec.after_sum - v_rec.before_sum));
    v_real := v_xp1 - v_xp0;

    update public.student_info
       set xp = v_xp1,
           level = public.level_from_xp(v_xp1)
     where class = v_rec.class and student_name = v_rec.student_name;

    if v_real < 0 then
      if coalesce(v_rate, 0) > 0 then
        perform public.class_add_xp(v_rec.class, v_real * v_rate);
      end if;
    end if;
    -- v_real > 0 不做额外处理：149 的 recalc 扣减时已同步减过 total_earned，
    -- 这里由 star_sync_wallet 触发器 +v_real 正好补回，再减一次会少算

    insert into public.challenge_restore_log(
      class, student_name, delta, should_sum, before_sum, after_sum, detail
    ) values (
      v_rec.class, v_rec.student_name, v_real,
      v_rec.should_sum, v_rec.before_sum, v_rec.after_sum,
      jsonb_build_array(jsonb_build_object(
        'reason', '英语挑战奖励被 149 重算清零，按计分表补回',
        'delta', v_real
      ))
    );
  end loop;
end $$;

-- ------------------------------------------------------------
-- 3. 重建「星光挑战」流水（圆周率 + 单词消消乐 + 单词默写）
--    一条实发记录一行，label 与实时触发器完全一致
-- ------------------------------------------------------------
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

-- ------------------------------------------------------------
-- 3.4 教师端档位统计：英语记录按「单元:级别」存，精确匹配永远 0/0
--     改为：圆周率精确匹配；其它游戏按 `...:级别` 后缀匹配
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
                              where a.game_key = l.game_key
                                and (a.level_key = l.level_key
                                     or (l.game_key <> 'pi'
                                         and a.level_key like '%:' || l.level_key))),
               'ok_count',  (select count(*)::int from public.challenge_attempt a
                              where a.game_key = l.game_key and a.done
                                and (a.level_key = l.level_key
                                     or (l.game_key <> 'pi'
                                         and a.level_key like '%:' || l.level_key)))
             ) as x,
             l.sort_order as x_sort, l.level_key as x_key
        from public.challenge_level l
    ) s;

  return jsonb_build_object('ok', true, 'games', v_games, 'levels', v_levels);
end;
$$;

revoke execute on function public.get_challenge_admin_config() from public;
grant  execute on function public.get_challenge_admin_config() to authenticated;

-- ------------------------------------------------------------
-- 3.5 教师端「挑战记录」补游戏名
--     英语三个游戏的 level_name 只写「Unit 1·进阶级」，看不出是消消乐还是默写，
--     这里把 game_key / game_name 一并返回，前端按游戏名分组显示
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
           'id', t.id, 'student_name', t.student_name,
           'game_key', t.game_key, 'game_name', coalesce(g.name, t.game_key),
           'level_name', t.level_name,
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
    ) t
    left join public.challenge_game g on g.key = t.game_key;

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

revoke execute on function public.get_challenge_log(text, int, int) from public;
grant  execute on function public.get_challenge_log(text, int, int) to authenticated;

-- ------------------------------------------------------------
-- 4. 自检（看最后这张表）
--    · 英语应发与记录不符 → 必须是 0（不为 0 说明有通关记录被删，需人工核对）
--    · 圆周率分档异常 → 必须是 0
--    · 记录与流水不符 → 必须是 0
--    · 谭欣龙英语补回 / 记录合计 / 流水合计
-- ------------------------------------------------------------
with en_should as (
  select class, student_name, sum(reward)::int as r from (
    select class, student_name, reward from public.english_match_scored
    union all
    select class, student_name, reward from public.english_dict_scored where reward > 0
  ) t group by 1, 2
), en_has as (
  select class, student_name, sum(coalesce(reward, 0))::int as r
    from public.challenge_attempt
   where game_key in ('en_match', 'en_dict')
   group by 1, 2
), pi_per_level as (
  select class, student_name, game_key, level_key,
         sum(coalesce(reward, 0)) as paid,
         max(coalesce(score, 0))  as best
    from public.challenge_attempt
   where game_key = 'pi'
   group by 1, 2, 3, 4
), per_student as (
  select class, student_name, sum(coalesce(reward, 0)) as rec_sum
    from public.challenge_attempt
   group by 1, 2
), log_sum as (
  select class, student_name, sum(xp) as log_sum
    from public.xp_log where source = 'star_game'
   group by 1, 2
)
select
  (select count(*) from (
     select coalesce(s.class, h.class) as c,
            coalesce(s.student_name, h.student_name) as n,
            coalesce(s.r, 0) as sr, coalesce(h.r, 0) as hr
       from en_should s
       full join en_has h on h.class = s.class and h.student_name = s.student_name
    ) x where x.sr <> x.hr)                                              as "英语应发与记录不符",
  (select count(*) from pi_per_level where paid <> best)                    as "圆周率分档异常",
  (select count(*) from per_student p
     left join log_sum g on g.class = p.class and g.student_name = p.student_name
    where coalesce(p.rec_sum, 0) <> coalesce(g.log_sum, 0))                 as "记录与流水不符",
  (select count(*) from public.challenge_restore_log)                       as "补回日志条数",
  (select coalesce(sum(delta), 0) from public.challenge_restore_log)        as "补回星光合计",
  (select coalesce(sum(reward), 0) from public.challenge_attempt
    where game_key in ('en_match', 'en_dict'))                              as "英语记录实发合计",
  (select coalesce(xp, 0) from public.student_info
    where student_name = '谭欣龙' order by class limit 1)                   as "谭欣龙星光值",
  (select coalesce(sum(xp), 0) from public.xp_log
    where source = 'star_game' and student_name = '谭欣龙')                 as "谭欣龙挑战流水";

-- ------------------------------------------------------------
-- 5. 明细：英语挑战发奖记录（核对用，可单独选中执行）
-- ------------------------------------------------------------
-- select a.class, a.student_name, a.game_key, a.level_name, a.used_ms,
--        a.reward, a.created_at
--   from public.challenge_attempt a
--  where a.game_key in ('en_match', 'en_dict')
--  order by a.created_at desc
--  limit 100;
