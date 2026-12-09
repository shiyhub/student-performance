-- ============================================================
-- 156 · 星光值「窗口 / 越权 / 时间口径」修复
-- ------------------------------------------------------------
-- 对应审计报告 B1/B2/B3/B4/B5/A12/C1/C3/C4/C7
--   1. 班级打卡：日期由服务端定（学生端只能打当天）、0 分项不占名额、
--      记录调用者与客户端便于追溯
--   2. 自动奖励：只允许教师调用 + 日期窗口 + 幂等键加班级；
--      no_tag 规则改为「次日结算」，避免当天先发后补标签撤不回
--   3. 教师端挑战日志「近 N 天」改成自然日
--   4. 挑战首页补回 score/bonus/tier 与 score_max/bonus_max
--   5. 流水日期统一到中国时区（current_date 写入时自动纠正）
--
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run（单事务）
-- 可重复执行。
-- ============================================================

-- ------------------------------------------------------------
-- 1. 班级打卡
-- ------------------------------------------------------------
alter table public.checkin_log add column if not exists client text;

drop function if exists public.submit_checkin(text, uuid, text[], date);
create or replace function public.submit_checkin(
  p_class text,
  p_item_id uuid,
  p_students text[],
  p_date date default null
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class,''));
  v_claims text := current_setting('request.jwt.claims', true);
  v_role   text := 'anon';
  v_operator text := '';
  v_client text := coalesce(
    nullif(current_setting('request.headers', true), '')::jsonb ->> 'user-agent', '');
  v_today date := public.xp_today();
  v_date  date;
  v_item  public.checkin_item%rowtype;
  v_name  text;
  v_added int := 0;
  v_skip  int := 0;
  v_miss  int := 0;
  v_zero  int := 0;
  v_miss_names text[] := '{}';
  v_old_xp int;
  v_ins uuid;
begin
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_class');
  end if;
  if p_students is null or array_length(p_students, 1) is null then
    return jsonb_build_object('ok', false, 'reason', 'no_students');
  end if;

  -- 调用者身份：anon = 学生页；authenticated = 教师/班委；空 = SQL 编辑器
  if coalesce(v_claims, '') <> '' then
    begin
      v_role := coalesce(v_claims::jsonb ->> 'role', 'anon');
      v_operator := case when v_role = 'anon' then 'anon'
                         else coalesce(v_claims::jsonb ->> 'sub', v_role) end;
    exception when others then
      v_role := 'anon'; v_operator := 'anon';
    end;
  else
    v_role := 'sql'; v_operator := 'sql';
  end if;

  -- 日期窗口：只有教师（authenticated）可以补录近 7 天，学生端永远是今天
  v_date := v_today;
  if p_date is not null and v_role <> 'anon' then
    if p_date between v_today - 7 and v_today then
      v_date := p_date;
    elsif p_date > v_today then
      return jsonb_build_object('ok', false, 'reason', 'date_locked',
        'message', '不能给未来日期打卡');
    else
      return jsonb_build_object('ok', false, 'reason', 'date_locked',
        'message', '只能补录最近 7 天');
    end if;
  end if;

  select * into v_item from public.checkin_item where id = p_item_id;
  if v_item.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_item');
  end if;
  if not v_item.enabled then
    return jsonb_build_object('ok', false, 'reason', 'item_disabled');
  end if;
  if coalesce(v_item.xp, 0) <= 0 then
    -- 0 分项只用于考勤统计，不许占用「今日已记」名额，也不写流水
    return jsonb_build_object('ok', false, 'reason', 'zero_xp',
      'message', '这项打卡没有设置星光值，不记入打卡');
  end if;

  for v_name in
    select distinct btrim(x) from unnest(p_students) x where btrim(coalesce(x,'')) <> ''
  loop
    select coalesce(xp,0) into v_old_xp
      from public.student_info
     where class = v_class and student_name = v_name
     limit 1;

    if v_old_xp is null then
      v_miss := v_miss + 1;
      v_miss_names := v_miss_names || v_name;
      continue;
    end if;

    v_ins := null;

    insert into public.checkin_log(class, record_date, item_id, item_name, dim, xp, student_name, operator, client)
    values (v_class, v_date, v_item.id, v_item.name, v_item.dim, v_item.xp, v_name, v_operator, v_client)
    on conflict (class, record_date, item_id, student_name) do nothing
    returning id into v_ins;

    if v_ins is null then
      v_skip := v_skip + 1;
      continue;
    end if;

    update public.student_info
       set xp     = greatest(0, coalesce(xp,0) + v_item.xp),
           xp_de  = greatest(0, coalesce(xp_de,0)  + case when v_item.dim = 'de'  then v_item.xp else 0 end),
           xp_zhi = greatest(0, coalesce(xp_zhi,0) + case when v_item.dim = 'zhi' then v_item.xp else 0 end),
           xp_ti  = greatest(0, coalesce(xp_ti,0)  + case when v_item.dim = 'ti'  then v_item.xp else 0 end),
           xp_mei = greatest(0, coalesce(xp_mei,0) + case when v_item.dim = 'mei' then v_item.xp else 0 end),
           xp_lao = greatest(0, coalesce(xp_lao,0) + case when v_item.dim = 'lao' then v_item.xp else 0 end),
           level  = public.level_from_xp(greatest(0, coalesce(xp,0) + v_item.xp))
     where class = v_class and student_name = v_name;

    v_added := v_added + 1;
    v_ins := null;
  end loop;

  return jsonb_build_object(
    'ok', true, 'date', v_date,
    'item', v_item.name, 'dim', v_item.dim, 'xp', v_item.xp,
    'added', v_added, 'skipped', v_skip, 'zero', v_zero,
    'missing', v_miss, 'missing_names', to_jsonb(v_miss_names),
    'as_role', v_role
  );
