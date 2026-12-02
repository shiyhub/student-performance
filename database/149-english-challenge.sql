-- ============================================================
-- 149-english-challenge.sql
-- 星光挑战 · 英语小游戏（消消乐 / 双人PK / 单词默写）
--
-- 口径（2026-12-02 与老师确认）
--   · challenge_game 新增三个游戏键，与圆周率速算并存：
--       en_match  单词消消乐  单选单元 × 基础/进阶/挑战 三档，奖励 2/3/5 星光
--       en_pk     单词双人PK  先选左右两位同学，纯娱乐，不计星光、无冷却
--       en_dict   单词默写    先选学生，按单元词序出题，完成一轮得 2 星光
--   · 消消乐：同一单元同一级别只发一次星光（english_match_scored 登记），
--     通关才发；每次提交（含未通关）进 5 分钟冷却，方便同学轮换设备。
--   · 默写：按单元词表顺序出题，词不重复；一轮打完后随机重排该单元词汇
--     开始新一轮（进度存 english_dict_progress，中途退出可续）。
--     每天首次完成一轮得 2 星光（english_dict_scored 按天去重），冷却 5 分钟。
--     冷却只拦「新一轮开始」，中途退出再进来接着答不受冷却影响。
--   · PK 完全不写库：无记录、无冷却、无星光。
--   · 星光只走 student_info.xp 一个口子（109 触发器同步钱包/班级），
--     流水由 144 号 trg_star_game_xplog 触发器挂在 challenge_attempt 上自动写入。
--
-- 并发防刷：
--   · 计分/出题入口统一 pg_advisory_xact_lock(班级:学生:游戏键)，
--     关掉 143 遗留的「先 select 再 insert」冷却穿透与消消乐重复发奖竞态。
--   · 通关判定以档位配置为准：题量取 min(档位配置, 单元词数)，
--     用时必须落在 [词数×0.7秒, 时限+5秒] 区间。
--
-- 幂等：全部 create ... if not exists / create or replace / on conflict，可重复执行。
-- 执行位置：Supabase Dashboard → SQL Editor → 整段粘贴 → Run
-- ============================================================

-- ------------------------------------------------------------
-- 1. 单元与词汇（服务端出题/校验的唯一词源；改词只动这两张表）
-- ------------------------------------------------------------
create table if not exists public.english_unit (
  unit  text primary key,
  label text not null,
  sort  int not null default 0,
  created_at timestamptz not null default now()
);

create table if not exists public.english_unit_word (
  unit    text not null references public.english_unit(unit) on delete cascade,
  idx     int  not null,
  english text not null,
  chinese text not null,
  primary key (unit, idx)
);

create index if not exists english_unit_word_eng_idx
  on public.english_unit_word (unit, english);

-- ------------------------------------------------------------
-- 2. 消消乐计分登记：每单元每级别只发一次
-- ------------------------------------------------------------
create table if not exists public.english_match_scored (
  class        text not null,
  student_name text not null,
  unit         text not null,
  level        text not null,
  reward       int  not null default 0,
  scored_at    timestamptz not null default now(),
  primary key (class, student_name, unit, level)
);

-- ------------------------------------------------------------
-- 3. 默写进度：round 轮次 / word_order 本轮出题顺序 / pos 已出到第几个
--    第一轮严格按词表 idx 顺序，之后每轮随机重排（「消耗完随机补充」）
-- ------------------------------------------------------------
create table if not exists public.english_dict_progress (
  class        text not null,
  student_name text not null,
  unit         text not null,
  round        int  not null default 1,
  word_order   jsonb not null default '[]'::jsonb,
  pos          int  not null default 0,
  updated_at   timestamptz not null default now(),
  primary key (class, student_name, unit)
);

-- ------------------------------------------------------------
-- 4. 默写每日计分：每天（Asia/Shanghai）首次完成一轮得 2 星光
-- ------------------------------------------------------------
create table if not exists public.english_dict_scored (
  class        text not null,
  student_name text not null,
  day          date not null,
  unit         text not null default '',
  reward       int  not null default 0,
  scored_at    timestamptz not null default now(),
  primary key (class, student_name, day)
);

-- ------------------------------------------------------------
-- 5. 权限：表只给 RPC 用
-- ------------------------------------------------------------
alter table public.english_unit          enable row level security;
alter table public.english_unit_word     enable row level security;
alter table public.english_match_scored  enable row level security;
alter table public.english_dict_progress enable row level security;
alter table public.english_dict_scored   enable row level security;

revoke all on public.english_unit          from anon, authenticated;
revoke all on public.english_unit_word     from anon, authenticated;
revoke all on public.english_match_scored  from anon, authenticated;
revoke all on public.english_dict_progress from anon, authenticated;
revoke all on public.english_dict_scored   from anon, authenticated;

-- ------------------------------------------------------------
-- 6. 游戏清单：三个英语模式（pi 的 sort=10，英语排在后面）
-- ------------------------------------------------------------
insert into public.challenge_game(key, name, icon, intro, enabled, sort_order) values
  ('en_match', '单词消消乐', 'book-open', '选一个单元配对消除，通关得星光', true, 20),
  ('en_pk',    '单词双人PK', 'users',     '两位同学对战答题，纯娱乐不计分', true, 30),
  ('en_dict',  '单词默写',   'pencil',    '看中文拼单词，完成一轮得 2 星光', true, 40)
on conflict (key) do update
  set name = excluded.name, icon = excluded.icon,
      intro = excluded.intro, sort_order = excluded.sort_order;

