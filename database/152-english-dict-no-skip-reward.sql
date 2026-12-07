-- ============================================================
-- 152-english-dict-no-skip-reward.sql
-- 挂机漏洞修复：单词默写「全部跳过也能拿 2 星光」
--
-- 一、原因
--   english_dict_settle 只判断「本轮进度 pos 是否打满」：
--       if v_prog.pos < v_total then return round_done=false; end if;
--   而「跳过这个词」在下一次取词时同样把 pos 推一格，于是 26 个词全点跳过、
--   一个字母都不拼，pos 照样打满 → 判定完成 → 发 2 星光。
--   结算里从来没有看过「拼对几个 / 跳过几个」。线上已发生：
--   14 条默写流水（7 名学生）全部是这么来的，13 条 correct=0。
--
-- 二、修复口径（跳过不得分）
--   客户端每次「取下一词 / 收尾」都要上报上一个词的结果（拼对 / 跳过），
--   服务端在 english_dict_progress 里累计本轮 ok_cur 与 skip_cur，
--   结算时：
--       skip_cur = 0  且  ok_cur >= 词表总数   → 发 2 星光
--       其余情况（有跳过、或没拼完）           → 记成绩、重排下一轮、不发星光
--   中途退出再进来接着答不受影响（ok_cur 存在进度行里，跨局累计）。
--   并且只有真正发奖时才写 english_dict_scored 的「今天已领」，
--   否则被跳过的那一轮会把当天的名额白占掉。
--
-- 三、历史回退
--   把「reward > 0 但 correct < total」的默写记录（即跳过刷出来的分）
--   全部回退：记录 reward 置 0（连带删除该条星光流水）、扣回星光值、
--   同步累计获得与班级经验、撤销当天默写名额（当天可重打），
--   逐条写入 challenge_dict_refund_log，可复核、可重复执行。
--
-- 不改动：圆周率速算、单词消消乐、单词 PK、五维、等级、其它流水。
-- 执行位置：Supabase → SQL Editor → 整段粘贴 → Run（可重复执行）
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查 + 进度表加两列（本轮拼对数 / 本轮跳过数）
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.english_dict_progress') is null then
    raise exception '缺少 public.english_dict_progress，请先执行 149-english-challenge.sql';
  end if;
  if to_regclass('public.english_dict_scored') is null then
    raise exception '缺少 public.english_dict_scored，请先执行 149-english-challenge.sql';
  end if;

  if not exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'english_dict_progress'
       and column_name = 'ok_cur'
  ) then
    alter table public.english_dict_progress add column ok_cur int not null default 0;
  end if;

  if not exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'english_dict_progress'
       and column_name = 'skip_cur'
  ) then
    alter table public.english_dict_progress add column skip_cur int not null default 0;
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 去掉旧签名，避免新旧两个重载版本并存
--    （旧 finish 会调到旧 settle，绕开新规则）
-- ------------------------------------------------------------
drop function if exists public.english_dict_fetch(text, text, text);
drop function if exists public.english_dict_finish(text, text, text, int, int);
drop function if exists public.english_dict_settle(text, text, text, int, int);

