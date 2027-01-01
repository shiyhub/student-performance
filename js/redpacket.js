/* =====================================================================
 * 221 · 2027 新年抢红包（学生端）
 *   - 入口：进入自己的主页（showForm → switchAccount）→ 活动窗口内且本人未选 → 弹出
 *   - 数据：redpacket_status / redpacket_open / redpacket_submit（SQL 221）
 *   - 玩法：亮面值 → 翻面 → 洗牌 → 凭记忆选 2 个（确认前可改）→ 提交开奖
 *   - 结果只显示学生自己的 2 个包；服务端一次锁定，重复提交只回放不重抽
 *   - 未选下次进主页还弹；确认后不再弹
 * ===================================================================== */
(function () {
  'use strict';

  var SHOW_MS = 2800;     // 亮面值停留
  var FLIP_MS = 620;      // 翻面时长（与 CSS 翻转过渡对齐）
  var SHUF_ROUNDS = 3;    // 洗牌轮数
  var SHUF_MS = 480;      // 每轮位移时长（与内联 transition 对齐）
  var SHUF_GAP = 120;     // 轮间停顿
  var BOOT_DELAY = 450;   // 进主页后稍等首帧再检查

  var S = {
    cls: '', name: '', epoch: 0, open: false, busy: false,
    phase: 'idle',            // idle / intro / reveal / flip / shuffle / pick / submitting / result
    ev: null, packets: [], picked: [], claim: null,
    packetCount: 6, pickCount: 2, jackpotAmount: 2027,
    timers: [], els: null
  };

  /* 烫金装饰：四角星芒 / 五角星 / 星晶菱形 / 封面祥云（统一 currentColor，配色交给 CSS） */
  var SVG_SPK = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 1.6C13 6.5 14.8 9.5 22.4 12 14.8 14.5 13 17.5 12 22.4 11 17.5 9.2 14.5 1.6 12 9.2 9.5 11 6.5 12 1.6Z" fill="currentColor"/></svg>';
  var SVG_STAR = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2.4l2.9 6 6.6.8-4.9 4.4 1.3 6.4L12 16.9 6.1 20l1.3-6.4L2.5 9.2l6.6-.8z" fill="currentColor"/></svg>';
  var SVG_GEM = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2.2l9 7.2L12 21.8 3 9.4z" fill="currentColor"/></svg>';
  var SVG_CLOUD_PATH = 'M8 22c-4 0-7-2.8-7-6.2 0-3.4 2.9-5.9 6.2-5.5C8.3 6.6 11.8 4 15.6 4c2.9 0 5.4 1.4 6.8 3.7C24.4 6 27 5.2 29.4 6c1.3-2.1 4.4-2.7 6.4-.9 1.6-1 3.8-.7 4.9.9 3.2-.6 6.2 1.5 6.6 4.6 3.1-.3 5.7 2 5.7 5 3.1 3.1-2.5 5.4-5.6 5.4H8Z';
  function cloudSVG(side) {
    return '<svg class="rp-cover-cloud rp-cover-cloud-' + side + '" viewBox="0 0 64 24" aria-hidden="true">' +
      '<path d="' + SVG_CLOUD_PATH + '" fill="currentColor"/></svg>';
  }

  /* ---------------- 小工具 ---------------- */
  function $(id) { return document.getElementById(id); }
  function esc(s) {
    return String(s == null ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }
  function toast(msg) { try { if (typeof window.toast === 'function') window.toast(msg); } catch (e) {} }
  function sfx(name) {
    try { var x = window.SFX; if (x && typeof x[name] === 'function') x[name](); } catch (e) {}
  }
  function timeout(p) {
    var ms = typeof window.DATA_TIMEOUT === 'number' ? window.DATA_TIMEOUT : 12000;
    return Promise.race([p, new Promise(function (_, rej) { setTimeout(function () { rej(new Error('timeout')); }, ms); })]);
  }
  // student.js 顶层的 const supabase 就是已创建的客户端；独立使用时再按需 createClient
  function sup() {
    try { if (typeof supabase !== 'undefined' && supabase) return supabase; } catch (e) {}
    try {
      if (window.SUPABASE_CONFIG && window.supabase && window.supabase.createClient) {
        return window.supabase.createClient(window.SUPABASE_CONFIG.url, window.SUPABASE_CONFIG.anonKey);
      }
    } catch (e) {}
    return null;
  }
  function rpc(fn, args) {
    var c = sup();
    if (!c) return Promise.reject(new Error('no_supabase'));
    return timeout(c.rpc(fn, args));
  }
  function isMissingFn(r) {
    var msg = String((r && r.error && (r.error.message || r.error.details || r.error.hint)) || '');
    var code = String((r && r.error && r.error.code) || '');
    return code === 'PGRST202' || /PGRST202|does not exist|Could not find the function/i.test(msg);
  }
  function schedule(fn, ms) {
    var id = setTimeout(function () {
      var i = S.timers.indexOf(id);
      if (i >= 0) S.timers.splice(i, 1);
      fn();
    }, ms);
    S.timers.push(id);
    return id;
  }
  function clearTimers() {
    S.timers.forEach(function (id) { clearTimeout(id); });
    S.timers = [];
  }
  function shuffleArr(a) {
    for (var i = a.length - 1; i > 0; i--) {
      var j = Math.floor(Math.random() * (i + 1));
      var t = a[i]; a[i] = a[j]; a[j] = t;
    }
    return a;
  }
  function pad2(n) { return String(n).padStart(2, '0'); }
  function bjParts(iso) {
    var d = new Date(iso);
    if (isNaN(d.getTime())) return null;
    var b = new Date(d.getTime() + 8 * 3600000);
    return { m: b.getUTCMonth() + 1, d: b.getUTCDate(), hh: b.getUTCHours(), mm: b.getUTCMinutes() };
  }
  function startLabel(iso) {
    var p = bjParts(iso);
    return p ? (p.m + ' 月 ' + p.d + ' 日 ' + pad2(p.hh) + ':' + pad2(p.mm)) : '';
  }
  function endLabel(iso) {
    var p = bjParts(iso);
    if (!p) return '';
    if (p.hh === 0 && p.mm === 0) {              // 00:00 收尾 → 显示成前一天 24:00
      var b = new Date(new Date(iso).getTime() + 8 * 3600000 - 86400000);
      return (b.getUTCMonth() + 1) + ' 月 ' + b.getUTCDate() + ' 日 24:00';
    }
    return p.m + ' 月 ' + p.d + ' 日 ' + pad2(p.hh) + ':' + pad2(p.mm);
  }
  function windowText(st) {
    if (!st) return '';
    return startLabel(st.start_at) + ' — ' + endLabel(st.end_at);
  }
  function shake(el) {
    if (!el) return;
    el.classList.remove('rp-shake');
    void el.offsetWidth;
    el.classList.add('rp-shake');
    setTimeout(function () { el.classList.remove('rp-shake'); }, 360);
  }

  /* ---------------- DOM ---------------- */
  function ensureDom() {
    if (S.els && S.els.mask && document.body.contains(S.els.mask)) return S.els;
    var mask = document.createElement('div');
    mask.id = 'rpModal';
    mask.className = 'modal-mask rp-mask';
    mask.innerHTML =
      '<div class="rp-box" role="dialog" aria-modal="true" aria-label="新年抢红包">' +
        '<button type="button" class="rp-close" id="rpClose" aria-label="关闭">×</button>' +
        '<div class="rp-scr" id="rpIntro">' +
          '<div class="rp-hero">' +
            '<span class="rp-hero-spk rp-hero-spk-a" aria-hidden="true">' + SVG_SPK + '</span>' +
            '<span class="rp-hero-spk rp-hero-spk-b" aria-hidden="true">' + SVG_SPK + '</span>' +
            '<div class="rp-emblem" aria-hidden="true"><span class="rp-emblem-fu">福</span></div>' +
            '<div class="rp-kicker">2027 · 新年星光红包</div>' +
            '<div class="rp-title">抢红包</div>' +
            '<div class="rp-sub" id="rpIntroSub"></div>' +
          '</div>' +
          '<ol class="rp-steps">' +
            '<li><i aria-hidden="true">壹</i><div><b>看清金额</b><span id="rpStep1">6 个红包先亮出星光与星晶</span></div></li>' +
            '<li><i aria-hidden="true">贰</i><div><b>翻面洗牌</b><span>盖上红包封面，位置全部打乱</span></div></li>' +
            '<li><i aria-hidden="true">叁</i><div><b id="rpStep3">凭记忆选 2 个</b><span>确认前可改选，确认后当场到账</span></div></li>' +
          '</ol>' +
          '<div class="rp-jackline" id="rpJackLine"><span class="rp-spk" aria-hidden="true">' + SVG_SPK + '</span>里面藏着 1 个 <b id="rpJackNum">2027</b> 星宠能量大奖</div>' +
          '<button type="button" class="rp-btn rp-btn-main" id="rpStart">开抢</button>' +
          '<button type="button" class="rp-later" id="rpLater">稍后再来</button>' +
        '</div>' +
        '<div class="rp-scr" id="rpGame" hidden>' +
          '<div class="rp-ghead">' +
            '<div class="rp-step" id="rpStep">第一步 · 看清金额</div>' +
            '<div class="rp-gtitle" id="rpGTitle">记住 6 个红包的数字</div>' +
            '<div class="rp-ghint" id="rpHint"></div>' +
          '</div>' +
          '<div class="rp-grid" id="rpGrid"></div>' +
          '<div class="rp-gfoot">' +
            '<div class="rp-picked" id="rpPicked"></div>' +
            '<div class="rp-gbtns">' +
              '<button type="button" class="rp-btn rp-btn-ghost" id="rpClear" hidden>重选</button>' +
              '<button type="button" class="rp-btn rp-btn-main" id="rpConfirm" disabled>确认拆开</button>' +
            '</div>' +
          '</div>' +
        '</div>' +
        '<div class="rp-scr" id="rpResult" hidden>' +
          '<div class="rp-rhead" id="rpResHead"></div>' +
          '<div class="rp-res-list" id="rpResList"></div>' +
          '<div class="rp-res-total" id="rpResTotal"></div>' +
          '<div class="rp-res-note" id="rpResNote"></div>' +
          '<button type="button" class="rp-btn rp-btn-main" id="rpDone">开心收下</button>' +
        '</div>' +
        '<div class="rp-burst" id="rpBurst" aria-hidden="true"></div>' +
      '</div>';
    document.body.appendChild(mask);

    var els = {
      mask: mask,
      intro: $('rpIntro'), game: $('rpGame'), result: $('rpResult'),
      introSub: $('rpIntroSub'), step1: $('rpStep1'), step3: $('rpStep3'), jackNum: $('rpJackNum'),
      start: $('rpStart'), later: $('rpLater'), close: $('rpClose'),
      grid: $('rpGrid'), step: $('rpStep'), gtitle: $('rpGTitle'), hint: $('rpHint'),
      picked: $('rpPicked'), clear: $('rpClear'), confirm: $('rpConfirm'),
      resHead: $('rpResHead'), resList: $('rpResList'), resTotal: $('rpResTotal'),
      resNote: $('rpResNote'), done: $('rpDone'), burst: $('rpBurst')
    };
    S.els = els;

    els.start.addEventListener('click', onStart);
    els.later.addEventListener('click', function () { close(); });
    els.close.addEventListener('click', function () { if (!S.busy) close(); });
    els.done.addEventListener('click', function () { sfx('tap'); close(); });
    els.clear.addEventListener('click', function () {
      if (S.phase !== 'pick' || S.busy) return;
      S.picked = [];
      sfx('back');
      refreshPickUI();
    });
    els.confirm.addEventListener('click', onSubmit);
    els.grid.addEventListener('click', onGridClick);
    mask.addEventListener('click', function (e) { if (e.target === mask && !S.busy) close(); });
    document.addEventListener('keydown', function (e) {
      if (!S.open) return;
      if (e.key === 'Escape' || e.key === 'Esc') {
        if (!S.busy) { e.preventDefault(); close(); }
      }
    });
    return els;
  }

  /* ---------------- 身份入口（student.js 的 switchAccount 调用） ---------------- */
  function onAccount(cls, name) {
    cls = String(cls || '').trim();
    name = String(name || '').trim();
    if (!cls || !name) { close(true); return; }
    // 老师预览（只读）模式下不弹，避免误领学生红包
    try { if (typeof state !== 'undefined' && state && state.readonly) return; } catch (e) {}
    var fv = $('formView');
    if (!fv || fv.hidden) return;                       // 只在学生主页里才弹
    if (cls === S.cls && name === S.name && (S.open || S.busy || S.phase === 'result')) return;

    var ep = ++S.epoch;
    var same = (cls === S.cls && name === S.name);
    if (!same) {
      close(true);
      S.ev = null; S.packets = []; S.picked = []; S.claim = null;
    }
    S.cls = cls; S.name = name;
    schedule(function () { checkAndOpen(ep); }, BOOT_DELAY);
  }

  function checkAndOpen(ep) {
    if (ep !== S.epoch) return;
    if (!sup()) return;
    rpc('redpacket_status', { p_class: S.cls, p_student: S.name }).then(function (r) {
      if (ep !== S.epoch) return;
      if (!r || r.error || !r.data || r.data.ok !== true) return;
      var st = r.data;
      if (!st.in_window || st.submitted) return;
      S.ev = st;
      S.packetCount = Number(st.packet_count) || 6;
      S.pickCount = Number(st.pick_count) || 2;
      S.packets = Array.isArray(st.packets) ? st.packets : [];
      var fv = $('formView');
      if (!fv || fv.hidden) return;
      if (S.open) return;
      openPopup(st);
    }).catch(function () {});
  }

  function openPopup(st) {
    var els = ensureDom();
    S.open = true; S.busy = false; S.phase = 'intro';
    S.picked = []; S.claim = null;
    els.grid.classList.remove('is-pick', 'is-full');
    els.grid.innerHTML = '';
    if (els.burst) els.burst.innerHTML = '';
    els.game.hidden = true; els.result.hidden = true; els.intro.hidden = false;
    els.introSub.textContent = windowText(st) + ' · 每人 ' + S.packetCount + ' 个红包，任选 ' + S.pickCount + ' 个';
    if (els.step1) els.step1.textContent = S.packetCount + ' 个红包先亮出星光与星晶';
    if (els.step3) els.step3.textContent = '凭记忆选 ' + S.pickCount + ' 个';
    if (els.jackNum) els.jackNum.textContent = String(S.jackpotAmount);
    els.start.disabled = false;
    els.start.textContent = (S.packets && S.packets.length >= S.packetCount) ? '继续抢红包' : '开抢';
    els.mask.classList.add('show');
    try { if (typeof Nav !== 'undefined' && Nav.push) Nav.push('redpacket'); } catch (e) {}
  }

  /* ---------------- 开始：打开红包 → 亮面值 → 翻面 → 洗牌 ---------------- */
  function onStart() {
    if (S.busy || S.phase !== 'intro') return;
    sfx('tap');
    if (S.packets && S.packets.length >= S.packetCount) { enterReveal(); return; }

    var ep = S.epoch;
    var btn = S.els.start;
    var old = btn.textContent;
    S.busy = true;
    btn.disabled = true; btn.textContent = '拆封中…';
    rpc('redpacket_open', { p_class: S.cls, p_student: S.name }).then(function (r) {
      if (ep !== S.epoch) return;
      if (r && r.error) {
        S.busy = false; btn.disabled = false; btn.textContent = old;
        toast(isMissingFn(r) ? '抢红包还没开放，请联系老师' : '红包暂时打不开，稍后再试');
        return;
      }
      var d = r && r.data;
      if (!d || d.ok !== true) {
        S.busy = false; btn.disabled = false; btn.textContent = old;
        toast((d && d.msg) || '红包暂时打不开，稍后再试');
        if (d && (d.reason === 'ended' || d.reason === 'not_started')) close();
        return;
      }
      if (d.submitted) { S.busy = false; showResult(d.claim); return; }
      S.packets = Array.isArray(d.packets) ? d.packets : [];
      S.packetCount = Number(d.packet_count) || S.packetCount;
      S.pickCount = Number(d.pick_count) || S.pickCount;
      S.jackpotAmount = Number(d.jackpot_amount) || S.jackpotAmount;
      S.busy = false; btn.disabled = false; btn.textContent = old;
      if (S.packets.length < S.pickCount) { toast('红包数据不对，请稍后再试'); return; }
      enterReveal();
    }).catch(function () {
      if (ep !== S.epoch) return;
      S.busy = false; btn.disabled = false; btn.textContent = old;
      toast('网络不太好，稍后再点一次');
    });
  }

  /* 顶部三行提示：小标题 / 主提示 / 辅助说明 */
  function setHead(step, title, hint) {
    if (!S.els) return;
    if (step != null) S.els.step.textContent = step;
    if (title != null) S.els.gtitle.textContent = title;
    if (hint != null) S.els.hint.textContent = hint;
  }

  /* 红包卡：正面是米白票券（面值），背面是烫金封面（福字+祥云+金封口） */
  function cardHTML(p, i) {
    var front;
    if (p.jackpot_face) {
      front = '<span class="rp-face rp-ticket rp-ticket-jp">' +
          '<span class="rp-tk-rays" aria-hidden="true"></span>' +
          '<span class="rp-jp-tag">终极大奖</span>' +
          '<span class="rp-tk-num rp-tk-num-jp">' + esc(S.jackpotAmount) + '</span>' +
          '<span class="rp-tk-unit rp-tk-unit-jp">星宠能量</span>' +
        '</span>';
    } else {
      front = '<span class="rp-face rp-ticket">' +
          '<span class="rp-tk-head"><span class="rp-spk" aria-hidden="true">' + SVG_SPK + '</span>星光红包<span class="rp-spk" aria-hidden="true">' + SVG_SPK + '</span></span>' +
          '<span class="rp-tk-num">' + esc(p.face_star) + '</span>' +
          '<span class="rp-tk-unit">星光 · 星晶</span>' +
          '<span class="rp-tk-foot">2027</span>' +
        '</span>';
    }
    var cover = '<span class="rp-face rp-cover">' +
        '<span class="rp-cover-flap" aria-hidden="true"><span class="rp-flap-bead"></span></span>' +
        cloudSVG('l') + cloudSVG('r') +
        '<span class="rp-cover-seal"><span class="rp-fu">福</span></span>' +
        '<span class="rp-cover-motto">星光满满</span>' +
        '<span class="rp-cover-year">2027</span>' +
      '</span>';
    return '<button type="button" class="rp-pk" data-id="' + esc(p.id) + '" aria-label="红包 ' + (i + 1) + '">' +
        '<span class="rp-pk-in">' + front + cover + '</span>' +
        '<span class="rp-no"></span>' +
      '</button>';
  }

  function tickCountdown(total) {
    var n = Math.ceil(total / 1000);
    for (var s = 1; s < n; s++) {
      (function (sec) {
        schedule(function () {
          if (S.phase !== 'reveal' || !S.els) return;
          S.els.hint.textContent = '还有 ' + (n - sec) + ' 秒，看清楚每个数字';
        }, sec * 1000);
      })(s);
    }
  }

  function enterReveal() {
    var els = ensureDom();
    clearTimers();
    S.phase = 'reveal'; S.busy = false; S.picked = [];
    els.intro.hidden = true; els.result.hidden = true; els.game.hidden = false;
    els.grid.classList.remove('is-pick', 'is-full');
    els.grid.innerHTML = S.packets.map(function (p, i) { return cardHTML(p, i); }).join('');
    els.picked.textContent = '已选 0 / ' + S.pickCount;
    els.confirm.disabled = true; els.confirm.textContent = '确认拆开';
    els.clear.hidden = true;
    setHead('第一步 · 看清金额', '记住 ' + S.packetCount + ' 个红包的数字',
      '还有 ' + Math.ceil(SHOW_MS / 1000) + ' 秒，看清楚每个数字');
    tickCountdown(SHOW_MS);
    schedule(function () { flipAll(); }, SHOW_MS);
  }

  function flipAll() {
    if (S.phase !== 'reveal') return;
    S.phase = 'flip';
    setHead('第二步 · 盖上封面', '封面全一样，就看位置', '翻面啦，记住它们的位置…');
    var cards = Array.prototype.slice.call(S.els.grid.children);
    cards.forEach(function (c) { c.classList.add('flipped'); });
    schedule(function () { doShuffle(0); }, FLIP_MS);
  }

  function doShuffle(round) {
    if (S.phase !== 'flip' && S.phase !== 'shuffle') return;
    var grid = S.els.grid;
    var cards = Array.prototype.slice.call(grid.children);
    if (!cards.length) return;
    if (round === 0) {
      S.phase = 'shuffle';
      setHead('第二步 · 洗牌', '位置打乱，盯住你记住的', '洗牌中…');
    }

    var first = cards.map(function (c) { return c.getBoundingClientRect(); });
    var order = shuffleArr(cards.slice());
    if (order.length > 1 && order.every(function (c, i) { return c === cards[i]; })) {
      order = shuffleArr(cards.slice());
    }
    order.forEach(function (c) { grid.appendChild(c); });

    order.forEach(function (c) {
      var f = first[cards.indexOf(c)];
      var l = c.getBoundingClientRect();
      var dx = f.left - l.left, dy = f.top - l.top;
      if (!dx && !dy) return;
      c.style.transition = 'none';
      c.style.transform = 'translate(' + dx + 'px,' + dy + 'px)';
      void c.offsetWidth;
      c.style.transition = 'transform ' + (SHUF_MS / 1000) + 's cubic-bezier(.2,.75,.25,1)';
      c.style.transform = '';
    });

    schedule(function () {
      if (round + 1 < SHUF_ROUNDS) {
        schedule(function () { doShuffle(round + 1); }, SHUF_GAP);
      } else {
        schedule(finishShuffle, SHUF_MS + 40);
      }
    }, SHUF_MS);
  }

  function finishShuffle() {
    if (S.phase !== 'shuffle') return;
    var grid = S.els.grid;
    Array.prototype.slice.call(grid.children).forEach(function (c) {
      c.style.transition = ''; c.style.transform = '';
    });
    S.phase = 'pick';
    grid.classList.add('is-pick');
    setHead('第三步 · 选红包', '凭记忆选出 ' + S.pickCount + ' 个', '点一下选中，再点一下取消');
    refreshPickUI();
  }

  /* ---------------- 选包与确认 ---------------- */
  function onGridClick(e) {
    if (S.phase !== 'pick' || S.busy) return;
    var t = e.target;
    var card = t && t.closest ? t.closest('.rp-pk') : null;
    if (!card || !S.els.grid.contains(card)) return;
    var id = card.getAttribute('data-id');
    if (!id) return;
    var at = S.picked.indexOf(id);
    if (at >= 0) {
      S.picked.splice(at, 1);
      sfx('tagOff');
      refreshPickUI();
      return;
    }
    if (S.picked.length >= S.pickCount) {
      shake(card);
      toast('最多选 ' + S.pickCount + ' 个，点已选的红包可以取消');
      sfx('oops');
      return;
    }
    S.picked.push(id);
    sfx('pick');
    refreshPickUI();
  }

  function refreshPickUI() {
    var els = S.els;
    if (!els) return;
    var n = S.picked.length;
    var cards = els.grid.querySelectorAll('.rp-pk');
    Array.prototype.forEach.call(cards, function (c) {
      var id = c.getAttribute('data-id');
      var at = S.picked.indexOf(id);
      c.classList.toggle('picked', at >= 0);
      var no = c.querySelector('.rp-no');
      if (no) no.textContent = at >= 0 ? String(at + 1) : '';
    });
    els.grid.classList.toggle('is-full', n >= S.pickCount);
    els.picked.textContent = '已选 ' + n + ' / ' + S.pickCount +
      (n === S.pickCount ? ' · 点已选的红包可取消重选' : ' · 确认前都能改');
    els.confirm.disabled = !(S.phase === 'pick' && n === S.pickCount) || S.busy;
    els.confirm.textContent = n === S.pickCount
      ? ('确认拆开这 ' + S.pickCount + ' 个')
      : ('确认拆开（' + n + '/' + S.pickCount + '）');
    els.clear.hidden = !(S.phase === 'pick' && n > 0);
  }

  function onSubmit() {
    if (S.phase !== 'pick' || S.busy) return;
    if (S.picked.length !== S.pickCount) { shake(S.els.confirm); return; }
    sfx('tap');
    var ep = S.epoch;
    S.busy = true; S.phase = 'submitting';
    S.els.confirm.disabled = true;
    S.els.confirm.textContent = '拆红包中…';
    S.els.clear.hidden = true;

    rpc('redpacket_submit', { p_class: S.cls, p_student: S.name, p_ids: S.picked.slice() }).then(function (r) {
      if (ep !== S.epoch) return;
      if (r && r.error) {
        S.busy = false; S.phase = 'pick';
        toast(isMissingFn(r) ? '抢红包还没开放，请联系老师' : '提交失败，请再点一次确认');
        refreshPickUI();
        return;
      }
      var d = r && r.data;
      if (!d || d.ok !== true) {
        S.busy = false; S.phase = 'pick';
        if (d && (d.reason === 'ended' || d.reason === 'not_started')) {
          toast((d && d.msg) || '活动不在时间内');
          close();
          return;
        }
        if (d && d.reason === 'no_student') { close(); return; }
        toast((d && d.msg) || '提交失败，请再点一次确认');
        refreshPickUI();
        return;
      }
      S.busy = false;
      showResult(d.claim);
    }).catch(function () {
      if (ep !== S.epoch) return;
      S.busy = false; S.phase = 'pick';
      toast('网络不太好，再点一次确认试试');
      refreshPickUI();
    });
  }

  /* ---------------- 结果 ---------------- */
  function showResult(claim) {
    var els = ensureDom();
    if (!claim || !Array.isArray(claim.result) || !claim.result.length) {
      toast('没拿到结果，请稍后再试');
      close();
      return;
    }
    clearTimers();
    S.claim = claim; S.phase = 'result'; S.busy = false; S.open = true;
    S.packets = []; S.picked = [];
    els.intro.hidden = true; els.game.hidden = true; els.result.hidden = false;
    els.grid.classList.remove('is-pick', 'is-full');

    var hit = !!claim.jackpot_hit;
    els.resHead.innerHTML =
      '<span class="rp-rh-emblem" aria-hidden="true">' + (hit ? SVG_STAR : SVG_SPK) + '</span>' +
      '<span class="rp-rh-title">' + (hit ? '中大奖啦' : '开奖啦') + '</span>' +
      '<span class="rp-rh-sub">' + (hit ? '2027 星宠能量被你拆中了' : '看看这两个红包手气怎么样') + '</span>';
    var html = '';
    for (var i = 0; i < claim.result.length; i++) {
      var it = claim.result[i] || {};
      var isJp = it.kind === 'jackpot';
      var chips = '';
      if (isJp) {
        chips = '<span class="rp-chip rp-chip-jp"><span class="rp-spk" aria-hidden="true">' + SVG_SPK + '</span>星宠能量 +' + (Number(it.energy) || 0) + '</span>';
      } else {
        if (Number(it.star) > 0) chips += '<span class="rp-chip rp-chip-star">' + SVG_STAR + '星光 +' + Number(it.star) + '</span>';
        if (Number(it.crystal) > 0) chips += '<span class="rp-chip rp-chip-cry">' + SVG_GEM + '星晶 +' + Number(it.crystal) + '</span>';
      }
      var tip = (!isJp && it.jackpot_face)
        ? '<span class="rp-res-tip">手气就差一点点，2027 没拆到～</span>' : '';
      html += '<div class="rp-res-row' + (isJp ? ' is-jp' : '') + '">' +
        '<span class="rp-res-no">红包 ' + (i + 1) + '</span>' + chips + tip +
      '</div>';
    }
    els.resList.innerHTML = html;

    var parts = [];
    if (Number(claim.star_total) > 0) parts.push('星光 +' + claim.star_total);
    if (Number(claim.crystal_total) > 0) parts.push('星晶 +' + claim.crystal_total);
    if (Number(claim.energy_total) > 0) parts.push('星宠能量 +' + claim.energy_total);
    els.resTotal.innerHTML = parts.length
      ? ('<span class="rp-total-k">共到账</span>' + parts.map(function (pt) {
          return '<span class="rp-total-v">' + pt + '</span>';
        }).join(''))
      : '';
    els.resNote.textContent = hit
      ? '2027 星宠能量已经到账，去星宠乐园看看它吧！'
      : '星光值和星晶已存入账户，可在星光账单里查看这笔「抢红包」。';
    els.done.textContent = '开心收下';
    if (els.burst) els.burst.innerHTML = new Array(13).join('<i></i>');
    els.mask.classList.add('show');
    sfx(hit ? 'success' : 'star');
    // 顺手刷新主页上的星光值显示（失败无所谓）
    try { if (typeof loadWallet === 'function') loadWallet(); } catch (e) {}
  }

  /* ---------------- 关闭 / 返回 ---------------- */
  function close(quiet) {
    clearTimers();
    var was = S.open || (S.els && S.els.mask && S.els.mask.classList.contains('show'));
    if (S.els && S.els.mask) S.els.mask.classList.remove('show');
    S.open = false; S.busy = false; S.phase = 'idle';
    S.picked = []; S.claim = null; S.packets = [];
    if (S.els && S.els.grid) {
      S.els.grid.classList.remove('is-pick', 'is-full');
      S.els.grid.innerHTML = '';
    }
    if (S.els && S.els.burst) S.els.burst.innerHTML = '';
    if (was && !quiet) sfx('back');
    return was;
  }

  function handleBack() {
    if (!S.open) return false;
    if (S.busy || S.phase === 'submitting') return true;   // 提交中不让返回打断
    close();
    return true;
  }

  window.Redpacket = {
    onAccount: onAccount,
    handleBack: handleBack,
    close: close,
    state: function () {
      return { cls: S.cls, name: S.name, open: S.open, phase: S.phase, picked: S.picked.slice() };
    }
  };
})();
