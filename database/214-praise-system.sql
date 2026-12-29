-- ============================================================================
-- 214 · 班级夸夸纸条系统（教师端唯一入口 / 匿名同学与老师两类身份 / 信封提醒 / 星光加分与撤回回退）
-- ----------------------------------------------------------------------------
-- 需求口径（2026-12-29 确认）：
--   1. 只有登录教师能写纸条（RPC 校验 auth.uid()），学生端无法绕过直接发或给自己加分。
--      老师多选学生群发同一张纸条；来源身份二选一：「来自老师」（可填称呼，留空显示「来自老师」）
--      或「来自匿名同学」（不显示执笔人）。
--   2. 内容自由手写 + 可选快捷模板（模板存数据库，老师共享增删）。
--   3. 发送时由老师自由填非负整数加分（0 即不加）；沿用现有星光真源
--      （star_adjust_xp + xp_log，含班级经验/等级与宠物能量同步）。
--   4. 学生个人主页「📩 夸夸信封 + 未读角标」：点开即已读归零；可按来源抬头与配色区分；
--      可删单条、可清空全部（均二次确认），删除只清学生自己的展示，教师后台保留记录并标「已删」，
--      已加星光不回退。
--   5. 班级宣传栏并入现有顶部轮播，按时间顺序与公告/值日混排，文案只报名字：
--      1 人「王五收到一条夸夸」，2 人「王五、李四收到一条夸夸」，≥3 人「王五、李四等 3 人各收到一条夸夸」。
--   6. 教师端历史按学生 + 日期 + 身份 + 删除状态筛选，显示已读/已删与删除时间；
--      可撤回纸条：学生端同步消失、宣传栏对应播报撤掉、星光按 xp_log 负流水同步回退。
--   7. 离线：学生端读 Offline 缓存；教师端沿用教师离线队列，联网后自动同步。
--
-- 幂等：可整段重跑；不删改既有纸条数据。
-- 执行位置：Supabase Dashboard → SQL Editor（整段 Run）。
-- ============================================================================

-- 0. 前置检查 ----------------------------------------------------------------
do $$
begin
  if to_regclass('public.student_info') is null or to_regclass('public.xp_log') is null
     or to_regprocedure('public.star_adjust_xp(text,text,int)') is null
     or to_regprocedure('public.xp_today()') is null then
    raise exception '缺少 student_info / xp_log / star_adjust_xp / xp_today，请先确认 137 / 208 已执行';
  end if;
end $$;

-- A. 表结构 ------------------------------------------------------------------
-- 一次群发 = 1 条 praise_note + N 条 praise_delivery（每人独立已读/删除/加分状态）
create table if not exists public.praise_note (
  id               uuid primary key default gen_random_uuid(),
  class            text not null,
  sender_role      text not null check (sender_role in ('teacher', 'anonymous_classmate')),
  sender_title     text not null default '',
  content          text not null,
  xp_award         int not null default 0 check (xp_award >= 0 and xp_award <= 1000),
  created_by       uuid,
  created_at       timestamptz not null default now(),
  revoked_at       timestamptz,
  revoked_by       uuid
);
create index if not exists praise_note_class_created_idx
  on public.praise_note (class, created_at desc) where revoked_at is null;

create table if not exists public.praise_delivery (
  id          uuid primary key default gen_random_uuid(),
  note_id     uuid not null references public.praise_note(id) on delete cascade,
  class       text not null,
  receiver    text not null,
  read_at     timestamptz,
  deleted_at  timestamptz,
  deleted_by  text,
  xp_granted  int not null default 0,
  unique (note_id, receiver)
);
create index if not exists praise_delivery_receiver_idx
  on public.praise_delivery (class, receiver) where deleted_at is null;
create index if not exists praise_delivery_note_idx on public.praise_delivery (note_id);

create table if not exists public.praise_template (
  id         uuid primary key default gen_random_uuid(),
  content    text not null,
  sort_order int not null default 0,
  enabled    boolean not null default true,
  created_by uuid,
  created_at timestamptz not null default now()
);

comment on table public.praise_note is '夸夸纸条主表（214）：登录教师发出，一条可对应多名学生';
comment on table public.praise_delivery is '夸夸纸条投递表：每名学生独立已读/删除/星光状态';
comment on table public.praise_template is '快捷夸夸模板（教师共享维护）';