-- ------------------------------------------------------------
-- 2. 结算：只有「零跳过 + 全部拼对」才发 2 星光
-- ------------------------------------------------------------
create or replace function public.english_dict_settle(
  p_class   text,
  p_student text,
  p_unit    text,
  p_correct int default null,
  p_used_ms int default null,
  p_ok      boolean default false,
  p_skip    boolean default false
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
  v_ok     int := 0;
  v_skip   int := 0;
  v_full   boolean := false;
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

  -- 本轮拼对数 / 跳过数：以服务端累计为准，再补上「最后一个词」的上报
  v_ok   := coalesce(v_prog.ok_cur, 0)
            + case when coalesce(p_ok, false) and not coalesce(p_skip, false) then 1 else 0 end;
  v_skip := coalesce(v_prog.skip_cur, 0)
            + case when coalesce(p_skip, false) then 1 else 0 end;
  v_full := (v_skip = 0 and v_ok >= v_total);

  select label into v_ulabel from public.english_unit where unit = p_unit;

  select exists (
    select 1 from public.english_dict_scored
     where class = p_class and student_name = p_student and day = v_day
  ) into v_scored;

  if v_full and not v_scored then
    v_reward := 2;
  end if;

  -- 只有真正发奖才登记「今天已领」；跳过的轮次不得占用当天名额
  if v_reward > 0 then
    insert into public.english_dict_scored(class, student_name, day, unit, reward)
    values (p_class, p_student, v_day, p_unit, v_reward)
    on conflict (class, student_name, day) do nothing;
  end if;

  insert into public.challenge_attempt(
    class, student_name, game_key, level_key, level_name,
    total, correct, wrong, done, used_ms, reward
  ) values (
    p_class, p_student, 'en_dict', p_unit,
    coalesce(v_ulabel, p_unit),
    v_total, least(v_total, v_ok), greatest(0, v_skip), v_full,
    greatest(0, coalesce(p_used_ms, 0)), v_reward
  );

  -- 「消耗完随机补充」：本轮打完（无论是否得奖），随机重排该单元词汇进入下一轮
  update public.english_dict_progress
     set round      = round + 1,
         word_order = (select coalesce(jsonb_agg(w.english order by random()), '[]'::jsonb)
                         from public.english_unit_word w where w.unit = p_unit),
         pos        = 0,
         ok_cur     = 0,
         skip_cur   = 0,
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

  return jsonb_build_object(
    'round_done', true,
    'reward', v_reward,
    'scored_before', v_scored,
    'day', v_day,
    'correct', least(v_total, greatest(0, v_ok)),
    'skipped', greatest(0, v_skip),
    'total', v_total,
    'reason', case when v_reward > 0 then 'ok'
                   when v_scored    then 'scored_before'
                   else 'incomplete' end
  );
end;
$$;

-- ------------------------------------------------------------
-- 3. 取词：记录上一个词的结果（拼对 / 跳过），再推进进度
-- ------------------------------------------------------------
create or replace function public.english_dict_fetch(
  p_class   text,
  p_student text,
  p_unit    text,
  p_ok      boolean default false,
  p_skip    boolean default false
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
    -- 词序数据异常（如词表后来改过）：重建词序重来，本局计数一并清零
    update public.english_dict_progress
       set word_order = (select jsonb_agg(w.english order by w.idx)
                           from public.english_unit_word w where w.unit = v_unit),
           pos = 0, ok_cur = 0, skip_cur = 0, updated_at = now()
     where class = v_class and student_name = v_stu and unit = v_unit;
    v_eng := (select w.english from public.english_unit_word w
               where w.unit = v_unit order by w.idx limit 1);
    v_prog.pos := 0;
  end if;

  select w.chinese into v_chn
    from public.english_unit_word w
   where w.unit = v_unit and w.english = v_eng
   limit 1;

  -- 推进一格，同时把「上一个词」的结果记进本轮累计
  -- v_prog.pos = 0 表示本轮还没出过词（刚开新一轮），此时没有「上一个词」，上报一律忽略
  update public.english_dict_progress
     set pos = pos + 1,
         ok_cur = greatest(0, coalesce(ok_cur, 0)
                    + case when v_prog.pos > 0
                            and coalesce(p_ok, false) and not coalesce(p_skip, false)
                           then 1 else 0 end),
         skip_cur = greatest(0, coalesce(skip_cur, 0)
                    + case when v_prog.pos > 0 and coalesce(p_skip, false) then 1 else 0 end),
         updated_at = now()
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
-- 4. 收尾：打完最后一个词后调用，结算 + 开新一轮
-- ------------------------------------------------------------
create or replace function public.english_dict_finish(
  p_class   text,
  p_student text,
  p_unit    text,
  p_correct int default null,
  p_used_ms int default null,
  p_ok      boolean default false,
  p_skip    boolean default false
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

  v_settle := public.english_dict_settle(v_class, v_stu, v_unit, p_correct, p_used_ms, p_ok, p_skip);

  select coalesce(xp, 0) into v_xp
    from public.student_info
   where class = v_class and student_name = v_stu;
  select coalesce(balance, 0) into v_bal
    from public.student_wallet
   where class = v_class and student_name = v_stu;

  return jsonb_build_object(
    'ok', true,
    'round_done', true,
    'reward', coalesce((v_settle ->> 'reward')::int, 0),
    'scored_before', coalesce((v_settle ->> 'scored_before')::boolean, false),
    'correct', coalesce((v_settle ->> 'correct')::int, 0),
    'skipped', coalesce((v_settle ->> 'skipped')::int, 0),
    'total', coalesce((v_settle ->> 'total')::int, v_total),
    'reason', coalesce(v_settle ->> 'reason', 'incomplete'),
    'balance', v_bal,
    'xp', v_xp
  );
end;
$$;

-- ------------------------------------------------------------
-- 5. 授权（新签名）
-- ------------------------------------------------------------
revoke execute on function public.english_dict_fetch(text, text, text, boolean, boolean) from public;
revoke execute on function public.english_dict_finish(text, text, text, int, int, boolean, boolean) from public;
revoke execute on function public.english_dict_settle(text, text, text, int, int, boolean, boolean)
  from public, anon, authenticated;

grant execute on function public.english_dict_fetch(text, text, text, boolean, boolean) to anon, authenticated;
grant execute on function public.english_dict_finish(text, text, text, int, int, boolean, boolean) to anon, authenticated;

-- ------------------------------------------------------------
-- 6. 回退审计表（记录每一笔撤销，可复核）
-- ------------------------------------------------------------
create table if not exists public.challenge_dict_refund_log (
  id           bigserial primary key,
  run_at       timestamptz not null default now(),
  class        text,
  student_name text,
  attempt_id   uuid,
  day          date,
  unit         text,
  correct      int,
  total        int,
  reward       int,
  delta        int,
  note         text
);
alter table public.challenge_dict_refund_log enable row level security;
revoke all on public.challenge_dict_refund_log from anon, authenticated;

-- ------------------------------------------------------------
-- 7. 回退历史：跳过刷出来的默写星光值
--    判据：game_key = 'en_dict' 且 reward > 0 且 correct < total
--    （全部拼对才可能 correct = total；correct 明显偏少即跳过）
-- ------------------------------------------------------------
do $$
declare
  v_rec   record;
  v_rate  int := 1;
  v_xp0   int;
  v_xp1   int;
  v_delta int;
  v_n     int := 0;
begin
  select coalesce(value, 1)::int into v_rate
    from public.star_config where key = 'star_to_class_xp';

  for v_rec in
    select a.id, a.class, a.student_name, a.level_key as unit,
           a.correct, a.total, a.reward,
           (a.created_at at time zone 'Asia/Shanghai')::date as day
      from public.challenge_attempt a
     where a.game_key = 'en_dict'
       and coalesce(a.reward, 0) > 0
       and coalesce(a.correct, 0) < coalesce(a.total, 0)
     order by a.created_at
  loop
    -- 记录奖励置 0 且不算完成：触发器会删掉这条对应的星光流水
    update public.challenge_attempt
       set reward = 0, done = false
     where id = v_rec.id;

    select coalesce(xp, 0) into v_xp0
      from public.student_info
     where class = v_rec.class and student_name = v_rec.student_name
     for update;
    if not found then
      continue;
    end if;

    v_xp1   := greatest(0, v_xp0 - v_rec.reward);
    v_delta := v_xp1 - v_xp0;

    update public.student_info
       set xp    = v_xp1,
           level = public.level_from_xp(v_xp1)
     where class = v_rec.class and student_name = v_rec.student_name;

    -- 109 的 star_sync_wallet 在扣减时只扣余额与流水，不动累计获得，这里补上
    update public.student_wallet
       set total_earned = greatest(0, coalesce(total_earned, 0) + v_delta),
           updated_at   = now()
     where class = v_rec.class and student_name = v_rec.student_name;

    -- 班级经验按倍率同步扣回
    if v_delta < 0 and coalesce(v_rate, 0) > 0 then
      perform public.class_add_xp(v_rec.class, v_delta * v_rate);
    end if;

    -- 撤销当天的默写名额，当天可以重打（历史日期无影响）
    delete from public.english_dict_scored
     where class = v_rec.class and student_name = v_rec.student_name
       and day = v_rec.day;

    insert into public.challenge_dict_refund_log(
      class, student_name, attempt_id, day, unit, correct, total, reward, delta, note
    ) values (
      v_rec.class, v_rec.student_name, v_rec.id, v_rec.day, v_rec.unit,
      v_rec.correct, v_rec.total, v_rec.reward, v_delta,
      case when v_delta = 0 then '星光值已为 0，仅撤销记录' else '跳过刷分回退' end
    );

    v_n := v_n + 1;
  end loop;

  raise notice '默写跳过刷分已回退 % 条', v_n;
end $$;

-- ------------------------------------------------------------
-- 8. 自检（看最后这张表）
--    · 剩余跳过刷分记录   → 必须 0
--    · 星光值与流水不符人数 → 必须 0
--    · 谭欣龙两列应相等
-- ------------------------------------------------------------
select
  (select count(*) from public.challenge_dict_refund_log)                 as "本次回退条数",
  (select coalesce(sum(delta), 0) from public.challenge_dict_refund_log)  as "星光净变化",
  (select count(*) from public.challenge_attempt
    where game_key = 'en_dict' and coalesce(reward, 0) > 0
      and coalesce(correct, 0) < coalesce(total, 0))                      as "剩余跳过刷分记录",
  (select count(*) from public.student_info s
     join (select class, student_name, sum(xp)::int sx
             from public.xp_log group by 1, 2) l
       on l.class = s.class and l.student_name = s.student_name
    where coalesce(s.xp, 0) <> l.sx)                                      as "星光值与流水不符人数",
  (select coalesce(xp, 0) from public.student_info
    where class = '六年级一班' and student_name = '谭欣龙')                as "谭欣龙星光值",
  (select coalesce(sum(xp), 0) from public.xp_log
    where class = '六年级一班' and student_name = '谭欣龙'
      and source = 'star_game')                                           as "谭欣龙挑战流水";

-- 期望：剩余跳过刷分记录 = 0、星光值与流水不符人数 = 0、
--       谭欣龙两列相等（未被误扣的正常学生不在本表体现）
