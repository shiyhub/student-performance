/**
 * 违纪记录插件 · 纪律委员端
 * 权限口径与全站一致：anon 不碰表，只走视图/白名单 RPC
 *   - 班级/花名册：student_directory（anon 只读视图）
 *   - 座位表：seat_grid（anon 可读，与教师端座位编排同源，7 行 × 6 列）
 *   - 类型字典：discipline_types()
 *   - 录入/归档/恢复/删除/查询：discipline_add / archive / archive_student / restore / remove / query
 * 录入流程：座位表多选姓名 → 每人各选违纪类型（可批量套用）→ 时间选填（留空=现在）
 *           → 一键提交，每人一条 discipline_add 记录（数据结构与单录完全一致）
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
const SEAT_ROWS = 7, SEAT_COLS = 6;   // 与教师端座位编排一致
const MONITORS = ['谭欣龙', '卿泽懿', '杨雨婷', '谭雪琪'];   // 纪律委员固定四人
const S = {
  cls: '',
  me: '',
  types: [],          // [{key,name,icon,enabled,sort_order}]
  roster: [],         // 本班全部学生姓名（student_directory）
  placed: {},         // 座位 "r_c" -> name
  sel: [],            // 已点名的学生（有序去重）
  records: [],        // 当前未归档记录（class 全量，筛选在本地做）
  statDays: 0,        // 统计范围
  archPending: null   // 待确认的归档动作 {msg,run}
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
  toast._t = setTimeout(() => t.classList.remove('show'), 2400);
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
  // 记录人：固定四人下拉，记住上次选择
  const meSel = $('inpMe');
  meSel.innerHTML = '<option value="">选择记录人…</option>' +
    MONITORS.map(n => `<option value="${esc(n)}">${esc(n)}</option>`).join('');
  const savedMe = loadLS(LS_ME);
  if (MONITORS.includes(savedMe)) meSel.value = savedMe;
  $('boardLink').href = 'discipline-board.html?class=' + encodeURIComponent(currentClass());

  S.me = $('inpMe').value.trim();
  S.cls = currentClass();

  // 类型字典
  try {
    S.types = await rpc('discipline_types', {}) || [];
  } catch (e) { S.types = []; }

  bind();
  await loadRoster();
  await loadSeats();
  renderSeatBoard();
  renderEditors();
  await reloadAll();
}

function currentClass() { return $('inpClass').value.trim(); }
function enabledTypes() { return S.types.filter(t => t.enabled); }
function typeName(key) {
  const t = S.types.find(x => x.key === key);
  return t ? t.name : key;
}

/* ===== 花名册 ===== */
async function loadRoster() {
  const cls = currentClass();
  S.roster = [];
  if (!cls) return;
  try {
    const { data, error } = await supabase
      .from('student_directory').select('student_name').eq('class', cls).limit(500);
    if (!error && data) S.roster = data.map(r => r.student_name).filter(Boolean);
  } catch (e) {}
}

