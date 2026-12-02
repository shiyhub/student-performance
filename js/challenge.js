/* ============================================================================
 * 星光挑战 · js/challenge.js
 * ----------------------------------------------------------------------------
 * 学生端小游戏框架：游戏选择 / 难度档位 / 全屏答题 / 排名 / 冷却
 *
 * 第一个游戏「圆周率速算」：
 *   题目在 1π ~ Nπ 之间随机出，全部出完为止；π 取 3.14。
 *   输入框在中间、数字键盘在下方；答案对就自动翻下一题，答案比正确值大了就判错。
 *
 * 依赖由 student.js 注入（init），本文件不直接碰 supabase，方便离线/预览时替换：
 *   rpc(fn, args) -> Promise<data>   getWho() -> {cls, name}   online() -> bool
 *   toast(msg)   sfx   onReward(data)    esc(s)
 *
 * 计分与冷却全部以服务端为准（submit_challenge / get_challenge_home），
 * 前端只负责把「用了几毫秒、对了几题」报上去。
 * ========================================================================== */
(function () {
  'use strict';

  var PI = 3.14;

  var D = {
    rpc: function () { return Promise.reject(new Error('no rpc')); },
    getWho: function () { return { cls: '', name: '' }; },
    online: function () { return false; },
    toast: function () {},
    sfx: null,
    onReward: null,
    esc: function (s) { return String(s == null ? '' : s); },
    getSeats: null,   // () -> { cls, me, roster:[姓名], seatMap:{姓名:槽位} }
    switchTo: null,   // (姓名) -> 走 student.js 的 pickName，与班级墙换人同一条路
    goWall: null,     // () -> 回班级墙（名单读不到时的兜底）
    onBalance: null   // (余额, 累计) -> 让主页身份卡跟着换人刷新
  };

  var el = {};
  var st = {
    open: false,
    game: 'pi',
    mode: 'normal',      // 答题模式：normal 普通 / speed 竞速（只影响输入，不影响成绩口径）
    levels: [],
    games: [],
    home: null,
    rankLevel: '',
    rankCache: {},
    cdUntil: 0,          // 冷却截止（本地毫秒时间戳，由服务端剩余秒数换算）
    cdTotal: 300,        // 服务端下发的冷却总秒数（用于文案）
    cdTimer: 0,
    play: null,
    readyTimer: 0,
    dirty: false,
    pending: null,
    loadSeq: 0,      // 换人后丢弃上一位同学的迟到响应
    rankSeq: 0
  };

  /* ---------------- 小工具 ---------------- */
  function $(id) { return document.getElementById(id); }

  function pad2(n) { return (n < 10 ? '0' : '') + n; }

  // 倒计时用：4:32
  function fmtClock(sec) {
    sec = Math.max(0, Math.round(sec));
    var m = Math.floor(sec / 60), s = sec % 60;
    return m + ':' + pad2(s);
  }

  // 时长文案：300 → 5 分钟；90 → 90 秒
  function fmtDur(sec) {
    sec = Math.max(0, Math.round(Number(sec) || 0));
    return (sec >= 60 && sec % 60 === 0) ? (sec / 60) + ' 分钟' : sec + ' 秒';
  }

  // 成绩用：18.4 秒 / 1 分 05 秒
  function fmtMs(ms) {
    if (ms == null || isNaN(ms)) return '—';
    if (ms < 60000) return (Math.round(ms / 100) / 10).toFixed(1) + ' 秒';
    var s = Math.round(ms / 1000);
    return Math.floor(s / 60) + ' 分 ' + pad2(s % 60) + ' 秒';
  }

  function fmtWhen(iso) {
    var d = new Date(iso);
    if (isNaN(d.getTime())) return '';
    return (d.getMonth() + 1) + '-' + pad2(d.getDate()) + ' ' + pad2(d.getHours()) + ':' + pad2(d.getMinutes());
  }

  function remainSec() {
    return Math.max(0, Math.ceil((st.cdUntil - Date.now()) / 1000));
  }

  function levelOf(key) {
    for (var i = 0; i < st.levels.length; i++) {
      if (st.levels[i].level_key === key) return st.levels[i];
    }
    return null;
  }

  function shuffle(a) {
    for (var i = a.length - 1; i > 0; i--) {
      var j = Math.floor(Math.random() * (i + 1));
      var t = a[i]; a[i] = a[j]; a[j] = t;
    }
    return a;
  }

  function sound(name, arg) {
    try { if (D.sfx && D.sfx[name]) D.sfx[name](arg); } catch (e) {}
  }

  /* ---------------- 答题模式（普通 / 竞速） ----------------
   * 只改「怎么输入」，不改判题规则与成绩口径：两种模式都走同一套
   * submit_challenge，排名、星光值、速度评级、冷却完全一致。
   * 选择记在本机；一局开始时快照到 p.mode，跑起来就不再受切换影响。
   */
  var MODE_KEY = 'sp_ch_mode_v1';

  function readMode() {
    try { return localStorage.getItem(MODE_KEY) === 'speed' ? 'speed' : 'normal'; }
    catch (e) { return 'normal'; }
  }

  function saveMode(m) {
    try { localStorage.setItem(MODE_KEY, m === 'speed' ? 'speed' : 'normal'); } catch (e) {}
  }

  function hintDefault(mode) {
    return mode === 'speed' ? '输完自动进入下一题' : '输入答案，点「确认」提交';
  }

  function renderMode() {
    if (!el.mode) return;
    Array.prototype.forEach.call(el.mode.querySelectorAll('[data-mode]'), function (b) {
      var on = b.getAttribute('data-mode') === st.mode;
      b.classList.toggle('on', on);
      b.setAttribute('aria-selected', on ? 'true' : 'false');
    });
  }

  /* ---------------- 打开 / 关闭页面 ---------------- */
  function init(deps) {
    for (var k in deps) if (Object.prototype.hasOwnProperty.call(deps, k)) D[k] = deps[k];

    el.view = $('challengeView');
    el.banner = $('challengeBanner');
    el.wallet = $('chWalletLabel');
    el.games = $('chGames');
    el.levels = $('chLevels');
    el.cooldown = $('chCooldown');
    el.tip = $('chTip');
    el.tabs = $('chRankTabs');
    el.rankBody = $('chRankBody');
    el.mineBody = $('chMineBody');

    el.game = $('piGame');
    el.levelName = $('piLevelName');
    el.timer = $('piTimer');
    el.progFill = $('piProgFill');
    el.progress = $('piProgress');
    el.q = $('piQ');
    el.input = $('piInput');
    el.val = $('piVal');
    el.hint = $('piHint');
    el.keys = $('piKeys');
    el.modeTag = $('piModeTag');
    el.mode = $('chMode');
    el.quit = $('piQuit');
    el.ready = $('piReady');
    el.readyNum = $('piReadyNum');
    el.result = $('piResult');
    el.resIcon = $('piResIcon');
    el.resTitle = $('piResTitle');
    el.resStats = $('piResStats');
    el.resReward = $('piResReward');
    el.resNote = $('piResNote');
    el.resBtns = $('piResBtns');
    el.whoName = $('chWhoName');
    el.switchBtn = $('chSwitchBtn');
    el.swMask = $('chSwitch');
    el.swCard = $('chSwitchCard');
    el.swWho = $('chSwitchWho');
    el.swBoard = $('chSwitchBoard');
    el.swPool = $('chSwitchPool');
    el.swClose = $('chSwitchClose');
    el.swCancel = $('chSwitchCancel');
    el.swWall = $('chSwitchWall');

    st.mode = readMode();
    renderMode();

    if (el.mode) {
      el.mode.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-mode]') : null;
        if (!b) return;
        var m = b.getAttribute('data-mode') === 'speed' ? 'speed' : 'normal';
        if (m === st.mode) return;
        st.mode = m;                 // 下一局生效；本局开始时就已快照，不会被改掉
        saveMode(m);
        sound('tap');
        renderMode();
        D.toast(m === 'speed' ? '竞速模式：输完自动进入下一题' : '普通模式：输完点「确认」再判');
      });
    }

    if (el.tabs) {
      el.tabs.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-rl]') : null;
        if (!b) return;
        var key = b.getAttribute('data-rl');
        if (key === st.rankLevel) return;
        st.rankLevel = key;
        sound('tap');
        markTabs();
        loadRank();
      });
    }

    if (el.keys) {
      el.keys.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-k]') : null;
        if (!b) return;
        press(b.getAttribute('data-k'));
      });
    }

    if (el.levels) {
      el.levels.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-start]') : null;
        if (!b) return;
        if (b.disabled) return;
        startLevel(b.getAttribute('data-start'));
      });
    }

    if (el.games) {
      el.games.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-game]') : null;
        if (!b) return;
        var key = b.getAttribute('data-game');
        if (b.classList.contains('soon') || key === st.game) return;
        st.game = key;
        st.rankLevel = '';
        st.rankCache = {};
        sound('tap');
        load();
      });
    }

    if (el.quit) el.quit.addEventListener('click', onQuit);

    if (el.result) {
      el.result.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-rbtn]') : null;
        if (!b || b.disabled) return;
        var act = b.getAttribute('data-rbtn');
        if (act === 'close') { closeGame(); return; }
        if (act === 'next') { closeGame(true); openSwitch(); return; }
        if (act === 'retry') {
          if (!st.pending) return;
          if (st.play) st.play.submitted = false;
          submit(st.pending.done, st.pending.used, st.pending.p);
          return;
        }
        if (act === 'again') {
          var key = b.getAttribute('data-level');
          closeGame();
          if (key) startLevel(key);
        }
      });
    }

    if (el.switchBtn) el.switchBtn.addEventListener('click', function () { openSwitch(); });
    if (el.swClose) el.swClose.addEventListener('click', function () { sound('back'); closeSwitch(); });
    if (el.swCancel) el.swCancel.addEventListener('click', function () { sound('back'); closeSwitch(); });
    if (el.swMask) {
      el.swMask.addEventListener('click', function (e) { if (e.target === el.swMask) closeSwitch(); });
    }
    if (el.swCard) {
      el.swCard.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-sw]') : null;
        if (!b) return;
        onSeatPick(b.getAttribute('data-sw'));
      });
    }
    if (el.swWall) {
      el.swWall.addEventListener('click', function () {
        closeSwitch();
        closeGame(true);
        if (typeof D.goWall === 'function') D.goWall();
      });
    }

    document.addEventListener('keydown', function (e) {
      if (el.swMask && !el.swMask.hidden && e.key === 'Escape') { closeSwitch(); return; }
      if (!st.play || !st.play.running) return;
      if (e.key >= '0' && e.key <= '9') { press(e.key); e.preventDefault(); }
      else if (e.key === '.') { press('.'); e.preventDefault(); }
      else if (e.key === 'Backspace') { press('del'); e.preventDefault(); }
      if (e.key === 'Enter') { press('ok'); e.preventDefault(); }
    });

    // 手机浏览器地址栏收起等场景，重新算一下高度（纯 CSS 处理，无需 JS）
  }

  function open() {
    st.open = true;
    if (el.banner) el.banner.hidden = !!D.online();
    if (el.view) el.view.hidden = false;
    if (el.swMask) el.swMask.hidden = true;
    if (el.whoName) el.whoName.textContent = (who0().name || '—');
    setLoading();
    return load();
  }

  function close() {
    st.open = false;
    closeSwitch();
    closeGame(true);
    st.play = null;
    clearCdTimer();
  }

  function isOpen() { return st.open; }
  function isPlaying() { return !!(st.play && el.game && !el.game.hidden); }

  /* ---------------- 数据 ---------------- */
  function setLoading() {
    if (el.games) el.games.innerHTML = '<div class="ch-empty">正在加载…</div>';
    if (el.levels) el.levels.innerHTML = '<div class="ch-empty">正在加载…</div>';
    if (el.rankBody) el.rankBody.innerHTML = '<div class="ch-empty">正在加载…</div>';
    if (el.mineBody) el.mineBody.innerHTML = '<div class="ch-empty">正在加载…</div>';
  }

  function load() {
    var who = D.getWho() || {};
    var seq = ++st.loadSeq;
    st.rankSeq++;                       // 让还在飞的排名请求作废
    if (!D.online()) {
      renderOffline();
      return Promise.resolve();
    }
    return D.rpc('get_challenge_home', {
      p_class: who.cls, p_student: who.name, p_game: st.game
    }).then(function (d) {
      if (seq !== st.loadSeq) return;   // 已经换成别的同学了，这份数据丢弃
      if (!d || d.ok === false) throw new Error((d && d.reason) || 'fail');
      st.home = d;
      if (d.mine && d.mine.balance != null && typeof D.onBalance === 'function') {
        try { D.onBalance(Number(d.mine.balance) || 0, d.mine.xp); } catch (e0) {}
      }
      st.games = d.games || [];
      st.levels = d.levels || [];
      if (!st.rankLevel || !levelOf(st.rankLevel)) {
        st.rankLevel = st.levels.length ? st.levels[0].level_key : '';
      }
      st.cdTotal = Number(d.cooldown && d.cooldown.total_sec) || 300;
      setCooldown((d.cooldown && d.cooldown.remain_sec) || 0);
      renderAll();
      if (st.rankLevel) return loadRank();
    }).catch(function (e) {
      if (seq !== st.loadSeq) return;
      if (el.levels) el.levels.innerHTML = '<div class="ch-empty">挑战内容没加载出来，稍后再试</div>';
      if (el.games) el.games.innerHTML = '<div class="ch-empty">—</div>';
      D.toast('挑战内容加载失败，请检查网络');
    });
  }

  function renderOffline() {
    if (el.wallet) el.wallet.textContent = '我的星光值：—';
    if (el.games) el.games.innerHTML = '<div class="ch-empty">需要联网才能玩，先连上网络再来</div>';
    if (el.levels) el.levels.innerHTML = '<div class="ch-empty">—</div>';
    if (el.rankBody) el.rankBody.innerHTML = '<div class="ch-empty">—</div>';
    if (el.mineBody) el.mineBody.innerHTML = '<div class="ch-empty">—</div>';
  }

  function renderAll() {
    if (el.whoName) el.whoName.textContent = (who0().name || '—');
    if (el.wallet) el.wallet.textContent = '我的星光值：' + ((st.home.mine && st.home.mine.balance) || 0);
    renderGames();
    renderTabs();
    renderLevels();
    renderMine();
  }

  function renderGames() {
    if (!el.games) return;
    var list = st.games.length ? st.games : [{ key: 'pi', name: '圆周率速算', intro: '', icon: 'gamepad', levels: 3 }];
    var html = list.map(function (g) {
      var on = g.key === st.game;
      var icon = g.icon || 'gamepad';
      return '<button type="button" class="ch-game' + (on ? ' on' : '') + '" data-game="' + D.esc(g.key) + '">' +
        '<span class="ch-game-ico"><svg class="ico" aria-hidden="true" focusable="false"><use href="#i-' + D.esc(icon) + '"/></svg></span>' +
        '<span class="ch-game-txt"><b>' + D.esc(g.name) + '</b><em>' + D.esc(g.intro || '') + '</em></span>' +
        '<span class="ch-game-n">' + (Number(g.levels) || 0) + ' 个难度</span>' +
        '</button>';
    }).join('');
    // 后续游戏位：先占个位，让人知道这里会越来越丰富
    html += '<div class="ch-game soon"><span class="ch-game-ico"><svg class="ico" aria-hidden="true" focusable="false"><use href="#i-sparkle"/></svg></span>' +
      '<span class="ch-game-txt"><b>更多游戏</b><em>正在准备中</em></span></div>';
    el.games.innerHTML = html;
  }

  function renderTabs() {
    if (!el.tabs) return;
    var html = st.levels.map(function (l) {
      return '<button type="button" class="ch-tab' + (l.level_key === st.rankLevel ? ' on' : '') +
        '" data-rl="' + D.esc(l.level_key) + '">' + D.esc(l.name) + '</button>';
    }).join('');
    el.tabs.innerHTML = html || '<span class="ch-tab on">—</span>';
  }

  function markTabs() {
    if (!el.tabs) return;
    Array.prototype.forEach.call(el.tabs.querySelectorAll('[data-rl]'), function (b) {
      b.classList.toggle('on', b.getAttribute('data-rl') === st.rankLevel);
    });
  }

  var TIER_NAME = { master: '驾轻就熟', great: '优秀', good: '强者' };
  function tierName(k) { return TIER_NAME[k] || ''; }

  function renderLevels() {
    if (!el.levels) return;
    if (!st.levels.length) {
      el.levels.innerHTML = '<div class="ch-empty">老师还没有开放难度</div>';
      return;
    }
    var remain = remainSec();
    el.levels.innerHTML = st.levels.map(function (l) {
      var best = l.best_ms == null
        ? '还没挑战过'
        : '最好 ' + fmtMs(l.best_ms) + ' · 通过 ' + (Number(l.ok_count) || 0) + ' 次';
      var base = Number(l.reward) || 0;
      var top = Number(l.score_max) || (base + 5);
      var btn;
      if (!l.enabled) {
        btn = '<button type="button" class="ch-lv-btn" disabled>未开放</button>';
      } else if (remain > 0) {
        btn = '<button type="button" class="ch-lv-btn rest" disabled>休息 ' + fmtClock(remain) + '</button>';
      } else {
        btn = '<button type="button" class="ch-lv-btn" data-start="' + D.esc(l.level_key) + '">开始</button>';
      }
      return '<div class="ch-lv" data-c="' + D.esc(l.level_key) + '">' +
        '<div class="ch-lv-dot">' + D.esc(l.name) + '</div>' +
        '<div class="ch-lv-main">' +
          '<div class="ch-lv-name">' + D.esc(l.name) + '<span class="ch-lv-num">' + (Number(l.max_n) || 0) + ' 题</span></div>' +
          '<div class="ch-lv-meta">π ~ ' + (Number(l.max_n) || 0) + 'π · 限时 ' + Math.round((Number(l.seconds) || 0) / 60) + ' 分钟</div>' +
          '<div class="ch-lv-best">' + (Number(l.ok_count) ? D.esc(best) : '还没挑战过') + '</div>' +
        '</div>' +
        '<div class="ch-lv-right">' +
          '<span class="ch-lv-reward' + (l.claimed ? ' claimed' : '') + '">' +
            (l.claimed ? '已领过' : '+' + base + '~' + top + ' 星光') + '</span>' +
          btn +
        '</div>' +
      '</div>';
    }).join('');
  }

  function renderMine() {
    if (!el.mineBody) return;
    var rows = (st.home && st.home.recent) || [];
    if (!rows.length) {
      el.mineBody.innerHTML = '<div class="ch-empty">还没有挑战记录，选一个难度开始吧</div>';
      return;
    }
    el.mineBody.innerHTML = rows.map(function (r) {
      var okCls = r.done ? ' ok' : ' no';
      var res = r.done ? fmtMs(r.used_ms) : (r.correct || 0) + '/' + (r.total || 0) + ' 题';
      var t = tierName(r.tier);
      if (t) res += ' · ' + t;
      return '<div class="ch-mine-row">' +
        '<span class="ch-mine-lv">' + D.esc(r.level_name || '') + '</span>' +
        '<span class="ch-mine-res' + okCls + '">' + res + '</span>' +
        (Number(r.reward) ? '<span class="ch-mine-reward">+' + r.reward + '</span>' : '') +
        '<span class="ch-mine-time">' + fmtWhen(r.created_at) + '</span>' +
      '</div>';
    }).join('');
  }

  function loadRank() {
    var who = D.getWho() || {};
    if (!st.rankLevel) return Promise.resolve();
    var key = st.game + ':' + st.rankLevel;
    var seq = st.rankSeq;
    return D.rpc('get_challenge_rank', {
      p_class: who.cls, p_game: st.game, p_level: st.rankLevel,
      p_student: who.name, p_limit: 10
    }).then(function (d) {
      if (seq !== st.rankSeq) return;        // 换人后旧排名作废
      if (!d || d.ok === false) throw new Error('rank');
      st.rankCache[key] = d;
      if (key === st.game + ':' + st.rankLevel) renderRank(d);
    }).catch(function () {
      if (seq !== st.rankSeq) return;
      if (el.rankBody) el.rankBody.innerHTML = '<div class="ch-empty">排名没加载出来</div>';
    });
  }

  function renderRank(d) {
    if (!el.rankBody) return;
    var rows = (d && d.rows) || [];
    var me = who0();
    if (!rows.length) {
      el.rankBody.innerHTML = '<div class="ch-empty">这个难度还没有人完成，来当第一名吧</div>';
      return;
    }
    el.rankBody.innerHTML = rows.map(function (r) {
      var top = r.rank <= 3 ? ' top' + r.rank : '';
      var mine = r.name === me.name ? ' me' : '';
      return '<div class="ch-rank-row' + mine + '">' +
        '<span class="ch-rank-no' + top + '">' + r.rank + '</span>' +
        '<span class="ch-rank-name">' + D.esc(r.name) + '</span>' +
        '<span class="ch-rank-time">' + fmtMs(r.used_ms) + '</span>' +
        (Number(r.wrong) ? '<span class="ch-rank-wrong">错 ' + r.wrong + '</span>' : '') +
      '</div>';
    }).join('') + (d.me && d.me.rank > rows.length
      ? '<div class="ch-rank-row me"><span class="ch-rank-no">' + d.me.rank + '</span>' +
        '<span class="ch-rank-name">我</span><span class="ch-rank-time">' + fmtMs(d.me.used_ms) + '</span></div>'
      : '');
  }

  function who0() { return D.getWho() || {}; }

  /* ---------------- 冷却 ---------------- */
  function setCooldown(remain) {
    var sec = Math.max(0, Number(remain) || 0);
    st.cdUntil = sec > 0 ? Date.now() + sec * 1000 : 0;
    clearCdTimer();
    tickCooldown();
    if (st.cdUntil) st.cdTimer = setInterval(tickCooldown, 1000);
  }

  function clearCdTimer() {
    if (st.cdTimer) { clearInterval(st.cdTimer); st.cdTimer = 0; }
  }

  function tickCooldown() {
    var remain = remainSec();
    if (el.cooldown) {
      if (remain > 0) {
        el.cooldown.hidden = false;
        el.cooldown.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-clock"/></svg> 休息中 ' +
          fmtClock(remain) + '，之后可以再挑战';
      } else {
        el.cooldown.hidden = true;
      }
    }
    if (el.tip) {
      el.tip.textContent = '每档星光值只算一次 · 每次挑战后要休息 ' + fmtDur(st.cdTotal) + '，让后面的同学也有机会';
    }
    // 只重绘按钮区，不动整块（避免动画抖动）
    if (el.levels) {
      Array.prototype.forEach.call(el.levels.querySelectorAll('.ch-lv'), function (card) {
        var key = card.getAttribute('data-c');
        var lv = levelOf(key);
        if (!lv || !lv.enabled) return;
        var old = card.querySelector('.ch-lv-btn');
        if (!old) return;
        if (remain > 0) {
          if (!old.classList.contains('rest')) {
            var nb = document.createElement('button');
            nb.type = 'button';
            nb.className = 'ch-lv-btn rest';
            nb.disabled = true;
            nb.textContent = '休息 ' + fmtClock(remain);
            old.parentNode.replaceChild(nb, old);
          } else {
            old.textContent = '休息 ' + fmtClock(remain);
          }
        } else if (old.classList.contains('rest')) {
          var gb = document.createElement('button');
          gb.type = 'button';
          gb.className = 'ch-lv-btn';
          gb.setAttribute('data-start', key);
          gb.textContent = '开始';
          old.parentNode.replaceChild(gb, old);
        }
      });
    }
    // 结果面板里的「再挑战一次」跟着解锁
    var again = el.resBtns && el.resBtns.querySelector('[data-rbtn="again"]');
    if (again) {
      if (remain > 0) {
        again.disabled = true;
        again.textContent = '休息 ' + fmtClock(remain);
      } else if (again.disabled) {
        again.disabled = false;
        again.textContent = '再挑战一次';
      }
    }
    if (remain > 0) {
      var note = el.resNote;
      if (note && note.getAttribute('data-cd') === '1') {
        note.textContent = '休息 ' + fmtClock(remain) + ' 后可以再挑战一次';
      }
    }
    if (!remain && st.cdTimer) clearCdTimer();
  }

  /* ---------------- 一局游戏 ---------------- */
  function startLevel(key) {
    var lv = levelOf(key);
    if (!lv || !lv.enabled) return;
    if (!D.online()) { D.toast('需要联网才能挑战'); return; }
    if (remainSec() > 0) {
      sound('oops');
      D.toast('还在休息，' + fmtClock(remainSec()) + ' 后可以再挑战');
      return;
    }
    if (st.play) return;

    sound('tap');
    var nums = [];
    for (var i = 1; i <= (Number(lv.max_n) || 10); i++) nums.push(i);

    st.play = {
      level: lv,
      mode: st.mode,        // 本局模式快照：中途切换不影响正在跑的这一局
      order: shuffle(nums),
      idx: 0,
      typed: '',
      correct: 0,
      wrong: 0,
      startAt: 0,
      deadline: 0,
      running: false,
      submitting: false,
      submitted: false,
      missed: false,        // 当前题是否已经记过一次错
      badTimer: 0,
      hintTimer: 0,
      judgeTimer: 0,        // 竞速模式：输入停顿后的兜底判题
      timer: 0,
      levelKey: lv.level_key
    };

    if (el.result) el.result.hidden = true;
    if (el.game) el.game.hidden = false;
    document.body.classList.add('pi-lock');
    if (el.levelName) el.levelName.textContent = lv.name;
    // 竞速模式：收起「确认」键、亮出竞速角标
    if (el.keys) el.keys.classList.toggle('speed', st.play.mode === 'speed');
    if (el.modeTag) el.modeTag.hidden = st.play.mode !== 'speed';
    if (el.timer) { el.timer.textContent = fmtClock(lv.seconds); el.timer.classList.remove('urgent'); }
    renderQuestion();
    countdown(3);
  }

  function countdown(n) {
    if (!st.play) return;
    if (el.ready) el.ready.hidden = false;
    if (el.readyNum) el.readyNum.textContent = n;
    sound('tap');
    st.readyTimer = setTimeout(function () {
      if (!st.play) return;
      if (n > 1) { countdown(n - 1); return; }
      if (el.ready) el.ready.hidden = true;
      begin();
    }, 780);
  }

  function begin() {
    var p = st.play;
    if (!p) return;
    p.running = true;
    p.startAt = Date.now();
    p.deadline = p.startAt + (Number(p.level.seconds) || 120) * 1000;
    p.timer = setInterval(tick, 100);
    tick();
  }

  function tick() {
    var p = st.play;
    if (!p || !p.running) return;
    var left = p.deadline - Date.now();
    if (left <= 0) {
      if (el.timer) el.timer.textContent = '0:00';
      finish(false, (Number(p.level.seconds) || 0) * 1000);
      return;
    }
    if (el.timer) {
      el.timer.textContent = fmtClock(Math.ceil(left / 1000));
      el.timer.classList.toggle('urgent', left <= 15000);
    }
  }

  function renderQuestion() {
    var p = st.play;
    if (!p) return;
    var n = p.order[p.idx];
    if (!n) return;
    clearJudge(p);
    if (el.q) el.q.textContent = (n === 1 ? 'π' : n + 'π') + ' = ?';
    if (el.progress) el.progress.textContent = '第 ' + (p.idx + 1) + ' / ' + p.order.length + ' 题';
    if (el.progFill) el.progFill.style.width = (p.idx / p.order.length * 100).toFixed(1) + '%';
    p.typed = '';
    p.missed = false;
    if (el.input) el.input.classList.remove('bad', 'good');
    if (el.hint) { el.hint.classList.remove('on'); el.hint.textContent = hintDefault(p.mode); }
    renderInput();
  }

  function renderInput() {
    var p = st.play;
    if (!p || !el.val) return;
    el.val.textContent = p.typed;
    if (el.input) el.input.classList.toggle('empty', !p.typed);
  }

  function press(k) {
    var p = st.play;
    if (!p || !p.running || p.submitted) return;
    if (k === 'ok') { judgeConfirm(); return; }
    sound('tap');

    if (k === 'del') {
      clearJudge(p);
      p.typed = p.typed.slice(0, -1);
      renderInput();
      // 删回到「还能补全」的状态时重新挂兜底计时，免得停在半路没有任何反馈
      if (p.mode === 'speed') speedCheck();
      return;
    }
    if (k === '.') {
      if (p.typed.indexOf('.') >= 0) return;
      p.typed = (p.typed || '0') + '.';
    } else if (k >= '0' && k <= '9') {
      if (p.typed.replace('.', '').length >= 6) return;
      if (p.typed === '0') p.typed = k;
      else p.typed += k;
    } else {
      return;
    }
    renderInput();
    if (p.mode === 'speed') speedCheck();   // 竞速：同一帧内判完，不等确认
  }

  /* ---------------- 竞速：输入即判，零等待 ----------------
   * 判题口径与普通模式完全一致（|输入 − n×3.14| < 0.005），只是判得更早：
   *   1) 已经等于正确答案        → 立刻算对、翻下一题
   *   2) 已经不可能再补成正确答案 → 立刻算错（输入保留，删了可以重答）
   *   3) 还能继续补（9.4 → 9.42）→ 等下一个数字
   * 只有「停在半路不动」才用 1.2 秒兜底判一次，正常连打完全不受影响。
   */
  function clearJudge(p) {
    if (!p) return;
    if (p.judgeTimer) { clearTimeout(p.judgeTimer); p.judgeTimer = 0; }
  }

  function armJudge(p) {
    clearJudge(p);
    if (!p || p.mode !== 'speed' || !p.running) return;
    p.judgeTimer = setTimeout(function () {
      p.judgeTimer = 0;
      if (st.play !== p || !p.running || p.submitted || !p.typed) return;
      judgeConfirm();
    }, 1200);
  }

  // 继续输入还有没有可能变成正确答案（答案最多两位小数）
  function canExtend(typed, expect) {
    var forms = [expect.toFixed(2), String(expect)];
    for (var i = 0; i < forms.length; i++) {
      if (forms[i].indexOf(typed) === 0) return true;
    }
    return false;
  }

  function speedCheck() {
    var p = st.play;
    if (!p || p.mode !== 'speed' || !p.running || p.submitted) return;
    var n = p.order[p.idx];
    if (!n || !p.typed) return;
    var expect = Math.round(n * PI * 100) / 100;
    var v = parseFloat(p.typed);
    if (!isNaN(v) && Math.abs(v - expect) < 0.005) { clearJudge(p); hit(); return; }
    if (canExtend(p.typed, expect)) { armJudge(p); return; }
    // 只按了一两个数字就判错太凶（多半是手滑），让它走兜底计时
    if (p.typed.length < 3) { armJudge(p); return; }
    clearJudge(p);
    miss();
  }

  /* 点「确认」才判题：对就翻下一题，错只提示、不清空输入 */
  function judgeConfirm() {
    var p = st.play;
    if (!p || !p.running || p.submitted) return;
    clearJudge(p);
    if (!p.typed) {
      sound('oops');
      flashHint(p.mode === 'speed' ? '先按数字输入答案' : '先按数字输入答案，再点「确认」');
      return;
    }
    var n = p.order[p.idx];
    if (!n) return;
    var expect = Math.round(n * PI * 100) / 100;
    var v = parseFloat(p.typed);
    if (isNaN(v)) return;
    if (Math.abs(v - expect) < 0.005) { hit(); return; }
    miss();
  }

  function flashHint(text) {
    var p = st.play;
    if (!el.hint) return;
    el.hint.textContent = text;
    el.hint.classList.add('on');
    if (p) clearTimeout(p.hintTimer);
    var keep = hintDefault(p ? p.mode : st.mode);
    var t = setTimeout(function () {
      if (!el.hint) return;
      el.hint.classList.remove('on');
      el.hint.textContent = keep;
    }, 1800);
    if (p) p.hintTimer = t;
  }

  function hit() {
    var p = st.play;
    clearJudge(p);
    p.correct++;
    p.idx++;
    sound('star', Math.min(5, 1 + (p.correct % 5)));
    if (el.input) {
      el.input.classList.add('good');
      setTimeout(function () { if (el.input) el.input.classList.remove('good'); }, 160);
    }
    if (p.idx >= p.order.length) {
      if (el.progFill) el.progFill.style.width = '100%';
      finish(true, Date.now() - p.startAt);
      return;
    }
    renderQuestion();
  }

  function miss() {
    var p = st.play;
    if (!p) return;
    // 同一题反复按错只记一次，避免错误数被点爆
    if (!p.missed) { p.wrong++; p.missed = true; }
    sound('oops');
    if (el.input) {
      el.input.classList.remove('bad');
      void el.input.offsetWidth;          // 强制回流，连续按错也能重新抖一次
      el.input.classList.add('bad');
      clearTimeout(p.badTimer);
      p.badTimer = setTimeout(function () {
        if (el.input && st.play === p) el.input.classList.remove('bad');
      }, 1000);
    }
    flashHint('答错了，再算算（π 取 3.14）');
  }

  function finish(done, usedMs) {
    var p = st.play;
    if (!p || p.submitted || p.submitting) return;
    p.running = false;
    p.submitting = true;
    clearJudge(p);
    clearInterval(p.timer);
    p.timer = 0;
    clearTimeout(st.readyTimer);
    if (el.ready) el.ready.hidden = true;
    // 收掉上一题的红色错误提示，别让它在结算面板下面留着
    if (el.hint) { el.hint.classList.remove('on'); el.hint.textContent = hintDefault(p.mode); }

    var used = Math.max(0, Math.round(usedMs));
    if (done) sound('success'); else sound('oops');
    submit(done, used, p);
  }

  function submit(done, used, p) {
    var who = D.getWho() || {};
    st.pending = { done: done, used: used, p: p };
    if (el.result) el.result.hidden = false;
    if (el.resIcon) el.resIcon.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-clock"/></svg>';
    if (el.resTitle) el.resTitle.textContent = '正在记录…';
    if (el.resStats) el.resStats.textContent = '';
    if (el.resReward) el.resReward.hidden = true;
    if (el.resNote) { el.resNote.textContent = ''; el.resNote.removeAttribute('data-cd'); }
    if (el.resBtns) el.resBtns.innerHTML = '';

    D.rpc('submit_challenge', {
      p_class: who.cls,
      p_student: who.name,
      p_game: st.game,
      p_level: p.levelKey,
      p_done: !!done,
      p_used_ms: used,
      p_correct: p.correct,
      p_wrong: p.wrong,
      p_total: p.order.length
    }).then(function (d) {
      p.submitted = true;
      p.submitting = false;
      if (!d || d.ok === false) {
        if (d && d.reason === 'cooldown') {
          setCooldown(d.remain_sec || 0);
          showResultCooldown(d, p, used, done);
          st.pending = null;
          return;
        }
        showError(d && d.reason);
        return;
      }
      st.dirty = true;
      setCooldown(d.remain_sec || 0);
      if (Number(d.reward) !== 0 && typeof D.onReward === 'function') {
        try { D.onReward(d); } catch (e) {}
      }
      showResult(d, p, used);
      st.pending = null;          // 已经记上了，换人时不必再提醒
    }).catch(function () {
      p.submitting = false;
      showError('network');
    });
  }

  function showResult(d, p, used) {
    var ok = !!d.done;
    if (el.resIcon) el.resIcon.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-' +
      (ok ? 'trophy' : 'heart') + '"/></svg>';
    if (el.resTitle) el.resTitle.textContent = ok ? '挑战完成！' : '加油！';
    if (el.resStats) {
      var parts = [];
      parts.push('答对 ' + (d.correct || 0) + ' / ' + (d.total || 0) + ' 题');
      parts.push('用时 ' + fmtMs(d.used_ms != null ? d.used_ms : used));
      if (Number(d.wrong)) parts.push('答错 ' + d.wrong + ' 次');
      el.resStats.textContent = parts.join(' · ');
    }
    if (el.resReward) {
      if (ok && Number(d.reward) > 0) {
        var tn = d.tier_name || tierName(d.tier);
        el.resReward.hidden = false;
        el.resReward.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-star"/></svg> 获得 ' +
          d.reward + ' 星光值' +
          (tn ? '<em>' + D.esc(tn) + ' +' + (Number(d.bonus) || 0) + '</em>' : '') +
          (d.rank ? '<em>全班第 ' + d.rank + ' 名</em>' : '');
      } else {
        el.resReward.hidden = true;
      }
    }
    if (el.resNote) {
      if (ok && Number(d.reward) === 0 && d.reward_claimed) {
        el.resNote.removeAttribute('data-cd');
        el.resNote.textContent = '这一档已经按你的最好成绩发过星光值了，这次只记成绩和排名';
      } else if (ok && Number(d.reward) < 0) {
        el.resNote.removeAttribute('data-cd');
        el.resNote.textContent = '这一档的星光值已按最好成绩重新核对，多发的 ' + Math.abs(d.reward) + ' 点已收回';
      } else if (ok && Number(d.reward) === 0 && remainSec() <= 0) {
        el.resNote.removeAttribute('data-cd');
        el.resNote.textContent = '成绩已记入排名，跑得更快就能拿到更多星光值';
      } else if (remainSec() > 0) {
        el.resNote.setAttribute('data-cd', '1');
        el.resNote.textContent = ok
          ? '最好成绩 ' + fmtMs(d.best_ms || d.used_ms) + ' · 休息 ' + fmtClock(remainSec()) + ' 后可以再挑战'
          : '这次没算完不打紧，休息一下再来，先把 π 的倍数念两遍';
      } else {
        el.resNote.removeAttribute('data-cd');
        el.resNote.textContent = ok
          ? '最好成绩 ' + fmtMs(d.best_ms || d.used_ms)
          : '这次没算完不打紧，先把 π 的倍数念两遍，下次一定行';
      }
    }
    var levelKey = d.level_key || p.levelKey;
    if (el.resBtns) {
      el.resBtns.innerHTML =
        '<button type="button" class="btn btn-primary" data-rbtn="next">换下一位同学</button>' +
        '<button type="button" class="btn btn-warn" data-rbtn="close">返回挑战页</button>' +
        '<button type="button" class="btn btn-ghost" data-rbtn="again" data-level="' + D.esc(levelKey) + '"' +
        (remainSec() > 0 ? ' disabled' : '') + '>' + (remainSec() > 0 ? '休息 ' + fmtClock(remainSec()) : '再挑战一次') + '</button>';
    }
    tickCooldown();
  }

  function showResultCooldown(d, p, used, done) {
    if (el.resIcon) el.resIcon.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-clock"/></svg>';
    if (el.resTitle) el.resTitle.textContent = '先休息一下';
    if (el.resStats) el.resStats.textContent = '刚才已经挑战过了，' + fmtClock(d.remain_sec || 0) + ' 后可以再来';
    if (el.resReward) el.resReward.hidden = true;
    if (el.resNote) { el.resNote.textContent = '让后面的同学也玩一局吧'; el.resNote.removeAttribute('data-cd'); }
    if (el.resBtns) el.resBtns.innerHTML =
      '<button type="button" class="btn btn-primary" data-rbtn="next">换下一位同学</button>' +
      '<button type="button" class="btn btn-warn" data-rbtn="close">返回挑战页</button>';
  }

  function showError(reason) {
    var msg = '成绩没记上，请叫老师看看';
    if (reason === 'no_student') msg = '名单里没有找到你，请先点名字';
    if (reason === 'level_disabled') msg = '这个难度已经关闭了';
    if (el.resIcon) el.resIcon.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-x-circle"/></svg>';
    if (el.resTitle) el.resTitle.textContent = '出了点小问题';
    if (el.resStats) el.resStats.textContent = msg;
    if (el.resReward) el.resReward.hidden = true;
    if (el.resNote) { el.resNote.textContent = '刚才这一次的成绩还在，网络好了可以再试一次'; el.resNote.removeAttribute('data-cd'); }
    if (el.resBtns) el.resBtns.innerHTML =
      '<button type="button" class="btn btn-warn" data-rbtn="retry">再试一次</button>' +
      '<button type="button" class="btn btn-ghost" data-rbtn="next">换下一位同学</button>' +
      '<button type="button" class="btn btn-ghost" data-rbtn="close">返回挑战页</button>';
  }

  /* ---------------- 换人：座位图 ---------------- */
  function openSwitch() {
    if (!el.swMask) return;
    renderSwitchBoard();
    el.swMask.hidden = false;
    document.body.classList.add('pi-lock');
    sound('tap');
  }

  function closeSwitch() {
    if (el.swMask) el.swMask.hidden = true;
    if (!isPlaying()) document.body.classList.remove('pi-lock');
  }

  function renderSwitchBoard() {
    if (!el.swBoard) return;
    var d = (typeof D.getSeats === 'function' && D.getSeats()) || {};
    var names = (d.roster || []).filter(Boolean);
    var me = String(d.me || who0().name || '').trim();
    if (el.swWho) el.swWho.textContent = me || '—';
    if (!names.length) {
      el.swBoard.innerHTML = '<div class="ch-empty" style="grid-column:1/-1">还没读到同学名单，先回班级墙刷新一下</div>';
      if (el.swPool) { el.swPool.hidden = true; el.swPool.innerHTML = ''; }
      return;
    }
    var seatMap = d.seatMap || {};
    var slot2name = Object.create(null);
    Object.keys(seatMap).forEach(function (n) {
      var s = Number(seatMap[n]);
      if (isFinite(s) && s >= 0) slot2name[s] = n;
    });
    var hasSeat = Object.keys(slot2name).length > 0;
    var maxSlot = 0;
    Object.keys(slot2name).forEach(function (k) { maxSlot = Math.max(maxSlot, Number(k)); });
    var cols = 6;
    var rows = hasSeat
      ? Math.max(4, Math.floor(maxSlot / cols) + 1)
      : Math.max(4, Math.ceil(names.length / cols));
    var placed = Object.create(null);
    var html = '';
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < cols; c++) {
        var nm = hasSeat ? slot2name[r * cols + c] : names[r * cols + c];
        if (!nm) { html += '<div class="ch-sw-seat empty">·</div>'; continue; }
        placed[nm] = 1;
        var mine = nm === me;
        html += '<button type="button" class="ch-sw-seat' + (mine ? ' me' : '') + '" data-sw="' + D.esc(nm) + '">' +
          (mine ? '<em>我</em>' : '') + D.esc(nm) + '</button>';
      }
    }
    el.swBoard.innerHTML = html;

    var rest = names.filter(function (n) { return !placed[n]; });
    if (el.swPool) {
      if (rest.length) {
        el.swPool.hidden = false;
        el.swPool.innerHTML = '<div class="ch-sw-pool-tip">未排座位（' + rest.length + ' 人）</div>' +
          rest.map(function (n) {
            return '<button type="button" class="ch-sw-chip' + (n === me ? ' me' : '') +
              '" data-sw="' + D.esc(n) + '">' + D.esc(n) + '</button>';
          }).join('');
      } else {
        el.swPool.hidden = true;
        el.swPool.innerHTML = '';
      }
    }
  }

  function onSeatPick(name) {
    var nm = String(name || '').trim();
    var me = String(who0().name || '').trim();
    if (!nm) return;
    if (nm === me) {
      closeSwitch();
      sound('tap');
      D.toast('现在就是 ' + nm + '，直接开始挑战吧');
      return;
    }
    // 上一位同学的成绩还没记上就换人 → 先确认，别把成绩弄丢
    if (st.pending && !window.confirm('上一位同学这次的成绩还没记上，换人就会丢掉这次成绩。确定换人吗？')) return;
    sound('tap');
    doSwitch(nm);
  }

  function doSwitch(name) {
    closeSwitch();
    // 把上一位同学的一局状态整体清空，避免数据串到下一个同学
    clearTimeout(st.readyTimer);
    st.readyTimer = 0;
    if (st.play && st.play.timer) clearInterval(st.play.timer);
    if (st.play) clearJudge(st.play);
    st.play = null;
    st.pending = null;
    st.dirty = false;
    st.rankCache = {};
    st.rankLevel = '';
    if (el.result) el.result.hidden = true;
    if (el.game) el.game.hidden = true;
    if (el.ready) el.ready.hidden = true;
    document.body.classList.remove('pi-lock');
    if (el.whoName) el.whoName.textContent = name;
    setLoading();

    var go = function () {
      D.toast('已换成 ' + name);
      if (st.open) load();
    };
    try {
      if (typeof D.switchTo === 'function') Promise.resolve(D.switchTo(name)).then(go, go);
      else go();
    } catch (e) { go(); }
  }

  function onQuit() {
    var p = st.play;
    if (!p) return;
    if (el.result && !el.result.hidden) { closeGame(); return; }
    if (p.submitted) { closeGame(); return; }
    var used = p.running ? (Date.now() - p.startAt) : 0;
    if (!window.confirm('现在退出？本次挑战会记为未完成，并进入 ' + fmtDur(st.cdTotal) + '休息。')) return;
    finish(false, used);
  }

  function closeGame(silent) {
    clearTimeout(st.readyTimer);
    st.readyTimer = 0;
    var p = st.play;
    if (p && p.timer) { clearInterval(p.timer); p.timer = 0; }
    if (p) { clearJudge(p); p.running = false; }
    if (el.result) el.result.hidden = true;
    if (el.game) el.game.hidden = true;
    if (el.ready) el.ready.hidden = true;
    document.body.classList.remove('pi-lock');
    st.play = null;
    if (!silent && st.dirty) {
      st.dirty = false;
      load();
    }
  }

  /* 浏览器返回键：优先收掉游戏层；返回 true 表示已处理 */
  function handleBack() {
    if (isPlaying()) {
      var p = st.play;
      if (p && !p.submitted) {
        var used = p.running ? (Date.now() - p.startAt) : 0;
        finish(false, used);
      } else {
        closeGame();
      }
      return true;
    }
    return false;
  }

  window.StarChallenge = {
    init: init,
    open: open,
    close: close,
    isOpen: isOpen,
    isPlaying: isPlaying,
    handleBack: handleBack,
    openSwitch: openSwitch,
    closeSwitch: closeSwitch,
    refresh: function () { if (st.open) load(); }
  };
})();
