-- ============================================================================
-- 162-avatars-comic13-game19.sql
--   上架 6 张新头像，全部归入【现有分类】，不新建分类，统一 36 星光值。
--
--     · comic13 白帽 / comic14 线稿 / comic15 铅笔   → 分类「漫画头像」
--     · game19  护目·蓝管 / game20 护目·夜行 / game21 护目·花房 → 分类「游戏风」
--
--   分类名不写死：直接沿用线上 comic12 / game17 所在的那个分类，
--   找不到才退回「漫画头像」/「游戏风」，确保不会因为名字不一致而冒出新分类。
--
--   排序：comic13~15 接在 comic12（1351）之后；game19~21 接在 game18（1218）之后。
--
--   配套文件（须一起上传仓库才生效）：
--     · assets/avatars/comic13.webp / comic13-s.webp    512 / 256
--     · assets/avatars/comic14.webp / comic14-s.webp    512 / 256
--     · assets/avatars/comic15.webp / comic15-s.webp    512 / 256
--     · assets/avatars/game19.webp  / game19-s.webp     512 / 256
--     · assets/avatars/game20.webp  / game20-s.webp     512 / 256
--     · assets/avatars/game21.webp  / game21-s.webp     512 / 256
--     · js/student.js  AVATAR_SM_KEYS 已加 6 个 key；
--                      IMG_KEY_RE / isNewKey 的 comic 段扩到 15、game 段扩到 21
--     · sw.js          缓存 sp-cache-v151，预缓存 +12 个文件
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
  v_game  text;
begin
  -- 漫画头像分类：沿用 comic12 所在分类
  select nullif(btrim(group_name), '') into v_comic
    from public.shop_item
   where item_key = 'comic12' and item_type = 'avatar';

  if v_comic is null then
    select nullif(btrim(group_name), '') into v_comic
      from public.shop_item
     where item_type = 'avatar' and group_name like '%漫画%'
     order by sort_order
     limit 1;
  end if;
  if v_comic is null then v_comic := '漫画头像'; end if;

  -- 游戏风分类：沿用 game17 所在分类
  select nullif(btrim(group_name), '') into v_game
    from public.shop_item
   where item_key = 'game17' and item_type = 'avatar';

  if v_game is null then
    select nullif(btrim(group_name), '') into v_game
      from public.shop_item
     where item_type = 'avatar' and group_name like '%游戏%'
     order by sort_order
     limit 1;
  end if;
  if v_game is null then v_game := '游戏风'; end if;

  insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
  values
    ('comic13', 'avatar', '白帽',       36, v_comic, 1352, true),
    ('comic14', 'avatar', '线稿',       36, v_comic, 1353, true),
    ('comic15', 'avatar', '铅笔',       36, v_comic, 1354, true),
    ('game19',  'avatar', '护目·蓝管',  36, v_game,  1219, true),
    ('game20',  'avatar', '护目·夜行',  36, v_game,  1220, true),
    ('game21',  'avatar', '护目·花房',  36, v_game,  1221, true)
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
  '本次 6 张是否在架', (
    select coalesce(jsonb_agg(jsonb_build_object(
             '键名', s.item_key, '名称', s.name, '价格', s.price,
             '分类', s.group_name, '排序', s.sort_order
           ) order by s.group_name, s.sort_order), '[]'::jsonb)
      from public.shop_item s
     where s.item_key in ('comic13','comic14','comic15','game19','game20','game21')
       and s.enabled
  ),
  '价格是否全为 36', (
    select count(*)::int = 6
      from public.shop_item
     where item_key in ('comic13','comic14','comic15','game19','game20','game21')
       and enabled and price = 36
  ),
  '是否只落在现有分类', (
    select coalesce(jsonb_agg(distinct s.group_name), '[]'::jsonb)
      from public.shop_item s
     where s.item_key in ('comic13','comic14','comic15','game19','game20','game21')
  ),
  '现有头像分类一览', (
    select coalesce(jsonb_agg(jsonb_build_object('分类', t.group_name, '款数', t.n)
             order by t.n desc), '[]'::jsonb)
      from (
        select group_name, count(*)::int as n
          from public.shop_item
         where item_type = 'avatar' and enabled and coalesce(group_name, '') <> ''
         group by group_name
      ) t
  )
)) as 检查结果;

-- 期望：
--   · 「本次 6 张是否在架」列出 6 条，价格都是 36
--   · 「价格是否全为 36」为 true
--   · 「是否只落在现有分类」只有 2 个分类名，且都是原本就有的
--   · 漫画头像 15 款（原 12 + 新 3），游戏风 21 款（原 18 + 新 3）
