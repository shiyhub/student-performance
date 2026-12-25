-- ============================================================
-- 87-xp-log.sql
-- v152.7：经验记录（流水台账）功能
-- 内容：
--   1) 建表 xp_log：每位学生每条经验增减的流水（按「真实经验值」记录）
--   2) inject_xp_log()：把现有全部历史加分按真实经验值注入流水
--      渠道：日常表现 / 每日任务 / 个人任务 / 挑战任务 / 手动任务
--      真实经验值口径：日常按「表现标签当前分值」（不是记录里的旧快照）；
--                      任务按 xp_awarded 净值；个人按任务分值；挑战按填报分值
--   3) get_xp_log(班级, 学生)：查询某学生经验流水 + 合计
-- 用法：
--   ① 执行本文件（可重复执行）
--   ② 教师后台 → 「📜 经验记录」页 → 选班级学生 → 查询
--   ③ 如需重注入（例如又加了新记录），再执行 select public.inject_xp_log();
-- ============================================================

-- ---------- 1) 经验流水表 ----------
create table if not exists public.xp_log (
  id           uuid primary key default gen_random_uuid(),
  class        text not null,
  student_name text not null,
  source       text not null,          -- daily/task/personal/challenge/manual
  ref_id       uuid,                   -- 来源记录 id（可追溯原记录）
  label        text,                   -- 说明（标签名/任务标题/任务内容）
  dim          text,                   -- de/zhi/ti/mei/lao（任务渠道为 null，不进五维）
  xp           int  not null,          -- 真实经验值（仅记加分项，0 分项不记）
  record_date  date,                   -- 发生日期
  note         text,                   -- 备注
  created_at   timestamptz not null default now(),
  unique (source, ref_id, label)       -- 幂等：重复执行不重复注入
);
create index if not exists idx_xp_log_stu on public.xp_log (class, student_name, record_date);

alter table public.xp_log enable row level security;
drop policy if exists "xplog teacher all" on public.xp_log;
create policy "xplog teacher all" on public.xp_log for all to authenticated using (true) with check (true);
drop policy if exists "xplog anon select" on public.xp_log;
create policy "xplog anon select" on public.xp_log for select to anon using (true);

-- ---------- 2) 注入函数：把现有历史加分按真实经验值写入流水 ----------
create or replace function public.inject_xp_log()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_cnt int := 0;
  v_rec record;
  v_tag_xp int;
  v_dim  text;
  v_label text;
