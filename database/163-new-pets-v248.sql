-- ============================================================
-- 163: 新增 8 只宠物（猞猁 / 雪鸮 / 雪豹 / 金渐层 / 哈士奇 / 萨摩耶 / 大熊猫 / 小熊猫）
-- 依赖：158 号（pet_species / shop_item），可重复执行（幂等）
-- 素材：assets/pets/<key>-{baby,adult,skin}.webp 与 -s.webp；微笑精灵图 assets/pets/smile/<key>-*.webp
-- 微笑数据：js/pet-smile-data.js、js/pet-face.js 同步登记
-- ============================================================

insert into public.pet_species
  (pet_key, name, trait, copy, baby_img, adult_img, skin_img, has_skin, color, color_alt, is_hidden, sort_order)
values
  ('lynx',         '短尾猞猁',   '观察型',
   '耳朵上两撮黑毛最灵敏，总能先听见答案的方向。',
   'assets/pets/lynx-baby.webp',         'assets/pets/lynx-adult.webp',         'assets/pets/lynx-skin.webp',         true, '#D2BA99', '#E1D1BB', false, 150),
  ('snowy-owl',    '极地雪鸮',   '沉稳型',
   '夜里也睁着大眼睛，安静地把每件事看清楚。',
   'assets/pets/snowy-owl-baby.webp',    'assets/pets/snowy-owl-adult.webp',    'assets/pets/snowy-owl-skin.webp',    true, '#CCC1B6', '#DDD6CE', false, 160),
  ('snow-leopard', '霜纹雪豹',   '敏捷型',
   '脚步轻得听不见，遇到难题也是一跃就过。',
   'assets/pets/snow-leopard-baby.webp', 'assets/pets/snow-leopard-adult.webp', 'assets/pets/snow-leopard-skin.webp', true, '#B8B8B4', '#CFCFCD', false, 170),
  ('golden-cat',   '蜜金渐层',   '温柔型',
   '毛色像午后阳光，慢慢陪你把题做完。',
   'assets/pets/golden-cat-baby.webp',   'assets/pets/golden-cat-adult.webp',   'assets/pets/golden-cat-skin.webp',   true, '#CAB390', '#DBCCB5', false, 180),
  ('husky',        '雪橇二哈',   '乐观型',
   '跑错了路也照样开心，回头再跑一遍就好。',
   'assets/pets/husky-baby.webp',        'assets/pets/husky-adult.webp',        'assets/pets/husky-skin.webp',        true, '#C9C4BF', '#DBD8D4', false, 190),
  ('samoyed',      '雪团萨摩',   '友善型',
   '见谁都摇尾巴，把好心情分给身边每个人。',
   'assets/pets/samoyed-baby.webp',      'assets/pets/samoyed-adult.webp',      'assets/pets/samoyed-skin.webp',      true, '#D3CCC1', '#E2DDD6', false, 200),
  ('panda',        '滚滚熊猫',   '沉稳型',
   '抱着竹子慢慢啃，难题也一口一口咬开。',
   'assets/pets/panda-baby.webp',        'assets/pets/panda-adult.webp',        'assets/pets/panda-skin.webp',        true, '#D1CBC4', '#E0DCD7', false, 210),
  ('red-panda',    '火尾小熊猫', '探索型',
   '尾巴一卷就出发，总想去看看下一棵树。',
   'assets/pets/red-panda-baby.webp',    'assets/pets/red-panda-adult.webp',    'assets/pets/red-panda-skin.webp',    true, '#C69878', '#D9BAA5', false, 220)
on conflict (pet_key) do update
  set name       = excluded.name,
      trait      = excluded.trait,
      copy       = excluded.copy,
      baby_img   = excluded.baby_img,
      adult_img  = excluded.adult_img,
      skin_img   = excluded.skin_img,
      has_skin   = excluded.has_skin,
      color      = excluded.color,
      color_alt  = excluded.color_alt,
      is_hidden  = excluded.is_hidden,
      sort_order = excluded.sort_order;

-- ------------------------------------------------------------
-- 指定宠物蛋：按 158 号同一套写法补上（40 星光值，幂等）
-- ------------------------------------------------------------
insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled, note)
select 'egg:' || s.pet_key, 'pet_egg', s.name || '宠物蛋', 40, '宠物蛋', 5200 + s.sort_order, true,
       '孵出「' || s.name || '」；在背包里用小型孵蛋器直接打开'
  from public.pet_species s
 where s.enabled and not s.is_hidden
on conflict (item_key) do update
  set item_type  = excluded.item_type,
      name       = excluded.name,
      price      = excluded.price,
      group_name = excluded.group_name,
      sort_order = excluded.sort_order,
      enabled    = true,
      note       = excluded.note,
      updated_at = now();

-- 校验：
--   select count(*) from public.pet_species;                       -- 158 为 19，执行后 27
--   select pet_key, name, sort_order from public.pet_species order by sort_order desc limit 8;
--   select count(*) from public.shop_item where item_type='pet_egg'; -- 应为「非隐藏物种数 + 1（盲盒）」
