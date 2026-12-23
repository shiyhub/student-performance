/* ============================================================
 * offline.js —— v107 统一离线数据层（v286：失败分流 + 死信清单 + 幂等入队）
 * ------------------------------------------------------------
 * 目标：断网时系统核心功能照常可用，联网后自动同步。
 * 存储：IndexedDB（本地数据量大，localStorage 装不下）
 *   - kv    表：数据快照缓存（名单/标签/墙/任务/档案等）
 *   - queue 表：待同步的写操作队列（提交表现/任务评改/换头像/戴头像框等）
 *     记录字段：name/params/fp/op_id/ts/tries/next_at/dead/dead_at/last_error
 *
 * 失败分流（S4 / T3）：
 *   · runner 返回 { ok:true }            → 出队
 *   · runner 返回 { network:true }       → 临时失败：保留待同步，指数退避重试
 *   · runner 返回 { permanent:true }     → 业务拒绝/不可重试：移入 dead（需处理）
 *   · 连续临时失败超过上限（50 次）      → 同样移入 dead，避免无限重试
 *   · dead 记录不会自动重试，需在角标面板中「重试」或「丢弃」
 *
 * 幂等入队：相同 name+params 的待同步操作不会重复入队；每条 op 带 op_id。
 * ============================================================ */
(function () {
  'use strict';
  const DB_NAME = 'sp-offline', DB_VER = 1;
  const MAX_TRANSIENT_TRIES = 50;
  const DEAD_LABEL = {
    submit_today: '提交今日表现',
    submit_task: '提交任务',
    set_student_avatar: '更换头像',
    set_student_frame: '佩戴头像框',
    set_student_card_theme: '更换卡片主题',
    confirm_challenge_levels: '提交挑战任务档位',
    confirm_personal_task: '确认个人任务',
    add_home_note: '提交在家表现',
    add_home_note_reply: '回复老师留言',
    task_insert: '新建每日任务',
    task_update: '修改每日任务',
    task_delete: '删除每日任务',
    delete_manual_task: '删除手动任务',
    create_manual_tasks: '创建手动任务',
    create_personal_tasks: '创建个人任务',
    delete_personal_task: '删除个人任务',
    delete_personal_tasks: '批量删除个人任务',
    teacher_fill_personal_task: '教师代填个人任务',
    create_challenge_tasks: '创建挑战任务',
    delete_challenge_task: '删除挑战任务',
    delete_challenge_tasks: '批量删除挑战任务',
    cancel_challenge_submission: '取消挑战填报',
    teacher_home_reply: '教师回复留言',
    exam_save: '保存试卷',
    exam_delete: '删除试卷',
    exam_batch_save: '保存成绩单',
    exam_batch_delete: '删除成绩单',
    seat_save: '保存座位表'
  };

  let db = null;
  let online = navigator.onLine;
  let pending = 0, dead = 0;
  let owner = '';   // v287(M4)：当前账号标识（小写邮箱）；队列按账号隔离，切换账号不会误同步他人操作
  function ownerMatch(x) {
    if (!x) return false;
    if (!owner) return true;
    return !x.owner || String(x.owner).toLowerCase() === owner;
  }
  const subs = new Set();
  const pendSubs = new Set();

  function open() {
    return new Promise((resolve, reject) => {
      if (db) return resolve(db);
      const req = indexedDB.open(DB_NAME, DB_VER);
      req.onupgradeneeded = e => {
        const d = e.target.result;
        if (!d.objectStoreNames.contains('kv')) d.createObjectStore('kv', { keyPath: 'key' });
        if (!d.objectStoreNames.contains('queue')) d.createObjectStore('queue', { keyPath: 'id', autoIncrement: true });
      };
      req.onsuccess = e => { db = e.target.result; resolve(db); };
      req.onerror = () => reject(req.error || new Error('indexedDB open failed'));
    });
  }
  function tx(store, mode, fn) {
    return open().then(d => new Promise((resolve, reject) => {
      const t = d.transaction(store, mode);
      const s = t.objectStore(store);
      let r;
      try { r = fn(s); } catch (err) { reject(err); return; }
      t.oncomplete = () => resolve(r && r.result);
      t.onerror = () => reject(t.error);
      t.onabort = () => reject(t.error);
    }));
  }
  function genId() {
    try { if (window.crypto && typeof window.crypto.randomUUID === 'function') return window.crypto.randomUUID(); } catch (e) {}
    return 'op-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
  }
  function stableStr(v) {
    try { return JSON.stringify(v === undefined ? null : v); } catch (e) { return String(v); }
  }
  function opFingerprint(name, params) {
    return String(name || '') + '|' + stableStr(params || {});
  }
  function errText(err, r) {
    const raw = (err && (err.message || err.details || err.hint || err.reason)) ||
                (r && (r.reason || r.error)) || '未知错误';
    return String(raw).slice(0, 300);
  }

  async function refreshPending() {
    try {
      const all = await tx('queue', 'readonly', s => s.getAll());
      let p = 0, d = 0;
      (all || []).forEach(x => { if (!ownerMatch(x)) return; if (x.dead) d++; else p++; });
      pending = p; dead = d;
    } catch (e) { pending = 0; dead = 0; }
    pendSubs.forEach(f => { try { f(pending, dead); } catch (e) {} });
  }
  async function resetBackoff() {
    try {
      const all = await tx('queue', 'readonly', s => s.getAll());
      for (const x of (all || [])) {
        if (ownerMatch(x) && !x.dead && x.next_at) {
          await tx('queue', 'readwrite', s => s.put(Object.assign({}, x, { next_at: 0 })));
        }
      }
    } catch (e) {}
  }

  const Offline = {
    get online() { return online; },
    get pending() { return pending; },
    get deadCount() { return dead; },
    // v287(M4)：切换教师账号时设置；队列里带 owner 的记录只对同一账号可见/可同步
    setOwner(email) {
      owner = String(email || '').trim().toLowerCase();
      refreshPending();
      return owner;
    },
    subscribe(fn) { subs.add(fn); return () => subs.delete(fn); },
    onPending(fn) { pendSubs.add(fn); fn(pending, dead); return () => pendSubs.delete(fn); },
    _setOnline(v) {
      const was = online;
      online = v;
      subs.forEach(f => { try { f(v); } catch (e) {} });
      if (v) {
        if (!was) resetBackoff().then(() => refreshPending());
        else refreshPending();
      }
    },
    // —— 数据快照 ——
    async get(key) {
      try { const r = await tx('kv', 'readonly', s => s.get(key)); return r ? r.val : undefined; }
      catch (e) { return undefined; }
    },
    async set(key, val) {
      try { await tx('kv', 'readwrite', s => s.put({ key, val: val === undefined ? null : val, ts: Date.now() })); return true; }
      catch (e) { return false; }
    },
    async del(key) {
      try { await tx('kv', 'readwrite', s => s.delete(key)); return true; }
      catch (e) { return false; }
    },
    // v287(M5)：列出快照缓存键（家长端旧明文键迁移/清理用）
    async keys() {
      try { const all = await tx('kv', 'readonly', s => s.getAllKeys()); return all || []; }
      catch (e) { return []; }
    },
    // —— 写操作队列 ——
    // 返回 true = 已入队（或同内容的操作已在队列中）；false = 本机存储写入失败
    async enqueue(op) {
      try {
        if (!op || !op.name) return false;
        const params = op.params || {};
        const fp = opFingerprint(op.name, params);
        const opOwner = String(op.owner || owner || '').trim();
        const all = await tx('queue', 'readonly', s => s.getAll());
        const dup = (all || []).some(x => x && !x.dead
          && String(x.owner || '').trim().toLowerCase() === opOwner.toLowerCase()
          && (x.fp || opFingerprint(x.name, x.params)) === fp);
        if (dup) { await refreshPending(); return true; }
        await tx('queue', 'readwrite', s => s.add({
          name: op.name,
          params,
          fp,
          owner: opOwner,
          op_id: op.op_id || genId(),
          ts: Date.now(),
          tries: 0,
          next_at: 0,
          dead: false,
          dead_at: 0,
          last_error: ''
        }));
        await refreshPending();
        return true;
      } catch (e) { return false; }
    },
    async queueLen() {
      try { const r = await tx('queue', 'readonly', s => s.count()); return r || 0; }
      catch (e) { return 0; }
    },
    async counts() {
      await refreshPending();
      return { pending, dead };
    },
    // 不区分账号的全部队列计数（切换账号时提示上一账号遗留操作）
    async countsAll() {
      try {
        const all = await tx('queue', 'readonly', s => s.getAll());
        let p = 0, d = 0;
        (all || []).forEach(x => { if (x && x.dead) d++; else if (x) p++; });
        return { pending: p, dead: d };
      } catch (e) { return { pending: 0, dead: 0 }; }
    },
    async listDead() {
      try {
        const all = await tx('queue', 'readonly', s => s.getAll());
        return (all || []).filter(x => x && x.dead && ownerMatch(x)).sort((a, b) => (b.dead_at || b.ts || 0) - (a.dead_at || a.ts || 0));
      } catch (e) { return []; }
    },
    async retryDead(id) {
      try {
        const rec = await tx('queue', 'readonly', s => s.get(id));
        if (!rec) return false;
        await tx('queue', 'readwrite', s => s.put(Object.assign({}, rec, {
          dead: false, dead_at: 0, tries: 0, next_at: 0, last_error: ''
        })));
        await refreshPending();
        return true;
      } catch (e) { return false; }
    },
    async dropDead(id) {
      try {
        await tx('queue', 'readwrite', s => s.delete(id));
        await refreshPending();
        return true;
      } catch (e) { return false; }
    },
    // 清空全部本机缓存与队列（退出登录 / 清除本机缓存用）
    // v287(M4)：{ keepQueue:true } 只清快照缓存、保留待同步队列（会话被动失效时避免丢数据）
    async clearAll(opts) {
      opts = opts || {};
      try { await tx('kv', 'readwrite', s => s.clear()); } catch (e) {}
      if (opts.keepQueue) {
        // 保留队列
      } else if (opts.keepOthers && owner) {
        // 只清当前账号的队列，保留其他账号在会话失效时遗留的操作
        try {
          const all = await tx('queue', 'readonly', s => s.getAll());
          for (const x of (all || [])) {
            if (x && ownerMatch(x)) {
              try { await tx('queue', 'readwrite', s => s.delete(x.id)); } catch (e2) {}
            }
          }
        } catch (e) {}
      } else {
        try { await tx('queue', 'readwrite', s => s.clear()); } catch (e) {}
      }
      try { localStorage.removeItem('sp-drain-lock'); } catch (e) {}
      await refreshPending();
      return true;
    },
    // runner(op) 应返回 { ok:true } 或 { ok:false, network?:true, permanent?:true, error?:any }
    // v124(Bug-7)/v128(RSK-03)：跨标签页防重入锁（navigator.locks 优先，降级 localStorage 锁）
    async drain(runner, limit) {
      if (this._draining) return 0;
      if (typeof navigator !== 'undefined' && navigator.locks && navigator.locks.request) {
        const result = await navigator.locks.request('sp-offline-drain', { ifAvailable: true }, async (lock) => {
          if (!lock) return 'skipped';
          const done = await this._doDrain(runner, limit);
          return 'done:' + done;
        });
        if (typeof result === 'string' && result.indexOf('done:') === 0) {
          return Number(result.slice(5)) || 0;
        }
        return 0;
      }
      const LOCK_KEY = 'sp-drain-lock';
      try {
        const now = Date.now();
        const holder = localStorage.getItem(LOCK_KEY);
        if (holder && (now - Number(holder)) < 120000) return 0;
        localStorage.setItem(LOCK_KEY, String(now));
        this._draining = true;
        try { return await this._doDrain(runner, limit); }
        finally { localStorage.removeItem(LOCK_KEY); this._draining = false; }
      } catch (e) { this._draining = false; return 0; }
    },
    async _doDrain(runner, limit) {
      let ops = [];
      try { ops = await tx('queue', 'readonly', s => s.getAll()); } catch (e) { return 0; }
      ops = (ops || []).filter(o => o && !o.dead && ownerMatch(o)).sort((a, b) => (a.id || 0) - (b.id || 0));
      if (!ops.length) { this._lastDone = 0; return 0; }
      if (limit && ops.length > limit) ops = ops.slice(0, limit);
      const now = Date.now();
      let done = 0;
      for (const op of ops) {
        if (op.next_at && op.next_at > now) continue;   // 退避期内跳过
        let r = null, thrown = null;
        try { r = await runner(op); } catch (e) { thrown = e; }
        if (r && r.ok) {
          try { await tx('queue', 'readwrite', s => s.delete(op.id)); } catch (e2) {}
          done++;
          continue;
        }
        const err = (r && r.error) || thrown;
        const msg = errText(err, r);
        const permanent = !!(r && (r.permanent || r.dead)) || (!!thrown && !(r && r.network));
        const tries = (op.tries || 0) + 1;
        try {
          if (permanent || tries >= MAX_TRANSIENT_TRIES) {
            // 业务拒绝 / 多次重试仍失败 → 进入「需处理」清单，不再自动重试
            await tx('queue', 'readwrite', s => s.put(Object.assign({}, op, {
              dead: true, dead_at: Date.now(), tries,
              last_error: permanent ? msg : ('重试 ' + tries + ' 次仍失败：' + msg)
            })));
          } else {
            // 网络/临时失败：指数退避后重试（5s → 30min 封顶）
            const backoff = Math.min(30 * 60 * 1000, 5000 * Math.pow(2, Math.min(tries, 8)));
            await tx('queue', 'readwrite', s => s.put(Object.assign({}, op, {
              tries, next_at: Date.now() + backoff, last_error: msg
            })));
          }
        } catch (e3) {}
        if (r && r.network && !permanent) break;   // 网络类失败：停止本轮，避免逐条空等
      }
      await refreshPending();
      this._lastDone = done;
      return done;
    },
    // —— 待同步角标（右下角） + 需处理清单 ——
    mountBadge() {
      if (document.getElementById('spPendingBadge') || !document.body) return null;
      const b = document.createElement('div');
      b.id = 'spPendingBadge';
      b.style.cssText = 'position:fixed;right:14px;bottom:14px;z-index:9998;background:#d9a441;color:#fff;font-size:12.5px;font-weight:700;padding:6px 12px;border-radius:999px;box-shadow:0 3px 10px rgba(0,0,0,.22);display:none;cursor:pointer;';
      b.title = '离线操作未同步，点击同步；有「需处理」时可查看原因';
      document.body.appendChild(b);
      b.addEventListener('click', async () => {
        if (dead > 0) showDeadPanel();
        if (typeof window.TeacherSync === 'function') window.TeacherSync();
        if (typeof window.StudentSync === 'function') window.StudentSync();
        if (typeof window.ParentSync === 'function') window.ParentSync();
      });
      const render = (n, d) => {
        const dc = d || 0;
        b.textContent = '待同步 ' + (n || 0) + (dc ? ' · 需处理 ' + dc : '');
        b.style.display = ((n || 0) + dc) > 0 ? 'block' : 'none';
        b.style.background = dc ? '#b84c3a' : '#d9a441';
        b.dataset.pending = String(n || 0);
        b.dataset.dead = String(dc);
      };
      this.onPending(render);
      const closePanel = () => {
        const old = document.getElementById('spDeadPanel');
        if (old) old.remove();
      };
      const showDeadPanel = async () => {
        closePanel();
        const items = await this.listDead();
        const p = document.createElement('div');
        p.id = 'spDeadPanel';
        p.style.cssText = 'position:fixed;right:14px;bottom:56px;z-index:9999;max-width:340px;max-height:60vh;overflow:auto;background:#fff;color:#1f2937;border:1px solid #e5e7eb;border-radius:10px;box-shadow:0 8px 28px rgba(0,0,0,.22);padding:12px;font-size:13px;line-height:1.5;';
        if (!items.length) {
          p.innerHTML = '<div style="font-weight:700;margin-bottom:6px;">需处理操作</div><div style="color:#6b7280;">暂无</div>';
        } else {
          p.innerHTML =
            '<div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px;">' +
              '<b>需处理操作（' + items.length + '）</b>' +
              '<button type="button" data-sp-close style="border:0;background:transparent;font-size:16px;cursor:pointer;">×</button>' +
            '</div>' +
            '<div style="color:#6b7280;margin-bottom:8px;">这些操作被服务端拒绝或多次重试失败，已停止自动同步。请核对后重试或丢弃。</div>' +
            items.map(it => {
              const label = DEAD_LABEL[it.name] || it.name;
              const t = new Date(it.dead_at || it.ts || Date.now()).toLocaleString('zh-CN', { hour12: false });
              return '<div style="border-top:1px solid #f0f0f0;padding:8px 0;">' +
                '<div style="font-weight:600;">' + label + '</div>' +
                '<div style="color:#6b7280;font-size:12px;">' + t + '</div>' +
                '<div style="color:#b84c3a;font-size:12px;word-break:break-all;margin:4px 0;">' + String(it.last_error || '未知原因').replace(/</g, '&lt;') + '</div>' +
                '<div style="display:flex;gap:6px;">' +
                  '<button type="button" data-sp-retry="' + it.id + '" style="border:1px solid #d1d5db;background:#fff;border-radius:6px;padding:3px 10px;cursor:pointer;">重试</button>' +
                  '<button type="button" data-sp-drop="' + it.id + '" style="border:1px solid #fca5a5;background:#fff;color:#b84c3a;border-radius:6px;padding:3px 10px;cursor:pointer;">丢弃</button>' +
                '</div>' +
              '</div>';
            }).join('');
        }
        document.body.appendChild(p);
        p.querySelectorAll('[data-sp-close]').forEach(x => x.addEventListener('click', closePanel));
        p.querySelectorAll('[data-sp-retry]').forEach(x => x.addEventListener('click', async () => {
          x.disabled = true;
          await Offline.retryDead(Number(x.dataset.spRetry));
          closePanel();
          if (typeof window.TeacherSync === 'function') window.TeacherSync();
          if (typeof window.StudentSync === 'function') window.StudentSync();
          if (typeof window.ParentSync === 'function') window.ParentSync();
        }));
        p.querySelectorAll('[data-sp-drop]').forEach(x => x.addEventListener('click', async () => {
          if (!confirm('丢弃后这条离线操作不会再同步，确定吗？')) return;
          x.disabled = true;
          await Offline.dropDead(Number(x.dataset.spDrop));
          closePanel();
          if (await Offline.counts().then(c => c.dead > 0)) showDeadPanel();
        }));
      };
      return b;
    }
  };
  window.Offline = Offline;

  window.addEventListener('online', () => Offline._setOnline(true));
  window.addEventListener('offline', () => Offline._setOnline(false));
  refreshPending();
})();
