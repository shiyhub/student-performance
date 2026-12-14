-- ============================================================
-- 173-duty-task.sql
-- 班级事务管理（值日排班表）
--
-- 背景：
--   原来的「牛奶搬运打卡 / 美味佳肴运输打卡」是随手打卡，点一下就算，
--   没法体现「今天该谁做」。现改为按日期排班的事务表：
--   每个项目每天由两个人完成，完成人点「完成」才加分。
--
-- 规则：
--   · 每个项目每天两个人（worker1 / worker2）
--   · 教师可增删项目、按日期生成安排、随时调整完成人
--   · 学生可在「空槽」自己填报（防老师漏排），填好即锁，
--     之后再改只能由教师端操作
--   · 完成人点「完成」各加一次星光，重复点不重复加
--
-- 幂等：create ... if not exists / create or replace，可重复执行。
-- 执行位置：Supabase Dashboard → SQL Editor
-- ============================================================

-- ------------------------------------------------------------
-- 0. 项目表（教师可增删）
-- ------------------------------------------------------------
create table if not exists public.duty_project (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  dim         text not null default 'lao',
  xp          int  not null default 2,
  icon        text not null default '',
  note        text not null default '',
  enabled     boolean not null default true,
  sort_order  int not null default 0,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  constraint duty_project_dim_chk check (dim in ('de','zhi','ti','mei','lao')),
  constraint duty_project_xp_chk  check (xp >= 0 and xp <= 50)
);

create unique index if not exists duty_project_name_uniq
  on public.duty_project (lower(btrim(name)));

