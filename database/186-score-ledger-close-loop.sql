-- ============================================================
-- 186-score-ledger-close-loop.sql
-- 计分记录器闭环修复（H2）+ 挑战任务作废档位展示（L2）
--
-- 修复内容：
--   1) 新增内部回退函数 score_ledger_revoke_internal：
--      统一走 star_adjust_xp（星光值 / 累计获得 / 班级经验）+ 五维扣回 + 负向 xp_log，
--      并把记录器标记 revoked；已 revoked 的档位不会二次扣分。
--   2) 重写 cancel_challenge_submission（取消挑战填报）：
--      只回退记录器里仍为 awarded 的档位；已被教师回退的档位不再重复扣分；
--      不再删除正向 xp_log，改为写负向流水，正负并存保证账目可对平。
--   3) 重写 delete_challenge_task（删除挑战任务）：
--      按记录器逐档回退并标记 revoked（原因：删除挑战任务）；
--      无记录器的旧数据才走原提交额兜底。
--   4) 重写 cancel_duty_done（取消值日完成）：
--      改走 star_adjust_xp（补齐 total_earned 与班级经验回退）+ 五维扣回 +
--      负向 xp_log，并同步把 duty 记录器标记 revoked；重复回退不重复扣分。
--   5) 新增 get_student_challenge_tasks(p_class, p_student)：
--      返回任务列表与 void_levels（已回退/取消作废的档位），
--      供学生端把作废档位标成“已作废、不可再勾选”（L2）。
--
-- 依赖：已执行 155、173/174、184。
-- 可重复执行（幂等）。
-- 执行位置：Supabase Dashboard → SQL Editor → 整段粘贴 → Run
-- ============================================================