begin
  -- ① 日常表现：每项按「标签当前真实分值」注入（负面 0 分不记）
  for v_rec in
    select dr.id as ref_id, dr.class, dr.student_name, dr.record_date,
           e ->> 'id' as tag_id, e ->> 'category' as category,
           e ->> 'value' as value
      from public.daily_record dr,
           lateral jsonb_array_elements(
             case when jsonb_typeof(dr.behavior) = 'object'
                   and jsonb_typeof(dr.behavior -> 'items') = 'array'
                  then dr.behavior -> 'items'
                  else '[]'::jsonb end
           ) as e
  loop
    select t.xp_value, coalesce(nullif(t.dim, ''), 'zhi'), t.label
      into v_tag_xp, v_dim, v_label
      from public.behavior_tags t
     where t.id::text = v_rec.tag_id;
    if v_tag_xp is null then
      v_tag_xp := case when v_rec.category = 'negative' then 0 else 2 end;
      v_dim := 'zhi';
    end if;
    if coalesce(v_tag_xp, 0) > 0 then
      insert into public.xp_log
        (class, student_name, source, ref_id, label, dim, xp, record_date)
      values
        (v_rec.class, v_rec.student_name, 'daily', v_rec.ref_id,
         case when v_rec.value is not null and v_rec.value <> '' then v_label || '：' || v_rec.value else v_label end,
         v_dim, v_tag_xp, v_rec.record_date)
      on conflict (source, ref_id, label) do nothing;
      v_cnt := v_cnt + 1;
    end if;
  end loop;

  -- ② 每日任务：按 xp_awarded 净值（只加总经验，不进五维）
  for v_rec in
    select ts.id as ref_id, ts.class, ts.student_name, dt.task_date,
           coalesce(dt.title, '每日任务') as title, ts.xp_awarded
      from public.task_submission ts
      left join public.daily_task dt on dt.id = ts.task_id
     where ts.xp_awarded > 0
  loop
    insert into public.xp_log
      (class, student_name, source, ref_id, label, dim, xp, record_date)
    values
      (v_rec.class, v_rec.student_name, 'task', v_rec.ref_id, v_rec.title, null, v_rec.xp_awarded, v_rec.task_date)
    on conflict (source, ref_id, label) do nothing;
    v_cnt := v_cnt + 1;
  end loop;

  -- ③ 个人任务：已完成（含教师代填）按任务分值 + 维度
  for v_rec in
    select id as ref_id, class, student_name, content, xp_value, dim, task_date
      from public.personal_task
     where status = 'done' and coalesce(xp_value, 0) > 0
  loop
    insert into public.xp_log
      (class, student_name, source, ref_id, label, dim, xp, record_date)
    values
      (v_rec.class, v_rec.student_name, 'personal', v_rec.ref_id, v_rec.content,
       coalesce(nullif(v_rec.dim, ''), 'zhi'), v_rec.xp_value, v_rec.task_date)
    on conflict (source, ref_id, label) do nothing;
    v_cnt := v_cnt + 1;
  end loop;

  -- ④ 挑战任务：按填报记录（已取消的不算）
  for v_rec in
    select id as ref_id, class, student_name, levels, xp, dim, submitted_at
      from public.challenge_submission
     where status = 'active' and coalesce(xp, 0) > 0
  loop
    insert into public.xp_log
      (class, student_name, source, ref_id, label, dim, xp, record_date)
    values
      (v_rec.class, v_rec.student_name, 'challenge', v_rec.ref_id,
       '挑战任务', coalesce(nullif(v_rec.dim, ''), 'zhi'), v_rec.xp,
       (v_rec.submitted_at)::date)
    on conflict (source, ref_id, label) do nothing;
    v_cnt := v_cnt + 1;
  end loop;

  -- ⑤ 手动分配任务：确认完成按标签真实分值（当前表无记录不受影响；
  --    若确认函数同时写入 daily_record，注意会与①重复——当前数据为 0）
  for v_rec in
    select mt.id as ref_id, mt.class, mt.student_name, mt.task_date,
           mt.tag_id, bt.label, bt.xp_value, bt.dim
      from public.manual_task mt
      left join public.behavior_tags bt on bt.id = mt.tag_id
     where mt.status = 'done' and coalesce(bt.xp_value, 0) > 0
  loop
    insert into public.xp_log
      (class, student_name, source, ref_id, label, dim, xp, record_date)
    values
      (v_rec.class, v_rec.student_name, 'manual', v_rec.ref_id, v_rec.label,
       coalesce(nullif(v_rec.dim, ''), 'zhi'), v_rec.xp_value, v_rec.task_date)
    on conflict (source, ref_id, label) do nothing;
    v_cnt := v_cnt + 1;
  end loop;

  return jsonb_build_object('ok', true, 'injected', v_cnt);
end;
$$;

revoke execute on function public.inject_xp_log() from anon;
grant  execute on function public.inject_xp_log() to authenticated;

-- ---------- 3) 查询函数：某学生经验流水 + 合计 ----------
create or replace function public.get_xp_log(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_rows  jsonb;
  v_total int;
begin
  select coalesce(jsonb_agg(jsonb_build_object(
           'date', record_date, 'source', source, 'label', label,
           'dim', dim, 'xp', xp, 'note', note)), '[]'::jsonb)
    into v_rows
    from (select record_date, source, label, dim, xp, note
            from public.xp_log
           where btrim(class) = btrim(p_class)
             and btrim(student_name) = btrim(p_student)
           order by record_date asc, created_at asc) x;
  select coalesce(sum(xp), 0) into v_total
    from public.xp_log
   where btrim(class) = btrim(p_class)
     and btrim(student_name) = btrim(p_student);
  return jsonb_build_object('rows', v_rows, 'total', v_total);
end;
$$;

revoke execute on function public.get_xp_log(text,text) from anon;
grant  execute on function public.get_xp_log(text,text) to anon, authenticated;
