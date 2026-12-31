-- ============================================================
-- 220-exam-photo-import-20261231.sql
-- 六年级一班：数学第七单元 / 英语第六七单元测试 / 英语第八九单元测试
-- 成绩来源：照片模型识图 + 老师逐格核对修正（杨桃花/杨嘉豪 数学七 9、刘翼婷 34、杨叶珊 英语八九 37、杨雨婷 英语八九 35、杨鑫 英语八九 6）
-- 星光规则：0.25 倍；90 分及以上 0.35 倍；stars = round(score * 倍率)
-- 幂等：同班同日同名批次已存在则整批跳过，不重复发星光；出错整体回滚
-- 说明：英语两批同日同科会触发 exam_batch_guard，故第三批 subject 记「英语（八九单元）」
-- 执行：Supabase → SQL Editor → 整段粘贴 → Run
-- ============================================================

do $$
declare
  v_class  constant text := '六年级一班';
  v_date   constant date := date '2026-12-31';
  v_note   constant text := '照片模型识图录入；星光 0.25 倍，90 分及以上 0.35 倍';
  v_b      record;
  v_r      record;
  v_batch  uuid;
  v_sid    uuid;
  v_stars  int;
  v_mult   numeric;
  v_total  int := 0;
  v_cnt    int := 0;
  v_hi     int := 0;
  v_skip   int := 0;
