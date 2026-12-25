-- ============================================================
-- 84-fix-confirm-challenge-overload.sql
-- v152.1 补充修复：删除 confirm_challenge_levels 的旧版重载函数
--
-- 问题：历史版本曾创建 confirm_challenge_levels(p_task_id uuid, p_levels integer[])，
-- 82 号 SQL 用 create or replace 新增了 jsonb 版本，但不会删除不同签名的旧函数，
-- 导致线上同时存在两个重载：integer[] 与 jsonb。PostgREST 无法自动选择候选函数，
-- 学生端提交挑战档位报 PGRST203（Could not choose the best candidate function），
-- 页面提示"提交失败，请重试"。
--
-- 修复：drop 掉旧版 integer[] 函数，仅保留 82 号创建的 jsonb 版本。
-- 可重复执行；须在 82 号（与 83 号）之后执行。
-- ============================================================
drop function if exists public.confirm_challenge_levels(uuid, integer[]);

notify pgrst, 'reload schema';

-- 自检（可选）：应只剩 jsonb 版一个候选
--   select proname, pg_get_function_arguments(oid)
--     from pg_proc
--    where proname = 'confirm_challenge_levels';
