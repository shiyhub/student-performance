-- ============================================================================
-- 183 · 修复基因重置编码器席位显示「可用」却判定冷却
-- ----------------------------------------------------------------------------
-- 问题：
--   js/pet.js 的基因重置编码器从 pet_get_bag 的 reset_slots 读取两个席位，
--   但 181 版 pet_get_bag 没有返回 reset_slots：
--     · freeSeats() 读到空 → 恒为 0 → 提示「两个席位都在冷却」、确认按钮禁用；
--     · seatRowHTML() 在空数组时兜底渲染两个默认「可用」席位。
--   于是一直出现「席位可用」与「都在冷却」同时显示。
--
-- 修复：
--   1. 重建 pet_get_bag：保持 181 版所有字段不变，新增 reset_slots：
--      [{ slot, busy, remain_sec }, ...]，口径与 pet_recycle 返回的 slots 完全一致
--      （按 pet_reset_slot.ready_at 判断：busy = ready_at > now()，remain_sec 向上取整）
--   2. 仅新增字段，不改旧字段；老前端忽略新字段不受影响。
--   3. 只读，不改表结构、不改数据。
--
-- 幂等：create or replace，可重复执行。
-- 注意：本文件已与 187 合并（函数体同步为 187 版，含 reveal / recycle_gain 字段），
--       重复执行 183 不会再覆盖 187 的字段。
-- 顺序：先执行本脚本，再发布配套前端（其实老前端 + 本脚本也已恢复正常）。
-- ============================================================================

-- 0. 前置检查
do $$
begin
  if to_regclass('public.pet_reset_slot') is null then
    raise exception '缺少 public.pet_reset_slot，请先确认 158 / 176 已执行';
  end if;
  if to_regprocedure('public.pet_get_bag(text,text)') is null then
    raise exception '线上没有 public.pet_get_bag(text,text)，请确认项目后再执行';
  end if;
end $$;

-- 1. pet_get_bag：补回 reset_slots
create or replace function public.pet_get_bag(p_class text, p_student text)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_class text := btrim(coalesce(p_class, ''));
  v_name  text := btrim(coalesce(p_student, ''));
  v_pets  jsonb;
  v_eggs  jsonb;
  v_items jsonb;
  v_slots jsonb;
