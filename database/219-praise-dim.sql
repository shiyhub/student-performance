-- ============================================================
-- 219-praise-dim.sql  夸夸纸条「加分维度」
--   前置：已执行 214（夸夸纸条）。幂等，可重复执行。
--   口径：
--     1) praise_note 新增 xp_dim（de 德 / zhi 智 / ti 体 / mei 美 / lao 劳；未加分则为 null）
--     2) praise_send 增加第 7 参 p_xp_dim（默认 null→德）：
--        加分 > 0 时同时写 student_info.xp_<dim> 与 xp_log.dim，总星光仍走 star_adjust_xp；
--        加分 = 0 时 xp_dim 存 null，不碰维度。
--     3) praise_revoke 撤回时按同一 xp_dim 扣回 student_info.xp_<dim>，xp_log 负流水同样带 dim。
--     4) praise_inbox / praise_history 返回 xp_dim，学生信封与教师历史都能显示「德育星光」等。
--     5) student_dims（沿用 140 口径）补上带维度的夸夸流水，本周/上周五维与德育之星同步生效。
--     6) 顺手收紧 praise_templates 的 anon 执行权限（自检发现 Supabase 默认授权漏 revoke anon）。
-- ============================================================

alter table public.praise_note add column if not exists xp_dim text;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'praise_note_xp_dim_chk') then
    alter table public.praise_note
      add constraint praise_note_xp_dim_chk
      check (xp_dim is null or xp_dim in ('de','zhi','ti','mei','lao'));
  end if;
end $$;

-- 旧 6 参签名删掉，避免 PostgREST 重载歧义
drop function if exists public.praise_send(text, text[], text, text, text, integer);