/* ===== 座位表（与教师端 7 行 × 6 列同源 seat_grid） ===== */
async function loadSeats() {
  S.placed = {};
  const cls = currentClass();
  if (!cls) return;
  try {
    const { data, error } = await supabase
      .from('seat_grid').select('seat_row,seat_col,student_name').eq('class', cls);
    if (!error && data) {
      data.forEach(s => { S.placed[s.seat_row + '_' + s.seat_col] = s.student_name; });
    }
  } catch (e) {}
}
function renderSeatBoard() {
  const board = $('seatBoard');
  let html = '';
  for (let r = 0; r < SEAT_ROWS; r++) {
    for (let c = 0; c < SEAT_COLS; c++) {
      const name = S.placed[r + '_' + c];
      if (!name) { html += '<div class="d-seat" style="border-style:dashed;opacity:.45;"></div>'; continue; }
      const on = S.sel.includes(name);
      html += `<div class="d-seat${on ? ' on' : ''}" data-name="${esc(name)}" title="第${r + 1}排第${c + 1}列"><span>${esc(name)}</span></div>`;
    }
  }
  board.innerHTML = html;
  // 未入座学生池
  const placedSet = new Set(Object.values(S.placed));
  const pool = S.roster.filter(n => !placedSet.has(n));
  $('seatPool').innerHTML = pool.map(n => {
    const on = S.sel.includes(n);
    return `<div class="d-seat${on ? ' on' : ''}" data-name="${esc(n)}" style="min-height:38px;padding:5px 12px;"><span>${esc(n)}</span></div>`;
  }).join('');
  // 点名事件（board + pool 一起绑）
  document.querySelectorAll('#seatBoard .d-seat[data-name], #seatPool .d-seat[data-name]')
    .forEach(el => el.addEventListener('click', () => toggleSel(el.dataset.name)));
  refreshSelCount();
}
function toggleSel(name) {
  const i = S.sel.indexOf(name);
  if (i >= 0) S.sel.splice(i, 1); else S.sel.push(name);
  renderSeatBoard();
  renderEditors(true);
}
function refreshSelCount() {
  $('selCount').textContent = `已选 ${S.sel.length} 人`;
  $('btnSubmit').textContent = `✓ 提交违纪记录（${S.sel.length} 条）`;
}

/* ===== 逐人编辑行 ===== */
function typeOptions(selected) {
  const list = enabledTypes();
  const opts = ['<option value="">选择类型…</option>']
    .concat(list.map(t => `<option value="${esc(t.key)}"${t.key === selected ? ' selected' : ''}>${esc(t.icon)} ${esc(t.name)}</option>`));
  return opts.join('');
}
function renderEditors(keep) {
  const box = $('stuEditors');
  if (!S.sel.length) {
    box.innerHTML = '<div class="empty">先在上面的座位表点选违纪的同学</div>';
    refreshSelCount();
    return;
  }
  // 保留已填内容（按姓名记忆）
  S._draft = S._draft || {};
  if (keep) {
    box.querySelectorAll('.d-ed').forEach(row => {
      const name = row.dataset.name;
      S._draft[name] = {
        type: row.querySelector('.d-ed-type').value,
        note: row.querySelector('.d-ed-note').value,
        time: row.querySelector('.d-ed-time').value
      };
    });
  }
  box.innerHTML = S.sel.map(name => {
    const d = S._draft[name] || {};
    return `<div class="d-ed" data-name="${esc(name)}">
      <div class="d-ed-head">
        <span class="d-ed-name">${esc(name)}</span>
        <button class="btn btn-sm btn-danger-ghost d-ed-rm" data-rm="${esc(name)}">✕ 移除</button>
      </div>
      <div class="d-ed-grid">
        <select class="input d-ed-type" data-ed="type">${typeOptions(d.type)}</select>
        <input class="input d-ed-time" data-ed="time" type="datetime-local" value="${esc(d.time || '')}" title="发生时间（选填，留空=现在）">
        <input class="input d-ed-note" data-ed="note" maxlength="200" placeholder="备注（选填）" value="${esc(d.note || '')}">
      </div>
    </div>`;
  }).join('');
  // 移除按钮
  box.querySelectorAll('[data-rm]').forEach(b => b.addEventListener('click', () => {
    toggleSel(b.dataset.rm);
  }));
  refreshSelCount();
}
function collectDrafts() {
  const rows = [];
  document.querySelectorAll('#stuEditors .d-ed').forEach(row => {
    rows.push({
      name: row.dataset.name,
      type: row.querySelector('.d-ed-type').value,
      time: row.querySelector('.d-ed-time').value,
      note: row.querySelector('.d-ed-note').value.trim()
    });
  });
  return rows;
}
/* 把改好的草稿回填到编辑行（不重排 DOM，只改值） */
function paintDrafts(rows) {
  const map = {};
  rows.forEach(r => { map[r.name] = r; });
  document.querySelectorAll('#stuEditors .d-ed').forEach(row => {
    const r = map[row.dataset.name];
    if (!r) return;
    row.querySelector('.d-ed-type').value = r.type;
    if (r.time) row.querySelector('.d-ed-time').value = r.time;
    if (r.note) row.querySelector('.d-ed-note').value = r.note;
  });
}

