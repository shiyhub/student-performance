-- ============================================================
-- 146-avatar-upload.sql
--   教师端「头像上传」上线 + 新上架 5 张拟人漫画头像
--
-- 本次做三件事：
--   A. 建一个公开读的存储桶 avatars（只给已登录教师写权限）。
--      浏览器把图片压成 512 / 256 两个 WebP 传进来，学生端直接用
--      /storage/v1/object/public/avatars/xxx.webp 读，不需要登录。
--   B. 新增 admin_add_avatar 函数：上传完成后由它把商品写进 shop_item。
--      **只允许归入已存在的头像分类**：分组名必须在现有分类里找得到，
--      找不到直接报错，绝不会凭一个名字新建分类。
--      同时校验：键名格式、存储里确实有这张图、价格范围。
--   C. 把 5 张新头像（comic8 ~ comic12）上架到现有分类「漫画头像」，
--      定价 36，与 comic1~7 同价，排在同分类末尾。
--
-- 执行位置：Supabase → SQL Editor → 整段粘贴 → Run
-- 前置：109（商店目录）、139（漫画头像分类）已执行
-- 可重复执行：桶、策略、函数都是 if not exists / or replace，
--            商品行 conflict 时更新，不会重复上架。
-- ============================================================

-- ------------------------------------------------------------
-- 1. 存储桶 avatars（公开读，教师可写）
-- ------------------------------------------------------------
insert into storage.buckets (id, name, public)
values ('avatars', 'avatars', true)
on conflict (id) do update set public = true;

-- 桶策略：只有已登录教师能增删改；匿名端不加任何策略
-- （public 桶的直读地址 /object/public/... 不受 RLS 限制，学生端照常显示）
drop policy if exists avatars_bucket_teacher_all on storage.objects;
create policy avatars_bucket_teacher_all on storage.objects
  for all to authenticated
  using (bucket_id = 'avatars')
  with check (bucket_id = 'avatars');

-- ------------------------------------------------------------
-- 2. 入库函数：上传完成后写商品行
--    参数：键名 / 名称 / 价格 / 归入分类（必须已存在）
-- ------------------------------------------------------------
create or replace function public.admin_add_avatar(
  p_item_key text,
  p_name     text,
  p_price    int,
  p_group    text
)
returns jsonb
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_key    text := lower(btrim(coalesce(p_item_key, '')));
  v_name   text := nullif(btrim(coalesce(p_name, '')), '');
  v_group  text := nullif(btrim(coalesce(p_group, '')), '');
  v_price  int  := coalesce(p_price, 0);
  v_groups text[];
  v_sort   int;
  v_exists boolean := false;
begin
  -- 键名：up + 8~16 位十六进制（前端按「原图 SHA-256 前 10 位」生成）
  if v_key !~ '^up[0-9a-f]{8,16}$' then
    raise exception '键名格式不对（应形如 up1a2b3c4d5e）';
  end if;
  if v_name is null then
    v_name := '新头像';
  end if;
  v_name := left(v_name, 12);
  if v_price < 0 or v_price > 200 then
    raise exception '价格需在 0~200 星光值之间';
  end if;

  -- 只认现有分类：分类名必须已经出现在头像类商品里
  select array_agg(distinct group_name)
    into v_groups
    from public.shop_item
   where item_type = 'avatar'
     and enabled
     and coalesce(btrim(group_name), '') <> '';

  if v_group is null or v_groups is null or not (v_group = any (v_groups)) then
    raise exception '分类不存在，请从现有头像分类中选择'
      using hint = coalesce(array_to_string(v_groups, ' / '), '当前还没有任何头像分类');
  end if;

  -- 存储里必须已经有这张图，否则上架了也是空图
  if not exists (
    select 1 from storage.objects
     where bucket_id = 'avatars' and name = v_key || '.webp'
  ) then
    raise exception '存储里还没有这张图，请先上传成功再入库';
  end if;

  select exists (select 1 from public.shop_item where item_key = v_key)
    into v_exists;

  if v_exists then
    update public.shop_item
       set name = v_name, price = v_price, group_name = v_group,
           enabled = true, updated_at = now()
     where item_key = v_key;
    return jsonb_build_object('ok', true, 'existed', true, 'item_key', v_key,
                              'group', v_group, 'price', v_price);
  end if;

  select coalesce(max(sort_order), 9000) + 10
    into v_sort
    from public.shop_item
   where item_type = 'avatar' and group_name = v_group;

  insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
  values (v_key, 'avatar', v_name, v_price, v_group, v_sort, true);

  return jsonb_build_object('ok', true, 'existed', false, 'item_key', v_key,
                            'group', v_group, 'price', v_price, 'sort_order', v_sort);