create or replace function public.praise_send(
  p_class text,
  p_students text[],
  p_role text,
  p_content text,
  p_title text default '',
  p_xp_award int default 0,
  p_xp_dim text default null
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
  v_dim     text := nullif(btrim(coalesce(p_xp_dim, '')), '');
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
  if v_award > 0 then
    if v_dim is null then v_dim := 'de'; end if;
    if v_dim not in ('de','zhi','ti','mei','lao') then
      return jsonb_build_object('ok', false, 'reason', 'bad_dim', 'msg', '加分维度须为德/智/体/美/劳之一');
    end if;
  else
    v_dim := null;
  end if;
  if p_students is null or coalesce(array_length(p_students, 1), 0) = 0 then
    return jsonb_build_object('ok', false, 'reason', 'no_student', 'msg', '请至少选一位学生');
  end if;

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

  insert into public.praise_note(class, sender_role, sender_title, content, xp_award, xp_dim, created_by)
  values (v_class, v_role, case when v_role = 'teacher' then v_title else '' end,
          v_content, v_award, v_dim, auth.uid())
  returning id into v_note_id;

  foreach v_stu in array v_seen loop
    insert into public.praise_delivery(note_id, class, receiver, xp_granted)
    values (v_note_id, v_class, v_stu, 0)
    returning id into v_del_id;

    if v_award > 0 then
      perform public.star_adjust_xp(v_class, v_stu, v_award);
      update public.student_info set
        xp_de  = greatest(0, coalesce(xp_de,  0) + case when v_dim = 'de'  then v_award else 0 end),
        xp_zhi = greatest(0, coalesce(xp_zhi, 0) + case when v_dim = 'zhi' then v_award else 0 end),
        xp_ti  = greatest(0, coalesce(xp_ti,  0) + case when v_dim = 'ti'  then v_award else 0 end),
        xp_mei = greatest(0, coalesce(xp_mei, 0) + case when v_dim = 'mei' then v_award else 0 end),
        xp_lao = greatest(0, coalesce(xp_lao, 0) + case when v_dim = 'lao' then v_award else 0 end)
      where btrim(class) = v_class and btrim(student_name) = v_stu;
      insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
      values (v_class, v_stu, 'praise', v_del_id, '夸夸纸条', v_dim, v_award, public.xp_today());
      update public.praise_delivery set xp_granted = v_award where id = v_del_id;
    end if;
    v_cnt := v_cnt + 1;
  end loop;

  return jsonb_build_object('ok', true, 'note_id', v_note_id,
    'count', v_cnt, 'students', to_jsonb(v_seen), 'xp_award', v_award, 'xp_dim', v_dim);
end;
$$;

-- 学生信封：返回 xp_dim（旧客户端忽略该字段，兼容）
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
        'xp_dim', case when d.xp_granted > 0 then coalesce(n.xp_dim, null) else null end,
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

-- 教师历史：返回 xp_dim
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
               'content', n.content, 'xp_award', n.xp_award, 'xp_dim', n.xp_dim,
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

-- 撤回：总星光 + 同维度 + xp_log.dim 一起回退
create or replace function public.praise_revoke(p_note_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_note   public.praise_note%rowtype;
  v_d      record;
  v_dim    text;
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
  v_dim := case when v_note.xp_dim in ('de','zhi','ti','mei','lao') then v_note.xp_dim else null end;

  update public.praise_note set revoked_at = now(), revoked_by = auth.uid() where id = p_note_id;

  for v_d in
    select * from public.praise_delivery where note_id = p_note_id and xp_granted > 0 for update
  loop
    select coalesce(xp, 0) into v_before from public.student_info
     where btrim(class) = btrim(v_d.class) and btrim(student_name) = btrim(v_d.receiver);
    perform public.star_adjust_xp(v_d.class, v_d.receiver, -v_d.xp_granted);
    if v_dim is not null then
      update public.student_info set
        xp_de  = greatest(0, coalesce(xp_de,  0) - case when v_dim = 'de'  then v_d.xp_granted else 0 end),
        xp_zhi = greatest(0, coalesce(xp_zhi, 0) - case when v_dim = 'zhi' then v_d.xp_granted else 0 end),
        xp_ti  = greatest(0, coalesce(xp_ti,  0) - case when v_dim = 'ti'  then v_d.xp_granted else 0 end),
        xp_mei = greatest(0, coalesce(xp_mei, 0) - case when v_dim = 'mei' then v_d.xp_granted else 0 end),
        xp_lao = greatest(0, coalesce(xp_lao, 0) - case when v_dim = 'lao' then v_d.xp_granted else 0 end)
      where btrim(class) = btrim(v_d.class) and btrim(student_name) = btrim(v_d.receiver);
    end if;
    select coalesce(xp, 0) into v_after from public.student_info
     where btrim(class) = btrim(v_d.class) and btrim(student_name) = btrim(v_d.receiver);
    insert into public.xp_log(class, student_name, source, ref_id, label, dim, xp, record_date)
    values (v_d.class, v_d.receiver, 'praise_revoke', v_d.id, '撤回夸夸纸条', v_dim,
            -v_d.xp_granted, public.xp_today())
    on conflict (source, ref_id, label) do nothing;
    if to_regclass('public.xp_adjust_audit') is not null then
      insert into public.xp_adjust_audit(class, student_name, xp_before, xp_after, delta, reason, operator_uid)
      values (v_d.class, v_d.receiver, v_before, v_after, -v_d.xp_granted,
              '撤回夸夸纸条', auth.uid());
    end if;
    v_refund := v_refund + v_d.xp_granted;
    update public.praise_delivery set xp_granted = 0 where id = v_d.id;
  end loop;

  return jsonb_build_object('ok', true, 'note_id', p_note_id, 'refunded_count', v_refund);
end;
$$;

-- 五维累计 / 本周（含夸夸带维度流水）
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
  a_de numeric := 0; a_zhi numeric := 0; a_ti numeric := 0; a_mei numeric := 0; a_lao numeric := 0;
  g_de numeric := 1; g_zhi numeric := 1; g_ti numeric := 1; g_mei numeric := 1; g_lao numeric := 1;
  n_de int := 0; n_zhi int := 0; n_ti int := 0; n_mei int := 0; n_lao int := 0;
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
  -- 打卡记录一并计入（打卡不落 daily_record，这里补上）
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
                  else t.xp_value end as xp,
             false as is_praise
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
             l.xp_value as xp,
             false as is_praise
        from public.auto_bonus_log l
       where l.class = v_class
         and l.student_name = v_name
         and l.bonus_date >= v_prev
      union all
      select c.record_date as rd,
             coalesce(nullif(c.dim, ''), 'lao') as dim,
             c.xp as xp,
             false as is_praise
        from public.checkin_log c
       where c.class = v_class
         and c.student_name = v_name
         and c.record_date >= v_prev
      union all
      -- 219：带维度的夸夸纸条（撤回为负流水）也计入本周/上周维度统计
      select l.record_date as rd,
             l.dim as dim,
             l.xp as xp,
             true as is_praise
        from public.xp_log l
       where l.class = v_class
         and l.student_name = v_name
         and l.source in ('praise', 'praise_revoke')
         and l.dim is not null
         and l.record_date >= v_prev
    ) s
   where (s.xp > 0 and not s.is_praise) or (s.is_praise and s.xp <> 0);

  -- 全班同维度均值（不含测试学生）
  select coalesce(avg(coalesce(xp_de, 0)), 0),
         coalesce(avg(coalesce(xp_zhi,0)), 0),
         coalesce(avg(coalesce(xp_ti, 0)), 0),
         coalesce(avg(coalesce(xp_mei,0)), 0),
         coalesce(avg(coalesce(xp_lao,0)), 0)
    into a_de, a_zhi, a_ti, a_mei, a_lao
    from public.student_info
   where class = v_class
     and coalesce(is_test, false) = false;

  select coalesce(weight,1) into g_de  from public.dim_weight where dim = 'de';
  select coalesce(weight,1) into g_zhi from public.dim_weight where dim = 'zhi';
  select coalesce(weight,1) into g_ti  from public.dim_weight where dim = 'ti';
  select coalesce(weight,1) into g_mei from public.dim_weight where dim = 'mei';
  select coalesce(weight,1) into g_lao from public.dim_weight where dim = 'lao';
  g_de  := coalesce(g_de,1);  g_zhi := coalesce(g_zhi,1);
  g_ti  := coalesce(g_ti,1);  g_mei := coalesce(g_mei,1); g_lao := coalesce(g_lao,1);

  n_de  := least(100, greatest(0, round(60.0 * v_de  / greatest(a_de,  20) * g_de )::int));
  n_zhi := least(100, greatest(0, round(60.0 * v_zhi / greatest(a_zhi, 20) * g_zhi)::int));
  n_ti  := least(100, greatest(0, round(60.0 * v_ti  / greatest(a_ti,  20) * g_ti )::int));
  n_mei := least(100, greatest(0, round(60.0 * v_mei / greatest(a_mei, 20) * g_mei)::int));
  n_lao := least(100, greatest(0, round(60.0 * v_lao / greatest(a_lao, 20) * g_lao)::int));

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
    'norm',  jsonb_build_object('de', n_de, 'zhi', n_zhi, 'ti', n_ti, 'mei', n_mei, 'lao', n_lao),
    'dim_avg', jsonb_build_object('de', round(a_de)::int, 'zhi', round(a_zhi)::int,
                                  'ti', round(a_ti)::int, 'mei', round(a_mei)::int,
                                  'lao', round(a_lao)::int),
    'dim_weight', jsonb_build_object('de', g_de, 'zhi', g_zhi, 'ti', g_ti, 'mei', g_mei, 'lao', g_lao),
    'total_sum', v_de + v_zhi + v_ti + v_mei + v_lao,
    'week_sum',  w_de + w_zhi + w_ti + w_mei + w_lao,
    'prev_sum',  p_de + p_zhi + p_ti + p_mei + p_lao,
    'week_start', v_ws,
    'norm_base', 60,
    'norm_floor', 20,
    'top', coalesce(v_top, ''), 'top_xp', coalesce(v_top_xp, 0),
    'prev_top', coalesce(v_ptop, ''), 'prev_xp', coalesce(v_ptop_xp, 0),
    'medal_min', 5
  );
end;
$$;

-- 权限（Supabase 默认会给 anon 授权新函数，统一显式 revoke）
revoke all on function public.praise_send(text, text[], text, text, text, integer, text) from public, anon;
grant execute on function public.praise_send(text, text[], text, text, text, integer, text) to authenticated;
revoke all on function public.praise_inbox(text, text) from public;
grant execute on function public.praise_inbox(text, text) to anon, authenticated;
revoke all on function public.praise_history(text, text, date, text, text, integer) from public, anon;
grant execute on function public.praise_history(text, text, date, text, text, integer) to authenticated;
revoke all on function public.praise_revoke(uuid) from public, anon;
grant execute on function public.praise_revoke(uuid) to authenticated;
revoke execute on function public.student_dims(text, text) from public;
grant execute on function public.student_dims(text, text) to anon, authenticated;
revoke all on function public.praise_templates() from public, anon;
grant execute on function public.praise_templates() to authenticated;

notify pgrst, 'reload schema';
