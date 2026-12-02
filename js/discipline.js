/**
 * 违纪记录插件 · 纪律委员端
 * 权限口径与全站一致：anon 不碰表，只走视图/白名单 RPC
 *   - 班级/花名册：student_directory（anon 只读视图）
 *   - 类型字典：discipline_types()
 *   - 录入/归档/恢复/删除/查询：discipline_add / archive / archive_student / restore / remove / query
 * 依赖：js/vendor/supabase.js、js/config.js、css/common.css
 */
'use strict';

const supabase = window.supabase
  ? window.supabase.createClient(window.SUPABASE_CONFIG.url, window.SUPABASE_CONFIG.anonKey)
  : null;
const ready = !!supabase &&
  !String(window.SUPABASE_CONFIG.url || '').includes('YOUR_PROJECT_REF');

/* ===== 常量与状态 ===== */
const LS_CLS = 'sp_disc_class_v1';
const LS_ME  = 'sp_disc_me_v1';
const S = {
  cls: '',
  me: '',
  types: [],        // [{key,name,icon,enabled,sort_order}]
  roster: [],       // 本班学生姓名
  records: [],      // 当前未归档记录（class 全量，筛选在本地做）
  statDays: 0,      // 统计范围
  archPending: null // 待确认的归档动作 {title,msg,run}
};

/* ===== 工具 ===== */
const $ = (id) => document.getElementById(id);
function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, c => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
  }[c]));
}
function toast(msg, ok) {
  const t = $('toast');
  t.textContent = msg;
  t.style.background = ok === false ? 'rgba(169,59,54,.95)' : '';
  t.classList.add('show');
  clearTimeout(toast._t);
  toast._t = setTimeout(() => t.classList.remove('show'), 2200);
}
function fmtTime(ts) {
  const d = new Date(ts);
  if (isNaN(d)) return '';
  const p = n => String(n).padStart(2, '0');
  return `${d.getMonth() + 1}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}
function localDT(d) {
  const p = n => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}T${p(d.getHours())}:${p(d.getMinutes())}`;
}
async function rpc(fn, args) {
  const { data, error } = await supabase.rpc(fn, args);
  if (error) throw error;
  return data;
}
function saveClass(cls) { try { localStorage.setItem(LS_CLS, cls); } catch (e) {} }
function loadLS(k) { try { return localStorage.getItem(k) || ''; } catch (e) { return ''; } }

/* ===== 初始化 ===== */
async function init() {
  if (!ready) { $('configBanner').hidden = false; return; }

  // 班级列表
  let classes = [];
  try {
    const { data, error } = await supabase
      .from('student_directory').select('class').limit(2000);
    if (!error && data) classes = [...new Set(data.map(r => r.class))].filter(Boolean).sort();
  } catch (e) {}
  const sel = $('inpClass');
  sel.innerHTML = classes.map(c => `<option value="${esc(c)}">${esc(c)}</option>`).join('');

  // 恢复记住的班级/记录人；URL ?class= 优先
  const urlCls = new URLSearchParams(location.search).get('class');
  const saved = loadLS(LS_CLS);
  const pick = urlCls || saved || classes[0] || '';
  if (classes.includes(pick)) sel.value = pick;
  $('inpMe').value = loadLS(LS_ME);
  $('boardLink').href = 'discipline-board.html?class=' + encodeURIComponent(currentClass());

  S.me = $('inpMe').value.trim();
  S.cls = currentClass();

  // 类型字典
  try {
    S.types = await rpc('discipline_types', {}) || [];
  } catch (e) { S.types = []; }
  renderTypeChips();

  bind();
  await loadRoster();
  resetTime();
  await reloadAll();
}
function currentClass() { return $('inpClass').value.trim(); }

/* ===== 类型选择 ===== */
function renderTypeChips() {
  const box = $('typeChips');
  const list = S.types.filter(t => t.enabled);
  box.innerHTML = list.map(t =>
    `<button type="button" class="d-type" data-key="${esc(t.key)}">
       <span class="d-emoji">${esc(t.icon) || '📌'}</span>${esc(t.name)}</button>`).join('');
  box.querySelectorAll('.d-type').forEach(b => b.addEventListener('click', () => {
    box.querySelectorAll('.d-type').forEach(x => x.classList.remove('on'));
    b.classList.add('on');
  }));
}
function currentType() {
  const on = document.querySelector('#typeChips .d-type.on');
  return on ? on.dataset.key : '';
}

