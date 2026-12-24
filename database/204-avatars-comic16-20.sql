-- ============================================================================
-- 204-avatars-comic16-20.sql
--   上架 5 张新头像，全部归入【现有分类「漫画头像」】，不新建分类，统一 36 星光值。
--
--     · comic16 绯樱映雪  （樱花树下银发红瞳·和风少女）
--     · comic17 霜华映月  （白发回眸·黑白线稿·金徽）
--     · comic18 鎏金回响  （金发耳机·银杏金叶侧颜）
--     · comic19 云巅白羽  （蓝天白鸽·山岩上的银发少年）
--     · comic20 墨羽清音  （水墨圆雀·戴耳机单脚站立）
--
--   分类名不写死：直接沿用线上 comic15 所在的那个分类，
--   找不到才退回「漫画头像」，确保不会因为名字不一致而冒出新分类。
--   排序：接在 comic15 之后，依次 +1。
--
--   配套文件（须一起上传仓库才生效）：
--     · assets/avatars/comic16.webp ~ comic20.webp        512×512 主图
--     · assets/avatars/comic16-s.webp ~ comic20-s.webp    256×256 缩略图（墙上/小图用）
--     · js/student.js  AVATAR_SM_KEYS 已加 comic16~20；
--                      IMG_KEY_RE / isNewKey 的 comic 段扩到 20
--     · sw.js          缓存 sp-cache-v200，预缓存 +10 个文件
--
--   说明：set_student_avatar 只校验「商品存在 + 学生已拥有」，不写死头像名单，
--         插商品行即可佩戴，无需改函数。
--   可重复执行（幂等）：已存在则更新名称/价格/分类/排序。
--
--   执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- ============================================================================

do $$
declare
  v_comic text;
  v_base  int;
begin
  -- 漫画头像分类：沿用 comic15 所在分类
  select nullif(btrim(group_name), '') into v_comic
    from public.shop_item
   where item_key = 'comic15' and item_type = 'avatar';

  if v_comic is null then
    select nullif(btrim(group_name), '') into v_comic
      from public.shop_item
     where item_type = 'avatar' and group_name like '%漫画%'
     order by sort_order
     limit 1;
  end if;
  if v_comic is null then v_comic := '漫画头像'; end if;

  -- 排序基准：固定取 comic15 的 sort_order（重复执行时不会把自己上次插入的排序再往后推）
  select sort_order into v_base
    from public.shop_item
   where item_key = 'comic15' and item_type = 'avatar';
  if v_base is null then
    select coalesce(max(sort_order), 1354) into v_base
      from public.shop_item
     where item_type = 'avatar'
       and item_key not in ('comic16','comic17','comic18','comic19','comic20');
  end if;

  insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
  values
    ('comic16', 'avatar', '绯樱映雪', 36, v_comic, v_base + 1, true),
    ('comic17', 'avatar', '霜华映月', 36, v_comic, v_base + 2, true),
    ('comic18', 'avatar', '鎏金回响', 36, v_comic, v_base + 3, true),
    ('comic19', 'avatar', '云巅白羽', 36, v_comic, v_base + 4, true),
    ('comic20', 'avatar', '墨羽清音', 36, v_comic, v_base + 5, true)
  on conflict (item_key) do update
    set item_type  = excluded.item_type,
        name       = excluded.name,
        price      = excluded.price,
        group_name = excluded.group_name,
        sort_order = excluded.sort_order,
        enabled    = true,
        updated_at = now();
end;
$$;

notify pgrst, 'reload schema';

-- ----------------------------------------------------------------------------
-- 自检（本次执行显示的就是这一条）
-- ----------------------------------------------------------------------------
select jsonb_pretty(jsonb_build_object(
  '本次 5 张是否在架', (
    select coalesce(jsonb_agg(jsonb_build_object(
             '键名', s.item_key, '名称', s.name, '价格', s.price,
             '分类', s.group_name, '排序', s.sort_order
           ) order by s.sort_order), '[]'::jsonb)
      from public.shop_item s
     where s.item_key in ('comic16','comic17','comic18','comic19','comic20')
       and s.enabled
  ),
  '价格是否全为 36', (
    select count(*)::int = 5
      from public.shop_item
     where item_key in ('comic16','comic17','comic18','comic19','comic20')
       and enabled and price = 36
  ),
  '分类是否与 comic15 一致', (
    select count(distinct group_name)::int = 1
      from public.shop_item
     where item_key in ('comic15','comic16','comic17','comic18','comic19','comic20')
  ),
  '漫画头像分类现有款数', (
    select count(*)::int
      from public.shop_item
     where item_type = 'avatar' and enabled
       and group_name = (select group_name from public.shop_item where item_key = 'comic15')
  )
)) as 检查结果;