-- B. RLS：表不直接授权，全部经下方 RPC 读写 -----------------------------------
alter table public.praise_note enable row level security;
alter table public.praise_delivery enable row level security;
alter table public.praise_template enable row level security;
revoke all on table public.praise_note, public.praise_delivery, public.praise_template from anon, authenticated;

-- 预置快捷模板（首次执行写入；重跑不覆盖老师已改内容）
insert into public.praise_template(content, sort_order)
select v.content, v.sort_order
from (values
  ('今天上课特别专注，眼睛亮亮的，老师为你点赞！', 1),
  ('主动帮助同学，热心又贴心，是我们班的小榜样。', 2),
  ('作业写得认真又整洁，进步看得见！', 3),
  ('朗读声音响亮、有感情，大家都听得很认真。', 4),
  ('值日不怕脏不怕累，把教室收拾得干干净净。', 5),
  ('遇到问题不放弃，坚持到底，真棒！', 6),
  ('今天发言很积极，想法说得又清楚又有条理。', 7),
  ('待人文明有礼，字迹也越来越漂亮，继续保持！', 8)
) as v(content, sort_order)
where not exists (select 1 from public.praise_template);

-- C. 内部辅助：在册学生且非测试生 ---------------------------------------------
create or replace function public.praise_valid_student(p_class text, p_name text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.student_info i
     where btrim(i.class) = btrim(p_class)
       and btrim(i.student_name) = btrim(p_name)
       and coalesce(i.is_test, false) = false
  );
$$;

-- D. 快捷模板：读取 / 增删 ----------------------------------------------------
create or replace function public.praise_templates()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', t.id, 'content', t.content, 'sort_order', t.sort_order
  ) order by t.sort_order, t.created_at), '[]'::jsonb)
    from public.praise_template t
   where t.enabled;
$$;

create or replace function public.praise_template_save(
  p_content text,
  p_id uuid default null,
  p_delete boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_content text := btrim(coalesce(p_content, ''));
  v_id uuid;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'reason', 'teacher_only');
  end if;
  if p_delete then
    if p_id is null then
      return jsonb_build_object('ok', false, 'reason', 'bad_id');
    end if;
    update public.praise_template set enabled = false where id = p_id;
    return jsonb_build_object('ok', true, 'deleted', true);
  end if;
  if v_content = '' or char_length(v_content) > 300 then
    return jsonb_build_object('ok', false, 'reason', 'bad_content', 'msg', '模板内容请控制在 300 字内');
  end if;
  if p_id is not null then
    update public.praise_template
       set content = v_content, sort_order = sort_order, created_by = auth.uid()
     where id = p_id and enabled;
    if found then
      return jsonb_build_object('ok', true, 'id', p_id, 'updated', true);
    end if;
  end if;
  insert into public.praise_template(content, sort_order, created_by, enabled)
  values (v_content, coalesce((select max(sort_order) + 1 from public.praise_template), 1), auth.uid(), true)
  returning id into v_id;
  return jsonb_build_object('ok', true, 'id', v_id, 'content', v_content);
end;
$$;

