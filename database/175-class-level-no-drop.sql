-- ============================================================
-- 175-class-level-no-drop.sql
-- 班级等级只升不降：任何「扣回 / 重算」路径都不得把 class_progress.level 降级
-- ------------------------------------------------------------
-- 现象：班级等级总在 Lv.7 与 Lv.8 之间来回「徘徊」。
--
-- 原因（不是显示 bug）：
--   · 班级星光值 class_progress.xp 按「累计获得 - 回退」记净值；
--     班级星光值 11000 是 Lv.8 的门槛（125 曲线：Lv7=9000 / Lv8=11000 / Lv9=13000）。
--   · 109 的 class_add_xp 本意只升不降（v_new > v_old 才写 level），
--     但后来 144 / 145 / 149 / 150 / 154 / 155 在「回退星光」时都补了一句
--     update class_progress set level = class_level_of(xp)  ← 按净值重算等级，
--     于是任何一次扣回（改/删日常表现记录、撤销考试加分、删挑战记录、
--     手动任务退款、一键重算出现负差额）都会把 level 直接打回低一级。
--   · 学生再得点星光，xp 回到 11000，level 又升回 8 —— 只要班级 xp 贴着门槛
--     （线上当前 11108，只比 11000 多 108），就会反复 7↔8 摆动。
--
-- 修复：在 class_progress 上装一个 BEFORE UPDATE 触发器，凡是要把 level
--       改小的，一律拉回旧值。不改任何业务函数（star_adjust_xp 等一字不动），
--       xp 照旧记净值、进度百分比照旧实时反映，只是「等级不倒退」。
--       反复升降也不会重复发抽奖机会（class_add_xp 的 on conflict do nothing）。
--
-- 可重复执行。执行位置：Supabase Dashboard → SQL Editor（整段 Run）。
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置检查
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.class_progress') is null then
    raise exception '缺少 public.class_progress，请先执行 109-star-currency.sql';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 触发器函数：等级不低于旧值
-- ------------------------------------------------------------
create or replace function public.class_level_keep_max()
returns trigger
language plpgsql
set search_path to 'public'
as $$
begin
  if coalesce(new.level, 1) < coalesce(old.level, 1) then
    new.level := old.level;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_class_level_no_drop on public.class_progress;
create trigger trg_class_level_no_drop
before update of level on public.class_progress
for each row execute function public.class_level_keep_max();

-- ------------------------------------------------------------
-- 2. 验证（取消注释后执行）
-- ------------------------------------------------------------
-- ① 当前班级等级 / 门槛对照
-- select class, xp, level, public.class_level_of(xp) as calc_level
--   from public.class_progress order by xp desc;
--
-- ② 模拟回退脚本的重算写法（把 level 照当前 xp 硬算）：执行后 level 应保持原值
-- update public.class_progress set level = public.class_level_of(xp) where true;
-- select class, xp, level from public.class_progress order by xp desc;
--
-- ③ 触发器在位
-- select tgname from pg_trigger
--  where tgrelid = 'public.class_progress'::regclass and not tgisinternal;
-- 预期：trg_class_level_no_drop
--
-- 说明：以后若真要「降级」（比如调整曲线重设等级），先
--       drop trigger trg_class_level_no_drop on public.class_progress;
--       或暂时 disable trigger，改完再启用。