/* ===== 花名册 ===== */
async function loadRoster() {
  const cls = currentClass();
  const dl = $('rosterList');
  dl.innerHTML = '';
  S.roster = [];
  if (!cls) return;
  try {
    const { data, error } = await supabase
      .from('student_directory').select('student_name').eq('class', cls).limit(500);
    if (!error && data) {
      S.roster = data.map(r => r.student_name).filter(Boolean);
      dl.innerHTML = S.roster.map(n => `<option value="${esc(n)}"></option>`).join('');
    }
  } catch (e) {}
}

/* ===== 全量刷新 ===== */
async function reloadAll() {
  await loadList();
  await loadStats();
}

/* ===== 记录列表 ===== */
async function loadList() {
  const cls = currentClass();
  const box = $('recList');
  const sel = $('filterStudent');
  if (!cls) { box.innerHTML = '<div class="empty">请先选择班级</div>'; return; }
  box.innerHTML = '<div class="loading-row"><span class="spinner"></span>加载中…</div>';
  try {
    const rows = await rpc('discipline_query', {
      p_class: cls, p_status: 'active', p_limit: 500
    }) || [];
    S.records = rows;
    renderList();
    // 未归档人数角标 + 学生筛选下拉
    const students = [...new Set(rows.map(r => r.student_name))];
    const n = $('nActive');
    n.textContent = rows.length; n.hidden = rows.length === 0;
    const keep = sel.value;
    sel.innerHTML = '<option value="">全部同学</option>' +
      students.map(s => `<option value="${esc(s)}">${esc(s)}</option>`).join('');
    if (students.includes(keep)) sel.value = keep;
  } catch (e) {
    box.innerHTML = `<div class="empty">加载失败：${esc(e.message)}</div>`;
  }
}
function renderList() {
  const f = $('filterStudent').value;
  const rows = S.records.filter(r => !f || r.student_name === f);
  const box = $('recList');
  if (!rows.length) { box.innerHTML = '<div class="empty">没有未归档的违纪记录 👍</div>'; return; }
  box.innerHTML = rows.map(r => {
    const ty = S.types.find(t => t.key === r.type_key);
    const icon = ty ? (ty.icon || '📌') : '📌';
    const canDel = r.recorded_by === S.me && S.me;
    return `<div class="d-rec">
      <div class="d-rec-main">
        <div class="d-rec-head">
          <span class="d-rec-name">${esc(r.student_name)}</span>
          <span class="d-chip">${esc(icon)} ${esc(r.type_name)}</span>
          <span class="d-rec-time">${esc(fmtTime(r.occurred_at))}</span>
        </div>
        ${r.note ? `<div class="d-rec-note">📝 ${esc(r.note)}</div>` : ''}
        <div class="d-rec-by">记录人：${esc(r.recorded_by || '—')}</div>
      </div>
      <div class="d-rec-ops">
        <button class="btn btn-sm btn-ghost" data-arch="${r.id}" data-name="${esc(r.student_name)}">归档</button>
        ${canDel ? `<button class="btn btn-sm btn-danger-ghost" data-del="${r.id}">删除</button>` : ''}
      </div>
    </div>`;
  }).join('');
  bindRecOps();
}
function bindRecOps() {
  document.querySelectorAll('#recList [data-arch]').forEach(b => b.addEventListener('click', () => {
    askArchive(`归档 ${b.dataset.name} 的这一条记录？`, async () => {
      const n = await rpc('discipline_archive', { p_ids: [b.dataset.arch], p_by: S.me });
      toast(n ? '已归档' : '该记录可能已被归档', !!n);
      await reloadAll();
    });
  }));
  document.querySelectorAll('#recList [data-del]').forEach(b => b.addEventListener('click', () => {
    if (!confirm('确认删除这条误录的记录？')) return;
    rpc('discipline_remove', { p_id: b.dataset.del, p_by: S.me })
      .then(n => { toast(n ? '已删除' : '只能删除自己 24 小时内录的未归档记录', !!n); if (n) reloadAll(); })
      .catch(e => toast('删除失败：' + e.message, false));
  }));
}

/* ===== 归档确认弹窗 ===== */
function askArchive(msg, run) {
  $('archMsg').textContent = msg;
  S.archPending = run;
  $('archMask').classList.add('show');
}