-- E. 发送夸夸纸条（仅登录教师；多选学生群发；加分走星光真源） -------------------
create or replace function public.praise_send(
  p_class text,
  p_students text[],
  p_role text,
  p_content text,
  p_title text default '',
  p_xp_award int default 0
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_class   text := btrim(coalesce(p_class, ''));
  v_role    text := case when p_role = 'anonymous_classmate' then 'anonymous_classmate' else 'teacher' end;
  v_title   text := btrim(coalesce(p_title, ''));
  v_content text := btrim(coalesce(p_content, ''));
  v_award   int  := coalesce(p_xp_award, 0);
  v_note_id uuid;
  v_stu     text;
  v_del_id  uuid;
  v_cnt     int := 0;
  v_seen    text[] := array[]::text[];
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'reason', 'teacher_only', 'msg', '只有登录教师可以发送夸夸纸条');
  end if;
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'bad_class', 'msg', '请选择班级');
  end if;
  if v_content = '' or char_length(v_content) > 300 then
    return jsonb_build_object('ok', false, 'reason', 'bad_content', 'msg', '夸夸内容不能为空且不超过 300 字');
  end if;
  if v_role = 'teacher' and char_length(v_title) > 20 then
    return jsonb_build_object('ok', false, 'reason', 'bad_title', 'msg', '称呼请控制在 20 字以内');
  end if;
  if v_award < 0 or v_award > 1000 then
    return jsonb_build_object('ok', false, 'reason', 'bad_award', 'msg', '加分须为 0~1000 的整数');
  end if;
  if p_students is null or coalesce(array_length(p_students, 1), 0) = 0 then
    return jsonb_build_object('ok', false, 'reason', 'no_student', 'msg', '请至少选一位学生');
  end if;

  -- 去重并校验所有收件人：须同班在册、非测试学生
  foreach v_stu in array p_students loop
    v_stu := btrim(coalesce(v_stu, ''));
    if v_stu = '' then continue; end if;
    if v_stu = any(v_seen) then continue; end if;
    if not public.praise_valid_student(v_class, v_stu) then
      return jsonb_build_object('ok', false, 'reason', 'bad_student', 'msg', '「' || v_stu || '」不在本班有效名单中');
    end if;
    v_seen := array_append(v_seen, v_stu);
  end loop;
  if coalesce(array_length(v_seen, 1), 0) = 0 then
    return jsonb_build_object('ok', false, 'reason', 'no_student', 'msg', '请至少选一位学生');
  end if;

  insert into public.praise_note(class, sender_role, sender_title, content, xp_award, created_by)
  values (v_class, v_role, case when v_role = 'teacher' then v_title else '' end,
          v_content, v_award, auth.uid())
  returning id into v_note_id;

  foreach v_stu in array v_seen loop
    insert into public.praise_delivery(note_id, class, receiver, xp_granted)
    values (v_note_id, v_class, v_stu, 0)
    returning id into v_del_id;

    if v_award > 0 then
      -- 沿用现有星光真源：xp / 等级 / 钱包累计 / 班级经验 / 宠物能量同步
      perform public.star_adjust_xp(v_class, v_stu, v_award);
      -- 流水以 delivery.id 为 ref_id，唯一键 (source, ref_id, label) 保证幂等
      insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
      values (v_class, v_stu, 'praise', v_del_id, '夸夸纸条', null, v_award, public.xp_today());
      update public.praise_delivery set xp_granted = v_award where id = v_del_id;
    end if;
    v_cnt := v_cnt + 1;
  end loop;

  return jsonb_build_object('ok', true, 'note_id', v_note_id,
    'count', v_cnt, 'students', to_jsonb(v_seen), 'xp_award', v_award);
end;
$$;