begin
  if not exists (select 1 from public.student_info where class = v_class) then
    raise exception '班级 % 没有学生记录，请检查班级名称', v_class;
  end if;
  create temp table if not exists _imp_220 (exam_name text, student_name text, score numeric);
  truncate _imp_220;
  insert into _imp_220(exam_name, student_name, score) values
    ('数学第七单元', '谭文博', 45),
    ('数学第七单元', '杨千慧', 45),
    ('数学第七单元', '杨紫睿', 69),
    ('数学第七单元', '谢慕芸', 63),
    ('数学第七单元', '王星宇', 76),
    ('数学第七单元', '杨桃花', 9),
    ('数学第七单元', '卿泽懿', 97),
    ('数学第七单元', '杨悦', 97),
    ('数学第七单元', '杨丽琪', 75),
    ('数学第七单元', '卿芷妍', 42),
    ('数学第七单元', '杨妍晰', 49),
    ('数学第七单元', '卢杨洋', 46),
    ('数学第七单元', '杨嘉豪', 9),
    ('数学第七单元', '王玥', 71),
    ('数学第七单元', '杨沐晴', 95),
    ('数学第七单元', '卿瑶', 55),
    ('数学第七单元', '杨思琪', 44),
    ('数学第七单元', '谭意霖', 76),
    ('数学第七单元', '杨文卓', 45),
    ('数学第七单元', '卿梓桐', 13),
    ('数学第七单元', '杨紫菡', 77),
    ('数学第七单元', '谭欣龙', 82),
    ('数学第七单元', '卿诺晨', 78),
    ('数学第七单元', '梁雅茹', 78),
    ('数学第七单元', '谭奕婷', 54),
    ('数学第七单元', '杨宸', 66),
    ('数学第七单元', '刘翼婷', 34),
    ('数学第七单元', '杨叶珊', 56),
    ('数学第七单元', '谭芸熙', 76),
    ('数学第七单元', '谭雪琪', 71),
    ('数学第七单元', '周劲苗', 81),
    ('数学第七单元', '杨艺彤', 13),
    ('数学第七单元', '卿伟林', 35),
    ('数学第七单元', '杨素菲', 13),
    ('数学第七单元', '杨雨婷', 33),
    ('数学第七单元', '杨依依', 82),
    ('数学第七单元', '杨晨磊', 32),
    ('数学第七单元', '杨书鸿', 94),
    ('数学第七单元', '杨鑫', 18),
    ('数学第七单元', '卿梦雅', 35),
    ('英语第六七单元测试', '谭文博', 48),
    ('英语第六七单元测试', '杨千慧', 51),
    ('英语第六七单元测试', '杨紫睿', 64),
    ('英语第六七单元测试', '谢慕芸', 63),
    ('英语第六七单元测试', '王星宇', 41),
    ('英语第六七单元测试', '杨桃花', 34),
    ('英语第六七单元测试', '卿泽懿', 86),
    ('英语第六七单元测试', '杨悦', 91),
    ('英语第六七单元测试', '杨丽琪', 56),
    ('英语第六七单元测试', '卿芷妍', 44),
    ('英语第六七单元测试', '杨妍晰', 66),
    ('英语第六七单元测试', '卢杨洋', 54),
    ('英语第六七单元测试', '杨嘉豪', 23),
    ('英语第六七单元测试', '王玥', 59),
    ('英语第六七单元测试', '杨沐晴', 86),
    ('英语第六七单元测试', '卿瑶', 62),
    ('英语第六七单元测试', '杨思琪', 56),
    ('英语第六七单元测试', '谭意霖', 38),
    ('英语第六七单元测试', '杨文卓', 53),
    ('英语第六七单元测试', '卿梓桐', 30),
    ('英语第六七单元测试', '杨紫菡', 82),
    ('英语第六七单元测试', '谭欣龙', 81),
    ('英语第六七单元测试', '卿诺晨', 49),
    ('英语第六七单元测试', '梁雅茹', 72),
    ('英语第六七单元测试', '谭奕婷', 68),
    ('英语第六七单元测试', '杨宸', 67),
    ('英语第六七单元测试', '刘翼婷', 63),
    ('英语第六七单元测试', '杨叶珊', 45),
    ('英语第六七单元测试', '谭芸熙', 71),
    ('英语第六七单元测试', '谭雪琪', 67),
    ('英语第六七单元测试', '周劲苗', 72),
    ('英语第六七单元测试', '杨艺彤', 41),
    ('英语第六七单元测试', '卿伟林', 51),
    ('英语第六七单元测试', '杨素菲', 24),
    ('英语第六七单元测试', '杨雨婷', 51),
    ('英语第六七单元测试', '杨依依', 54),
    ('英语第六七单元测试', '杨晨磊', 35),
    ('英语第六七单元测试', '杨书鸿', 81),
    ('英语第六七单元测试', '杨鑫', 45),
    ('英语第六七单元测试', '卿梦雅', 60),
    ('英语第八九单元测试', '谭文博', 41),
    ('英语第八九单元测试', '杨千慧', 64),
    ('英语第八九单元测试', '杨紫睿', 63),
    ('英语第八九单元测试', '谢慕芸', 70),
    ('英语第八九单元测试', '王星宇', 52),
    ('英语第八九单元测试', '杨桃花', 35),
    ('英语第八九单元测试', '卿泽懿', 86),
    ('英语第八九单元测试', '杨悦', 90),
    ('英语第八九单元测试', '杨丽琪', 70),
    ('英语第八九单元测试', '卿芷妍', 63),
    ('英语第八九单元测试', '杨妍晰', 52),
    ('英语第八九单元测试', '卢杨洋', 49),
    ('英语第八九单元测试', '杨嘉豪', 35),
    ('英语第八九单元测试', '王玥', 73),
    ('英语第八九单元测试', '杨沐晴', 95),
    ('英语第八九单元测试', '卿瑶', 73),
    ('英语第八九单元测试', '杨思琪', 57),
    ('英语第八九单元测试', '谭意霖', 40),
    ('英语第八九单元测试', '杨文卓', 53),
    ('英语第八九单元测试', '卿梓桐', 26),
    ('英语第八九单元测试', '杨紫菡', 73),
    ('英语第八九单元测试', '谭欣龙', 83),
    ('英语第八九单元测试', '卿诺晨', 48),
    ('英语第八九单元测试', '梁雅茹', 66),
    ('英语第八九单元测试', '谭奕婷', 73),
    ('英语第八九单元测试', '杨宸', 74),
    ('英语第八九单元测试', '刘翼婷', 53),
    ('英语第八九单元测试', '杨叶珊', 37),
    ('英语第八九单元测试', '谭芸熙', 78),
    ('英语第八九单元测试', '谭雪琪', 80),
    ('英语第八九单元测试', '周劲苗', 87),
    ('英语第八九单元测试', '杨艺彤', 31),
    ('英语第八九单元测试', '卿伟林', 30),
    ('英语第八九单元测试', '杨素菲', 24),
    ('英语第八九单元测试', '杨雨婷', 35),
    ('英语第八九单元测试', '杨依依', 60),
    ('英语第八九单元测试', '杨晨磊', 56),
    ('英语第八九单元测试', '杨书鸿', 88),
    ('英语第八九单元测试', '杨鑫', 6),
    ('英语第八九单元测试', '卿梦雅', 71);

  for v_b in
    select * from (values
      ('数学第七单元', '数学'),
      ('英语第六七单元测试', '英语'),
      ('英语第八九单元测试', '英语（八九单元）')
    ) as t(exam_name, subject)
  loop
    select id into v_batch
      from public.exam_batch
     where class = v_class and exam_name = v_b.exam_name and exam_date = v_date
     limit 1;
    if v_batch is not null then
      raise notice '已存在批次「%」，整批跳过（不重复发星光）', v_b.exam_name;
      v_skip := v_skip + 1;
      continue;
    end if;

    insert into public.exam_batch(class, exam_name, subject, exam_date, note, star_multiplier, visible_parent)
    values (v_class, v_b.exam_name, v_b.subject, v_date, v_note, 0.25, true)
    returning id into v_batch;

    for v_r in
      select student_name, score from _imp_220 where exam_name = v_b.exam_name
    loop
      select id into v_sid
        from public.student_info
       where class = v_class and student_name = v_r.student_name
       limit 1;
      if v_sid is null then
        raise exception '找不到学生「%」（班级 %），已回滚', v_r.student_name, v_class;
      end if;

      v_mult  := case when v_r.score >= 90 then 0.35 else 0.25 end;
      v_stars := round(v_r.score * v_mult)::int;

      insert into public.exam_score(batch_id, student_id, class, student_name, score, star_awarded)
      values (v_batch, v_sid, v_class, v_r.student_name, v_r.score, v_stars);

      if v_stars > 0 then
        perform public.award_exam_stars(v_class, v_r.student_name, v_stars);
      end if;
      v_total := v_total + v_stars;
      v_cnt   := v_cnt + 1;
      if v_r.score >= 90 then v_hi := v_hi + 1; end if;
    end loop;
  end loop;

  raise notice '录入完成：分数 % 条，星光合计 %，其中 90 分及以上 % 条，跳过批次 % 个',
    v_cnt, v_total, v_hi, v_skip;
end $$;

-- 汇总（SQL Editor 显示最后一条语句结果）
select b.exam_name                                             as exam_name,
       b.subject                                                as subject,
       count(s.*)                                               as students,
       sum(s.score)::int                                        as score_sum,
       sum(s.star_awarded)::int                                 as stars_sum,
       count(*) filter (where s.score >= 90)                    as ge90
  from public.exam_batch b
  join public.exam_score s on s.batch_id = b.id
 where b.class = '六年级一班'
   and b.exam_date = date '2026-12-31'
 group by b.exam_name, b.subject
 order by b.exam_name;
