-- ============================================================
-- 148-discipline.sql
-- 违纪记录插件 · 纪律委员记录 + 按学生统计 + 桌面展示板 + 归档
--
-- 设计口径
--   · discipline_type  违纪类型字典（前端下拉/统计都从这里取名，可加可停用）
--   · discipline_log   每次违纪一条记录（status='active' 未归档 / 'archived' 已归档）
--   · discipline_active_summary 视图：未归档学生汇总（姓名、各类型次数、累计、首次/最近时间）
--     —— 桌面常驻展示板 discipline-board.html 直接读它，anon 只读视图不碰表
--   · 录入走 RPC，服务端校验：类型必须存在且启用、学生必须在花名册里、
--     时间不许填太远的未来、备注限长 —— 不信任前端传参
--   · 归档是「学生改过」后的动作：支持按记录 id 批量归档、也可一键归档
--     某位学生的全部未归档记录；误归档可恢复，误录入可由记录人本人删除
--
-- 权限口径（与全站一致）
--   · 两张表 revoke anon/authenticated，RLS enable 且不放行任何策略
--   · anon 只拿到：汇总视图 select + 白名单 RPC execute
--   · 记录人只是签个名（recorded_by），删除自己 24h 内录的未归档记录，
--     超过 24 小时只能走 Supabase 控制台——避免随手清历史
--
-- 幂等：全部 create if not exists / create or replace，可重复执行。
-- 执行位置：Supabase Dashboard → SQL Editor → 整段粘贴 → Run
-- ============================================================

-- ------------------------------------------------------------
-- 1. 违纪类型字典
--    seeded 脚本只负责「补齐 name/sort/icon」，不覆盖 enabled——
--    老师在控制台停用某类型后，重跑本脚本不会把它复活。
-- ------------------------------------------------------------
create table if not exists public.discipline_type (
  key        text primary key,
  name       text not null,
  icon       text not null default '',      -- 前端展示用 emoji
  enabled    boolean not null default true,
  sort_order int not null default 0,
  created_at timestamptz not null default now()
);

insert into public.discipline_type (key, name, icon, sort_order) values
  ('talk',      '上课讲话',           '💬', 10),
  ('note',      '上课传纸条',         '📄', 20),
  ('eat',       '上课吃东西',         '🍪', 30),
  ('game',      '上课玩游戏',         '🎮', 40),
  ('sleep',     '上课睡觉',           '😴', 50),
  ('phone',     '违规使用电子产品',   '📱', 60),
  ('leave_seat','擅自离座走动',       '🚶', 70),
  ('fight',     '追逐打闹',           '🤼', 80),
  ('abuse',     '毫无理由辱骂同学',   '🗯️', 90),
  ('homework',  '欠作业',             '📕', 100),
  ('late',      '迟到',               '⏰', 110),
  ('litter',    '乱扔垃圾',           '🗑️', 120),
  ('noise',     '喧哗起哄',           '📢', 130),
  ('other',     '其他违纪',           '📌', 990)
on conflict (key) do update
  set name       = excluded.name,
      icon       = excluded.icon,
      sort_order = excluded.sort_order;

-- ------------------------------------------------------------
-- 2. 违纪记录表
-- ------------------------------------------------------------
create table if not exists public.discipline_log (
  id           uuid primary key default gen_random_uuid(),
  class        text not null,
  student_name text not null,
  type_key     text not null references public.discipline_type(key),
  occurred_at  timestamptz not null default now(),  -- 发生时间（可补录过去的时间）
  note         text not null default '',            -- 备注
  recorded_by  text not null default '',            -- 记录人（纪律委员签名）
  status       text not null default 'active',      -- active 未归档 / archived 已归档
  archived_at  timestamptz,
  archived_by  text not null default '',
  created_at   timestamptz not null default now(),
  constraint discipline_log_status_chk check (status in ('active', 'archived')),
  constraint discipline_log_name_chk   check (char_length(student_name) between 1 and 20),
  constraint discipline_log_class_chk  check (char_length(class) between 1 and 30)
);

create index if not exists idx_discipline_log_board
  on public.discipline_log (class, student_name) where status = 'active';
create index if not exists idx_discipline_log_time
  on public.discipline_log (class, occurred_at desc);
create index if not exists idx_discipline_log_arch
  on public.discipline_log (archived_at desc) where status = 'archived';

