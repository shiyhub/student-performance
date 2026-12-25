-- ============================================================================
-- 140-crew-themes-4.sql
--   上架 4 套「合影」卡片主题（crew1 ~ crew4），统一定价 36 星光值。
--
--   配套文件（须一起上传才生效）：
--     · assets/themes/crew1..4.webp      每张 480×452（卡片比例 1.06）
--     · js/student.js   CARD_THEMES 已加 4 项（彩泡欢歌 / 草间晴日 / 台前灯暖 / 猫耳浮光）
--     · css/student.css v206 区块：4 条背景图 + 4 组配色 + crew 前缀的层级规则
--     · sw.js           缓存版本 v109，预缓存已加 4 个文件
--
--   素材口径：原图五人横构图，硬 cover 会裁掉两端的人，所以走「扩图」——
--     底图 = 原图 cover 后高斯模糊（同色延伸），前景 = 原图等比缩小后完整贴底，
--     人物一个不少；人脸落在头像圆（y 48~266）之外，姓名带压在胸口/腿部。
--
--   说明：set_student_card_theme 只校验「商品存在 + 学生已拥有」，不写死主题名单，
--         所以插完商品行即可佩戴，无需改函数。
--   可重复执行（幂等）。
-- ============================================================================

-- ------------------------------------------------------------
-- 1. 4 套合影主题（sort_order 4240 起，接在 18 套场景主题 4060-4230 之后）
-- ------------------------------------------------------------
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
values
  ('crew1', 'theme', '彩泡欢歌', 36, '合影主题', 4240, true),
  ('crew2', 'theme', '草间晴日', 36, '合影主题', 4250, true),
  ('crew3', 'theme', '台前灯暖', 36, '合影主题', 4260, true),
  ('crew4', 'theme', '猫耳浮光', 36, '合影主题', 4270, true)
on conflict (item_key) do update
  set item_type  = excluded.item_type,
      name       = excluded.name,
      price      = excluded.price,
      group_name = excluded.group_name,
      sort_order = excluded.sort_order,
      enabled    = excluded.enabled,
      updated_at = now();

notify pgrst, 'reload schema';

-- ------------------------------------------------------------
-- 2. 自检：应返回 4 行，price 全部 36，group_name = 合影主题
-- ------------------------------------------------------------
select item_key, name, price, group_name, sort_order, enabled
  from public.shop_item
 where item_key like 'crew%'
 order by sort_order;