-- ------------------------------------------------------------
-- 7. 消消乐三档：max_n = 目标配对数（实际取 min(配置, 单元词数)）
--    棋盘 = 词数×2 张卡（英文+中文各一张），不足格用装饰块补齐
-- ------------------------------------------------------------
insert into public.challenge_level(
  game_key, level_key, name, max_n, seconds, reward, cooldown_sec, note, enabled, sort_order
) values
  ('en_match', 'basic',     '基础级', 17,  60, 2, 300, '5×7 棋盘 · 60 秒',  true, 10),
  ('en_match', 'advanced',  '进阶级', 24,  80, 3, 300, '6×8 棋盘 · 80 秒',  true, 20),
  ('en_match', 'challenge', '挑战级', 36, 110, 5, 300, '8×9 棋盘 · 110 秒', true, 30)
on conflict (game_key, level_key) do update
  set name = excluded.name, max_n = excluded.max_n, seconds = excluded.seconds,
      reward = excluded.reward, cooldown_sec = excluded.cooldown_sec,
      note = excluded.note, sort_order = excluded.sort_order;

-- ------------------------------------------------------------
-- 8. 消消乐提交：通关且该单元该级别首过才发奖
-- ------------------------------------------------------------
create or replace function public.submit_english_match(
  p_class   text,
  p_student text,
  p_unit    text,
  p_level   text,
  p_done    boolean,
  p_used_ms int,
  p_correct int,
  p_wrong   int,
  p_total   int default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_stu    text := btrim(coalesce(p_student, ''));
  v_unit   text := btrim(coalesce(p_unit, ''));
  v_levelk text := btrim(coalesce(p_level, ''));
  v_lv     public.challenge_level%rowtype;
  v_ulabel text;
  v_words  int;
  v_until  timestamptz;
  v_remain int := 0;
  v_cd     int := 300;
  v_total  int;
  v_correct int;
  v_wrong  int;
  v_used   int;
  v_done   boolean := false;
  v_first  boolean := false;
  v_reward int := 0;
  v_xp     int;
  v_bal    int := 0;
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
   where game_key = 'en_match' and level_key = v_levelk;
  if v_lv.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_level');
  end if;
  if not v_lv.enabled then
    return jsonb_build_object('ok', false, 'reason', 'level_disabled');
  end if;

  select u.label, count(w.idx)::int into v_ulabel, v_words
    from public.english_unit u
    left join public.english_unit_word w on w.unit = u.unit
   where u.unit = v_unit
   group by u.label;
  if v_ulabel is null then
    return jsonb_build_object('ok', false, 'reason', 'no_unit');
  end if;

  -- 同一学生同一游戏串行化：关掉冷却穿透与「首过」竞态
  perform pg_advisory_xact_lock(hashtext(v_class || ':' || v_stu || ':en_match'));

  select c.until_at into v_until
    from public.challenge_cooldown c
   where c.class = v_class and c.student_name = v_stu and c.game_key = 'en_match';
  if v_until is not null and v_until > now() then
    v_remain := ceil(extract(epoch from (v_until - now())))::int;
    return jsonb_build_object('ok', false, 'reason', 'cooldown',
                              'remain_sec', v_remain, 'until_at', v_until);
  end if;

  v_total   := least(v_lv.max_n, greatest(1, v_words));
  v_used    := greatest(0, coalesce(p_used_ms, 0));
  v_correct := least(v_total, greatest(0, coalesce(p_correct, 0)));
  v_wrong   := greatest(0, coalesce(p_wrong, 0));

  v_done := coalesce(p_done, false)
            and v_correct >= v_total
            and v_used >= greatest(2000, v_total * 700)
            and v_used <= v_lv.seconds * 1000 + 5000;

  if v_done then
    select not exists (
      select 1 from public.english_match_scored
       where class = v_class and student_name = v_stu
         and unit = v_unit and level = v_levelk
    ) into v_first;
    if v_first then v_reward := v_lv.reward; end if;
  end if;

  insert into public.challenge_attempt(
    class, student_name, game_key, level_key, level_name,
    total, correct, wrong, done, used_ms, reward
  ) values (
    v_class, v_stu, 'en_match', v_unit || ':' || v_levelk,
    v_ulabel || '·' || v_lv.name,
    v_total, v_correct, v_wrong, v_done, v_used, v_reward
  );

  if v_reward > 0 then
    insert into public.english_match_scored(class, student_name, unit, level, reward)
    values (v_class, v_stu, v_unit, v_levelk, v_reward)
    on conflict (class, student_name, unit, level) do nothing;
  end if;

  -- 每次提交都进冷却（通关/失败都算，方便同学轮换）
  insert into public.challenge_cooldown(class, student_name, game_key, level_key, until_at)
  values (v_class, v_stu, 'en_match', v_levelk, now() + make_interval(secs => v_lv.cooldown_sec))
  on conflict (class, student_name, game_key) do update
    set level_key  = excluded.level_key,
        until_at   = excluded.until_at,
        updated_at = now();

  if v_reward > 0 then
    update public.student_info
       set xp    = greatest(0, coalesce(xp, 0) + v_reward),
           level = public.level_from_xp(greatest(0, coalesce(xp, 0) + v_reward))
     where class = v_class and student_name = v_stu
    returning xp into v_xp;

    update public.star_ledger
       set reason = '星光挑战·单词消消乐·' || v_ulabel || '·' || v_lv.name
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

  return jsonb_build_object(
    'ok', true,
    'done', v_done,
    'reward', v_reward,
    'first_scored', v_first,
    'xp', coalesce(v_xp, 0),
    'balance', coalesce(v_bal, 0),
    'total', v_total,
    'correct', v_correct,
    'wrong', v_wrong,
    'used_ms', v_used,
    'unit', v_unit,
    'level_key', v_levelk,
    'level_name', v_ulabel || '·' || v_lv.name,
    'remain_sec', v_lv.cooldown_sec
  );
end;
$$;

-- ------------------------------------------------------------
-- 9. 默写结算（私有，供 fetch 兜底 / finish 调用）
--    pos 打满一轮 → 按天发 2 星光 → 重排词序开新一轮 → 进冷却
-- ------------------------------------------------------------
create or replace function public.english_dict_settle(
  p_class   text,
  p_student text,
  p_unit    text,
  p_correct int default null,
  p_used_ms int default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_prog   public.english_dict_progress%rowtype;
  v_total  int;
  v_day    date := (now() at time zone 'Asia/Shanghai')::date;
  v_scored boolean := false;
  v_reward int := 0;
  v_ulabel text;
  v_cd     int := 300;
begin
  select * into v_prog
    from public.english_dict_progress
   where class = p_class and student_name = p_student and unit = p_unit
   for update;
  if v_prog.class is null then
    return jsonb_build_object('round_done', false);
  end if;

  select count(*)::int into v_total
    from public.english_unit_word where unit = p_unit;
  if v_prog.pos < v_total then
    return jsonb_build_object('round_done', false);   -- 一轮还没打完
  end if;

  select label into v_ulabel from public.english_unit where unit = p_unit;

  select exists (
    select 1 from public.english_dict_scored
     where class = p_class and student_name = p_student and day = v_day
  ) into v_scored;
  if not v_scored then v_reward := 2; end if;

  insert into public.english_dict_scored(class, student_name, day, unit, reward)
  values (p_class, p_student, v_day, p_unit, v_reward)
  on conflict (class, student_name, day) do nothing;

  insert into public.challenge_attempt(
    class, student_name, game_key, level_key, level_name,
    total, correct, wrong, done, used_ms, reward
  ) values (
    p_class, p_student, 'en_dict', p_unit,
    coalesce(v_ulabel, p_unit),
    v_total, greatest(0, coalesce(p_correct, 0)), 0, true,
    greatest(0, coalesce(p_used_ms, 0)), v_reward
  );

  -- 「消耗完随机补充」：本轮打完，随机重排该单元词汇进入下一轮
  update public.english_dict_progress
     set round      = round + 1,
         word_order = (select coalesce(jsonb_agg(w.english order by random()), '[]'::jsonb)
                         from public.english_unit_word w where w.unit = p_unit),
         pos        = 0,
         updated_at = now()
   where class = p_class and student_name = p_student and unit = p_unit;

  -- 完成一轮进冷却 5 分钟（只拦下一轮的开始，续答不受影响）
  insert into public.challenge_cooldown(class, student_name, game_key, level_key, until_at)
  values (p_class, p_student, 'en_dict', p_unit, now() + make_interval(secs => v_cd))
  on conflict (class, student_name, game_key) do update
    set level_key  = excluded.level_key,
        until_at   = excluded.until_at,
        updated_at = now();

  if v_reward > 0 then
    update public.student_info
       set xp    = greatest(0, coalesce(xp, 0) + v_reward),
           level = public.level_from_xp(greatest(0, coalesce(xp, 0) + v_reward))
     where class = p_class and student_name = p_student;

    update public.star_ledger
       set reason = '星光挑战·单词默写·' || coalesce(v_ulabel, p_unit)
     where id = (
       select l.id from public.star_ledger l
        where l.class = p_class and l.student_name = p_student
          and l.source = 'earn' and l.amount = v_reward
          and l.created_at >= now() - interval '30 seconds'
        order by l.created_at desc
        limit 1
     );
  end if;

  return jsonb_build_object('round_done', true, 'reward', v_reward,
                            'scored_before', v_scored, 'day', v_day);
end;
$$;

-- ------------------------------------------------------------
-- 10. 默写取词：取当前位置的词并把 pos 前进一格（服务端管顺序，防跳题）
--     返回 word 给前端渲染字母块；判题在前端（字母块本身就是答案字母）
-- ------------------------------------------------------------
create or replace function public.english_dict_fetch(
  p_class   text,
  p_student text,
  p_unit    text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_stu    text := btrim(coalesce(p_student, ''));
  v_unit   text := btrim(coalesce(p_unit, ''));
  v_prog   public.english_dict_progress%rowtype;
  v_total  int;
  v_until  timestamptz;
  v_remain int := 0;
  v_eng    text;
  v_chn    text;
  v_settle jsonb;
  v_scored boolean := false;
  v_day    date := (now() at time zone 'Asia/Shanghai')::date;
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
  if not exists (select 1 from public.english_unit where unit = v_unit) then
    return jsonb_build_object('ok', false, 'reason', 'no_unit');
  end if;

  perform pg_advisory_xact_lock(hashtext(v_class || ':' || v_stu || ':en_dict'));

  select count(*)::int into v_total
    from public.english_unit_word where unit = v_unit;
  if v_total = 0 then
    return jsonb_build_object('ok', false, 'reason', 'no_unit');
  end if;

  -- 首次玩：按词表 idx 顺序初始化本轮词序
  insert into public.english_dict_progress(class, student_name, unit, round, word_order, pos)
  values (v_class, v_stu, v_unit, 1,
          (select jsonb_agg(w.english order by w.idx)
             from public.english_unit_word w where w.unit = v_unit),
          0)
  on conflict (class, student_name, unit) do nothing;

  select * into v_prog
    from public.english_dict_progress
   where class = v_class and student_name = v_stu and unit = v_unit
   for update;

  -- 冷却只拦「新一轮开始」；中途退出再进来接着答（pos>0）不受影响
  if v_prog.pos = 0 then
    select c.until_at into v_until
      from public.challenge_cooldown c
     where c.class = v_class and c.student_name = v_stu and c.game_key = 'en_dict';
    if v_until is not null and v_until > now() then
      v_remain := ceil(extract(epoch from (v_until - now())))::int;
      return jsonb_build_object('ok', false, 'reason', 'cooldown',
                                'remain_sec', v_remain, 'until_at', v_until);
    end if;
  end if;

  -- 兜底：上一轮打满了但没结算成功（断网等），这里顺手结算再开新一轮
  if v_prog.pos >= v_total then
    v_settle := public.english_dict_settle(v_class, v_stu, v_unit);
    select * into v_prog
      from public.english_dict_progress
     where class = v_class and student_name = v_stu and unit = v_unit
     for update;
  end if;

  select exists (
    select 1 from public.english_dict_scored
     where class = v_class and student_name = v_stu and day = v_day
  ) into v_scored;

  if v_prog.pos >= v_total then
    return jsonb_build_object('ok', false, 'reason', 'no_words');
  end if;

  v_eng := v_prog.word_order ->> v_prog.pos;
  if v_eng is null then
    -- 词序数据异常（如词表后来改过）：重建词序重来
    update public.english_dict_progress
       set word_order = (select jsonb_agg(w.english order by w.idx)
                           from public.english_unit_word w where w.unit = v_unit),
           pos = 0, updated_at = now()
     where class = v_class and student_name = v_stu and unit = v_unit;
    v_eng := (select w.english from public.english_unit_word w
               where w.unit = v_unit order by w.idx limit 1);
    v_prog.pos := 0;
  end if;

  select w.chinese into v_chn
    from public.english_unit_word w
   where w.unit = v_unit and w.english = v_eng
   limit 1;

  update public.english_dict_progress
     set pos = pos + 1, updated_at = now()
   where class = v_class and student_name = v_stu and unit = v_unit;

  return jsonb_build_object(
    'ok', true,
    'round', v_prog.round,
    'idx', v_prog.pos + 1,
    'total', v_total,
    'word', jsonb_build_object('english', v_eng, 'chinese', coalesce(v_chn, '')),
    'scored_today', v_scored,
    'round_done', (v_settle ->> 'round_done')::boolean,
    'settle_reward', coalesce((v_settle ->> 'reward')::int, 0)
  );
end;
$$;

-- ------------------------------------------------------------
-- 11. 默写收尾：打完最后一个词后由前端调用，结算 + 开新一轮
-- ------------------------------------------------------------
create or replace function public.english_dict_finish(
  p_class   text,
  p_student text,
  p_unit    text,
  p_correct int default null,
  p_used_ms int default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class  text := btrim(coalesce(p_class, ''));
  v_stu    text := btrim(coalesce(p_student, ''));
  v_unit   text := btrim(coalesce(p_unit, ''));
  v_prog   public.english_dict_progress%rowtype;
  v_total  int;
  v_settle jsonb;
  v_bal    int := 0;
  v_xp     int;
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

  perform pg_advisory_xact_lock(hashtext(v_class || ':' || v_stu || ':en_dict'));

  select * into v_prog
    from public.english_dict_progress
   where class = v_class and student_name = v_stu and unit = v_unit
   for update;
  if v_prog.class is null then
    return jsonb_build_object('ok', false, 'reason', 'no_progress');
  end if;

  select count(*)::int into v_total
    from public.english_unit_word where unit = v_unit;

  if v_prog.pos < v_total then
    return jsonb_build_object('ok', true, 'round_done', false,
                              'pos', v_prog.pos, 'total', v_total);
  end if;

  v_settle := public.english_dict_settle(v_class, v_stu, v_unit, p_correct, p_used_ms);

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = v_class and student_name = v_stu;
  select coalesce(balance, 0) into v_bal
    from public.student_wallet
   where class = v_class and student_name = v_stu;

  return jsonb_build_object(
    'ok', true,
    'round_done', true,
    'reward', coalesce(v_settle ->> 'reward', '0')::int,
    'scored_before', coalesce((v_settle ->> 'scored_before')::boolean, false),
    'balance', v_bal,
    'xp', v_xp
  );
end;
$$;

-- ------------------------------------------------------------
-- 12. 首页读数扩展：英语游戏附加数据（单元清单 / 已计分 / 默写进度）
--     pi 游戏行为与 143 完全一致（extra 返回 null）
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
  v_extra  jsonb;
  v_best   int;
  v_runs   int := 0;
  v_units  jsonb;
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

  -- 英语游戏附加数据：单元清单（三个模式共用）
  if v_game like 'en_%' then
    select coalesce(jsonb_agg(jsonb_build_object(
             'key', u.unit, 'label', u.label, 'cnt', coalesce(w.cnt, 0)
           ) order by u.sort, u.unit), '[]'::jsonb)
      into v_units
      from public.english_unit u
      left join (
        select unit, count(*)::int as cnt
          from public.english_unit_word group by unit
      ) w on w.unit = u.unit;

    if v_game = 'en_match' then
      v_extra := jsonb_build_object(
        'units', v_units,
        'claimed', (select coalesce(jsonb_object_agg(s.unit, s.levels), '{}'::jsonb)
                      from (
                        select unit, jsonb_object_agg(level, true) as levels
                          from public.english_match_scored
                         where class = v_class and student_name = v_stu
                         group by unit
                      ) s)
      );
    elsif v_game = 'en_dict' then
      v_extra := jsonb_build_object(
        'units', v_units,
        'dict', (select coalesce(jsonb_object_agg(g.unit, jsonb_build_object(
                    'round', g.round, 'pos', g.pos,
                    'total', coalesce(w.cnt, 0)
                 )), '{}'::jsonb)
                   from public.english_dict_progress g
                   left join (
                     select unit, count(*)::int as cnt
                       from public.english_unit_word group by unit
                   ) w on w.unit = g.unit
                  where g.class = v_class and g.student_name = v_stu),
        'scored_today', exists (
          select 1 from public.english_dict_scored
           where class = v_class and student_name = v_stu
             and day = (now() at time zone 'Asia/Shanghai')::date
        )
      );
    elsif v_game = 'en_pk' then
      v_extra := jsonb_build_object('units', v_units);
    end if;
  end if;

  return jsonb_build_object(
    'ok', true,
    'game', v_game,
    'games', v_games,
    'levels', v_levels,
    'recent', v_recent,
    'mine', v_my_game,
    'extra', v_extra,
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

insert into public.english_unit(unit, label, sort) values
  ('u1', 'Unit 1 学习经历', 1),
  ('u2', 'Unit 2 学习习惯', 2),
  ('u3', 'Unit 3 比赛经历', 3),
  ('u4', 'Unit 4 人物故事', 4),
  ('u5', 'Unit 5 童话与成长', 5),
  ('u6', 'Unit 6 榜样人物', 6),
  ('u7', 'Unit 7 环保行动', 7),
  ('u8', 'Unit 8 水资源保护', 8),
  ('u9', 'Unit 9 绿色生活', 9)
on conflict (unit) do update set label = excluded.label, sort = excluded.sort;

insert into public.english_unit_word(unit, idx, english, chinese) values
  ('u1', 1, 'then', '（指过去）当时，那时'),
  ('u1', 2, 'learned', '（learn 的过去式）学；学习'),
  ('u1', 3, 'learn from', '向（某人）学习'),
  ('u1', 4, 'were', '（be 的复数和第二人称单数的过去式）是'),
  ('u1', 5, 'did', '（do 的过去式）做，办（某事）；（用于实义动词前构成否定句和疑问句）'),
  ('u1', 6, 'listened', '（listen 的过去式）（注意地）听；倾听'),
  ('u1', 7, 'watched', '（watch 的过去式）看；观看'),
  ('u1', 8, 'helped', '（help 的过去式）有帮助；有用'),
  ('u1', 9, 'easy', '容易的；轻易的；不费力的'),
  ('u1', 10, 'talked', '（talk 的过去式）（用某种语言）讲，说'),
  ('u1', 11, 'play', '戏剧；剧本'),
  ('u1', 12, 'riddle', '谜；谜语'),
  ('u1', 13, 'took', '（take 的过去式）携带；拿走'),
  ('u1', 14, 'take part in', '参与某事'),
  ('u1', 15, 'contest', '比赛；竞赛'),
  ('u1', 16, 'dub', '配音'),
  ('u1', 17, 'follow', '跟着'),
  ('u1', 18, 'video', '视频'),
  ('u1', 19, 'practised', '（practise 的过去式）练习；实践'),
  ('u1', 20, 'again and again', '再三；反复'),
  ('u1', 21, 'best', '最好的；最出色的；最优秀的'),
  ('u1', 22, 'quite', '颇；相当；某种程度上'),
  ('u1', 23, 'experience', '经验；经历'),
  ('u1', 24, 'English corner', '英语角'),
  ('u1', 25, 'improve', '改进；改善'),
  ('u1', 26, 'hard', '艰难的；努力地'),
  ('u2', 1, 'kid', '小孩；年轻人'),
  ('u2', 2, 'study', '学习；研究'),
  ('u2', 3, 'habit', '习惯'),
  ('u2', 4, 'really', '事实上，真正地，真实地'),
  ('u2', 5, 'start', '开始，着手，动手（做或使用）'),
  ('u2', 6, 'asked', '（ask 的过去式）问；询问'),
  ('u2', 7, 'answered', '（answer 的过去式）回答'),
  ('u2', 8, 'actively', '认真地；积极地'),
  ('u2', 9, 'later', '后来；以后'),
  ('u2', 10, 'read', '（read 的过去式）读；阅读'),
  ('u2', 11, 'wrote', '（write 的过去式）书写；写字'),
  ('u2', 12, 'studied', '（study 的过去式）学习；攻读'),
  ('u2', 13, 'study in groups', '分组学习'),
  ('u2', 14, 'keep it up', '不松劲；继续下去'),
  ('u2', 15, 'looked', '（look 的过去式）寻找；寻求'),
  ('u2', 16, 'look up', '（在词典、参考书中或通过电脑）查阅，查检'),
  ('u2', 17, 'carefully', '仔细地；小心地；谨慎地'),
  ('u2', 18, 'made', '（make 的过去式）制造；做；制订；使发生'),
  ('u2', 19, 'make plans', '制订计划'),
  ('u2', 20, 'take notes', '记笔记'),
  ('u2', 21, 'reviewed', '（review 的过去式）复习'),
  ('u2', 22, 'taught', '（teach 的过去式）教'),
  ('u2', 23, 'thought', '（think 的过去式）认为；以为'),
  ('u2', 24, 'key', '要诀；关键'),
  ('u2', 25, 'make use of', '使用；利用'),
  ('u2', 26, 'during', '在……期间'),
  ('u2', 27, 'find out', '查明，弄清（情况）'),
  ('u2', 28, 'answer', '答案'),
  ('u2', 29, 'anything', '任何事物；任何事情'),
  ('u2', 30, 'saw', '（see 的过去式）看见；看到'),
  ('u2', 31, 'insect', '昆虫'),
  ('u2', 32, 'scientist', '科学家'),
  ('u2', 33, 'example', '典型；例子'),
  ('u2', 34, 'problem', '问题；困难'),
  ('u2', 35, 'solved', '（solve 的过去式）解开，解决'),
  ('u2', 36, 'number', '数字'),
  ('u2', 37, 'puzzle', '谜；智力游戏'),
  ('u2', 38, 'yesterday', '昨天'),
  ('u2', 39, 'the day before yesterday', '前天'),
  ('u2', 40, 'worked', '（work 的过去式）工作'),
  ('u2', 41, 'had', '（have 的过去式）有；进行'),
  ('u3', 1, 'competition', '比赛；竞赛'),
  ('u3', 2, 'won', '（win 的过去式）赢得；获得'),
  ('u3', 3, 'win a prize', '获奖'),
  ('u3', 4, 'Congratulations!', '祝贺你！'),
  ('u3', 5, 'felt', '（feel 的过去式）觉得；感到'),
  ('u3', 6, 'ask for', '寻求'),
  ('u3', 7, 'gave', '（give 的过去式）（为某人）提供'),
  ('u3', 8, 'relaxed', '放松的；轻松的'),
  ('u3', 9, 'told', '（tell 的过去式）讲述；说；表达'),
  ('u3', 10, 'Never give up!', '永不言弃！'),
  ('u3', 11, 'kept', '（keep 的过去式）保持；继续，重复（做某事）'),
  ('u3', 12, 'violin', '小提琴'),
  ('u3', 13, 'performance', '演出'),
  ('u3', 14, 'MVP', '（=most valuable player）最优秀选手；最有价值球员'),
  ('u3', 15, 'ago', '（与动词的一般过去时连用）以前'),
  ('u3', 16, 'him', '（he 的宾格形式）他'),
  ('u3', 17, 'catch', '接（球等）；抓，捉'),
  ('u3', 18, 'pass', '传（球等）'),
  ('u3', 19, 'day and night', '日日夜夜；夜以继日'),
  ('u3', 20, 'against', '对抗'),
  ('u3', 21, 'shark', '鲨鱼'),
  ('u3', 22, 'fell', '（fall 的过去式）跌倒；落下；进入（某状态）'),
  ('u3', 23, 'fall onto the ground', '摔倒在地上'),
  ('u3', 24, 'hurt', '（hurt 的过去式）感到疼痛'),
  ('u3', 25, 'teammate', '同队队员；队友'),
  ('u3', 26, 'shouted', '（shout 的过去式）喊叫'),
  ('u3', 27, 'cheer up', '（使）变得更高兴，振奋起来'),
  ('u3', 28, 'stood', '（stand 的过去式）站'),
  ('u3', 29, 'stand up', '站起来'),
  ('u3', 30, 'in the end', '最终；最后'),
  ('u3', 31, 'showed', '（show 的过去式）证明；表明；表现；体现'),
  ('u3', 32, 'lead to', '通向；引起'),
  ('u3', 33, 'dish', '菜肴'),
  ('u3', 34, 'cooking show', '烹饪节目'),
  ('u3', 35, 'practice', '练习'),
  ('u3', 36, 'musical notes', '音符'),
  ('u3', 37, 'at first', '最初'),
  ('u3', 38, 'lots of', '许多的'),
  ('u3', 39, 'started', '（start 的过去式）开始，着手，动手（做某事）'),
  ('u3', 40, 'start with', '从……开始'),
  ('u3', 41, 'solution', '解决办法'),
  ('u3', 42, 'soccer', '（英式）足球'),
  ('u4', 1, 'writer', '作家；作者'),
  ('u4', 2, 'American', '美国的'),
  ('u4', 3, 'be born', '出生'),
  ('u4', 4, 'young', '年轻的；岁数不大的'),
  ('u4', 5, 'age', '年龄'),
  ('u4', 6, 'fall ill', '生病，患病'),
  ('u4', 7, 'hear', '听见；听到'),
  ('u4', 8, 'become', '成为'),
  ('u4', 9, 'as brave as', '像（同）……一样勇敢'),
  ('u4', 10, 'can''t wait', '迫不及待'),
  ('u4', 11, 'adventure', '冒险；冒险经历；奇遇'),
  ('u4', 12, 'by', '（图书、音乐、绘画等）由……创作'),
  ('u4', 13, 'title', '（书、诗歌、图画、乐曲等的）名称，标题，题目'),
  ('u4', 14, 'author', '著者；作者；作家'),
  ('u4', 15, 'character', '（书籍、戏剧或电影中的）人物，角色'),
  ('u4', 16, 'summary', '总结；概要'),
  ('u4', 17, 'imagine', '想象'),
  ('u4', 18, 'would', '（will 的过去式）将，将会'),
  ('u4', 19, 'could', '（can 的过去式）能，会，可以'),
  ('u4', 20, 'loved ones', '所爱的人'),
  ('u4', 21, 'explore', '探索'),
  ('u4', 22, 'main', '主要的'),
  ('u4', 23, 'monster', '怪兽'),
  ('u4', 24, 'Snow White', '白雪公主'),
  ('u4', 25, 'fairy tale', '童话（故事）'),
  ('u4', 26, 'Cinderella', '灰姑娘'),
  ('u4', 27, 'dream', '梦想'),
  ('u4', 28, 'hole', '洞穴'),
  ('u5', 1, 'man', '成年男子；男人'),
  ('u5', 2, 'so', '如此，这样'),
  ('u5', 3, 'lived', '（live 的过去式）（以某种方式）生活，过日子'),
  ('u5', 4, 'live a hard life', '过着艰难的生活'),
  ('u5', 5, 'time', '时期；时代；年代'),
  ('u5', 6, 'inspire', '激励；鼓舞'),
  ('u5', 7, 'poor', '贫穷的；不幸的；可怜的'),
  ('u5', 8, 'care', '关心；担忧'),
  ('u5', 9, 'medicine', '医学'),
  ('u5', 10, 'help the sick', '帮助病人'),
  ('u5', 11, 'came', '（come 的过去式）来'),
  ('u5', 12, 'come back', '返回'),
  ('u5', 13, 'believed', '（believe 的过去式）相信'),
  ('u5', 14, 'narrator', '叙述者'),
  ('u5', 15, 'scene', '地点，现场'),
  ('u5', 16, 'yard', '院子'),
  ('u5', 17, 'met', '（meet 的过去式）相遇；遇见'),
  ('u5', 18, 'became', '（become 的过去式）成为'),
  ('u5', 19, 'sparrow', '麻雀'),
  ('u5', 20, 'snowfall', '下雪'),
  ('u5', 21, 'watermelon', '西瓜'),
  ('u5', 22, 'field', '田；地；牧场'),
  ('u5', 23, 'guard', '守卫；保卫'),
  ('u5', 24, 'laugh', '笑；发笑'),
  ('u5', 25, 'shore', '（海洋、湖泊等大水域的）岸，滨'),
  ('u5', 26, 'tide', '潮；潮汐'),
  ('u5', 27, 'frog', '蛙；青蛙'),
  ('u5', 28, 'dreamily', '出神地；梦幻般地'),
  ('u5', 29, 'sadly', '悲伤地；伤心地'),
  ('u5', 30, 'look away', '（扭头）看别处'),
  ('u5', 31, 'hard-working', '辛苦工作的'),
  ('u5', 32, 'cared', '（care 的过去式）关心；担忧'),
  ('u5', 33, 'care about', '关心；担忧'),
  ('u6', 1, 'went', '（go 的过去式）去；走'),
  ('u6', 2, 'memorial hall', '纪念馆'),
  ('u6', 3, 'think of', '对……有特定看法（或想法）'),
  ('u6', 4, 'kind-hearted', '仁慈的；善良的；宽容的'),
  ('u6', 5, 'seat', '座位，坐处'),
  ('u6', 6, 'older people', '老人；上了年纪的人'),
  ('u6', 7, 'loved', '（love 的过去式）喜欢；热爱'),
  ('u6', 8, 'chairman', '主席'),
  ('u6', 9, 'called', '（call 的过去式）（公开）要求'),
  ('u6', 10, 'call on', '呼吁，号召'),
  ('u6', 11, 'truly', '真诚地，诚恳地，衷心地'),
  ('u6', 12, 'role model', '楷模；行为榜样'),
  ('u6', 13, 'cleaned', '（clean 的过去式）除去……的灰尘；使……干净；打扫'),
  ('u6', 14, 'truck', '卡车'),
  ('u6', 15, 'lost', '（lose 的过去式）丧失，失去'),
  ('u6', 16, 'luckily', '幸运地'),
  ('u6', 17, 'deed', '行为；行动'),
  ('u6', 18, 'volunteer', '自愿做；义务做'),
  ('u6', 19, 'die', '死，死亡'),
  ('u6', 20, 'accident', '（交通）事故'),
  ('u6', 21, 'spirit', '精神；心灵'),
  ('u6', 22, 'gold', '金子'),
  ('u6', 23, 'career', '职业；事业'),
  ('u6', 24, 'saved', '（save 的过去式）救；救助；挽救'),
  ('u6', 25, 'founded', '（found 的过去式）创建，创办'),
  ('u6', 26, 'high school', '中学；高中'),
  ('u6', 27, 'physics', '物理'),
  ('u7', 1, 'fresh', '新鲜的'),
  ('u7', 2, 'air', '空气'),
  ('u7', 3, 'health', '人的身体（或精神）状况；健康'),
  ('u7', 4, 'agree', '同意；赞成'),
  ('u7', 5, 'true', '真实的'),
  ('u7', 6, 'smoke', '烟雾'),
  ('u7', 7, 'factory', '工厂；制造厂'),
  ('u7', 8, 'save energy', '节省能源'),
  ('u7', 9, 'reduce air pollution', '减少空气污染'),
  ('u7', 10, 'green', '环保的；环境保护的'),
  ('u7', 11, 'cycle', '骑自行车'),
  ('u7', 12, 'what''s more', '而且；更重要的是'),
  ('u7', 13, 'turn off', '关闭；关掉'),
  ('u7', 14, 'in use', '使用'),
  ('u7', 15, 'turn on', '打开'),
  ('u7', 16, 'at a time', '一次；每次'),
  ('u7', 17, 'take action', '采取行动'),
  ('u7', 18, 'journey', '（尤指长途）旅行，旅程'),
  ('u7', 19, 'mobile phone', '移动电话；手机'),
  ('u7', 20, 'heating', '供暖；供暖系统'),
  ('u7', 21, 'by', '通过，凭借（做某事）'),
  ('u7', 22, 'solar', '太阳的'),
  ('u7', 23, 'power', '能，能量；功率'),
  ('u7', 24, 'business', '商业机构；企业；公司；商店；工厂'),
  ('u7', 25, 'eco-friendly', '对环境无害的；环保的'),
  ('u7', 26, 'transport', '运输工具；交通车辆'),
  ('u7', 27, 'waste', '浪费；滥用；垃圾'),
  ('u7', 28, 'make a difference', '有影响；起（重要）作用'),
  ('u7', 29, 'proposal', '提议；建议'),
  ('u7', 30, 'cut down', '砍倒'),
  ('u7', 31, 'burn', '燃烧'),
  ('u7', 32, 'trash', '垃圾'),
  ('u7', 33, 'electric', '电的；用电的；电动的；发电的'),
  ('u7', 34, 'quick', '快的；迅速的'),
  ('u7', 35, 'badly', '不好地'),
  ('u7', 36, 'happily', '快乐地；高兴地'),
  ('u8', 1, 'a few', '有些，几个'),
  ('u8', 2, 'threw', '（throw 的过去式）投；掷；抛；扔'),
  ('u8', 3, 'reuse paper bags', '重复利用纸袋'),
  ('u8', 4, 'as well', '也'),
  ('u8', 5, 'reduce dirty water', '减少污水'),
  ('u8', 6, 'pieces of', '几件，几块'),
  ('u8', 7, 'than', '比'),
  ('u8', 8, 'salt water', '海水；咸水'),
  ('u8', 9, 'fresh water', '淡水'),
  ('u8', 10, 'about', '大约；左右'),
  ('u8', 11, 'around', '围绕；环绕'),
  ('u8', 12, 'while', '然而；在……期间'),
  ('u8', 13, 'only', '仅仅，只有'),
  ('u8', 14, 'frozen', '冷冻的；冷藏的'),
  ('u8', 15, 'glacier', '冰川'),
  ('u8', 16, 'ice cap', '（尤指北极和南极的）冰冠'),
  ('u8', 17, 'deep', '深的'),
  ('u8', 18, 'underground', '地下的；地面以下的'),
  ('u8', 19, 'stream', '小河；溪'),
  ('u8', 20, 'make up', '形成；构成'),
  ('u8', 21, 'take a shower', '洗淋浴'),
  ('u8', 22, 'leftover', '剩余的；用剩的'),
  ('u8', 23, 'bucket', '（有提梁的）桶'),
  ('u8', 24, 'grandma', '奶奶；外婆'),
  ('u8', 25, 'rainwater', '雨水'),
  ('u8', 26, 'tap', '水龙头'),
  ('u8', 27, 'brush', '（用刷子）刷'),
  ('u9', 1, 'cool down', '变凉；冷却下来'),
  ('u9', 2, 'produce', '生产；产生'),
  ('u9', 3, 'prevent', '阻止；阻碍；阻挠'),
  ('u9', 4, 'disaster', '灾难；灾害'),
  ('u9', 5, 'cause', '导致'),
  ('u9', 6, 'global warming', '全球（气候）变暖'),
  ('u9', 7, 'take away', '扔；带走'),
  ('u9', 8, 'sunlight', '阳光'),
  ('u9', 9, 'wood', '木头'),
  ('u9', 10, 'Kenya', '肯尼亚'),
  ('u9', 11, 'garden', '做园艺工作；种植花木'),
  ('u9', 12, 'soil', '泥土；土壤'),
  ('u9', 13, 'used', '（use 的过去式）使用；利用'),
  ('u9', 14, 'grassland', '草原；草地；草场'),
  ('u9', 15, 'coffee', '咖啡'),
  ('u9', 16, 'drinking water', '饮用水'),
  ('u9', 17, 'poorer', '（poor 的比较级）更贫穷的；更不幸的；更可怜的'),
  ('u9', 18, 'wanted', '（want 的过去式）想要'),
  ('u9', 19, 'belt', '腰带；皮带；带状区域'),
  ('u9', 20, 'stronger', '（strong 的比较级）更加坚固的；更加结实的'),
  ('u9', 21, 'stored', '（store 的过去式）贮存'),
  ('u9', 22, 'provided', '（provide 的过去式）提供；供给'),
  ('u9', 23, 'firewood', '木柴'),
  ('u9', 24, 'success', '成功'),
  ('u9', 25, 'called', '（call 的过去分词）叫；称呼'),
  ('u9', 26, 'drank', '（drink 的过去式）喝；饮'),
  ('u9', 27, 'make money', '赚钱；获利'),
  ('u9', 28, 'flood', '洪水；洪灾'),
  ('u9', 29, 'drought', '旱灾'),
  ('u9', 30, 'sandstorm', '沙暴；沙尘暴'),
  ('u9', 31, 'landslide', '塌方'),
  ('u9', 32, 'earthquake', '地震')
on conflict (unit, idx) do update set english = excluded.english, chinese = excluded.chinese;

-- ------------------------------------------------------------
-- 13. 授权
-- ------------------------------------------------------------
revoke execute on function public.submit_english_match(text, text, text, text, boolean, int, int, int, int) from public;
revoke execute on function public.english_dict_fetch(text, text, text) from public;
revoke execute on function public.english_dict_finish(text, text, text, int, int) from public;
revoke execute on function public.english_dict_settle(text, text, text, int, int) from public, anon, authenticated;

grant execute on function public.submit_english_match(text, text, text, text, boolean, int, int, int, int) to anon, authenticated;
grant execute on function public.english_dict_fetch(text, text, text) to anon, authenticated;
grant execute on function public.english_dict_finish(text, text, text, int, int) to anon, authenticated;

-- ------------------------------------------------------------
-- 14. 自检
-- ------------------------------------------------------------
select '英语单元' as 项目, count(*)::text as 数量 from public.english_unit
union all
select '英语词汇', count(*)::text from public.english_unit_word
union all
select '英语游戏', count(*)::text from public.challenge_game where key like 'en_%'
union all
select '消消乐档位', count(*)::text from public.challenge_level where game_key = 'en_match';

-- 期望：单元 9，词汇 292，英语游戏 3，消消乐档位 3
-- 自查语句（换成你的班级/学生）：
--   select public.get_challenge_home('六年级一班', '王玥', 'en_match');
--   select public.english_dict_fetch('六年级一班', '王玥', 'u1');
--   select public.english_dict_fetch('六年级一班', '王玥', 'u1');  -- 连取两次，idx 应 +1
--   select public.english_dict_finish('六年级一班', '王玥', 'u1'); -- 一轮没打完返回 round_done:false
--   select level_key, level_name, reward from public.challenge_attempt
--    where game_key like 'en_%' order by created_at desc limit 10;
--   select * from public.xp_log where source = 'star_game' order by created_at desc limit 5;
