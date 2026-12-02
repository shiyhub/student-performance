/**
 * 违纪记录插件 · 桌面常驻展示板
 * 数据源：discipline_active_summary 视图（anon 只读）——未归档违纪按学生汇总
 * 班级：网址 ?class=班级名；每 30 秒自动刷新；断网时保留上一次画面并提示
 * 依赖：js/vendor/supabase.js、js/config.js、css/discipline.css
 */
'use strict';

const supabase = window.supabase
  ? window.supabase.createClient(window.SUPABASE_CONFIG.url, window.SUPABASE_CONFIG.anonKey)
  : null;
const ready = !!supabase &&
  !String(window.SUPABASE_CONFIG.url || '').includes('YOUR_PROJECT_REF');

const LS_CLS = 'sp_disc_class_v1';
const REFRESH_MS = 30 * 1000;

const $ = (id) => document.getElementById(id);
function esc(s) {
  return String(s == null ? '' : s).replace(/[&<>"']/g, c => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
  }[c]));
}
function fmtTime(ts) {
  const d = new Date(ts);
  if (isNaN(d)) return '';
  const p = n => String(n).padStart(2, '0');
  return `${d.getMonth() + 1}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

/* 班级：?class= 优先，其次委员端记住的班级，再退默认 */
const urlCls = new URLSearchParams(location.search).get('class') || '';
let savedCls = '';
try { savedCls = localStorage.getItem(LS_CLS) || ''; } catch (e) {}
const CLS = (urlCls || savedCls || '').trim() || '六年级一班';

function tick() {
  const d = new Date();
  const p = n => String(n).padStart(2, '0');
  $('bdClock').textContent = `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}`;
}

async function load() {
  if (!ready) {
    const e = $('bdError');
    e.textContent = '尚未连接数据库（检查 js/config.js 或网络）';
    e.hidden = false;
    return;
  }
  try {
    const { data, error } = await supabase
      .from('discipline_active_summary')
      .select('class, student_name, total, first_at, last_at, types')
      .eq('class', CLS)
      .order('total', { ascending: false })
      .order('last_at', { ascending: false })
      .limit(200);
    if (error) throw error;
    $('bdError').hidden = true;
    render(data || []);
  } catch (e) {
    const el = $('bdError');
    el.textContent = '刷新失败，稍后自动重试：' + e.message;
    el.hidden = false;
  }
}

function render(rows) {
  const grid = $('bdGrid');
  const people = rows.length;
  const total = rows.reduce((s, r) => s + (+r.total || 0), 0);
  $('bdClass').textContent = CLS;
  $('bdTotal').textContent = total;
  $('bdPeople').textContent = people;
  $('bdEmpty').hidden = people > 0;
  $('bdGrid').hidden = people === 0;
  grid.innerHTML = rows.map(r => {
    const types = Array.isArray(r.types) ? r.types : [];
    return `<div class="bd-card">
      <div class="bd-card-head">
        <div>
          <div class="bd-name">${esc(r.student_name)}</div>
          <div class="bd-last">最近违纪 ${esc(fmtTime(r.last_at))}</div>
        </div>
        <span class="bd-total">累计 ${r.total} 次</span>
      </div>
      <div class="bd-types">
        ${types.map(t => `<span class="bd-chip">${esc(t.name)} ×<b>${t.count}</b></span>`).join('')}
      </div>
    </div>`;
  }).join('');
}

tick();
setInterval(tick, 30 * 1000);
load();
setInterval(load, REFRESH_MS);