-- F. 学生信封（免登录点名字口径；仅读本人、未删、未撤回） -----------------------
create or replace function public.praise_inbox(
  p_class text,
  p_student text
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_stu   text := btrim(coalesce(p_student, ''));
  v_notes jsonb;
begin
  if v_class = '' or v_stu = '' or not public.praise_valid_student(v_class, v_stu) then
    return jsonb_build_object('ok', false, 'reason', 'bad_student');
  end if;
  select coalesce(jsonb_agg(x order by x->>'created_at' desc, x->>'id' desc), '[]'::jsonb)
    into v_notes
    from (
      select jsonb_build_object(
        'id', d.id, 'note_id', n.id,
        'sender_role', n.sender_role,
        'sender_title', case when n.sender_role = 'teacher' then
          case when n.sender_title = '' then '来自老师' else '来自' || n.sender_title end
          else '来自匿名同学' end,
        'content', n.content,
        'xp_award', d.xp_granted,
        'created_at', n.created_at,
        'read_at', d.read_at
      ) as x
      from public.praise_delivery d
      join public.praise_note n on n.id = d.note_id
      where btrim(d.class) = v_class and btrim(d.receiver) = v_stu
        and d.deleted_at is null and n.revoked_at is null
      order by n.created_at desc, d.id desc
      limit 200
    ) t;
  return jsonb_build_object(
    'ok', true,
    'unread', (select count(*)::int from public.praise_delivery d
                join public.praise_note n on n.id = d.note_id
                where btrim(d.class) = v_class and btrim(d.receiver) = v_stu
                  and d.deleted_at is null and n.revoked_at is null and d.read_at is null),
    'total', jsonb_array_length(v_notes),
    'notes', v_notes
  );
end;
$$;

-- G. 已读（点开信封即归零；可指定 ids，默认全部标已读） ------------------------
create or replace function public.praise_mark_read(
  p_class text,
  p_student text,
  p_delivery_ids uuid[] default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_stu   text := btrim(coalesce(p_student, ''));
  v_cnt   int;
begin
  if v_class = '' or v_stu = '' or not public.praise_valid_student(v_class, v_stu) then
    return jsonb_build_object('ok', false, 'reason', 'bad_student');
  end if;
  update public.praise_delivery d
     set read_at = now()
    from public.praise_note n
   where d.note_id = n.id
     and btrim(d.class) = v_class and btrim(d.receiver) = v_stu
     and d.deleted_at is null and n.revoked_at is null and d.read_at is null
     and (p_delivery_ids is null or d.id = any(p_delivery_ids));
  get diagnostics v_cnt = row_count;
  return jsonb_build_object('ok', true, 'marked', v_cnt, 'unread', 0);
end;
$$;

-- H. 学生删除展示（单条 / 清空全部；不动星光、不动他人、不动教师后台记录） ------
create or replace function public.praise_delete_delivery(
  p_class text,
  p_student text,
  p_delivery_id uuid default null,
  p_all boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_stu   text := btrim(coalesce(p_student, ''));
  v_cnt   int;
begin
  if v_class = '' or v_stu = '' or not public.praise_valid_student(v_class, v_stu) then
    return jsonb_build_object('ok', false, 'reason', 'bad_student');
  end if;
  if not p_all and p_delivery_id is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_id');
  end if;
  update public.praise_delivery
     set deleted_at = now(), deleted_by = v_stu
   where btrim(class) = v_class and btrim(receiver) = v_stu
     and deleted_at is null
     and (p_all or id = p_delivery_id);
  get diagnostics v_cnt = row_count;
  return jsonb_build_object('ok', true, 'deleted', v_cnt);
end;
$$;

-- I. 班级宣传栏播报段（按时间顺序；只报名字不带内容/身份；老师撤回即消失） ------
create or replace function public.praise_broadcast(
  p_class text,
  p_limit int default 30
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_lim   int  := least(greatest(coalesce(p_limit, 30), 1), 100);
  v_out   jsonb;
begin
  if v_class = '' then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'at', created_at, 'text', txt) order by created_at, id), '[]'::jsonb)
    into v_out
    from (
      select n.id, n.created_at,
        case
          when array_length(names, 1) = 1 then names[1] || '收到一条夸夸'
          when array_length(names, 1) = 2 then names[1] || '、' || names[2] || '收到一条夸夸'
          else names[1] || '、' || names[2] || '等 ' || array_length(names, 1) || ' 人各收到一条夸夸'
        end as txt
      from (
        select n.id, n.created_at,
               array_agg(d.receiver order by d.receiver) as names
          from public.praise_note n
          join public.praise_delivery d on d.note_id = n.id
         where btrim(n.class) = v_class and n.revoked_at is null
         group by n.id, n.created_at
      ) n
      order by n.created_at desc
      limit v_lim
    ) t;
  return v_out;
end;
$$;

-- J. 教师后台历史（按学生 + 日期 + 身份 + 删除状态筛选） ------------------------
create or replace function public.praise_history(
  p_class text,
  p_student text default null,
  p_date date default null,
  p_role text default null,
  p_del_status text default null,
  p_limit int default 100
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_stu   text := btrim(coalesce(p_student, ''));
  v_lim   int  := least(greatest(coalesce(p_limit, 100), 1), 300);
  v_out   jsonb;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'reason', 'teacher_only');
  end if;
  select coalesce(jsonb_agg(t.row_obj order by t.created_at desc, t.id desc), '[]'::jsonb)
    into v_out
    from (
      select n.id, n.created_at,
             jsonb_build_object(
               'note_id', n.id, 'created_at', n.created_at,
               'sender_role', n.sender_role, 'sender_title', n.sender_title,
               'content', n.content, 'xp_award', n.xp_award,
               'revoked_at', n.revoked_at,
               'receivers', r.receivers
             ) as row_obj
        from public.praise_note n
        join lateral (
          select coalesce(jsonb_agg(jsonb_build_object(
            'delivery_id', d.id, 'receiver', d.receiver, 'read_at', d.read_at,
            'deleted_at', d.deleted_at, 'deleted_by', d.deleted_by,
            'xp_granted', d.xp_granted
          ) order by d.receiver), '[]'::jsonb) as receivers
            from public.praise_delivery d
           where d.note_id = n.id
             and (v_stu = '' or btrim(d.receiver) = v_stu)
             and (coalesce(p_del_status, 'all') = 'all'
                  or (coalesce(p_del_status, 'all') = 'deleted' and d.deleted_at is not null)
                  or (coalesce(p_del_status, 'all') = 'active' and d.deleted_at is null))
        ) r on true
       where btrim(n.class) = v_class
         and (p_role is null or p_role = '' or p_role = 'all' or n.sender_role = p_role)
         and (p_date is null or (n.created_at at time zone 'Asia/Shanghai')::date = p_date)
         and jsonb_array_length(r.receivers) > 0
       order by n.created_at desc, n.id desc
       limit v_lim
    ) t;
  return jsonb_build_object('ok', true, 'notes', v_out);
end;
$$;

-- K. 教师撤回纸条（学生端同步消失 + 播报撤掉 + 星光按 xp_log 负流水回退） ------
create or replace function public.praise_revoke(p_note_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_note   public.praise_note%rowtype;
  v_d      record;
  v_before int;
  v_after  int;
  v_refund int := 0;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'reason', 'teacher_only');
  end if;
  select * into v_note from public.praise_note where id = p_note_id and revoked_at is null;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'not_found');
  end if;

  update public.praise_note set revoked_at = now(), revoked_by = auth.uid() where id = p_note_id;

  for v_d in
    select * from public.praise_delivery where note_id = p_note_id and xp_granted > 0 for update
  loop
    select coalesce(xp, 0) into v_before from public.student_info
     where btrim(class) = btrim(v_d.class) and btrim(student_name) = btrim(v_d.receiver);
    perform public.star_adjust_xp(v_d.class, v_d.receiver, -v_d.xp_granted);
    select coalesce(xp, 0) into v_after from public.student_info
     where btrim(class) = btrim(v_d.class) and btrim(student_name) = btrim(v_d.receiver);
    insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
    values (v_d.class, v_d.receiver, 'praise_revoke', v_d.id, '撤回夸夸纸条', null,
            -v_d.xp_granted, public.xp_today())
    on conflict (source, ref_id, label) do nothing;
    if to_regclass('public.xp_adjust_audit') is not null then
      insert into public.xp_adjust_audit(class, student_name, xp_before, xp_after, delta, reason, operator_uid)
      values (v_d.class, v_d.receiver, v_before, v_after, -v_d.xp_granted,
              '撤回夸夸纸条', auth.uid());
    end if;
    v_refund := v_refund + v_d.xp_granted;   -- 必须在清零前累加
    update public.praise_delivery set xp_granted = 0 where id = v_d.id;
  end loop;

  return jsonb_build_object('ok', true, 'note_id', p_note_id, 'refunded_count', v_refund);