-- ------------------------------------------------------------
-- 1. 安排表：某天某项目一条，含两名完成人
--    item_name / dim / xp 是生成时的快照，
--    以后教师改项目分值不会追改历史安排。
-- ------------------------------------------------------------
create table if not exists public.duty_slot (
  id          uuid primary key default gen_random_uuid(),
  class       text not null,
  task_date   date not null,
  project_id  uuid not null references public.duty_project(id) on delete restrict,
  worker1     text not null default '',
  worker2     text not null default '',
  item_name   text not null default '',
  dim         text not null default 'lao',
  xp          int  not null default 2,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create unique index if not exists duty_slot_uniq
  on public.duty_slot (class, task_date, project_id);

create index if not exists duty_slot_day_idx
  on public.duty_slot (class, task_date);

-- ------------------------------------------------------------
-- 2. 完成记录：一人一槽一条，重复点不重复加分
-- ------------------------------------------------------------
create table if not exists public.duty_done (
  id           uuid primary key default gen_random_uuid(),
  class        text not null,
  task_date    date not null,
  slot_id      uuid not null references public.duty_slot(id) on delete cascade,
  project_id   uuid not null,
  student_name text not null,
  item_name    text not null default '',
  dim          text not null default 'lao',
  xp           int  not null default 2,
  created_at   timestamptz not null default now()
);

create unique index if not exists duty_done_uniq
  on public.duty_done (slot_id, student_name);

create index if not exists duty_done_day_idx
  on public.duty_done (class, task_date);

-- ------------------------------------------------------------
-- 3. 权限：读开放，写只走 RPC
-- ------------------------------------------------------------
alter table public.duty_project enable row level security;
alter table public.duty_slot    enable row level security;
alter table public.duty_done    enable row level security;

drop policy if exists "事务项目可读" on public.duty_project;
create policy "事务项目可读" on public.duty_project for select using (true);

drop policy if exists "事务安排可读" on public.duty_slot;
create policy "事务安排可读" on public.duty_slot for select using (true);

drop policy if exists "事务完成可读" on public.duty_done;
create policy "事务完成可读" on public.duty_done for select using (true);

-- ------------------------------------------------------------
-- 4. 读接口：项目列表（教师管理页用；p_all 含停用）
-- ------------------------------------------------------------
create or replace function public.get_duty_projects(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path to 'public'
as $$
  select jsonb_build_object(
    'ok', true,
    'items', coalesce(jsonb_agg(jsonb_build_object(
      'id', p.id, 'name', p.name, 'dim', p.dim, 'xp', p.xp,
      'icon', coalesce(p.icon,''), 'note', coalesce(p.note,''),
      'enabled', p.enabled, 'sort_order', p.sort_order
    ) order by p.sort_order, p.created_at), '[]'::jsonb)
  )
  from public.duty_project p
  where p_all or p.enabled;
$$;

-- ------------------------------------------------------------
-- 5. 读接口：某班某段日期的排班（学生端 / 教师端 / 星光墙共用）
--    不传日期默认「今天 → 今天+7 天」
--    返回 days: [{ date, items: [{slot_id, project_id, name, icon, dim, xp,
--                                worker1, worker2, done:[names]}] }]
-- ------------------------------------------------------------
create or replace function public.get_duty_board(
  p_class text,
  p_from  date default null,
  p_to    date default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class,''));
  v_from  date := coalesce(p_from, (now() at time zone 'Asia/Shanghai')::date);
  v_to    date := coalesce(p_to, coalesce(p_from, (now() at time zone 'Asia/Shanghai')::date) + 7);
  v_days  jsonb;
begin
  if v_class = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_class');
  end if;
  if v_to < v_from then
    v_to := v_from;
  end if;
  -- 一次最多看 31 天，防止误传大区间把库拖垮
  if v_to > v_from + 30 then
    v_to := v_from + 30;
  end if;

  select coalesce(jsonb_agg(t.day_obj order by t.d), '[]'::jsonb)
    into v_days
    from (
      select s.task_date as d,
             jsonb_build_object(
               'date', s.task_date,
               'items', jsonb_agg(jsonb_build_object(
                  'slot_id',   s.id,
                  'project_id', s.project_id,
                  'name',      s.item_name,
                  'icon',      coalesce(p.icon,''),
                  'dim',       s.dim,
                  'xp',        s.xp,
                  'worker1',   s.worker1,
                  'worker2',   s.worker2,
                  'done',      coalesce(dd.names, '[]'::jsonb),
                  'done_ids',  coalesce(dd.ids, '{}'::jsonb)
               ) order by p.sort_order, s.item_name)
             ) as day_obj
        from public.duty_slot s
        join public.duty_project p on p.id = s.project_id
        left join lateral (
          select jsonb_agg(x.student_name order by x.student_name) as names,
                 jsonb_object_agg(x.student_name, x.id) as ids
            from public.duty_done x
           where x.slot_id = s.id
        ) dd on true
       where s.class = v_class
         and s.task_date between v_from and v_to
       group by s.task_date
    ) t;

  return jsonb_build_object(
    'ok', true, 'class', v_class, 'from', v_from, 'to', v_to, 'days', v_days
  );
end;
$$;

-- ------------------------------------------------------------
-- 6. 学生认领空槽（B 路径）
--    只允许写空槽；已填即锁，返回 locked（只有教师能改）
-- ------------------------------------------------------------
create or replace function public.claim_duty(
  p_slot_id uuid,
  p_slot_no int,
  p_student text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_slot  public.duty_slot%rowtype;
  v_name  text := btrim(coalesce(p_student,''));
  v_in_cls boolean;
begin
  if p_slot_no is null or p_slot_no not in (1,2) then
    return jsonb_build_object('ok', false, 'reason', 'bad_slot_no');
  end if;
  if v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_slot from public.duty_slot where id = p_slot_id for update;
  if v_slot.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_slot');
  end if;

  -- 已经是本人，直接回报成功（刷新页面后重复点不算错）
  if btrim(v_slot.worker1) = v_name or btrim(v_slot.worker2) = v_name then
    return jsonb_build_object('ok', true, 'reason', 'already',
                              'worker1', v_slot.worker1, 'worker2', v_slot.worker2);
  end if;

  -- 该槽已被别人占了 → 锁死
  if (p_slot_no = 1 and btrim(v_slot.worker1) <> '')
     or (p_slot_no = 2 and btrim(v_slot.worker2) <> '') then
    return jsonb_build_object('ok', false, 'reason', 'locked',
                              'worker1', v_slot.worker1, 'worker2', v_slot.worker2);
  end if;

  -- 必须在班级名单里
  select exists(
    select 1 from public.student_info
     where class = v_slot.class and student_name = v_name
  ) into v_in_cls;
  if not v_in_cls then
    return jsonb_build_object('ok', false, 'reason', 'no_student_in_class');
  end if;

  update public.duty_slot
     set worker1 = case when p_slot_no = 1 then v_name else worker1 end,
         worker2 = case when p_slot_no = 2 then v_name else worker2 end,
         updated_at = now()
   where id = p_slot_id
   returning * into v_slot;

  return jsonb_build_object('ok', true,
                            'worker1', v_slot.worker1, 'worker2', v_slot.worker2);
end;
$$;

-- ------------------------------------------------------------
-- 7. 完成并加分
--    只允许 worker1 / worker2 本人提交；一人一槽只加一次
-- ------------------------------------------------------------
create or replace function public.submit_duty_done(
  p_slot_id uuid,
  p_student text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_slot    public.duty_slot%rowtype;
  v_name    text := btrim(coalesce(p_student,''));
  v_done_id uuid;
  v_new_xp  int;
begin
  if v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_slot from public.duty_slot where id = p_slot_id for update;
  if v_slot.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_slot');
  end if;

  if v_name <> btrim(v_slot.worker1) and v_name <> btrim(v_slot.worker2) then
    return jsonb_build_object('ok', false, 'reason', 'not_worker');
  end if;

  if coalesce(v_slot.xp, 0) <= 0 then
    return jsonb_build_object('ok', false, 'reason', 'zero_xp');
  end if;

  v_done_id := null;   -- RETURNING INTO 无行时不会自动置空，必须先清
  insert into public.duty_done(class, task_date, slot_id, project_id, student_name, item_name, dim, xp)
  values (v_slot.class, v_slot.task_date, v_slot.id, v_slot.project_id,
          v_name, v_slot.item_name, v_slot.dim, v_slot.xp)
  on conflict (slot_id, student_name) do nothing
  returning id into v_done_id;

  if v_done_id is null then
    return jsonb_build_object('ok', true, 'reason', 'already', 'xp', v_slot.xp);
  end if;

  update public.student_info
     set xp     = greatest(0, coalesce(xp,0) + v_slot.xp),
         xp_de  = greatest(0, coalesce(xp_de,0)  + case when v_slot.dim = 'de'  then v_slot.xp else 0 end),
         xp_zhi = greatest(0, coalesce(xp_zhi,0) + case when v_slot.dim = 'zhi' then v_slot.xp else 0 end),
         xp_ti  = greatest(0, coalesce(xp_ti,0)  + case when v_slot.dim = 'ti'  then v_slot.xp else 0 end),
         xp_mei = greatest(0, coalesce(xp_mei,0) + case when v_slot.dim = 'mei' then v_slot.xp else 0 end),
         xp_lao = greatest(0, coalesce(xp_lao,0) + case when v_slot.dim = 'lao' then v_slot.xp else 0 end),
         level  = public.level_from_xp(greatest(0, coalesce(xp,0) + v_slot.xp))
   where class = v_slot.class and student_name = v_name
  returning xp into v_new_xp;

  -- 写星光流水（source='duty'，ref 用完成记录 id，唯一键天然幂等）
  perform public.xplog_put(v_slot.class, v_name, 'duty', v_done_id::text,
                           v_slot.item_name, v_slot.dim, v_slot.xp, v_slot.task_date);

  return jsonb_build_object('ok', true, 'reason', 'added',
                            'xp', v_slot.xp, 'xp_now', coalesce(v_new_xp, 0));
end;
$$;

-- ------------------------------------------------------------
-- 8. 撤销完成（教师端）：删记录 + 扣回星光 + 删流水
-- ------------------------------------------------------------
create or replace function public.cancel_duty_done(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g    jsonb := public.shop_admin_guard();
  v_row  public.duty_done%rowtype;
  v_new  int;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select * into v_row from public.duty_done where id = p_id;
  if v_row.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_record');
  end if;

  delete from public.duty_done where id = p_id;

  update public.student_info
     set xp     = greatest(0, coalesce(xp,0) - v_row.xp),
         xp_de  = greatest(0, coalesce(xp_de,0)  - case when v_row.dim = 'de'  then v_row.xp else 0 end),
         xp_zhi = greatest(0, coalesce(xp_zhi,0) - case when v_row.dim = 'zhi' then v_row.xp else 0 end),
         xp_ti  = greatest(0, coalesce(xp_ti,0)  - case when v_row.dim = 'ti'  then v_row.xp else 0 end),
         xp_mei = greatest(0, coalesce(xp_mei,0) - case when v_row.dim = 'mei' then v_row.xp else 0 end),
         xp_lao = greatest(0, coalesce(xp_lao,0) - case when v_row.dim = 'lao' then v_row.xp else 0 end)
   where class = v_row.class and student_name = v_row.student_name
  returning xp into v_new;

  update public.student_info
     set level = public.level_from_xp(coalesce(v_new, 0))
   where class = v_row.class and student_name = v_row.student_name;

  perform public.xplog_drop('duty', p_id::text);

  return jsonb_build_object('ok', true, 'student', v_row.student_name,
                            'item', v_row.item_name, 'xp', v_row.xp,
                            'xp_now', coalesce(v_new, 0));
end;
$$;

-- ------------------------------------------------------------
-- 9. 教师端：按日期生成当天全部项目的空槽（幂等，不覆盖已有人名）
-- ------------------------------------------------------------
create or replace function public.add_duty_date(p_class text, p_date date)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g     jsonb := public.shop_admin_guard();
  v_class text := btrim(coalesce(p_class,''));
  v_cnt   int := 0;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;
  if v_class = '' or p_date is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_args');
  end if;

  insert into public.duty_slot(class, task_date, project_id, item_name, dim, xp)
  select v_class, p_date, p.id, p.name, p.dim, p.xp
    from public.duty_project p
   where p.enabled
  on conflict (class, task_date, project_id) do nothing;

  get diagnostics v_cnt = row_count;
  return jsonb_build_object('ok', true, 'date', p_date, 'created', v_cnt);
end;
$$;

-- ------------------------------------------------------------
-- 10. 教师端：设置 / 修改某天某项目的完成人
--     教师可随时覆盖，不受「已填锁定」限制
-- ------------------------------------------------------------
create or replace function public.upsert_duty_slot(
  p_class      text,
  p_date       date,
  p_project_id uuid,
  p_worker1    text,
  p_worker2    text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g     jsonb := public.shop_admin_guard();
  v_class text := btrim(coalesce(p_class,''));
  v_w1    text := btrim(coalesce(p_worker1,''));
  v_w2    text := btrim(coalesce(p_worker2,''));
  v_id    uuid;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;
  if v_class = '' or p_date is null or p_project_id is null then
    return jsonb_build_object('ok', false, 'reason', 'bad_args');
  end if;

  -- 两个人可以是同一人？不允许：同一格重复写没有意义
  if v_w1 <> '' and v_w1 = v_w2 then
    return jsonb_build_object('ok', false, 'reason', 'same_person');
  end if;

  insert into public.duty_slot(class, task_date, project_id, worker1, worker2, item_name, dim, xp)
  select v_class, p_date, p.id, v_w1, v_w2, p.name, p.dim, p.xp
    from public.duty_project p
   where p.id = p_project_id
  on conflict (class, task_date, project_id) do update
     set worker1 = excluded.worker1,
         worker2 = excluded.worker2,
         updated_at = now()
  returning id into v_id;

  if v_id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_project');
  end if;

  return jsonb_build_object('ok', true, 'slot_id', v_id,
                            'worker1', v_w1, 'worker2', v_w2);
end;
$$;

-- ------------------------------------------------------------
-- 11. 教师端：删除某天某项目（已完成的不允许直接删）
-- ------------------------------------------------------------
create or replace function public.delete_duty_slot(p_slot_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g   jsonb := public.shop_admin_guard();
  v_cnt int;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select count(*)::int into v_cnt from public.duty_done where slot_id = p_slot_id;
  if v_cnt > 0 then
    return jsonb_build_object('ok', false, 'reason', 'has_done', 'used', v_cnt);
  end if;

  delete from public.duty_slot where id = p_slot_id;
  return jsonb_build_object('ok', true);
end;
$$;

-- ------------------------------------------------------------
-- 12. 教师端：项目新增 / 编辑
-- ------------------------------------------------------------
create or replace function public.save_duty_project(p_item jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g    jsonb := public.shop_admin_guard();
  v_id   uuid;
  v_name text := btrim(coalesce(p_item ->> 'name',''));
  v_dim  text := coalesce(nullif(p_item ->> 'dim',''), 'lao');
  v_xp   int  := coalesce((p_item ->> 'xp')::int, 2);
  v_icon text := coalesce(p_item ->> 'icon','');
  v_note text := coalesce(p_item ->> 'note','');
  v_en   boolean := coalesce((p_item ->> 'enabled')::boolean, true);
  v_sort int  := coalesce((p_item ->> 'sort_order')::int, 0);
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
  if v_xp < 0 or v_xp > 50 then
    return jsonb_build_object('ok', false, 'reason', 'bad_xp');
  end if;

  if p_item ? 'id' and (p_item ->> 'id') <> '' then
    v_id := (p_item ->> 'id')::uuid;
    update public.duty_project
       set name = v_name, dim = v_dim, xp = v_xp, icon = v_icon,
           note = v_note, enabled = v_en, sort_order = v_sort, updated_at = now()
     where id = v_id;
    if not found then
      return jsonb_build_object('ok', false, 'reason', 'no_item');
    end if;
  else
    insert into public.duty_project(name, dim, xp, icon, note, enabled, sort_order)
    values (v_name, v_dim, v_xp, v_icon, v_note, v_en, v_sort)
    returning id into v_id;
  end if;

  return jsonb_build_object('ok', true, 'id', v_id);
exception
  when unique_violation then
    return jsonb_build_object('ok', false, 'reason', 'dup_name');
end;
$$;

-- ------------------------------------------------------------
-- 13. 教师端：删除项目（已生成过安排的只停用，保历史可追溯）
-- ------------------------------------------------------------
create or replace function public.delete_duty_project(p_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_g   jsonb := public.shop_admin_guard();
  v_cnt int;
begin
  if not (v_g ->> 'ok')::boolean then
    return jsonb_build_object('ok', false, 'reason', 'unauthorized');
  end if;

  select count(*)::int into v_cnt from public.duty_slot where project_id = p_id;
  if v_cnt > 0 then
    update public.duty_project set enabled = false, updated_at = now() where id = p_id;
    return jsonb_build_object('ok', true, 'disabled', true, 'used', v_cnt);
  end if;

  delete from public.duty_project where id = p_id;
  return jsonb_build_object('ok', true, 'disabled', false, 'used', 0);
end;
$$;

-- ------------------------------------------------------------
-- 14. 执行权限
--     学生端（anon）：读排班、认领空槽、完成加分
--     教师端（authenticated）：其余管理接口
-- ------------------------------------------------------------
revoke execute on function public.get_duty_projects(boolean) from public, anon;
revoke execute on function public.get_duty_board(text, date, date) from public, anon;
revoke execute on function public.claim_duty(uuid, int, text) from public, anon;
revoke execute on function public.submit_duty_done(uuid, text) from public, anon;
revoke execute on function public.cancel_duty_done(uuid) from public, anon;
revoke execute on function public.add_duty_date(text, date) from public, anon;
revoke execute on function public.upsert_duty_slot(text, date, uuid, text, text) from public, anon;
revoke execute on function public.delete_duty_slot(uuid) from public, anon;
revoke execute on function public.save_duty_project(jsonb) from public, anon;
revoke execute on function public.delete_duty_project(uuid) from public, anon;

grant execute on function public.get_duty_projects(boolean) to anon, authenticated;
grant execute on function public.get_duty_board(text, date, date) to anon, authenticated;
grant execute on function public.claim_duty(uuid, int, text) to anon, authenticated;
grant execute on function public.submit_duty_done(uuid, text) to anon, authenticated;
grant execute on function public.cancel_duty_done(uuid) to authenticated;
grant execute on function public.add_duty_date(text, date) to authenticated;
grant execute on function public.upsert_duty_slot(text, date, uuid, text, text) to authenticated;
grant execute on function public.delete_duty_slot(uuid) to authenticated;
grant execute on function public.save_duty_project(jsonb) to authenticated;
grant execute on function public.delete_duty_project(uuid) to authenticated;

-- ------------------------------------------------------------
-- 15. 停用旧的两项随手打卡（由事务表接替）
--     只停用不删除，历史记录仍可追溯
-- ------------------------------------------------------------
update public.checkin_item
   set enabled = false, updated_at = now()
 where lower(btrim(name)) in ('牛奶搬运打卡', '美味佳肴运输打卡');

-- ------------------------------------------------------------
-- 16. 种子：四个事务项目（已存在则不动）
-- ------------------------------------------------------------
insert into public.duty_project(name, dim, xp, icon, note, enabled, sort_order) values
  ('牛奶搬运员',     'lao', 2, '🥛', '每周一、三、五负责搬运牛奶',                          true, 10),
  ('美味佳肴运输员', 'lao', 2, '🍚', '负责端菜、打菜',                                      true, 20),
  ('卫生监督员',     'lao', 2, '🧹', '查看公共区域是否打扫干净、垃圾桶是否清理、扫把摆放', true, 30),
  ('老师助理',       'lao', 2, '📋', '帮老师发作业、录分数等，按任务次数计分，每次两分',    true, 40)
on conflict do nothing;

-- ------------------------------------------------------------
-- 17. 自检（SQL Editor 只显示最后一条结果）
-- ------------------------------------------------------------
select '事务项目' as 检查项, count(*)::text as 数量 from public.duty_project
union all
select '已生成安排', count(*)::text from public.duty_slot
union all
select '完成记录',   count(*)::text from public.duty_done
union all
select '旧打卡已停用', count(*)::text from public.checkin_item
 where lower(btrim(name)) in ('牛奶搬运打卡','美味佳肴运输打卡') and enabled = false
union all
select '读接口可用', case when public.get_duty_board(
  (select class from public.student_info where class is not null limit 1), null, null
)->>'ok' = 'true' then 'ok' else 'fail' end;