end;
$$;

revoke execute on function public.submit_checkin(text, uuid, text[], date) from public;
grant  execute on function public.submit_checkin(text, uuid, text[], date) to anon, authenticated;

-- 打卡项：0 分不再允许（0 分会让「今日已记」与流水对不上）
-- 其余逐字沿用 140 的实现（含 sort_order 与同名拦截）
create or replace function public.save_checkin_item(p_item jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g     jsonb := public.shop_admin_guard();
  v_id    uuid;
  v_name  text := btrim(coalesce(p_item ->> 'name',''));
  v_dim   text := coalesce(nullif(p_item ->> 'dim',''), 'lao');
  v_xp    int  := coalesce((p_item ->> 'xp')::int, 2);
  v_icon  text := coalesce(p_item ->> 'icon','');
  v_note  text := coalesce(p_item ->> 'note','');
  v_en    boolean := coalesce((p_item ->> 'enabled')::boolean, true);
  v_sort  int  := coalesce((p_item ->> 'sort_order')::int, 0);
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;
  if v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_name');
  end if;
  if v_dim not in ('de','zhi','ti','mei','lao') then
    return jsonb_build_object('ok', false, 'reason', 'bad_dim');
  end if;
  if v_xp < 1 or v_xp > 50 then
    return jsonb_build_object('ok', false, 'reason', 'bad_xp');
  end if;

  if p_item ? 'id' and (p_item ->> 'id') <> '' then
    v_id := (p_item ->> 'id')::uuid;
    update public.checkin_item
       set name = v_name, dim = v_dim, xp = v_xp, icon = v_icon,
           note = v_note, enabled = v_en, sort_order = v_sort, updated_at = now()
     where id = v_id;
    if not found then
      return jsonb_build_object('ok', false, 'reason', 'no_item');
    end if;
  else
    insert into public.checkin_item(name, dim, xp, icon, note, enabled, sort_order)
    values (v_name, v_dim, v_xp, v_icon, v_note, v_en, v_sort)
    returning id into v_id;
  end if;

  return jsonb_build_object('ok', true, 'id', v_id);
exception
  when unique_violation then
    return jsonb_build_object('ok', false, 'reason', 'dup_name');
end;
$$;

revoke execute on function public.save_checkin_item(jsonb) from public, anon;
grant  execute on function public.save_checkin_item(jsonb) to authenticated;

-- ------------------------------------------------------------
-- 2. 自动奖励：教师专用 + 日期窗口 + 班级幂等 + no_tag 次日结算
-- ------------------------------------------------------------
drop index if exists uq_auto_bonus_log;
create unique index if not exists uq_auto_bonus_log
  on public.auto_bonus_log (class, rule_id, student_name, bonus_date);

create or replace function public.run_auto_bonus(p_date date default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date := public.xp_today();
  v_date  date := coalesce(p_date, v_today);
  v_rule  record;
  v_stu   record;
  v_day   date;
  v_hit   boolean;
  v_ok    int := 0;
  v_skip  int := 0;
  v_rule_cnt int := 0;
  v_stu_cnt  int := 0;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'reason', 'teacher_only');
  end if;
  -- 只允许今天或最近 3 天，不能提前领、也不能无限补历史
  if v_date > v_today or v_date < v_today - 3 then
    return jsonb_build_object('ok', false, 'reason', 'date_out_of_range',
                              'today', v_today, 'asked', v_date);
  end if;

  for v_rule in
    select r.* from public.auto_rules r
     where r.is_active
     order by r.id
  loop
    -- has_tag 看当天；no_tag 看前一天（当天过完才能确定「没有这个标签」）
    v_day := case when v_rule.trigger_type = 'no_tag' then v_date - 1 else v_date end;

    if not (
      (v_rule.start_date is null or v_rule.start_date <= v_day)
      and (v_rule.end_date is null or v_rule.end_date >= v_day)
      and extract(isodow from v_day) = any(v_rule.weekdays)
    ) then
      continue;
    end if;

    v_rule_cnt := v_rule_cnt + 1;

    for v_stu in select id, class, student_name from public.student_info loop
      v_stu_cnt := v_stu_cnt + 1;

      if exists (
        select 1 from public.auto_bonus_log
         where class = v_stu.class and rule_id = v_rule.id
           and student_name = v_stu.student_name and bonus_date = v_day
      ) then
        v_skip := v_skip + 1;
        continue;
      end if;

      select exists (
        select 1 from public.daily_record r
        where btrim(r.class) = btrim(v_stu.class)
          and btrim(r.student_name) = btrim(v_stu.student_name)
          and r.record_date = v_day
          and exists (
            select 1 from jsonb_array_elements(coalesce(r.behavior -> 'items', '[]'::jsonb)) it
            where it ->> 'id' = v_rule.tag_id::text
          )
      ) into v_hit;

      if (v_rule.trigger_type = 'no_tag' and not v_hit)
         or (v_rule.trigger_type = 'has_tag' and v_hit) then
        update public.student_info s
           set xp    = s.xp + v_rule.xp_value,
               level = public.level_from_xp(s.xp + v_rule.xp_value),
               xp_de  = case when v_rule.dim = 'de'  then s.xp_de  + v_rule.xp_value else s.xp_de  end,
               xp_zhi = case when v_rule.dim = 'zhi' then s.xp_zhi + v_rule.xp_value else s.xp_zhi end,
               xp_ti  = case when v_rule.dim = 'ti'  then s.xp_ti  + v_rule.xp_value else s.xp_ti  end,
               xp_mei = case when v_rule.dim = 'mei' then s.xp_mei + v_rule.xp_value else s.xp_mei end,
               xp_lao = case when v_rule.dim = 'lao' then s.xp_lao + v_rule.xp_value else s.xp_lao end
         where s.id = v_stu.id;

        insert into public.auto_bonus_log(rule_id, class, student_name, dim, xp_value, bonus_date)
        values (v_rule.id, v_stu.class, v_stu.student_name, v_rule.dim, v_rule.xp_value, v_day)
        on conflict do nothing;

        v_ok := v_ok + 1;
      end if;
    end loop;
  end loop;

  return jsonb_build_object(
    'date', v_date::text,
    'rules_active', v_rule_cnt,
    'students_scanned', v_stu_cnt,
    'awarded', v_ok,
    'skipped_duplicate', v_skip
  );
end;
$$;

revoke execute on function public.run_auto_bonus(date) from public, anon;
grant  execute on function public.run_auto_bonus(date) to authenticated, service_role;

-- ------------------------------------------------------------
-- 3. 教师端挑战日志：近 N 天改成自然日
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
  v_from  date := public.xp_today() - (least(180, greatest(1, coalesce(p_days, 7))) - 1);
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
           'game_key', t.game_key,
           'created_at', t.created_at
         ) order by t.created_at desc), '[]'::jsonb)
    into v_rows
    from (
      select * from public.challenge_attempt a
       where btrim(a.class) = v_class
         and (a.created_at at time zone 'Asia/Shanghai')::date >= v_from
       order by a.created_at desc
       limit v_limit
    ) t;

  select jsonb_build_object(
           'attempts', count(*)::int,
           'done', count(*) filter (where done)::int,
           'players', count(distinct student_name)::int,
           'reward', coalesce(sum(reward), 0)::int
         )
    into v_sum
    from public.challenge_attempt a
   where btrim(a.class) = v_class
     and (a.created_at at time zone 'Asia/Shanghai')::date >= v_from;

  return jsonb_build_object('ok', true, 'class', v_class, 'days', v_days,
                            'from', v_from, 'summary', v_sum, 'rows', v_rows);
