-- ============================================================================
-- 187 · 恢复 pet_get_bag 的盲盒蛋解析字段（基因解码仪 / 镊子入口 / 回收提示）
-- ----------------------------------------------------------------------------
-- 问题：
--   168 版 pet_get_bag 会返回盲盒蛋解析结果与回收估值
--   （revealed / rare / reveal_name / reveal_img / recycle_gain），
--   js/pet.js 的蛋卡靠这几个字段区分「基因未解析 / 已解析 / 稀有基因·形象未知」，
--   并决定显示哪些按钮：
--     · 未解析 → 解析基因 + 加速
--     · 已解析 / 指定蛋 → 加速（时空孵化箱、镊子） + 回收
--   181 与 183 重写 pet_get_bag 时复制了旧版（158/164）的蛋字段，把这 5 个字段弄丢：
--     · 所有盲盒蛋都显示「基因未解析」，解析过的也变回未解析；
--     · 已解析的盲盒蛋永远走不到「已解析」分支，镊子按钮不渲染
--       （学生反馈「镊子无法使用」）；
--     · 蛋卡上的「回收 +N」按钮也不出现；
--     · 点「解析基因」成功后重拉背包又显示未解析。
--   解析结果本身还在库里（pet_egg_item.reveal_key / revealed_at），只是接口没返回。
--
-- 修复：
--   重建 pet_get_bag：保留 183 的全部字段（pets 的 outfit / skin2_img、reset_slots 等），
--   蛋项补回：
--     revealed      是否已解析（reveal_key 非空）
--     rare          解析出的是否隐藏款（pet_species.is_hidden 或 tier <> 'normal'）
--     reveal_name   普通物种的解析名字；隐藏款返回 ''（前端显示「？？？」）
--     reveal_img    普通物种的解析幼年图；隐藏款返回 ''
--     recycle_gain  回收蛋退回能量 = floor(cost / 2)，与 176 pet_recycle 口径一致
--   只加字段，不改旧字段、不改表结构、不改数据。
--
-- 幂等：create or replace，可重复执行。
-- 顺序：先执行 183（reset_slots）再执行本脚本；本脚本也已包含 183 的 reset_slots，
--       单独执行同样可用（但之后若又去执行 183，会把本脚本的字段覆盖掉）。
--       （编号说明：186 已被 score-ledger-close-loop 占用，本脚本顺延为 187）
-- ============================================================================

-- 0. 前置检查
do $$
begin
  if to_regclass('public.pet_egg_item') is null then
    raise exception '缺少 public.pet_egg_item，请先确认 158 已执行';
  end if;
  if not exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = 'pet_egg_item'
                    and column_name = 'reveal_key') then
    raise exception 'pet_egg_item 缺少 reveal_key 列，请确认 168-gene-decoder-reset.sql 已执行';
  end if;
  if to_regclass('public.pet_reset_slot') is null then
    raise exception '缺少 public.pet_reset_slot，请先确认 158 / 176 已执行';
  end if;
end $$;

-- 1. pet_get_bag：183 全字段 + 盲盒蛋解析/回收字段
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
-- ① 返回的蛋已带解析字段与回收估值（看 revealed / rare / reveal_name / reveal_img / recycle_gain）：
-- select jsonb_pretty(public.pet_get_bag('班级', '姓名') -> 'eggs');
-- ② 各个蛋的解析状态（应与 ① 一一对应）：
-- select id, is_blind, reveal_key, revealed_at, cost,
--        greatest(0, floor(coalesce(cost, 0) / 2.0))::int as recycle_gain
--   from public.pet_egg_item
--  where class = '班级' and student_name = '姓名' and status = 'waiting'
--  order by created_at;
-- ③ 学生端验收（刷新后）：
--   背包 → 蛋：
--     · 未解析的盲盒蛋：有「解析基因」+ 加速（时空孵化箱 / 镊子）；点「解析基因」后
--       显示「已识别」物种名与幼年图，稀有款显示「？？？」；
--     · 已解析的普通盲盒蛋 / 指定蛋（孵化中）：显示「时空孵化箱 ×N」「镊子 ×N」，
--       有基因重置编码器时还有「回收 +N」；点镊子提示「加速 3 小时，还需 …」；
--     · 背包有镊子且蛋在孵化中，镊子按钮应不再是灰色。