end;
$$;

revoke execute on function public.admin_add_avatar(text, text, int, text) from public, anon;
grant  execute on function public.admin_add_avatar(text, text, int, text) to authenticated;

-- ------------------------------------------------------------
-- 3. 上架 5 张新头像（归入现有分类「漫画头像」，不新建分类）
--    comic8  白袍兽人 · comic9  独眼星帽 · comic10 铁面医师
--    comic11 鸭舌帽猴 · comic12 雪团小鸟
--    素材：assets/avatars/comicN.webp（512）+ comicN-s.webp（256）
--
--    分类名不写死：直接沿用线上 comic7 所在的那个分类
--    （139 号没跑过时，线上分类名可能是在控制台手填的），
--    找不到 comic7 才退回「漫画头像」，确保不会因为名字不一致而出现新分类。
-- ------------------------------------------------------------
do $$
declare
  v_group text;
begin
  select nullif(btrim(group_name), '') into v_group
    from public.shop_item
   where item_key = 'comic7' and item_type = 'avatar';

  if v_group is null then
    select nullif(btrim(group_name), '') into v_group
      from public.shop_item
     where item_type = 'avatar' and group_name like '%漫画%'
     order by sort_order
     limit 1;
  end if;
  if v_group is null then v_group := '漫画头像'; end if;

  insert into public.shop_item(item_key, item_type, name, price, group_name, sort_order, enabled)
  values
    ('comic8',  'avatar', '白袍兽人', 36, v_group, 1347, true),
    ('comic9',  'avatar', '独眼星帽', 36, v_group, 1348, true),
    ('comic10', 'avatar', '铁面医师', 36, v_group, 1349, true),
    ('comic11', 'avatar', '鸭舌帽猴', 36, v_group, 1350, true),
    ('comic12', 'avatar', '雪团小鸟', 36, v_group, 1351, true)
  on conflict (item_key) do update
    set name = excluded.name,
        price = excluded.price,
        group_name = excluded.group_name,
        sort_order = excluded.sort_order,
        enabled = true,
        updated_at = now();
end;
$$;

-- ------------------------------------------------------------
-- 4. 自检（本次执行显示的就是这一条）
-- ------------------------------------------------------------
select jsonb_pretty(jsonb_build_object(
  '存储桶', (
    select jsonb_build_object('id', b.id, 'public', b.public)
      from storage.buckets b where b.id = 'avatars'
  ),
  '桶策略数', (
    select count(*)::int from pg_policies
     where schemaname = 'storage' and tablename = 'objects'
       and policyname = 'avatars_bucket_teacher_all'
  ),
  '入库函数', (
    select count(*)::int from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'admin_add_avatar'
  ),
  '新 5 张所在分类', (
    select coalesce(string_agg(distinct s.group_name, ' / '), '（无）')
      from public.shop_item s
     where s.item_key in ('comic8','comic9','comic10','comic11','comic12') and s.enabled
  ),
  '该分类在架数量', (
    select count(*)::int
      from public.shop_item s
     where s.item_type = 'avatar' and s.enabled
       and s.group_name = (select group_name from public.shop_item where item_key = 'comic7')
  ),
  '本次 5 张是否在架', (
    select coalesce(jsonb_agg(jsonb_build_object(
             '键名', s.item_key, '名称', s.name, '价格', s.price, '排序', s.sort_order
           ) order by s.sort_order), '[]'::jsonb)
      from public.shop_item s
     where s.item_key in ('comic8','comic9','comic10','comic11','comic12')
       and s.enabled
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
--   · 存储桶 public = true，桶策略数 = 1，入库函数 = 1
--   · 漫画头像分类在架 12 款（原 7 + 新 5）
--   · 「本次 5 张是否在架」列出 5 条，价格都是 36