-- ------------------------------------------------------------
-- 1. 内部回退：记录器 awarded → revoked，并扣回星光/五维/写负向流水
--    返回 { ok, refunded(实际扣回正数), amount(记录值), real(带符号差额) }
-- ------------------------------------------------------------
create or replace function public.score_ledger_revoke_internal(
  p_ledger_id    uuid,
  p_reason       text,
  p_by           text default null,
  p_label_prefix text default '回退·'
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_l      public.score_ledger%rowtype;
  v_real   int := 0;
  v_by     text;
  v_src    text;
  v_lbl    text;
  v_claims jsonb;
begin
  select * into v_l from public.score_ledger where id = p_ledger_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found', 'refunded', 0);
  end if;
  if v_l.status <> 'awarded' then
    return jsonb_build_object('ok', false, 'reason', 'already_revoked',
                              'refunded', 0, 'amount', coalesce(v_l.amount, 0));
  end if;

  v_claims := coalesce(nullif(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb);
  v_by := coalesce(
    nullif(btrim(coalesce(p_by, '')), ''),
    nullif(btrim(coalesce(v_claims ->> 'email', '')), ''),
    'system'
  );

  if coalesce(v_l.amount, 0) > 0 then
    v_real := public.star_adjust_xp(v_l.class, v_l.student_name, -v_l.amount);

    if coalesce(v_real, 0) < 0 then
      -- 五维同步扣回（不截断为负）
      if v_l.dim in ('de', 'zhi', 'ti', 'mei', 'lao') then
        execute format(
          'update public.student_info set %I = greatest(0, coalesce(%I, 0) + $1) where class = $2 and student_name = $3',
          'xp_' || v_l.dim, 'xp_' || v_l.dim
        ) using v_real, v_l.class, v_l.student_name;
      end if;

      -- 负向流水（与原正向流水并存，来源与既有渠道名对齐）
      v_src := case v_l.source_type
                 when 'challenge_task' then 'challenge'
                 when 'english_match'  then 'english_match'
                 when 'english_dict'   then 'english_dict'
                 when 'duty'           then 'duty'
                 else v_l.source_type
               end;
      v_lbl := coalesce(nullif(p_label_prefix, ''), '回退·')
               || coalesce(nullif(v_l.label, ''), v_l.source_type);
      insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
      values (v_l.class, v_l.student_name, v_src, v_l.id, v_lbl,
              v_l.dim, v_real, public.xp_today())
      on conflict (source, ref_id, label) do nothing;
    end if;
  end if;

  update public.score_ledger
     set status = 'revoked', revoked_at = now(), revoked_by = v_by,
         revoke_reason = coalesce(nullif(btrim(coalesce(p_reason, '')), ''), '回退')
   where id = v_l.id;

  return jsonb_build_object(
    'ok', true,
    'refunded', abs(coalesce(v_real, 0)),
    'amount', coalesce(v_l.amount, 0),
    'real', coalesce(v_real, 0)
  );
end;
$$;

revoke execute on function public.score_ledger_revoke_internal(uuid, text, text, text)
  from public, anon, authenticated;

-- ------------------------------------------------------------
-- 2. 取消挑战填报：按记录器逐档回退（已回退档位不重复扣）
-- ------------------------------------------------------------
create or replace function public.cancel_challenge_submission(p_submission_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_s        public.challenge_submission%rowtype;
  v_t        public.challenge_task%rowtype;
  v_done     int[] := '{}';
  v_removed  int[] := '{}';
  v_newdone  int[] := '{}';
  v_lv_num   int;
  v_lv_key   text;
  v_l        public.score_ledger%rowtype;
  v_rev      jsonb;
  v_refund   int := 0;
  v_one      int := 0;
  v_real     int := 0;
  v_col      text;
  v_lv       int;
  v_total    int;
  v_done_cnt int;
  v_sub_id   uuid := p_submission_id;
begin
  select * into v_s from public.challenge_submission
   where id = p_submission_id and status = 'active'
   for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '填报记录不存在或已取消');
  end if;

  select * into v_t from public.challenge_task where id = v_s.challenge_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '对应挑战不存在');
  end if;

  select coalesce(array_agg((e#>>'{}')::int), '{}')
    into v_removed
    from jsonb_array_elements(coalesce(v_s.levels, '[]'::jsonb)) e
   where (e#>>'{}') ~ '^-?[0-9]+$';

  select coalesce(array_agg((e#>>'{}')::int), '{}')
    into v_done
    from jsonb_array_elements(coalesce(v_t.done_levels, '[]'::jsonb)) e
   where (e#>>'{}') ~ '^-?[0-9]+$';
  v_newdone := array(
    select distinct x from unnest(v_done) x
     where not (x = any(v_removed))
     order by 1
  );
  v_done_cnt := cardinality(v_newdone);
  v_total := (select count(*)::int from jsonb_array_elements(coalesce(v_t.levels, '[]'::jsonb)));

  v_col := case v_t.dim
             when 'de'  then 'xp_de'
             when 'zhi' then 'xp_zhi'
             when 'ti'  then 'xp_ti'
             when 'mei' then 'xp_mei'
             when 'lao' then 'xp_lao'
             else 'xp_zhi'
           end;

  -- 逐档处理：记录器里仍为 awarded 的才回退；已 revoked（教师已回退）直接跳过
  foreach v_lv_num in array v_removed loop
    v_lv_key := v_lv_num::text;
    select * into v_l from public.score_ledger
     where class = v_s.class and student_name = v_s.student_name
       and source_type = 'challenge_task' and source_id = v_t.id::text
       and level_key = v_lv_key
     for update;

    if found then
      if v_l.status = 'awarded' then
        v_rev := public.score_ledger_revoke_internal(v_l.id, '取消填报', null, '回退·取消填报·');
        v_refund := v_refund + coalesce((v_rev ->> 'refunded')::int, 0);
      end if;
    else
      -- 旧数据兜底（无记录器）：按档位方案回退，写负向流水（不删除原正向流水）
      select coalesce((a ->> 1)::int, 0)
        into v_one
        from jsonb_array_elements(coalesce(v_t.levels, '[]'::jsonb)) a
       where (a ->> 0) = v_lv_key
       limit 1;
      if coalesce(v_one, 0) > 0 then
        v_real := public.star_adjust_xp(v_s.class, v_s.student_name, -v_one);
        if coalesce(v_real, 0) < 0 then
          if v_t.dim in ('de', 'zhi', 'ti', 'mei', 'lao') then
            execute format(
              'update public.student_info set %I = greatest(0, coalesce(%I, 0) + $1) where class = $2 and student_name = $3',
              v_col, v_col
            ) using v_real, v_s.class, v_s.student_name;
          end if;
          insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
          values (v_s.class, v_s.student_name, 'challenge', v_sub_id,
                  '回退·取消填报·' || coalesce(nullif(btrim(v_t.title), ''), '挑战任务') || '·' || v_lv_key || '档',
                  v_t.dim, v_real, public.xp_today())
          on conflict (source, ref_id, label) do nothing;
          v_refund := v_refund + abs(v_real);
        end if;
      end if;
    end if;
  end loop;

  -- 写 done_levels → 触发器会把仍为 awarded 的被移除档位标记 revoked（此处通常已是 no-op）
  update public.challenge_task
     set done_levels = to_jsonb(v_newdone),
         max_level = coalesce((select max(x) from unnest(v_newdone) x), 0),
         status = case when v_done_cnt >= v_total and v_total > 0 then 'done'
                       else 'pending' end
   where id = v_t.id;

  update public.challenge_submission
     set status = 'cancelled'
   where id = p_submission_id;

  select level into v_lv from public.student_info
   where class = v_s.class and student_name = v_s.student_name;

  return jsonb_build_object(
    'ok', true, 'refund_xp', v_refund, 'level', v_lv,
    'removed_levels', to_jsonb(v_removed),
    'done_count', v_done_cnt, 'total_count', v_total,
    'status', case when v_done_cnt >= v_total and v_total > 0 then 'done' else 'pending' end
  );
end;
$$;

revoke execute on function public.cancel_challenge_submission(uuid) from public, anon;
grant  execute on function public.cancel_challenge_submission(uuid) to authenticated;

-- ------------------------------------------------------------
-- 3. 删除挑战任务：按记录器逐档回退并标记 revoked
-- ------------------------------------------------------------
create or replace function public.delete_challenge_task(p_task_id uuid)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_t         public.challenge_task%rowtype;
  v_l         public.score_ledger%rowtype;
  v_rev       jsonb;
  v_refund    int := 0;
  v_has_ledger boolean := false;
  v_gain      int := 0;
  v_real      int := 0;
  v_lv        int;
begin
  select * into v_t from public.challenge_task where id = p_task_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', '挑战不存在或已删除');
  end if;

  select exists(
    select 1 from public.score_ledger l
     where l.class = v_t.class and l.student_name = v_t.student_name
       and l.source_type = 'challenge_task' and l.source_id = v_t.id::text
  ) into v_has_ledger;

  if v_has_ledger then
    -- 记录器闭环：只回退仍为 awarded 的档位；已回退的不再重复扣分
    for v_l in
      select * from public.score_ledger
       where class = v_t.class and student_name = v_t.student_name
         and source_type = 'challenge_task' and source_id = v_t.id::text
         and status = 'awarded'
       order by created_at
       for update
    loop
      v_rev := public.score_ledger_revoke_internal(v_l.id, '删除挑战任务', null, '回退·删除挑战任务·');
      v_refund := v_refund + coalesce((v_rev ->> 'refunded')::int, 0);
    end loop;
  else
    -- 旧数据兜底（无记录器）：沿用原逻辑按有效填报额回退
    select coalesce(sum(cs.xp), 0) into v_gain
      from public.challenge_submission cs
     where cs.challenge_id = p_task_id and cs.status = 'active';
    if v_gain > 0 then
      v_real := public.star_adjust_xp(v_t.class, v_t.student_name, -v_gain);
      v_refund := abs(coalesce(v_real, 0));
    end if;
    delete from public.xp_log
     where source = 'challenge'
       and ref_id in (select id from public.challenge_submission where challenge_id = p_task_id);
  end if;

  delete from public.challenge_task where id = p_task_id;

  select level into v_lv from public.student_info
   where class = v_t.class and student_name = v_t.student_name;

  return jsonb_build_object('ok', true, 'refund_xp', v_refund, 'level', v_lv);
end;
$$;

revoke execute on function public.delete_challenge_task(uuid) from public, anon;
grant  execute on function public.delete_challenge_task(uuid) to authenticated;

-- delete_challenge_tasks 在 83 号中逐条调用 delete_challenge_task，无需改写；
-- 这里只确保其权限保持仅教师可调用（防止旧库仍残留 anon 授权）
do $$
begin
  if to_regprocedure('public.delete_challenge_tasks(jsonb)') is not null then
    execute 'revoke execute on function public.delete_challenge_tasks(jsonb) from public, anon';
    execute 'grant execute on function public.delete_challenge_tasks(jsonb) to authenticated';
  end if;
end $$;

-- ------------------------------------------------------------
-- 4. 取消值日完成：走统一扣分（含累计获得/班级经验）+ 记录器回退
-- ------------------------------------------------------------
create or replace function public.cancel_duty_done(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g      jsonb := public.shop_admin_guard();
  v_row    public.duty_done%rowtype;
  v_l      public.score_ledger%rowtype;
  v_rev    jsonb;
  v_refund int := 0;
  v_real   int := 0;
  v_new    int := 0;
  v_lv     int := 1;
  v_col    text;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into v_row from public.duty_done where id = p_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_record');
  end if;

  select * into v_l from public.score_ledger
   where class = v_row.class and student_name = v_row.student_name
     and source_type = 'duty' and source_id = v_row.slot_id::text
     and level_key = 'done'
   for update;

  if found then
    if v_l.status = 'awarded' then
      v_rev := public.score_ledger_revoke_internal(v_l.id, '取消值日', null, '回退·取消值日·');
      v_refund := coalesce((v_rev ->> 'refunded')::int, 0);
    end if;
  else
    -- 旧数据兜底（无记录器）
    if coalesce(v_row.xp, 0) > 0 then
      v_real := public.star_adjust_xp(v_row.class, v_row.student_name, -v_row.xp);
      if coalesce(v_real, 0) < 0 then
        if v_row.dim in ('de', 'zhi', 'ti', 'mei', 'lao') then
          v_col := 'xp_' || v_row.dim;
          execute format(
            'update public.student_info set %I = greatest(0, coalesce(%I, 0) + $1) where class = $2 and student_name = $3',
            v_col, v_col
          ) using v_real, v_row.class, v_row.student_name;
        end if;
        insert into public.xp_log (class, student_name, source, ref_id, label, dim, xp, record_date)
        values (v_row.class, v_row.student_name, 'duty', v_row.id,
                '回退·取消值日·' || coalesce(nullif(btrim(v_row.item_name), ''), '值日'),
                v_row.dim, v_real, public.xp_today())
        on conflict (source, ref_id, label) do nothing;
        v_refund := abs(v_real);
      end if;
    end if;
  end if;

  delete from public.duty_done where id = p_id;

  select coalesce(xp, 0), coalesce(level, 1) into v_new, v_lv
    from public.student_info
   where class = v_row.class and student_name = v_row.student_name;

  return jsonb_build_object('ok', true, 'student', v_row.student_name,
                            'item', v_row.item_name, 'xp', v_refund,
                            'xp_original', coalesce(v_row.xp, 0),
                            'xp_now', coalesce(v_new, 0), 'level', coalesce(v_lv, 1));
end;
$$;

revoke execute on function public.cancel_duty_done(uuid) from public, anon;
grant  execute on function public.cancel_duty_done(uuid) to authenticated;

-- ------------------------------------------------------------
-- 5. 学生端挑战任务列表（带作废档位 void_levels）
-- ------------------------------------------------------------
create or replace function public.get_student_challenge_tasks(
  p_class text,
  p_student text
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_cls  text := btrim(coalesce(p_class, ''));
  v_stu  text := btrim(coalesce(p_student, ''));
  v_rows jsonb := '[]'::jsonb;
begin
  if v_cls = '' or v_stu = '' then
    return jsonb_build_object('ok', true, 'rows', v_rows);
  end if;

  select coalesce(jsonb_agg(x order by x ->> 'task_date' desc), '[]'::jsonb)
    into v_rows
    from (
      select jsonb_build_object(
        'id', t.id,
        'status', t.status,
        'title', t.title,
        'dim', t.dim,
        'levels', t.levels,
        'done_levels', t.done_levels,
        'task_date', t.task_date,
        'void_levels', coalesce((
          select jsonb_agg(l.level_key order by l.level_key)
            from public.score_ledger l
           where l.class = t.class and l.student_name = t.student_name
             and l.source_type = 'challenge_task' and l.source_id = t.id::text
             and l.status = 'revoked' and l.level_key ~ '^[0-9]+$'
        ), '[]'::jsonb)
      ) as x
        from public.challenge_task t
       where t.class = v_cls and t.student_name = v_stu
         and t.status <> 'cancelled'
    ) s;

  return jsonb_build_object('ok', true, 'rows', v_rows);
end;
$$;

revoke execute on function public.get_student_challenge_tasks(text, text) from public;
grant  execute on function public.get_student_challenge_tasks(text, text) to anon, authenticated;

notify pgrst, 'reload schema';
