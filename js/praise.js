/* =====================================================================
 * 214 · 夸夸信封（学生端）
 *   - 入口：个人主页身份卡旁「📩 夸夸信封 + 未读角标」
 *   - 数据：praise_inbox / praise_mark_read / praise_delete_delivery / praise_broadcast
 *   - 权限：学生端只能读、标已读、删自己的展示；写纸条仅教师端（RPC 校验 auth.uid()）
 *   - 离线：读 Offline 缓存并提示；身份切换用 v288 epoch 守卫防串信
 * ===================================================================== */
(function () {
  const CACHE_KEY = 'praise_inbox';
  const PERIODIC_KEY = 'praise_broadcast_at';
  const S = {
    cls: '', name: '', notes: [], unread: 0, total: 0,
    open: false, offline: false, broadcast: [], busy: false,
    modal: null, badge: null, btn: null, list: null, sub: null, clearBtn: null, offlineTip: null
  };

  const pEsc = s => String(s == null ? '' : s)
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  const pToast = msg => { try { if (typeof window.toast === 'function') window.toast(msg); } catch (e) {} };
  const pTimeout = p => {
    const ms = typeof window.DATA_TIMEOUT === 'number' ? window.DATA_TIMEOUT : 12000;
    return Promise.race([p, new Promise((_, rej) => setTimeout(() => rej(new Error('timeout')), ms))]);
  };
  // student.js 顶层的 const supabase 就是已创建的客户端；独立使用时再按需 createClient
  const sup = () => {
    try { if (typeof supabase !== 'undefined' && supabase) return supabase; } catch (e) {}
    try {
      if (window.SUPABASE_CONFIG && window.supabase && window.supabase.createClient)
        return window.supabase.createClient(window.SUPABASE_CONFIG.url, window.SUPABASE_CONFIG.anonKey);
    } catch (e) {}
    return null;
  };
  const ticket = () => {
    try { if (typeof window.accountTicket === 'function') return window.accountTicket(); } catch (e) {}
    return { ep: 0, cls: S.cls, name: S.name };
  };
  const still = t => {
    try { if (typeof window.accountStill === 'function') return window.accountStill(t); } catch (e) {}
    return !!t && t.cls === S.cls && t.name === S.name;
  };
  const identity = () => {
    if (typeof window.accountClass === 'function' && window.accountClass()) {
      return { cls: window.accountClass(), name: window.accountName() };
    }
    const c = document.getElementById('inpClass'), n = document.getElementById('inpName');
    return { cls: (c && c.value || '').trim(), name: (n && n.value || '').trim() };
  };

  function cacheKey(cls, name) { return CACHE_KEY + ':' + cls + '|' + name; }
  async function readCache(cls, name) {
    try { if (window.Offline && window.Offline.get) return await window.Offline.get(cacheKey(cls, name)); } catch (e) {}
    try { return JSON.parse(localStorage.getItem('sp_' + cacheKey(cls, name)) || 'null'); } catch (e) { return null; }
  }
  async function writeCache(cls, name, data) {
    try { if (window.Offline && window.Offline.set) await window.Offline.set(cacheKey(cls, name), data); } catch (e) {}
    try { localStorage.setItem('sp_' + cacheKey(cls, name), JSON.stringify(data)); } catch (e) {}
  }

  function ensureDom() {
    let btn = document.getElementById('btnPraiseInbox');
    if (btn) {
      btn.addEventListener('click', () => { try { if (window.sfx && sfx.tap) sfx.tap(); } catch (e) {} open(); });
    }
    S.btn = btn;
    S.badge = document.getElementById('praiseBadge');
    if (!btn || S.modal) return;

    const mask = document.createElement('div');
    mask.id = 'praiseModal';
    mask.className = 'modal-mask';
    mask.innerHTML =
      '<div class="modal" role="dialog" aria-modal="true" aria-label="我的夸夸信封">' +
        '<div class="pm-head">' +
          '<div><div class="pm-title"><span class="pm-ico">📩</span> 我的夸夸信封</div>' +
          '<div class="pm-sub" id="pmSub">每一张纸条，都是一份心意</div></div>' +
          '<div class="pm-head-actions">' +
            '<button type="button" class="pm-btn danger" id="pmClearAll" hidden>清空全部</button>' +
            '<button type="button" class="pm-close" id="pmClose" aria-label="关闭">×</button>' +
          '</div>' +
        '</div>' +
        '<div class="pm-offline" id="pmOffline" hidden>当前离线，显示上次缓存的纸条</div>' +
        '<div class="pm-list" id="pmList"></div>' +
      '</div>';
    document.body.appendChild(mask);
    S.modal = mask;
    S.list = mask.querySelector('#pmList');
    S.sub = mask.querySelector('#pmSub');
    S.clearBtn = mask.querySelector('#pmClearAll');
    S.offlineTip = mask.querySelector('#pmOffline');
    mask.querySelector('#pmClose').addEventListener('click', close);
    mask.addEventListener('click', e => { if (e.target === mask) close(); });
    S.clearBtn.addEventListener('click', onClearAll);
    S.list.addEventListener('click', onListClick);
    document.addEventListener('keydown', e => {
      if (!S.open || (e.key !== 'Escape' && e.key !== 'Esc')) return;
      try { if (typeof mbIsLocked === 'function' && mbIsLocked()) return; } catch (err) {}
      e.preventDefault();
      handleBack();
    });
  }

  function paintBadge(bump) {
    if (!S.badge) return;
    const n = Math.max(0, Number(S.unread) || 0);
    S.badge.textContent = n > 99 ? '99+' : String(n);
    S.badge.hidden = n === 0;
    if (bump && n > 0) {
      S.badge.classList.remove('bump');
      void S.badge.offsetWidth;
      S.badge.classList.add('bump');
    }
    if (S.btn) S.btn.title = n > 0 ? ('有 ' + n + ' 张未读夸夸纸条') : '查看我的夸夸纸条';
  }

  function fmtTime(iso) {
    const d = new Date(iso);
    if (isNaN(d.getTime())) return '';
    const p = n => String(n).padStart(2, '0');
    return p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
  }

  function renderList() {
    if (!S.list) return;
    S.offlineTip.hidden = !S.offline;
    S.clearBtn.hidden = S.notes.length === 0;
    S.sub.textContent = S.notes.length
      ? '共 ' + S.total + ' 张纸条 · 收下这一份夸奖吧'
      : '每一张纸条，都是一份心意';
    if (!S.notes.length) {
      S.list.innerHTML = '<div class="pm-empty"><span class="pm-empty-ico">💌</span>' +
        (S.offline ? '离线缓存里还没有纸条' : '还没有收到夸夸纸条，继续加油哦！') + '</div>';
      return;
    }
    S.list.innerHTML = S.notes.map(n => {
      const isTeacher = n.sender_role === 'teacher';
      const kind = isTeacher ? 'is-teacher' : 'is-anon';
      const from = isTeacher
        ? (n.sender_title && n.sender_title !== '来自老师' ? '来自' + n.sender_title : '来自老师')
        : '来自匿名同学';
      const ico = isTeacher ? '🌟' : '🤫';
      return '<article class="pm-note ' + kind + '" data-id="' + pEsc(n.id) + '">' +
        '<div class="pm-note-head"><span class="pm-from">' + ico + ' ' + pEsc(from) + '</span>' +
        '<span class="pm-date">' + pEsc(fmtTime(n.created_at)) + '</span></div>' +
        '<div class="pm-body">' + pEsc(n.content) + '</div>' +
        '<div class="pm-foot">' +
          (Number(n.xp_award) > 0
            ? '<span class="pm-xp">+' + Number(n.xp_award) + ' 星光' +
              (({ de: ' · 德育', zhi: ' · 智育', ti: ' · 体育', mei: ' · 美育', lao: ' · 劳育' })[n.xp_dim] || '') +
              '</span>'
            : '<span></span>') +
          '<button type="button" class="pm-del-btn" data-act="ask">删除</button>' +
        '</div>' +
        '<div class="pm-confirm" hidden><span>确定删除这张纸条？</span>' +
          '<button type="button" class="pm-no" data-act="no">取消</button>' +
          '<button type="button" class="pm-yes" data-act="yes">确定删除</button>' +
        '</div>' +
      '</article>';
    }).join('');
  }

  function applyResult(t, res, offline) {
    if (!still(t)) return;
    if (!res || res.ok === false) return;
    S.notes = Array.isArray(res.notes) ? res.notes : [];
    S.unread = Number(res.unread) || 0;
    S.total = Number(res.total != null ? res.total : S.notes.length);
    S.offline = !!offline;
    paintBadge(!offline && S.unread > 0);
    writeCache(S.cls, S.name, { notes: S.notes, unread: S.unread, total: S.total, ts: Date.now() });
    if (S.open) renderList();
  }

  async function refresh(cls, name) {
    ensureDom();   // 幂等：首帧尚未建弹窗时也要先拿到按钮与角标引用
    cls = String(cls || '').trim();
    name = String(name || '').trim();
    if (cls !== S.cls || name !== S.name) {
      S.cls = cls; S.name = name; S.notes = []; S.unread = 0; S.total = 0; S.offline = false;
    }
    const t = ticket();
    paintBadge(false);
    if (!cls || !name || !sup()) {
      const cached = await readCache(cls, name);
      if (cached && still(t)) applyResult(t, cached, true);
      return;
    }
    try {
      const r = await pTimeout(sup().rpc('praise_inbox', { p_class: cls, p_student: name }));
      if (r && r.error) throw r.error;
      if (r && r.data && r.data.ok !== false) {
        applyResult(t, r.data, false);
      } else {
        throw new Error('bad_result');
      }
    } catch (e) {
      const cached = await readCache(cls, name);
      if (cached && still(t)) applyResult(t, cached, true);
    }
  }

  async function markAllRead() {
    if (!S.cls || !S.name || !sup() || S.unread <= 0) return;
    const t = ticket();
    S.unread = 0;
    paintBadge(false);
    try {
      await pTimeout(sup().rpc('praise_mark_read', { p_class: S.cls, p_student: S.name }));
    } catch (e) {}
    if (still(t)) writeCache(S.cls, S.name, { notes: S.notes, unread: 0, total: S.total, ts: Date.now() });
  }

  async function open() {
    const id = identity();
    S.cls = id.cls; S.name = id.name;
    ensureDom();
    if (!S.modal) return;
    S.open = true;
    try { if (typeof window.Nav !== 'undefined' && Nav.push) Nav.push('praise'); } catch (e) {}
    S.modal.classList.add('show');
    renderList();
    await refresh(S.cls, S.name);
    await markAllRead();
  }

  function close() {
    if (!S.open && (!S.modal || !S.modal.classList.contains('show'))) return false;
    S.open = false;
    if (S.modal) S.modal.classList.remove('show');
    try { if (typeof window.sfx && sfx.back) sfx.back(); } catch (e) {}
    return true;
  }

  function handleBack() {
    const card = S.list && S.list.querySelector('.pm-confirm:not([hidden])');
    if (card) { card.hidden = true; return true; }   // 先收起删除确认条
    return close();
  }

  function onListClick(e) {
    const btn = e.target.closest('[data-act]');
    if (!btn) return;
    const card = btn.closest('.pm-note');
    if (!card) return;
    const id = card.dataset.id;
    const act = btn.dataset.act;
    if (act === 'ask') {
      S.list.querySelectorAll('.pm-confirm').forEach(c => { c.hidden = true; });
      const cf = card.querySelector('.pm-confirm');
      if (cf) cf.hidden = false;
    } else if (act === 'no') {
      const cf = card.querySelector('.pm-confirm');
      if (cf) cf.hidden = true;
    } else if (act === 'yes') {
      delOne(id);
    }
  }

  async function delOne(id) {
    if (!S.cls || !S.name || !sup() || S.busy) return;
    const t = ticket();
    S.busy = true;
    try {
      const r = await pTimeout(sup().rpc('praise_delete_delivery', {
        p_class: S.cls, p_student: S.name, p_delivery_id: id, p_all: false
      }));
      if (r && r.error) throw r.error;
      if (r && r.data && r.data.ok !== false) {
        pToast('已删除这张纸条（老师后台仍可回溯）');
        await refresh(S.cls, S.name);
      } else {
        pToast('删除失败：' + ((r && r.data && r.data.msg) || '请稍后重试'));
      }
    } catch (e) {
      pToast('删除失败，请检查网络后重试');
    } finally {
      S.busy = false;
    }
  }

  async function onClearAll() {
    if (!S.cls || !S.name || !sup() || S.busy) return;
    if (!window.confirm('确定清空信封里全部 ' + S.notes.length + ' 张夸夸纸条吗？\n（仅清除你自己的展示，老师后台仍保留记录，已加星光不回退）')) return;
    const t = ticket();
    S.busy = true;
    try {
      const r = await pTimeout(sup().rpc('praise_delete_delivery', {
        p_class: S.cls, p_student: S.name, p_delivery_id: null, p_all: true
      }));
      if (r && r.error) throw r.error;
      if (r && r.data && r.data.ok !== false) {
        pToast('已清空信封（老师后台仍可回溯）');
        await refresh(S.cls, S.name);
      } else {
        pToast('清空失败：' + ((r && r.data && r.data.msg) || '请稍后重试'));
      }
    } catch (e) {
      pToast('清空失败，请检查网络后重试');
    } finally {
      S.busy = false;
    }
  }

  // 班级宣传栏播报段（由 student.js 的 loadDutyBroadcast 拉取后传入）
  function setBroadcast(list) {
    S.broadcast = Array.isArray(list) ? list : [];
    try { sessionStorage.setItem(PERIODIC_KEY, String(Date.now())); } catch (e) {}
  }
  function broadcast() { return S.broadcast.slice(); }
  function broadcastSegs() {
    return S.broadcast.map(x =>
      '<span class="db-seg-tag is-praise">夸夸</span><span class="db-praise-seg">' +
      pEsc(x.text) + '</span> <i>｜</i> '
    );
  }

  function init() {
    ensureDom();
    const id = identity();
    if (id.cls && id.name) refresh(id.cls, id.name);
  }

  window.Praise = {
    init, refresh, open, close, handleBack,
    setBroadcast, broadcast, broadcastSegs,
    state: () => ({ cls: S.cls, name: S.name, unread: S.unread, total: S.total, offline: S.offline })
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', init);
  else init();
})();