/* ===== 统计 ===== */
async function loadStats() {
  const cls = currentClass();
  const statBox = $('statList');
  const sumBox = $('typeSummary');
  if (!cls) { statBox.innerHTML = '<div class="empty">请先选择班级</div>'; sumBox.innerHTML = ''; return; }
  statBox.innerHTML = '<div class="loading-row"><span class="spinner"></span>加载中…</div>';
  try {
    const days = S.statDays;
    const from = days > 0 ? new Date(Date.now() - days * 86400e3).toISOString().slice(0, 10) : null;
    const rows = (await rpc('discipline_query', {
      p_class: cls, p_status: 'all', p_from: from, p_limit: 1000
    }) || []).filter(r => r.status === 'active');

    // 按学生聚合
    const byStu = new Map();
    const byType = new Map();
    for (const r of rows) {
      if (!byStu.has(r.student_name)) byStu.set(r.student_name, []);
      byStu.get(r.student_name).push(r);
      byType.set(r.type_name, (byType.get(r.type_name) || 0) + 1);
    }
    const list = [...byStu.entries()]
      .map(([name, recs]) => {
        const tc = new Map();
        recs.forEach(r => tc.set(r.type_name, (tc.get(r.type_name) || 0) + 1));
        return {
          name, total: recs.length,
          types: [...tc.entries()].sort((a, b) => b[1] - a[1]),
          last: Math.max(...recs.map(r => +new Date(r.occurred_at)))
        };
      })
      .sort((a, b) => b.total - a.total || b.last - a.last);

    if (!list.length) {
      statBox.innerHTML = '<div class="empty">范围内没有未归档违纪 👍</div>';
    } else {
      statBox.innerHTML = list.map(s => `
        <div class="d-stat">
          <div class="d-stat-head">
            <div>
              <div class="d-stat-name">${esc(s.name)}</div>
              <div class="d-stat-sub">最近：${esc(fmtTime(s.last))}</div>
            </div>
            <span class="d-stat-total">累计 ${s.total} 次</span>
          </div>
          <div class="d-stat-types">
            ${s.types.map(([n, c]) => `<span class="d-chip">${esc(n)} ×${c}</span>`).join('')}
          </div>
          <div class="d-stat-ops">
            <button class="btn btn-sm btn-ghost" data-archstu="${esc(s.name)}">改过了 · 归档全部</button>
          </div>
        </div>`).join('');
      statBox.querySelectorAll('[data-archstu]').forEach(b => b.addEventListener('click', () => {
        askArchive(`把 ${b.dataset.archstu} 的全部未归档违纪记录归档？`, async () => {
          const n = await rpc('discipline_archive_student', {
            p_class: cls, p_student_name: b.dataset.archstu, p_by: S.me
          });
          toast(n ? `已归档 ${n} 条` : '没有需要归档的记录', n > 0);
          await reloadAll();
        });
      }));
    }

    // 全班类型合计条
    const max = Math.max(1, ...byType.values());
    sumBox.innerHTML = byType.size
      ? [...byType.entries()].sort((a, b) => b[1] - a[1]).map(([n, c]) => `
          <div class="d-bar-row">
            <span class="d-bar-label">${esc(n)}</span>
            <div class="d-bar-track"><div class="d-bar-fill" style="width:${Math.round(c / max * 100)}%"></div></div>
            <span class="d-bar-n">${c}</span>
          </div>`).join('')
      : '<div class="empty">暂无数据</div>';
  } catch (e) {
    statBox.innerHTML = `<div class="empty">加载失败：${esc(e.message)}</div>`;
    sumBox.innerHTML = '';
  }
}

/* ===== 归档库 ===== */
async function loadArchive() {
  const cls = currentClass();
  const box = $('archList');
  if (!cls) { box.innerHTML = '<div class="empty">请先选择班级</div>'; return; }
  box.innerHTML = '<div class="loading-row"><span class="spinner"></span>查询中…</div>';
  try {
    const rows = await rpc('discipline_query', {
      p_class: cls, p_status: 'archived',
      p_student: $('archStudent').value.trim() || null,
      p_from: $('archFrom').value || null,
      p_to: $('archTo').value || null,
      p_limit: 500
    }) || [];
    if (!rows.length) { box.innerHTML = '<div class="empty">这个范围里没有归档记录</div>'; return; }
    box.innerHTML = rows.map(r => {
      const ty = S.types.find(t => t.key === r.type_key);
      const icon = ty ? (ty.icon || '📌') : '📌';
      return `<div class="d-rec" style="opacity:.85;">
        <div class="d-rec-main">
          <div class="d-rec-head">
            <span class="d-rec-name">${esc(r.student_name)}</span>
            <span class="d-chip">${esc(icon)} ${esc(r.type_name)}</span>
            <span class="d-rec-time">发生 ${esc(fmtTime(r.occurred_at))} · 归档 ${esc(fmtTime(r.archived_at))}</span>
          </div>
          ${r.note ? `<div class="d-rec-note">📝 ${esc(r.note)}</div>` : ''}
          <div class="d-rec-by">记录人：${esc(r.recorded_by || '—')} · 归档人：${esc(r.archived_by || '—')}</div>
        </div>
        <div class="d-rec-ops">
          <button class="btn btn-sm btn-danger-ghost" data-restore="${r.id}">恢复</button>
        </div>
      </div>`;
    }).join('');
    box.querySelectorAll('[data-restore]').forEach(b => b.addEventListener('click', () => {
      if (!confirm('确认恢复这条记录为未归档？（会重新出现在展示板）')) return;
      rpc('discipline_restore', { p_ids: [b.dataset.restore] })
        .then(n => { toast(n ? '已恢复' : '恢复失败', n > 0); if (n) { loadArchive(); reloadAll(); } })
        .catch(e => toast('恢复失败：' + e.message, false));
    }));
  } catch (e) {
    box.innerHTML = `<div class="empty">查询失败：${esc(e.message)}</div>`;
  }
}

