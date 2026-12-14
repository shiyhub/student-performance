-- ============================================================
-- 174：班级事务的日期闸门（可重复执行）
--   背景：学生端此前可以直接把日期调到明天/以后，点「完成」就把星光
--         提前领了；前端已经挡了一层，这里在库里再挡一层，
--         即使有人直接调 RPC 也拿不到未来的分。
--   规则：
--     · 认领（claim_duty）：只能认领「今天及以后」的空位
--     · 完成（submit_duty_done）：只有 task_date = 今天（北京时间）才加分
--     · 昨天及以前：既不能认领也不能完成（补记由老师在教师端处理）
-- ============================================================

-- ------------------------------------------------------------
-- 1. 认领：加「不能认领过去的日期」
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
  v_today date := (now() at time zone 'Asia/Shanghai')::date;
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

  if v_slot.task_date < v_today then
    return jsonb_build_object('ok', false, 'reason', 'past_date');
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
-- 2. 完成加分：只认当天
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
  v_today   date := (now() at time zone 'Asia/Shanghai')::date;
begin
  if v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  select * into v_slot from public.duty_slot where id = p_slot_id for update;
  if v_slot.id is null then
    return jsonb_build_object('ok', false, 'reason', 'no_slot');
  end if;

  -- 日期闸门：未来的任务不能提前完成，过去的也不能补刷
  if v_slot.task_date <> v_today then
    return jsonb_build_object('ok', false, 'reason', 'not_today',
                              'task_date', v_slot.task_date, 'today', v_today);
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
