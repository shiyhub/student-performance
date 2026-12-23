-- ============================================================
-- 185-parent-cred-lock-home-notes.sql
-- 家长端：凭据校验统一（所有查询 RPC 都走 5 次失败锁 15 分钟）
--   P1 所有查询 RPC 先经 parent_cred_check（含失败计数/锁定），堵住绕锁枚举
--   P2 不再把凭据（出生日期/6位密码）写进 home_note.parent_name，并清洗历史
--   P3 留言线程 RPC 同时支持 出生日期 / access_code（与 31/38 口径一致）
--   P4 add_home_note 日期限制在 [今天-7天, 今天]
-- 可重复执行（幂等）。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 统一凭据校验（内部函数，供各家长查询 RPC 调用）
--    返回 {ok:true} / {ok:false, reason:'no_student'|'locked'|'no_birth'}
-- ------------------------------------------------------------
create or replace function public.parent_cred_check(
  p_class text, p_student text, p_birth text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_sid uuid;
  v_fails int;
  v_locked_at timestamptz;
begin
  select id, code_fails, code_locked_at into v_sid, v_fails, v_locked_at
    from public.student_info s
   where btrim(lower(s.class)) = btrim(lower(coalesce(p_class, '')))
     and btrim(lower(s.student_name)) = btrim(lower(coalesce(p_student, '')))
   limit 1
   for update;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  if v_locked_at is not null and v_locked_at > now() - interval '15 minutes' then
    return jsonb_build_object('ok', false, 'reason', 'locked');
  end if;
  if v_locked_at is not null then
    update public.student_info set code_locked_at = null, code_fails = 0 where id = v_sid;
    v_fails := 0;
  end if;

  if btrim(coalesce(p_birth, '')) <> '' and exists (
    select 1 from public.student_info s
     where s.id = v_sid
       and (
         btrim(coalesce(s.birth_date, '')) = btrim(p_birth)
         or (btrim(coalesce(s.access_code, '')) <> ''
             and btrim(s.access_code) = btrim(p_birth))
       )
  ) then
    if coalesce(v_fails, 0) <> 0 or v_locked_at is not null then
      update public.student_info set code_fails = 0, code_locked_at = null where id = v_sid;
    end if;
    return jsonb_build_object('ok', true);
  end if;

  v_fails := coalesce(v_fails, 0) + 1;
  if v_fails >= 5 then
    update public.student_info set code_fails = v_fails, code_locked_at = now() where id = v_sid;
    return jsonb_build_object('ok', false, 'reason', 'locked');
  end if;
  update public.student_info set code_fails = v_fails where id = v_sid;
  return jsonb_build_object('ok', false, 'reason', 'no_birth');
end;
$$;

revoke execute on function public.parent_cred_check(text, text, text)
  from public, anon, authenticated;

-- verify_parent 直接复用统一校验
create or replace function public.verify_parent(
  p_class text, p_student text, p_birth text
) returns jsonb
language sql
security definer
set search_path to 'public'
as $$
  select public.parent_cred_check(p_class, p_student, p_birth);
$$;
revoke execute on function public.verify_parent(text, text, text) from public;
grant execute on function public.verify_parent(text, text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 1. 家长查询 RPC：统一先校验（不再各自直比凭据）
-- ------------------------------------------------------------
create or replace function public.get_student_records(
  p_class text, p_student text, p_birth text
)
returns table (
  id uuid, student_name text, class text, record_date date,
  self_evaluation smallint, behavior jsonb, teacher_comment text, create_at timestamptz
)
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if coalesce((public.parent_cred_check(p_class, p_student, p_birth) ->> 'ok')::boolean, false) is not true then
    return;
  end if;
  return query
    select r.id, r.student_name, r.class, r.record_date,
           r.self_evaluation, r.behavior, r.teacher_comment, r.create_at
      from public.daily_record r
     where btrim(lower(r.class)) = btrim(lower(coalesce(p_class, '')))
       and btrim(lower(r.student_name)) = btrim(lower(coalesce(p_student, '')))
    union all
    select a.id, a.student_name, a.class, a.record_date,
           a.self_evaluation, a.behavior, a.teacher_comment, a.create_at
      from public.archive_daily_record a
     where btrim(lower(a.class)) = btrim(lower(coalesce(p_class, '')))
       and btrim(lower(a.student_name)) = btrim(lower(coalesce(p_student, '')))
    order by record_date desc, create_at desc;
end;
$$;
revoke execute on function public.get_student_records(text, text, text) from public;
grant execute on function public.get_student_records(text, text, text) to anon, authenticated;

create or replace function public.get_student_papers(
  p_class text, p_student text, p_birth text
)
returns table (
  id uuid, record_date date, subject text, score numeric, score_text text,
  image_url text, note text, create_at timestamptz
)
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if coalesce((public.parent_cred_check(p_class, p_student, p_birth) ->> 'ok')::boolean, false) is not true then
    return;
  end if;
  return query
    select e.id, e.record_date, e.subject, e.score, e.score_text,
           e.image_url, e.note, e.create_at
      from public.exam_paper e
     where e.class = btrim(coalesce(p_class, ''))
       and e.student_name = btrim(coalesce(p_student, ''))
       and coalesce(e.visible_parent, true)
     order by e.record_date desc, e.create_at desc;
end;
$$;
revoke execute on function public.get_student_papers(text, text, text) from public;
grant execute on function public.get_student_papers(text, text, text) to anon, authenticated;

create or replace function public.get_student_exam_batches(
  p_class text, p_student text, p_birth text
)
returns table (
  batch_id uuid, exam_name text, subject text, exam_date date,
  note text, image_url text, score numeric, create_at timestamptz
)
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if coalesce((public.parent_cred_check(p_class, p_student, p_birth) ->> 'ok')::boolean, false) is not true then
    return;
  end if;
  return query
    select b.id, b.exam_name, b.subject, b.exam_date, b.note, b.image_url,
           s.score, b.create_at
      from public.exam_batch b
      join public.exam_score s on s.batch_id = b.id
     where b.class = btrim(coalesce(p_class, ''))
       and s.student_name = btrim(coalesce(p_student, ''))
       and coalesce(b.visible_parent, true)
     order by b.exam_date desc, b.create_at desc;
end;
$$;
revoke execute on function public.get_student_exam_batches(text, text, text) from public;
grant execute on function public.get_student_exam_batches(text, text, text) to anon, authenticated;

create or replace function public.get_student_tasks(
  p_class text, p_student text, p_birth text, p_days int default 7
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_ok boolean := coalesce((public.parent_cred_check(p_class, p_student, p_birth) ->> 'ok')::boolean, false);
begin
  if not v_ok then
    return jsonb_build_object('ok', false, 'reason', 'mismatch');
  end if;

  return jsonb_build_object(
    'ok', true,
    'tasks', coalesce((
      select jsonb_agg(row_to_json(t)) from (
        select d.task_date, d.title, d.detail,
               coalesce(s.grade, 'none') as grade,
               s.mood_awarded
          from public.daily_task d
          left join public.task_submission s
            on s.task_id = d.id and s.student_name = btrim(p_student)
         where d.class = btrim(p_class)
           and d.task_date >= public.xp_today() - (coalesce(p_days, 7) || ' days')::interval
         order by d.task_date desc, d.create_at desc
      ) t
    ), '[]'::jsonb)
  );
end;
$$;
revoke execute on function public.get_student_tasks(text, text, text, int) from public;
grant execute on function public.get_student_tasks(text, text, text, int) to anon, authenticated;

-- ------------------------------------------------------------
-- 2. 家长留言：不再存凭据（parent_name 固定文案），日期收敛
-- ------------------------------------------------------------
create or replace function public.add_home_note(
  p_class text, p_student text, p_birth text,
  p_content text, p_date date default null
)
returns boolean
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_sid uuid;
  v_content text;
  v_date date;
  v_today date := public.xp_today();
begin
  v_content := nullif(left(btrim(coalesce(p_content, '')), 500), '');
  if v_content is null then
    return false;
  end if;

  if coalesce((public.parent_cred_check(p_class, p_student, p_birth) ->> 'ok')::boolean, false) is not true then
    return false;
  end if;

  v_date := coalesce(p_date, v_today);
  if v_date > v_today or v_date < v_today - 7 then
    return false;
  end if;

  select si.id into v_sid
    from public.student_info si
   where btrim(lower(si.class)) = btrim(lower(coalesce(p_class, '')))
     and btrim(lower(si.student_name)) = btrim(lower(coalesce(p_student, '')))
   limit 1;
  if v_sid is null then
    return false;
  end if;

  insert into public.home_note (student_id, parent_name, content, record_date)
  values (v_sid, '家长', v_content, v_date);

  return true;
end;
$$;
revoke execute on function public.add_home_note(text, text, text, text, date) from public;
grant execute on function public.add_home_note(text, text, text, text, date) to anon, authenticated;

-- 留言线程：支持 出生日期 或 access_code
create or replace function public.add_home_note_reply(
  p_class text, p_student text, p_birth text, p_note_id uuid, p_content text
)
returns boolean
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_sid uuid;
  v_content text;
begin
  v_content := nullif(left(btrim(coalesce(p_content, '')), 500), '');
  if v_content is null then
    return false;
  end if;

  if coalesce((public.parent_cred_check(p_class, p_student, p_birth) ->> 'ok')::boolean, false) is not true then
    return false;
  end if;

  select si.id into v_sid
    from public.student_info si
   where btrim(lower(si.class)) = btrim(lower(coalesce(p_class, '')))
     and btrim(lower(si.student_name)) = btrim(lower(coalesce(p_student, '')))
   limit 1;
  if v_sid is null then
    return false;
  end if;

  if not exists (
    select 1 from public.home_note
     where id = p_note_id and student_id = v_sid
  ) then
    return false;
  end if;

  insert into public.home_note_reply (note_id, sender, content)
  values (p_note_id, 'parent', v_content);

  return true;
end;
$$;
revoke execute on function public.add_home_note_reply(text, text, text, uuid, text) from public;
grant execute on function public.add_home_note_reply(text, text, text, uuid, text) to anon, authenticated;

create or replace function public.get_my_home_notes(
  p_class text, p_student text, p_birth text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_sid uuid;
begin
  if coalesce((public.parent_cred_check(p_class, p_student, p_birth) ->> 'ok')::boolean, false) is not true then
    return jsonb_build_object('ok', false, 'reason', 'mismatch');
  end if;

  select si.id into v_sid
    from public.student_info si
   where btrim(lower(si.class)) = btrim(lower(coalesce(p_class, '')))
     and btrim(lower(si.student_name)) = btrim(lower(coalesce(p_student, '')))
   limit 1;
  if v_sid is null then
    return jsonb_build_object('ok', false, 'reason', 'mismatch');
  end if;

  return jsonb_build_object(
    'ok', true,
    'notes', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id',          hn.id,
          'parent_name', hn.parent_name,
          'content',     hn.content,
          'record_date', hn.record_date,
          'create_at',   hn.create_at,
          'replies', coalesce((
            select jsonb_agg(
              jsonb_build_object(
                'id',        r.id,
                'sender',    r.sender,
                'content',   r.content,
                'create_at', r.create_at
              ) order by r.create_at, r.id
            )
            from public.home_note_reply r
            where r.note_id = hn.id
          ), '[]'::jsonb)
        ) order by hn.create_at desc, hn.id desc
      )
      from public.home_note hn
      where hn.student_id = v_sid
    ), '[]'::jsonb)
  );
end;
$$;
revoke execute on function public.get_my_home_notes(text, text, text) from public;
grant execute on function public.get_my_home_notes(text, text, text) to anon, authenticated;

-- ------------------------------------------------------------
-- 3. 历史数据清洗：parent_name 若等于该生凭据，替换为“家长”
-- ------------------------------------------------------------
update public.home_note hn
   set parent_name = '家长'
  from public.student_info si
 where si.id = hn.student_id
   and hn.parent_name is not null
   and (
     btrim(hn.parent_name) = btrim(si.birth_date)
     or (coalesce(btrim(si.access_code), '') <> '' and btrim(hn.parent_name) = btrim(si.access_code))
   );

notify pgrst, 'reload schema';
