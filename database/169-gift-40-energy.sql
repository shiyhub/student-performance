-- ============================================================
-- 169. 全服赠送 40 星宠能量
-- ------------------------------------------------------------
-- 一次性活动：v275（基因解码仪 / 基因重置编码器）上线，给每位学生
-- 送 40 星宠能量 —— 两颗普通盲盒蛋（20 能量/颗），或一颗指定星宠蛋（40），
-- 也可以兑一枚基因码（40 能量/枚，与指定蛋同价）。
--
-- 走唯一写入口 pet_energy_add：钱包余额与 pet_energy_ledger 流水一起写，
-- 不直接 update student_wallet（否则流水对不上）。
--
-- 幂等：pet_gift_log 主键 (gift_key, class, student_name) 防重。
--       同一个 gift_key 第二次执行时，insert 打不进去 → 跳过该生，不会重复发。
--       要再发一次（比如二期活动），换一个 gift_key 重跑即可。
--
-- 依赖：158（宠物模块）/ 166（星宠能量）/ 168（本次道具）。可重复执行。
-- 影响：student_wallet.energy +40、pet_energy_ledger 每人 +1 条（source='gift'）
-- ============================================================

-- ------------------------------------------------------------
-- 0. 前置守卫
-- ------------------------------------------------------------
do $$
begin
  if to_regclass('public.student_info') is null
     or to_regclass('public.student_wallet') is null
     or to_regprocedure('public.pet_energy_add(text,text,int,text,text,text)') is null then
    raise exception '缺 166 星宠能量补丁（student_wallet / pet_energy_add），请先执行';
  end if;
end $$;

-- ------------------------------------------------------------
-- 1. 礼物台账：谁在哪个活动里领过多少
-- ------------------------------------------------------------
create table if not exists public.pet_gift_log (
  gift_key     text not null,                  -- 活动标记，如 v275-gift-40
  class        text not null,
  student_name text not null,
  amount       int  not null,
  at           timestamptz not null default now(),
  primary key (gift_key, class, student_name)
);

comment on table public.pet_gift_log is '星宠能量赠送台账：防重复发放，一次活动一个 gift_key';

alter table public.pet_gift_log enable row level security;

-- 不给 anon / authenticated 任何策略：只有 service_role 与 definer 函数能碰
drop policy if exists pet_gift_log_read on public.pet_gift_log;

create index if not exists idx_pet_gift_log_stu
  on public.pet_gift_log(class, student_name, at desc);

-- ------------------------------------------------------------
-- 2. 发放
-- ------------------------------------------------------------
do $$
declare
  v_key   text := 'v275-gift-40';
  v_amt   int  := 40;
  v_note  text := 'v275 解码仪与重置编码器上线赠送';
  v_row   record;
  v_ok    int  := 0;
  v_skip  int  := 0;
begin
  for v_row in
    select s.class, s.student_name
      from public.student_info s
     order by s.class, s.student_name
  loop
    insert into public.pet_gift_log(gift_key, class, student_name, amount)
    values (v_key, v_row.class, v_row.student_name, v_amt)
    on conflict (gift_key, class, student_name) do nothing;

    -- 插进去了才发；已领过的（conflict）直接跳过
    if found then
      perform public.pet_energy_add(
        v_row.class, v_row.student_name, v_amt, 'gift', v_key, v_note);
      v_ok := v_ok + 1;
    else
      v_skip := v_skip + 1;
    end if;
  end loop;

  raise notice '169 赠送完成：新发放 % 人，已领过跳过 % 人，每人 % 点', v_ok, v_skip, v_amt;
end $$;

-- ------------------------------------------------------------
-- 3. 自检（在 SQL 编辑器里直接看结果）
-- ------------------------------------------------------------
-- 台账人数 vs 学生人数
select
  (select count(*) from public.pet_gift_log where gift_key = 'v275-gift-40') as 已发放人数,
  (select count(*) from public.student_info)                                as 学生总数,
  (select count(*) from public.pet_energy_ledger
    where source = 'gift' and ref = 'v275-gift-40')                         as 流水条数,
  (select coalesce(sum(amount), 0) from public.pet_energy_ledger
    where source = 'gift' and ref = 'v275-gift-40')                         as 发放能量合计;