end;
$$;

revoke execute on function public.get_challenge_log(text, int, int) from public, anon;
grant  execute on function public.get_challenge_log(text, int, int) to authenticated;

-- ------------------------------------------------------------
-- 4. 挑战首页：补回 recent 的评级字段与档位的上限字段
--    （149 英语版覆盖了 144 版，丢了这几列；这里包一层补齐，不动原实现）
-- ------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.challenge_home_core(text,text,text)') is null
     and to_regprocedure('public.get_challenge_home(text,text,text)') is not null then
    execute 'alter function public.get_challenge_home(text,text,text) rename to challenge_home_core';
  end if;
end $$;

create or replace function public.get_challenge_home(
  p_class text, p_student text, p_game text default 'pi')
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v jsonb;
  v_levels jsonb;
  v_recent jsonb;
begin
  if to_regprocedure('public.challenge_home_core(text,text,text)') is null then
    return jsonb_build_object('ok', false, 'reason', 'core_missing');
  end if;

  v := public.challenge_home_core(p_class, p_student, p_game);
  if v is null or not coalesce((v ->> 'ok')::boolean, false) then
    return v;
  end if;

  select coalesce(jsonb_agg(
           e || jsonb_build_object(
                  'bonus_max', 5,
                  'score_max', coalesce((e ->> 'reward')::int, 0) + 5)
           order by ord), '[]'::jsonb)
    into v_levels
    from jsonb_array_elements(coalesce(v -> 'levels', '[]'::jsonb)) with ordinality t(e, ord);

  select coalesce(jsonb_agg(
           e || coalesce((
                  select jsonb_build_object('score', a.score, 'bonus', a.bonus, 'tier', a.tier)
                    from public.challenge_attempt a
                   where a.id = (e ->> 'id')::uuid), '{}'::jsonb)
           order by ord), '[]'::jsonb)
    into v_recent
    from jsonb_array_elements(coalesce(v -> 'recent', '[]'::jsonb)) with ordinality t(e, ord);

  v := jsonb_set(v, '{levels}', v_levels, true);
  v := jsonb_set(v, '{recent}', v_recent, true);
  return v;