-- ------------------------------------------------------------
-- 3. 未归档汇总视图（桌面展示板数据源）
--    types 里按次数从多到少排：[{key,name,count},...]
-- ------------------------------------------------------------
create or replace view public.discipline_active_summary as
select
  l.class,
  l.student_name,
  count(*)::int as total,
  min(l.occurred_at) as first_at,
  max(l.occurred_at) as last_at,
  coalesce((
    select jsonb_agg(jsonb_build_object('key', g.type_key,
                                        'name', coalesce(t.name, g.type_key),
                                        'count', g.cnt)
                     order by g.cnt desc, g.type_key)
    from (select l2.type_key, count(*)::int as cnt
            from public.discipline_log l2
           where l2.class = l.class
             and l2.student_name = l.student_name
             and l2.status = 'active'
           group by l2.type_key) g
    left join public.discipline_type t on t.key = g.type_key
  ), '[]'::jsonb) as types
from public.discipline_log l
where l.status = 'active'
group by l.class, l.student_name;

comment on view public.discipline_active_summary is
  '违纪展示板：未归档违纪按学生汇总（各类型次数 + 累计 + 首末时间）';

-- ------------------------------------------------------------
-- 4. RPC：录入
--    校验：班级/姓名/类型必填、类型存在且启用、学生在花名册、
--          发生时间最多提前 1 天、备注 ≤200 字
-- ------------------------------------------------------------
create or replace function public.discipline_add(
  p_class        text,
  p_student_name text,
  p_type_key     text,
  p_occurred_at  timestamptz default now(),
  p_note         text default '',
  p_recorded_by  text default ''
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  p_class        := trim(coalesce(p_class, ''));
  p_student_name := trim(coalesce(p_student_name, ''));
  p_type_key     := trim(coalesce(p_type_key, ''));
  p_note         := trim(coalesce(p_note, ''));
  p_recorded_by  := trim(coalesce(p_recorded_by, ''));

  if p_class = '' or p_student_name = '' or p_type_key = '' then
    raise exception '班级、学生姓名、违纪类型都不能为空';
  end if;
  if char_length(p_note) > 200 then
    raise exception '备注不能超过 200 字';
  end if;
  if p_occurred_at is null or p_occurred_at > now() + interval '1 day' then
    raise exception '发生时间不合法';
  end if;
  if not exists (select 1 from public.discipline_type
                  where key = p_type_key and enabled) then
    raise exception '违纪类型不存在或已停用';
  end if;
  if not exists (select 1 from public.student_info
                  where class = p_class and student_name = p_student_name) then
    raise exception '该班级花名册中没有这名学生';
  end if;

  insert into public.discipline_log
    (class, student_name, type_key, occurred_at, note, recorded_by)
  values
    (p_class, p_student_name, p_type_key, p_occurred_at, p_note, p_recorded_by)
  returning id into v_id;

  return v_id;
end;
$$;

-- ------------------------------------------------------------
-- 5. RPC：按记录 id 批量归档 / 按学生一键归档 / 恢复 / 本人删误录
--    归档 = 学生改过：只动 status/archived_at/archived_by，记录永不物理删除
--    （discipline_remove 只删「本人 24h 内录的未归档记录」，纠错用）
-- ------------------------------------------------------------
create or replace function public.discipline_archive(
  p_ids uuid[],
  p_by  text default ''
) returns int
language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if p_ids is null or array_length(p_ids, 1) is null then return 0; end if;
  update public.discipline_log
     set status = 'archived', archived_at = now(), archived_by = trim(coalesce(p_by, ''))
   where id = any(p_ids) and status = 'active';
  get diagnostics v = row_count;
  return v;
end;
$$;

create or replace function public.discipline_archive_student(
  p_class        text,
  p_student_name text,
  p_by           text default ''
) returns int
language plpgsql security definer set search_path = public as $$
declare v int;
begin
  p_class        := trim(coalesce(p_class, ''));
  p_student_name := trim(coalesce(p_student_name, ''));
  if p_class = '' or p_student_name = '' then
    raise exception '班级、学生姓名都不能为空';
  end if;
  update public.discipline_log
     set status = 'archived', archived_at = now(), archived_by = trim(coalesce(p_by, ''))
   where class = p_class and student_name = p_student_name and status = 'active';
  get diagnostics v = row_count;
  return v;
end;
$$;

create or replace function public.discipline_restore(p_ids uuid[])
returns int
language plpgsql security definer set search_path = public as $$
declare v int;
begin
  if p_ids is null or array_length(p_ids, 1) is null then return 0; end if;
  update public.discipline_log
     set status = 'active', archived_at = null, archived_by = ''
   where id = any(p_ids) and status = 'archived';
  get diagnostics v = row_count;
  return v;
end;
$$;

create or replace function public.discipline_remove(p_id uuid, p_by text default '')
returns int
language plpgsql security definer set search_path = public as $$
declare v int;
begin
  delete from public.discipline_log
   where id = p_id
     and status = 'active'
     and recorded_by = trim(coalesce(p_by, ''))
     and created_at > now() - interval '24 hours';
  get diagnostics v = row_count;
  return v;
end;
$$;

-- ------------------------------------------------------------
-- 6. RPC：违纪类型清单（前端录入/统计的字典来源，含 enabled 供过滤）
-- ------------------------------------------------------------
create or replace function public.discipline_types()
returns table (key text, name text, icon text, enabled boolean, sort_order int)
language sql security definer set search_path = public as $$
  select key, name, icon, enabled, sort_order
    from public.discipline_type
   order by sort_order, key;
$$;

-- ------------------------------------------------------------
-- 7. RPC：查询记录（委员端记录列表 / 归档列表共用）
--    p_status='active' 未归档；'archived' 归档库；'all' 全部
--    p_from / p_to：按发生时间的日期范围（含当天，传 null 不限）
-- ------------------------------------------------------------
create or replace function public.discipline_query(
  p_class   text,
  p_status  text default 'active',
  p_student text default '',
  p_from    date default null,
  p_to      date default null,
  p_limit   int default 300,
  p_offset  int default 0
)
returns table (
  id           uuid,
  class        text,
  student_name text,
  type_key     text,
  type_name    text,
  occurred_at  timestamptz,
  note         text,
  recorded_by  text,
  status       text,
  archived_at  timestamptz,
  archived_by  text
)
language sql security definer set search_path = public as $$
  select l.id, l.class, l.student_name, l.type_key,
         coalesce(t.name, l.type_key) as type_name,
         l.occurred_at, l.note, l.recorded_by, l.status,
         l.archived_at, l.archived_by
    from public.discipline_log l
    left join public.discipline_type t on t.key = l.type_key
   where l.class = trim(coalesce(p_class, ''))
     and (p_status = 'all' or l.status = p_status)
     and (trim(coalesce(p_student, '')) = ''
          or l.student_name = trim(coalesce(p_student, '')))
     and (p_from is null or l.occurred_at >= p_from::timestamptz)
     and (p_to   is null or l.occurred_at <  (p_to + 1)::timestamptz)
   order by l.occurred_at desc
   limit least(greatest(coalesce(p_limit, 300), 1), 1000)
   offset greatest(coalesce(p_offset, 0), 0);
$$;

-- ------------------------------------------------------------
-- 8. RLS 与授权：表全关，anon 只给视图 + 白名单 RPC
-- ------------------------------------------------------------
alter table public.discipline_type enable row level security;
alter table public.discipline_log  enable row level security;

revoke all on public.discipline_type, public.discipline_log from anon, authenticated;
revoke all on public.discipline_active_summary from anon, authenticated;

revoke execute on function public.discipline_types()                                                       from public, anon;
revoke execute on function public.discipline_add(text, text, text, timestamptz, text, text)            from public, anon;
revoke execute on function public.discipline_archive(uuid[], text)                                     from public, anon;
revoke execute on function public.discipline_archive_student(text, text, text)                          from public, anon;
revoke execute on function public.discipline_restore(uuid[])                                            from public, anon;
revoke execute on function public.discipline_remove(uuid, text)                                         from public, anon;
revoke execute on function public.discipline_query(text, text, text, date, date, int, int)              from public, anon;

grant select on public.discipline_active_summary to anon, authenticated;

grant execute on function public.discipline_types()                                                       to anon, authenticated;
grant execute on function public.discipline_add(text, text, text, timestamptz, text, text)               to anon, authenticated;
grant execute on function public.discipline_archive(uuid[], text)                                        to anon, authenticated;
grant execute on function public.discipline_archive_student(text, text, text)                             to anon, authenticated;
grant execute on function public.discipline_restore(uuid[])                                               to anon, authenticated;
grant execute on function public.discipline_remove(uuid, text)                                            to anon, authenticated;
grant execute on function public.discipline_query(text, text, text, date, date, int, int)                 to anon, authenticated;

grant all on public.discipline_type, public.discipline_log to authenticated;

-- ============================================================
-- 自查语句（执行后逐条跑一遍，都应有结果）
-- ============================================================
-- select * from public.discipline_type order by sort_order;                 -- 14 种类型
-- select * from public.discipline_types();                                  -- 前端字典入口
-- select count(*) from public.discipline_log;                               -- 0（新装）或历史条数
-- select * from public.discipline_active_summary limit 5;                   -- 空或现有未归档学生
