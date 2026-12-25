-- ============================================================
-- 119-dim-radar-weekly-medal.sql
-- v178：五维可视化 + 每周维度勋章 + 成就扩展
--   1) student_dims(班级, 学生)：五维累计 / 本周 / 上周 / 本周最强维度
--      累计口径：student_info.xp_de/xp_zhi/xp_ti/xp_mei/xp_lao（与五维自动加分同一份数据）
--      周口径  ：daily_record.behavior.items → behavior_tags.dim（与 apply_record_xp 同口径）
--      周起始   ：Asia/Shanghai 时区的周一（date_trunc('week') 本身即周一）
--   2) sync_student_achievements：新增 6 枚维度成就（原 14 枚判定与键名不变）
--   3) get_student_profile：返回体新增 dims / card_theme，成就列表追加 6 项
--      其余字段（ok/xp/level/avatar/frame/metrics/achievements 结构）保持不变
--   说明：不新增表、不改任何已有函数签名、前端调用方式不变（dims 随档案一起返回）
--   可重复执行（create or replace / add column if not exists）。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置守卫：card_theme 列（117 号已加；此处幂等兜底，防执行顺序不同）
-- ------------------------------------------------------------
alter table public.student_info add column if not exists card_theme text;

-- ------------------------------------------------------------
-- 1. 五维读数
-- ------------------------------------------------------------
create or replace function public.student_dims(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_sid   uuid;
  v_de int := 0; v_zhi int := 0; v_ti int := 0; v_mei int := 0; v_lao int := 0;
  w_de int := 0; w_zhi int := 0; w_ti int := 0; w_mei int := 0; w_lao int := 0;
  p_de int := 0; p_zhi int := 0; p_ti int := 0; p_mei int := 0; p_lao int := 0;
  v_ws   date;
  v_prev date;
  v_top text; v_top_xp int;
  v_ptop text; v_ptop_xp int;
begin
  select id,
         coalesce(xp_de, 0), coalesce(xp_zhi, 0), coalesce(xp_ti, 0),
         coalesce(xp_mei, 0), coalesce(xp_lao, 0)
    into v_sid, v_de, v_zhi, v_ti, v_mei, v_lao
    from public.student_info
   where class = v_class and student_name = v_name
   limit 1;

  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  v_ws   := date_trunc('week', (now() at time zone 'Asia/Shanghai'))::date;  -- 本周一
  v_prev := v_ws - 7;                                                        -- 上周一

  -- 本周 / 上周：逐项取维度与真实分值（负向 0 分不计）
  -- 来源①：日常表现（behavior_tags.dim，与 apply_record_xp 同口径）
  -- 来源②：五维自动加分（63 号 run_auto_bonus 直接写维度列，不落 daily_record）
  -- 说明：考试成绩（116 号）只加 xp_zhi、无日期维度流水，仅进累计、不进周口径——
  --       周勋章定位是"本周的日常习惯"，累计五维才是全量。
  select coalesce(sum(xp) filter (where rd >= v_ws   and dim = 'de'),  0),
         coalesce(sum(xp) filter (where rd >= v_ws   and dim = 'zhi'), 0),
         coalesce(sum(xp) filter (where rd >= v_ws   and dim = 'ti'),  0),
         coalesce(sum(xp) filter (where rd >= v_ws   and dim = 'mei'), 0),
         coalesce(sum(xp) filter (where rd >= v_ws   and dim = 'lao'), 0),
         coalesce(sum(xp) filter (where rd <  v_ws   and dim = 'de'),  0),
         coalesce(sum(xp) filter (where rd <  v_ws   and dim = 'zhi'), 0),
         coalesce(sum(xp) filter (where rd <  v_ws   and dim = 'ti'),  0),
         coalesce(sum(xp) filter (where rd <  v_ws   and dim = 'mei'), 0),
         coalesce(sum(xp) filter (where rd <  v_ws   and dim = 'lao'), 0)
    into w_de, w_zhi, w_ti, w_mei, w_lao,
         p_de, p_zhi, p_ti, p_mei, p_lao
    from (
      select dr.record_date as rd,
             coalesce(nullif(t.dim, ''), 'zhi') as dim,
             case when t.xp_value is null
                  then (case when (e ->> 'category') = 'negative' then 0 else 2 end)
                  else t.xp_value end as xp
        from public.daily_record dr
        cross join lateral jsonb_array_elements(
               case when jsonb_typeof(dr.behavior -> 'items') = 'array'
                    then dr.behavior -> 'items' else '[]'::jsonb end) e
        left join public.behavior_tags t on t.id::text = (e ->> 'id')
       where dr.class = v_class
         and dr.student_name = v_name
         and dr.record_date >= v_prev
         and e is distinct from 'null'::jsonb
      union all
      select l.bonus_date as rd,
             coalesce(nullif(l.dim, ''), 'zhi') as dim,
             l.xp_value as xp
        from public.auto_bonus_log l
       where l.class = v_class
         and l.student_name = v_name
         and l.bonus_date >= v_prev
    ) s
   where s.xp > 0;

  -- 本周 / 上周最强维度（同分按 德→智→体→美→劳 的顺序稳定取第一个）
  select d.dim, d.xp into v_top, v_top_xp
    from (values ('de', w_de), ('zhi', w_zhi), ('ti', w_ti), ('mei', w_mei), ('lao', w_lao)) d(dim, xp)
   order by d.xp desc, array_position(array['de','zhi','ti','mei','lao'], d.dim)
   limit 1;

  select d.dim, d.xp into v_ptop, v_ptop_xp
    from (values ('de', p_de), ('zhi', p_zhi), ('ti', p_ti), ('mei', p_mei), ('lao', p_lao)) d(dim, xp)
   order by d.xp desc, array_position(array['de','zhi','ti','mei','lao'], d.dim)
   limit 1;

  return jsonb_build_object(
    'ok', true,
    'total', jsonb_build_object('de', v_de, 'zhi', v_zhi, 'ti', v_ti, 'mei', v_mei, 'lao', v_lao),
    'week',  jsonb_build_object('de', w_de, 'zhi', w_zhi, 'ti', w_ti, 'mei', w_mei, 'lao', w_lao),
    'prev',  jsonb_build_object('de', p_de, 'zhi', p_zhi, 'ti', p_ti, 'mei', p_mei, 'lao', p_lao),
    'total_sum', v_de + v_zhi + v_ti + v_mei + v_lao,
    'week_sum',  w_de + w_zhi + w_ti + w_mei + w_lao,
    'prev_sum',  p_de + p_zhi + p_ti + p_mei + p_lao,
    'week_start', v_ws,
    'top', coalesce(v_top, ''), 'top_xp', coalesce(v_top_xp, 0),
    'prev_top', coalesce(v_ptop, ''), 'prev_xp', coalesce(v_ptop_xp, 0),
    'medal_min', 5
  );
end;
$$;

revoke execute on function public.student_dims(text, text) from public;
grant  execute on function public.student_dims(text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 2. 成就自动结算（14 项判定原样保留 + 6 枚维度成就）
--    与 51 号同逻辑（array_append 防 22P02、动态撤销、幂等）
-- ------------------------------------------------------------
create or replace function public.sync_student_achievements(p_sid uuid)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_class   text;
  v_name    text;
  v_level   int;
  m         jsonb;
  v_de      int := 0;
  v_zhi     int := 0;
  v_ti      int := 0;
  v_mei     int := 0;
  v_lao     int := 0;
  v_min     int := 0;
  v_should  text[] := '{}';
  v_new     int := 0;
  v_revoked int := 0;
begin
  select class, student_name, level,
         coalesce(xp_de, 0), coalesce(xp_zhi, 0), coalesce(xp_ti, 0),
         coalesce(xp_mei, 0), coalesce(xp_lao, 0)
    into v_class, v_name, v_level, v_de, v_zhi, v_ti, v_mei, v_lao
    from public.student_info
   where id = p_sid;

  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  v_level := coalesce(v_level, 1);
  m := public.student_metrics(v_class, v_name);

  -- ── 原有 14 项（条件与 get_student_profile 完全一致）──
  if (m->>'total_records')::int >= 1  then v_should := array_append(v_should, 'first_record'); end if;
  if (m->>'total_days')::int    >= 10 then v_should := array_append(v_should, 'days10'); end if;
  if (m->>'total_days')::int    >= 30 then v_should := array_append(v_should, 'days30'); end if;
  if v_level >= 2 then v_should := array_append(v_should, 'level2'); end if;
  if v_level >= 3 then v_should := array_append(v_should, 'level3'); end if;
  if v_level >= 5 then v_should := array_append(v_should, 'level5'); end if;
  if v_level >= 7 then v_should := array_append(v_should, 'level7'); end if;
  if (m->>'good_tasks')::int    >= 10 then v_should := array_append(v_should, 'good10'); end if;
  if (m->>'good_tasks')::int    >= 30 then v_should := array_append(v_should, 'good30'); end if;
  if (m->>'perfect_tasks')::int >= 5  then v_should := array_append(v_should, 'perfect5'); end if;
  if (m->>'perfect_tasks')::int >= 15 then v_should := array_append(v_should, 'perfect15'); end if;
  if (m->>'tasks_done')::int    >= 10 then v_should := array_append(v_should, 'tasks10'); end if;
  if (m->>'active_records')::int >= 20 then v_should := array_append(v_should, 'active20'); end if;
  if (m->>'rank_in_class')::int <= 3 then v_should := array_append(v_should, 'top3'); end if;

  -- ── v178 新增 6 项：五维累计 ──
  if v_de  >= 100 then v_should := array_append(v_should, 'dim_de');  end if;
  if v_zhi >= 200 then v_should := array_append(v_should, 'dim_zhi'); end if;
  if v_ti  >= 100 then v_should := array_append(v_should, 'dim_ti');  end if;
  if v_mei >= 100 then v_should := array_append(v_should, 'dim_mei'); end if;
  if v_lao >= 100 then v_should := array_append(v_should, 'dim_lao'); end if;
  v_min := least(v_de, v_zhi, v_ti, v_mei, v_lao);
  if v_min >= 50 then v_should := array_append(v_should, 'dim_all'); end if;

  -- ── 纠错：删除已不再达标的成就（自动撤销）──
  delete from public.student_achievements
   where student_id = p_sid
     and not (a_key = any(v_should));
  get diagnostics v_revoked = row_count;

  -- ── 补齐：写入新达标的成就（unlocked_at 保留首次解锁时间）──
  insert into public.student_achievements(student_id, a_key)
  select p_sid, k from unnest(v_should) as k
  on conflict (student_id, a_key) do nothing;
  get diagnostics v_new = row_count;

  return jsonb_build_object(
    'ok', true,
    'new_unlocked', v_new,
    'revoked', v_revoked,
    'total_unlocked', (select count(*) from public.student_achievements where student_id = p_sid)
  );
end;
$$;

revoke execute on function public.sync_student_achievements(uuid) from public;
grant  execute on function public.sync_student_achievements(uuid) to anon, authenticated;

-- ------------------------------------------------------------
-- 3. 学生档案：返回体追加 dims / card_theme，成就列表追加 6 项
--    原有字段与结构不变（前端只做增量读取）
-- ------------------------------------------------------------
create or replace function public.get_student_profile(p_class text, p_student text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_sid    uuid;
  v_xp     int;
  v_level  int;
  v_avatar text;
  v_frame  text;
  v_ct     text;
  v_de     int := 0;
  v_zhi    int := 0;
  v_ti     int := 0;
  v_mei    int := 0;
  v_lao    int := 0;
  m        jsonb;
  v_dims   jsonb;
  v_keys   text[] := '{}';
begin
  select id, xp, level, avatar, frame, coalesce(card_theme, ''),
         coalesce(xp_de, 0), coalesce(xp_zhi, 0), coalesce(xp_ti, 0),
         coalesce(xp_mei, 0), coalesce(xp_lao, 0)
    into v_sid, v_xp, v_level, v_avatar, v_frame, v_ct,
         v_de, v_zhi, v_ti, v_mei, v_lao
    from public.student_info
   where class = btrim(coalesce(p_class, ''))
     and student_name = btrim(coalesce(p_student, ''))
   limit 1;

  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  -- 进主页也顺手同步一次（补结算 + 纠错，保证即时展示）
  perform public.sync_student_achievements(v_sid);

  select coalesce(array_agg(a_key), '{}') into v_keys
    from public.student_achievements
   where student_id = v_sid;

  m := public.student_metrics(p_class, p_student);
  v_dims := public.student_dims(p_class, p_student);

  return jsonb_build_object(
    'ok', true,
    'xp', v_xp,
    'level', v_level,
    'avatar', v_avatar,
    'frame', coalesce(v_frame, 'none'),
    'card_theme', coalesce(v_ct, ''),
    'metrics', m,
    'dims', v_dims,
    'achievements', jsonb_build_array(
      public.ach_badge_ex(v_keys,'first_record','🌱','初来乍到','提交第 1 条在校表现',(m->>'total_records')::int, 1),
      public.ach_badge_ex(v_keys,'days10','📔','记录小达人','累计记录 10 天',(m->>'total_days')::int, 10),
      public.ach_badge_ex(v_keys,'days30','🗓️','月度坚持','累计记录 30 天',(m->>'total_days')::int, 30),
      public.ach_badge_ex(v_keys,'level2','⭐','校园新星','升到 Lv.2',v_level, 2),
      public.ach_badge_ex(v_keys,'level3','🌟','学习能手','升到 Lv.3',v_level, 3),
      public.ach_badge_ex(v_keys,'level5','🎖️','班级榜样','升到 Lv.5',v_level, 5),
      public.ach_badge_ex(v_keys,'level7','👑','传奇之星','升到 Lv.7 满级',v_level, 7),
      public.ach_badge_ex(v_keys,'good10','👍','优秀少年','累计 10 次优秀 A',(m->>'good_tasks')::int, 10),
      public.ach_badge_ex(v_keys,'good30','💯','优秀达人','累计 30 次优秀 A',(m->>'good_tasks')::int, 30),
      public.ach_badge_ex(v_keys,'perfect5','🏆','完美主义','获得 5 次完美 A+',(m->>'perfect_tasks')::int, 5),
      public.ach_badge_ex(v_keys,'perfect15','🥇','完美学霸','获得 15 次完美 A+',(m->>'perfect_tasks')::int, 15),
      public.ach_badge_ex(v_keys,'tasks10','✅','作业小能手','累计完成 10 次任务',(m->>'tasks_done')::int, 10),
      public.ach_badge_ex(v_keys,'active20','🌻','积极分子','累计 20 次积极表现',(m->>'active_records')::int, 20),
      public.ach_badge_ex(v_keys,'top3','🥇','班级前三','经验冲进班级前三名',least((m->>'rank_in_class')::int, 3), 3),
      public.ach_badge_ex(v_keys,'dim_de','🤝','品德之星','德育累计 100 星',v_de, 100),
      public.ach_badge_ex(v_keys,'dim_zhi','📚','智慧之星','智育累计 200 星',v_zhi, 200),
      public.ach_badge_ex(v_keys,'dim_ti','🏃','运动健将','体育累计 100 星',v_ti, 100),
      public.ach_badge_ex(v_keys,'dim_mei','🎨','艺术之星','美育累计 100 星',v_mei, 100),
      public.ach_badge_ex(v_keys,'dim_lao','🧹','劳动能手','劳动累计 100 星',v_lao, 100),
      public.ach_badge_ex(v_keys,'dim_all','💎','五边形战士','五维各达 50 星',least(v_de, v_zhi, v_ti, v_mei, v_lao), 50)
    )
  );
end;
$$;

revoke execute on function public.get_student_profile(text, text) from public;
grant  execute on function public.get_student_profile(text, text) to anon, authenticated;

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 4. 全量补结算（幂等）：让新成就对历史数据立即生效
-- ------------------------------------------------------------
select count(*) as synced_students
  from (select public.sync_student_achievements(id) from public.student_info) t;

-- ------------------------------------------------------------
-- 5. 自检
-- ------------------------------------------------------------
-- 五维读数（把班级/姓名换成真实值）
-- select public.student_dims('六年级一班', '某学生');
-- 档案：dims 与成就总数（应为 20 项）
-- select public.get_student_profile('六年级一班','某学生') -> 'dims' as dims,
--        jsonb_array_length(public.get_student_profile('六年级一班','某学生') -> 'achievements') as ach_total;
-- 本周维度榜（教师核对用）
-- select student_name,
--        (public.student_dims(class, student_name) -> 'top') as top_dim,
--        (public.student_dims(class, student_name) -> 'top_xp') as top_xp
--   from public.student_info where class = '六年级一班' order by student_name;