end;
$$;

revoke execute on function public.get_challenge_home(text, text, text) from public;
grant  execute on function public.get_challenge_home(text, text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 5. 流水日期：把用 current_date（UTC）写进来的当天记录纠正到中国时区
--    （93 / 116 等旧函数都在凌晨 0–8 点写错日期；这里统一兜住）
-- ------------------------------------------------------------
create or replace function public.xp_log_date_guard()
returns trigger
language plpgsql
stable
security definer
set search_path to 'public'
as $$
begin
  if new.record_date = current_date and current_date <> public.xp_today() then
    new.record_date := public.xp_today();
  end if;
  return new;
end;
$$;

drop trigger if exists trg_xp_log_date_guard on public.xp_log;
create trigger trg_xp_log_date_guard
  before insert or update of record_date on public.xp_log
  for each row execute function public.xp_log_date_guard();

-- ------------------------------------------------------------
-- 5.5 批量删除：跟单条删除一样只留给教师
--     （83 号把 delete_*_tasks 同时授给了 anon，而它们内部循环调用单条删除，
--      SECURITY DEFINER 下权限检查按属主算，等于 anon 仍能删任务 → 这里收回）
-- ------------------------------------------------------------
do $$
begin
  if to_regprocedure('public.delete_personal_tasks(jsonb)') is not null then
    execute 'revoke execute on function public.delete_personal_tasks(jsonb) from public, anon';
    execute 'grant  execute on function public.delete_personal_tasks(jsonb) to authenticated';
  end if;
  if to_regprocedure('public.delete_challenge_tasks(jsonb)') is not null then
    execute 'revoke execute on function public.delete_challenge_tasks(jsonb) from public, anon';
    execute 'grant  execute on function public.delete_challenge_tasks(jsonb) to authenticated';
  end if;
end $$;

-- ------------------------------------------------------------
-- 6. 自检（看最后这张表）
-- ------------------------------------------------------------
select
  (select count(*)::int from public.checkin_item where coalesce(xp,0) <= 0)   as "0 分打卡项(应为0)",
  (select count(*) from pg_indexes where schemaname='public'
      and indexname='uq_auto_bonus_log'
      and indexdef like '%class%')                                            as "自动奖励幂等含班级",
  (select count(*) from pg_trigger where tgname='trg_xp_log_date_guard'
      and not tgisinternal)                                                   as "流水日期触发器",
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where n.nspname='public' and p.proname='challenge_home_core')            as "挑战首页原实现",
  (select count(*) from pg_proc p join pg_namespace n on n.oid=p.pronamespace
      where n.nspname='public'
        and p.proname in ('delete_personal_tasks','delete_challenge_tasks')
        and coalesce(p.proacl::text,'') not like '%anon=%')                    as "批量删除仅教师可用(应为2)";

notify pgrst, 'reload schema';