/* ===== 录入提交 ===== */
async function submitAdd() {
  const name = $('inpStudent').value.trim();
  const type = currentType();
  const time = $('inpTime').value;
  const note = $('inpNote').value.trim();
  const me = S.me;
  if (!me) { toast('请先填写记录人姓名', false); $('inpMe').focus(); return; }
  if (!name) { toast('请选择或输入学生姓名', false); $('inpStudent').focus(); return; }
  if (!type) { toast('请选择违纪类型', false); return; }
  const btn = $('btnSubmit');
  btn.disabled = true;
  try {
    await rpc('discipline_add', {
      p_class: S.cls,
      p_student_name: name,
      p_type_key: type,
      p_occurred_at: time ? new Date(time).toISOString() : null,
      p_note: note,
      p_recorded_by: me
    });
    toast(`已记录：${name} · ${S.types.find(t => t.key === type)?.name || ''}`);
    $('inpStudent').value = '';
    $('inpNote').value = ''; $('noteN').textContent = '0';
    $('btnNext').hidden = false;
    await reloadAll();
  } catch (e) {
    toast('记录失败：' + e.message, false);
  } finally {
    btn.disabled = false;
  }
}

function resetTime() { $('inpTime').value = localDT(new Date()); }

/* ===== 事件绑定 ===== */
function bind() {
  // 页签
  document.querySelectorAll('.d-tab').forEach(t => t.addEventListener('click', () => {
    document.querySelectorAll('.d-tab').forEach(x => x.classList.remove('on'));
    t.classList.add('on');
    ['add', 'list', 'stat', 'arch'].forEach(k => { $('tab' + k[0].toUpperCase() + k.slice(1)).hidden = k !== t.dataset.tab; });
    if (t.dataset.tab === 'arch') loadArchive();
    if (t.dataset.tab === 'stat') loadStats();
    if (t.dataset.tab === 'list') loadList();
  }));

  // 班级切换
  $('inpClass').addEventListener('change', async () => {
    S.cls = currentClass();
    saveClass(S.cls);
    $('boardLink').href = 'discipline-board.html?class=' + encodeURIComponent(S.cls);
    $('filterStudent').value = '';
    await loadRoster();
    await reloadAll();
  });

  // 记录人
  $('inpMe').addEventListener('input', () => {
    S.me = $('inpMe').value.trim();
    try { localStorage.setItem(LS_ME, S.me); } catch (e) {}
  });

  // 备注计数
  $('inpNote').addEventListener('input', () => { $('noteN').textContent = $('inpNote').value.length; });

  // 提交 / 换人
  $('btnSubmit').addEventListener('click', submitAdd);
  $('btnNext').addEventListener('click', () => {
    $('inpStudent').value = '';
    $('btnNext').hidden = true;
    resetTime();
    $('inpStudent').focus();
  });

  // 记录筛选 / 刷新
  $('filterStudent').addEventListener('change', renderList);
  $('btnReloadList').addEventListener('click', loadList);

  // 统计范围
  document.querySelectorAll('#statRange .seg-btn').forEach(b => b.addEventListener('click', () => {
    document.querySelectorAll('#statRange .seg-btn').forEach(x => x.classList.remove('on'));
    b.classList.add('on');
    S.statDays = +b.dataset.days || 0;
    loadStats();
  }));

  // 归档库
  $('btnArchQuery').addEventListener('click', loadArchive);

  // 归档确认弹窗
  $('archCancel').addEventListener('click', () => { $('archMask').classList.remove('show'); S.archPending = null; });
  $('archOk').addEventListener('click', async () => {
    const run = S.archPending;
    $('archMask').classList.remove('show');
    S.archPending = null;
    if (run) { try { await run(); } catch (e) { toast('操作失败：' + e.message, false); } }
  });
  $('archMask').addEventListener('click', e => {
    if (e.target === $('archMask')) { $('archMask').classList.remove('show'); S.archPending = null; }
  });

  // 录入页回车快速提交（姓名框内）
  $('inpStudent').addEventListener('keydown', e => { if (e.key === 'Enter') submitAdd(); });
}

init();