begin
  if v_class = '' or v_name = '' then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;
  if not exists (select 1 from public.student_info where class = v_class and student_name = v_name) then
    return jsonb_build_object('ok', false, 'reason', 'no_student');
  end if;

  perform public.pet_bag_ensure(v_class, v_name);

  select coalesce(jsonb_agg(jsonb_build_object(
           'pet_key',  o.pet_key,
           'name',     s.name,
           'trait',    s.trait,
           'level',    o.level,
           'food_fed', o.food_fed,
           'form',     o.form,
           'outfit',   o.outfit,
           'slot',     o.slot,
           'placed',   o.placed,
           'tier',     s.tier,
           'is_hidden', s.is_hidden,
           'baby_img', s.baby_img,
           'adult_img', s.adult_img,
           'skin_img', s.skin_img,
           'skin2_img', s.skin2_img,
           'stages',   s.stages,
           'color',    s.color,
           'color_alt', s.color_alt
         ) order by o.slot, o.acquired_at), '[]'::jsonb)
    into v_pets
    from public.pet_owned o
    join public.pet_species s on s.pet_key = o.pet_key
   where o.class = v_class and o.student_name = v_name;

  select coalesce(jsonb_agg(jsonb_build_object(
           'id',        e.id,
           'egg_key',   e.egg_key,
           'is_blind',  e.is_blind,
           'pet_key',   case when e.is_blind then null else replace(e.egg_key, 'egg:', '') end,
           'name',      case when e.is_blind then '盲盒宠物蛋'
                             else coalesce(s.name, '') || '宠物蛋' end,
           'img',       case when e.is_blind then ''
                             else coalesce(s.baby_img, '') end,
           'hatch_at',  e.hatch_at,
           'ready',     (e.hatch_at is null or e.hatch_at <= now()),
           'remain_sec', case when e.hatch_at is null then 0
                              else greatest(0, ceil(extract(epoch from (e.hatch_at - now())))::int) end,
           'speedup_sec', e.speedup_sec,
           'created_at', e.created_at,
           -- 168 基因解码仪：解析结果（reveal_key 存物种 key；隐藏款只给问号）
           'revealed',    (e.reveal_key is not null and btrim(e.reveal_key) <> ''),
           'rare',        (e.reveal_key is not null
                           and rs.pet_key is not null
                           and (coalesce(rs.is_hidden, false) or coalesce(rs.tier, 'normal') <> 'normal')),
           'reveal_name', case when e.reveal_key is not null
                                and rs.pet_key is not null
                                and not coalesce(rs.is_hidden, false)
                                and coalesce(rs.tier, 'normal') = 'normal'
                               then coalesce(rs.name, '') else '' end,
           'reveal_img',  case when e.reveal_key is not null
                                and rs.pet_key is not null
                                and not coalesce(rs.is_hidden, false)
                                and coalesce(rs.tier, 'normal') = 'normal'
                               then coalesce(rs.baby_img, '') else '' end,
           -- 176 回收：退回孵化费一半
           'recycle_gain', greatest(0, floor(coalesce(e.cost, 0) / 2.0)::int)
         ) order by e.created_at), '[]'::jsonb)
    into v_eggs
    from public.pet_egg_item e
    left join public.pet_species s
           on not e.is_blind and s.pet_key = replace(e.egg_key, 'egg:', '')
    left join public.pet_species rs
           on e.reveal_key is not null and rs.pet_key = e.reveal_key
   where e.class = v_class and e.student_name = v_name and e.status = 'waiting';

  select coalesce(jsonb_agg(jsonb_build_object(
           'item_key', b.item_key,
           'qty',      b.qty
         ) order by b.item_key), '[]'::jsonb)
    into v_items
    from public.pet_bag_item b
   where b.class = v_class and b.student_name = v_name;

  -- 基因重置编码器的两个席位：与 pet_recycle 的 slots 返回口径保持一致
  select coalesce(jsonb_agg(jsonb_build_object(
           'slot', s.slot,
           'busy', (r.ready_at is not null and r.ready_at > now()),
           'remain_sec', case when r.ready_at is null or r.ready_at <= now() then 0
                              else ceil(extract(epoch from (r.ready_at - now())))::int end
         ) order by s.slot), '[]'::jsonb)
    into v_slots
    from (values (1), (2)) as s(slot)
    left join public.pet_reset_slot r
           on r.class = v_class and r.student_name = v_name and r.slot = s.slot;

  return jsonb_build_object(
    'ok', true,
    'pets',  v_pets,
    'eggs',  v_eggs,
    'items', v_items,
    'reset_slots', v_slots,
    'server_now', now()
  );
end;
$$;

grant execute on function public.pet_get_bag(text, text) to anon, authenticated;

-- ============================================================================
-- 2. 执行后自查（只读，可另行运行）
-- ============================================================================
-- ① 函数返回体已带 reset_slots（应返回 2 条，slot 为 1、2）：
-- select jsonb_pretty(public.pet_get_bag('班级', '姓名') -> 'reset_slots');
-- ② 正在冷却的席位数（用于和 ① 对照）：
-- select slot, ready_at, (ready_at is not null and ready_at > now()) as busy,
--        greatest(0, ceil(extract(epoch from (ready_at - now()))))::int as remain_sec
--   from public.pet_reset_slot
--  where class = '班级' and student_name = '姓名' and ready_at > now()
--  order by slot;
-- ③ 学生端验收：
--   打开背包 → 基因重置编码器：
--     · 无冷却时两席位显示「可用」，不出现红色冷却提示，确认按钮可点；
--     · 有冷却的席位显示倒计时，两个都冷却时才出现「两个席位都在冷却」；
--     · 倒计时归零后席位自动变回「可用」，无需刷新；
--     · 回收成功后对应席位进入 8 小时倒计时，另一席仍可用。
