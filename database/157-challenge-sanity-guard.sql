-- ============================================================
-- 157 · 星光挑战「成绩合理性」守卫（B6）
-- ------------------------------------------------------------
-- 背景：三个游戏的成绩（完成/答对/用时）由客户端上报，服务端照单全收。
--       直接调 RPC 传 p_done=true、p_correct=满分、p_used_ms=1 就能拿满额。
-- 做法：在原函数外面包一层，不改协议、不改前端：
--   · 答对题数不能超过该档题量
--   · 报了 done 就必须真的全对
--   · 用时不能低于「每题 0.2 秒」的物理下限（正常人不可能更快）
--   不满足就返回 ok=false，reason=invalid_result / too_fast / incomplete，
--   前端现有逻辑会把非 ok 当成失败提示，不会入账。
--
-- 口径说明（重要）：
--   149 的核心函数本身已有「至少 0.7 秒/题」的门槛，这里故意把下限定得
--   比核心更宽（0.2 秒/题），所以正常学生永远不会被这一层拦下 —— 它只是
--   把「明显不可能的数据」从「静默记一条 done=false」变成明确的失败原因，
--   同时补上默写这一路原本完全没有的时间校验。
--   要把 B6 彻底根治仍需服务端下发开局令牌（改前端协议），另行评估。
--
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run（单事务）
-- 可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 1. 圆周率 / 通用挑战
-- ------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.submit_challenge_core(text,text,text,text,boolean,integer,integer,integer,integer)') is null
     and to_regprocedure('public.submit_challenge(text,text,text,text,boolean,integer,integer,integer,integer)') is not null then
    execute 'alter function public.submit_challenge(text,text,text,text,boolean,integer,integer,integer,integer) rename to submit_challenge_core';
  end if;
end $$;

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
  v_max int;
  v_sec int;
  v_total int;
begin
  select l.max_n, l.seconds into v_max, v_sec
    from public.challenge_level l
   where l.game_key = coalesce(nullif(btrim(p_game), ''), 'pi')
     and l.level_key = btrim(coalesce(p_level, ''))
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

  return public.submit_challenge_core(p_class, p_student, p_game, p_level,
                                      p_done, p_used_ms, p_correct, p_wrong, p_total);
end;
$$;

revoke execute on function public.submit_challenge(text,text,text,text,boolean,integer,integer,integer,integer) from public;
grant  execute on function public.submit_challenge(text,text,text,text,boolean,integer,integer,integer,integer) to anon, authenticated;

-- ------------------------------------------------------------
-- 2. 英语消消乐 / PK
-- ------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.submit_english_match_core(text,text,text,text,boolean,integer,integer,integer,integer)') is null
     and to_regprocedure('public.submit_english_match(text,text,text,text,boolean,integer,integer,integer,integer)') is not null then
    execute 'alter function public.submit_english_match(text,text,text,text,boolean,integer,integer,integer,integer) rename to submit_english_match_core';
  end if;
end $$;

create or replace function public.submit_english_match(
  p_class text,
  p_student text,
  p_unit text,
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
  v_total int := coalesce(p_total, 0);
begin
  if coalesce(p_correct, 0) < 0 or coalesce(p_wrong, 0) < 0 then
    return jsonb_build_object('ok', false, 'reason', 'invalid_result',
      'message', '成绩数据异常');
  end if;
  if v_total > 0 and coalesce(p_correct, 0) > v_total then
    return jsonb_build_object('ok', false, 'reason', 'invalid_result',
      'message', '配对数量超过本局题目数，成绩无效');
  end if;
  if v_total > 0 and coalesce(p_used_ms, 0) < v_total * 200 then
    return jsonb_build_object('ok', false, 'reason', 'too_fast',
      'message', '用时过短，成绩无效');
  end if;
  if coalesce(p_done, false) and v_total > 0 and coalesce(p_correct, 0) < v_total then
    return jsonb_build_object('ok', false, 'reason', 'incomplete',
      'message', '没有全部配完，不算完成');
  end if;

  return public.submit_english_match_core(p_class, p_student, p_unit, p_level,
                                          p_done, p_used_ms, p_correct, p_wrong, p_total);
end;
$$;

revoke execute on function public.submit_english_match(text,text,text,text,boolean,integer,integer,integer,integer) from public;
grant  execute on function public.submit_english_match(text,text,text,text,boolean,integer,integer,integer,integer) to anon, authenticated;

-- ------------------------------------------------------------
-- 3. 单词默写收尾：用时不能低于「每个拼对的词 0.4 秒」
--    注：默写允许中途退出、下次接着拼（english_dict_progress.pos 会留在
--    半途），所以下限只能按「本轮真正拼对的词数」算，不能按整单元词数算，
--    否则「只差 2 个词」的同学会被误判成用时过短。
-- ------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.english_dict_finish_core(text,text,text,integer,integer,boolean,boolean)') is null
     and to_regprocedure('public.english_dict_finish(text,text,text,integer,integer,boolean,boolean)') is not null then
    execute 'alter function public.english_dict_finish(text,text,text,integer,integer,boolean,boolean) rename to english_dict_finish_core';
  end if;
end $$;

create or replace function public.english_dict_finish(
  p_class text,
  p_student text,
  p_unit text,
  p_correct int default null,
  p_used_ms int default null,
  p_ok boolean default false,
  p_skip boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_total int;
  v_ok    int;
  v_min   int;
begin
  select count(*)::int into v_total from public.english_unit_word where unit = btrim(coalesce(p_unit,''));
  v_ok := greatest(0, coalesce(p_correct, 0));
  v_min := greatest(800, v_ok * 400);
  if v_ok > 0 and coalesce(p_used_ms, 0) < v_min then
    return jsonb_build_object('ok', false, 'reason', 'too_fast',
      'message', '用时过短，本轮成绩无效');
  end if;
  if v_total > 0 and v_ok > v_total then
    return jsonb_build_object('ok', false, 'reason', 'invalid_result',
      'message', '拼对数量超过本单元词数，成绩无效');
  end if;

  return public.english_dict_finish_core(p_class, p_student, p_unit, p_correct, p_used_ms, p_ok, p_skip);
end;
$$;

revoke execute on function public.english_dict_finish(text,text,text,integer,integer,boolean,boolean) from public;
grant  execute on function public.english_dict_finish(text,text,text,integer,integer,boolean,boolean) to anon, authenticated;

-- ------------------------------------------------------------
-- 4. 自检
-- ------------------------------------------------------------
select
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname in
      ('submit_challenge_core','submit_english_match_core','english_dict_finish_core')) as "已包一层(应为3)",
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='submit_challenge')                     as "圆周率入口(应为1)",
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname='submit_english_match')                 as "消消乐入口(应为1)";

notify pgrst, 'reload schema';