/* ===== 批量提交 ===== */
async function submitBatch() {
  const me = S.me;
  if (!me) { toast('请先选择记录人', false); $('inpMe').focus(); return; }
  const rows = collectDrafts();
  if (!rows.length) { toast('请先在座位表点选同学', false); return; }
  const bad = rows.find(r => !r.type);
  if (bad) { toast(`${bad.name} 还没选违纪类型`, false); return; }

  const btn = $('btnSubmit');
  btn.disabled = true;
  let ok = 0, fail = 0, failMsg = '';
  for (const r of rows) {
    try {
      const args = {
        p_class: S.cls,
        p_student_name: r.name,
        p_type_key: r.type,
        p_note: r.note,
        p_recorded_by: me
      };
      // 时间选填：留空时不传该参数，走服务端默认 now()
      if (r.time) args.p_occurred_at = new Date(r.time).toISOString();
      await rpc('discipline_add', args);
      ok++;
    } catch (e) {
      fail++;
      failMsg = r.name + '：' + e.message;
    }
  }
  btn.disabled = false;
  if (fail) toast(`成功 ${ok} 条，失败 ${fail} 条（${failMsg.slice(0, 40)}）`, false);
  else toast(`已记录 ${ok} 条违纪`);
  if (ok) {
    S.sel = [];
    S._draft = {};
    renderSeatBoard();
    renderEditors();
    await reloadAll();
  }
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

  // 班级切换：重拉花名册/座位/数据，清空选择
  $('inpClass').addEventListener('change', async () => {
    S.cls = currentClass();
    saveClass(S.cls);
    S.sel = [];
    S._draft = {};
    $('boardLink').href = 'discipline-board.html?class=' + encodeURIComponent(S.cls);
    $('filterStudent').value = '';
    await loadRoster();
    await loadSeats();
    renderSeatBoard();
    renderEditors();
    await reloadAll();
  });

  // 记录人（固定四选一）
  $('inpMe').addEventListener('change', () => {
    S.me = $('inpMe').value.trim();
    try { localStorage.setItem(LS_ME, S.me); } catch (e) {}
  });

  // 点名操作
  $('btnSelClear').addEventListener('click', () => { S.sel = []; renderSeatBoard(); renderEditors(); });
  $('btnSelAll').addEventListener('click', () => {
    S.sel = [...new Set(S.roster)];
    renderSeatBoard();
    renderEditors(true);
  });

  // 批量套用（类型 / 时间）
  $('quickType').innerHTML = '<option value="">先在这里选一种类型…</option>'
    + enabledTypes().map(t => `<option value="${esc(t.key)}">${esc(t.icon)} ${esc(t.name)}</option>`).join('');
  $('btnQuickApply').addEventListener('click', () => {
    const v = $('quickType').value;
    if (!v) { toast('先选一种类型再套用', false); return; }
    const rows = collectDrafts();
    if (!rows.length) { toast('先在座位表点选同学', false); return; }
    rows.forEach(r => { r.type = v; });
    paintDrafts(rows);
    toast('类型已应用到全部选中同学');
  });
  $('btnQuickTime').addEventListener('click', () => {
    const v = $('quickTime').value;
    if (!v) { toast('先选好时间再套用', false); return; }
    const rows = collectDrafts();
    if (!rows.length) { toast('先在座位表点选同学', false); return; }
    rows.forEach(r => { r.time = v; });
    paintDrafts(rows);
    toast('时间已应用到全部选中同学');
  });

  // 提交
  $('btnSubmit').addEventListener('click', submitBatch);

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
}

init();