end;
$$;

-- L. 授权 ---------------------------------------------------------------------
revoke all on function public.praise_valid_student(text, text) from public, anon, authenticated;
revoke all on function public.praise_templates() from public;
revoke all on function public.praise_template_save(text, uuid, boolean) from public, anon;
revoke all on function public.praise_send(text, text[], text, text, text, int) from public, anon;
revoke all on function public.praise_history(text, text, date, text, text, int) from public, anon;
revoke all on function public.praise_revoke(uuid) from public, anon;
revoke all on function public.praise_inbox(text, text) from public;
revoke all on function public.praise_mark_read(text, text, uuid[]) from public;
revoke all on function public.praise_delete_delivery(text, text, uuid, boolean) from public;
revoke all on function public.praise_broadcast(text, int) from public;

grant execute on function public.praise_templates() to authenticated;
grant execute on function public.praise_template_save(text, uuid, boolean) to authenticated;
grant execute on function public.praise_send(text, text[], text, text, text, int) to authenticated;
grant execute on function public.praise_history(text, text, date, text, text, int) to authenticated;
grant execute on function public.praise_revoke(uuid) to authenticated;
grant execute on function public.praise_inbox(text, text) to anon, authenticated;
grant execute on function public.praise_mark_read(text, text, uuid[]) to anon, authenticated;
grant execute on function public.praise_delete_delivery(text, text, uuid, boolean) to anon, authenticated;
grant execute on function public.praise_broadcast(text, int) to anon, authenticated;

notify pgrst, 'reload schema';

-- M. 自检（只读）--------------------------------------------------------------
select
  to_regclass('public.praise_note') is not null as note_table,
  to_regclass('public.praise_delivery') is not null as delivery_table,
  to_regclass('public.praise_template') is not null as template_table,
  to_regprocedure('public.praise_send(text,text[],text,text,text,integer)') is not null as send_rpc,
  has_function_privilege('anon', 'public.praise_send(text,text[],text,text,text,integer)', 'execute') as anon_can_send_should_be_false,
  has_function_privilege('authenticated', 'public.praise_send(text,text[],text,text,text,integer)', 'execute') as teacher_can_send,
  (select count(*)::int from public.praise_template where enabled) as templates;
