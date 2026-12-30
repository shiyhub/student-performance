/* ============================================================================
 * 星宠元旦词会 · js/newyear.js（v216 · 2026-12-31 限时一天）
 * ----------------------------------------------------------------------------
 * 宠物乐园顶栏「公告」旁边的「元旦词会」入口 → 全屏活动层：
 *   · 词库：直接复用 js/challenge.js 暴露的 window.EN_WORDS（u1~u9 全库）
 *   · 10 道题：全库随机抽 10 个不重复的词，5 题英译中 + 5 题中译英，顺序打乱；
 *     每题 4 个选项（1 正确 + 3 干扰，干扰项优先同单元，不够再从全库补），选项打乱
 *   · 两只宠物：左侧主问宠物（出题 / 鼓励 / 讲解），右侧宠物抛选项、加油、欢呼
 *   · 每题 15 秒；选完立即判对错并高亮正确答案；超时算错、显示正确答案后进入下一题
 *   · 结算由服务端说了算（database/216-newyear-word-party.sql）：
 *       答对 >=3 题 +9 星光；>=6 题 +18 星光；全对 10 题「三选二」（30 星光 / 66 粮食 / 金桂年糕）
 *       每档只发一次；全对当场选满 2 项确认后到账；每局结束（含中途退出）3 分钟冷却
 *   · 本文件只负责界面与出题；不直接碰 supabase，rpc 由 js/pet.js 传入
 *
 * 依赖（newyear.js 加载时）：
 *   window.I（图标）、window.EN_WORDS（challenge.js 暴露）、CSS 在 css/pet.css 的 v296 块
 * 对外：window.NewYearParty = { open, close, isOpen, handleBack }
 * ========================================================================== */
(function () {
  'use strict';

  var Q_TIME = 15;              // 每题秒数
  var TOTAL = 10;               // 每题数
  var THEMES = ['lantern', 'storybook', 'glass', 'paper'];
  var DEFAULT_THEME = 'lantern';
  var KEY_STORE = 'sp_ny_theme';

  var CHEER = {
    listen: ['认真听题哦～', '选一个吧！', '加油加油！', '这题不难～', '我看好你！'],
    right: ['太棒啦！', '答对咯～', '好厉害！', '就是这样！', '真聪明！'],
    wrong: ['没关系～', '记住它就好啦', '下一题加油！', '差一点点哦'],
    timeout: ['下次快一点点～', '时间到啦！', '别灰心～']
  };
  var TIP = {
    quiz: ['选完马上知道对不对哦', '不会就大声读一读英文吧', '看清楚再点，别点太快～'],
    last: ['最后一题啦，稳住～']
  };
  var PICKS = [
    { key: 'star30', title: '30 星光值', sub: '直接进可用星光值，星光账单可查', ic: 'star-fill' },
    { key: 'food66', title: '66 粮食', sub: '宠物口粮 +66，喂宠物用', ic: 'paw' },
    { key: 'niangao', title: '金桂年糕', sub: '元旦限定宠物，乐园空位自动入住', ic: 'gift' }
  ];

  var ctx = null;
  var NY = null;      // 当前一局 / 当前界面状态
  var root = null;
  var el = {};

  function byId(id) { return root ? root.querySelector('#' + id) : null; }
  function esc(s) { return ctx && ctx.esc ? ctx.esc(s) : String(s == null ? '' : s); }
  function icon(name, cls) {
    try { return window.I && window.I[name] ? window.I[name](cls) : ''; } catch (e) { return ''; }
  }
  function sfx(name) {
    try { if (ctx && ctx.sfx && typeof ctx.sfx[name] === 'function') ctx.sfx[name](); } catch (e) {}
  }
  function shuffle(a) {
    for (var i = a.length - 1; i > 0; i--) {
      var j = Math.floor(Math.random() * (i + 1));
      var t = a[i]; a[i] = a[j]; a[j] = t;
    }
    return a;
  }
  function pick(arr) { return arr[Math.floor(Math.random() * arr.length)]; }
  function two(n) { return (n < 10 ? '0' : '') + n; }
  function mmss(sec) {
    var s = Math.max(0, Math.ceil(Number(sec) || 0));
    return two(Math.floor(s / 60)) + ':' + two(s % 60);
  }
  function pickTheme() {
    var t = '';
    try { t = localStorage.getItem(KEY_STORE) || ''; } catch (e) {}
    if (!t) {
      try {
        var m = /[?&]ny_theme=([a-z]+)/.exec(location.search || '');
        if (m) t = m[1];
      } catch (e2) {}
    }
    return THEMES.indexOf(t) >= 0 ? t : DEFAULT_THEME;
  }

  /* ---------- 词库 → 10 道题 ---------- */
  function allWords() {
    var src = window.EN_WORDS || {};
    var out = [];
    Object.keys(src).forEach(function (u) {
      var list = src[u] || [];
      for (var i = 0; i < list.length; i++) {
        var w = list[i];
        if (!w || w.length < 2) continue;
        var en = String(w[0] || '').trim(), zh = String(w[1] || '').trim();
        if (en && zh) out.push({ unit: u, en: en, zh: zh });
      }
    });
    return out;
  }

  function buildQuestions() {
    var words = allWords();
    if (words.length < 10) return [];
    var byUnit = {};
    words.forEach(function (w) { (byUnit[w.unit] = byUnit[w.unit] || []).push(w); });
    var picked = shuffle(words.slice()).slice(0, TOTAL);
    // 5 英译中 + 5 中译英，顺序打乱
    var dirs = shuffle([
      'en2zh', 'en2zh', 'en2zh', 'en2zh', 'en2zh',
      'zh2en', 'zh2en', 'zh2en', 'zh2en', 'zh2en'
    ]);
    return picked.map(function (w, i) {
      var dir = dirs[i];
      var field = dir === 'en2zh' ? 'zh' : 'en';        // 选项文字所在字段
      var norm = function (x) {
        x = String(x || '').trim();
        return dir === 'en2zh' ? x : x.toLowerCase();
      };
      var seen = {};
      seen[norm(w[field])] = 1;
      var distract = [];
      var take = function (x) {
        if (distract.length >= 3 || !x || x === w) return;
        var k = norm(x[field]);
        if (!k || seen[k]) return;
        seen[k] = 1;
        distract.push(x);
      };
      // 干扰项优先同单元其他词，不够再从全库补
      shuffle((byUnit[w.unit] || []).filter(function (x) { return x !== w; })).forEach(take);
      if (distract.length < 3) {
        shuffle(words.filter(function (x) { return x.unit !== w.unit; })).forEach(take);
      }
      if (distract.length < 3) return null;             // 极端情况词库太小：该题放弃
      var opts = shuffle([w].concat(distract).map(function (x) {
        return {
          text: String(x[field]).trim(),
          lang: dir === 'en2zh' ? 'zh' : 'en',
          correct: x === w
        };
      }));
      var ans = -1;
      for (var k = 0; k < opts.length; k++) if (opts[k].correct) ans = k;
      return {
        dir: dir,
        prompt: dir === 'en2zh' ? w.en : w.zh,
        promptLang: dir === 'en2zh' ? 'en' : 'zh',
        en: w.en,
        opts: opts,
        answer: ans
      };
    }).filter(Boolean);
  }

  /* ---------- 朗读（点小喇叭才读） ---------- */
  function speakEn(text) {
    try {
      if (!('speechSynthesis' in window) || !window.SpeechSynthesisUtterance) return;
      window.speechSynthesis.cancel();
      var u = new window.SpeechSynthesisUtterance(String(text || ''));
      u.lang = 'en-US';
      u.rate = 0.92;
      u.pitch = 1.05;
      window.speechSynthesis.speak(u);
    } catch (e) {}
  }

  /* ---------- 外框 ---------- */
  function buildRoot() {
    root = document.createElement('div');
    root.className = 'ny-root';
    root.id = 'nyRoot';
    root.setAttribute('data-ny-theme', NY.theme);
    root.setAttribute('role', 'dialog');
    root.setAttribute('aria-modal', 'true');
    root.setAttribute('aria-labelledby', 'nyTitle');
    root.innerHTML =
      '<div class="ny-bg" aria-hidden="true"></div>' +
      '<div class="ny-veil" aria-hidden="true"></div>' +
      '<div class="ny-deco" aria-hidden="true">' +
        '<i class="ny-lan l1">' + icon('lantern') + '</i>' +
        '<i class="ny-lan l2">' + icon('lantern') + '</i>' +
        '<i class="ny-lan l3">' + icon('lantern') + '</i>' +
        '<i class="ny-lan l4">' + icon('lantern') + '</i>' +
        '<span class="ny-sp s1"></span><span class="ny-sp s2"></span><span class="ny-sp s3"></span>' +
        '<span class="ny-sp s4"></span><span class="ny-sp s5"></span><span class="ny-sp s6"></span>' +
      '</div>' +
      '<div class="ny-shell">' +
        '<header class="ny-top">' +
          '<div class="ny-brand">' +
            '<span class="ny-brand-ic" aria-hidden="true">' + icon('lantern') + '</span>' +
            '<div class="ny-brand-tx"><b id="nyTitle">星宠元旦词会</b><em>2027 元旦 · 12 月 31 日限定</em></div>' +
          '</div>' +
          '<div class="ny-hud">' +
            '<div class="ny-prog"><span id="nyProgTxt">第 1 / 10 题</span><div class="ny-dots" id="nyDots"></div></div>' +
            '<div class="ny-score"><span>答对</span><b id="nyScore">0</b></div>' +
            '<div class="ny-clock" id="nyClock" title="每题 15 秒">' +
              '<span class="ny-clock-ic" aria-hidden="true">' + icon('clock') + '</span>' +
              '<b id="nyTimeNum">15</b><i>秒</i>' +
              '<span class="ny-timebar"><span id="nyTimeFill"></span></span>' +
            '</div>' +
            '<button type="button" class="ny-exit" id="nyExit">退出</button>' +
          '</div>' +
        '</header>' +
        '<main class="ny-stage" id="nyStage"></main>' +
        '<div class="ny-confirm" id="nyConfirm" hidden></div>' +
        '<div class="ny-hint" id="nyHint" role="status" hidden></div>' +
      '</div>';
    var bg = root.querySelector('.ny-bg');
    // 背景图写内联：CSS 里的相对 url() 会按样式表位置解析
    if (bg) bg.style.backgroundImage = "url('assets/pets/scene/newyear.webp'), linear-gradient(180deg, #1d1440 0%, #3a1a3f 45%, #6a2b3c 70%, #b8553f 100%)";
    document.body.appendChild(root);
    el = {
      stage: byId('nyStage'),
      clock: byId('nyClock'), timeNum: byId('nyTimeNum'), timeFill: byId('nyTimeFill'),
      score: byId('nyScore'), progTxt: byId('nyProgTxt'), dots: byId('nyDots'),
      exit: byId('nyExit'), confirm: byId('nyConfirm'), hint: byId('nyHint')
    };
    el.exit.addEventListener('click', function () { askExit(); });
    el.stage.addEventListener('click', onStageClick);
    el.stage.addEventListener('keydown', function (e) {
      if (e.key !== 'Enter' && e.key !== ' ') return;
      var say = e.target.closest ? e.target.closest('.ny-say') : null;
      if (say) { e.preventDefault(); speakEn(say.getAttribute('data-say')); }
    });
  }

  function hint(text) {
    if (!el.hint) return;
    el.hint.textContent = text;
    el.hint.hidden = false;
    el.hint.classList.remove('is-show');
    void el.hint.offsetWidth;
    el.hint.classList.add('is-show');
    clearTimeout(NY && NY.hintTimer);
    if (NY) NY.hintTimer = setTimeout(function () {
      if (el.hint) { el.hint.classList.remove('is-show'); el.hint.hidden = true; }
    }, 1700);
  }

  function renderDots() {
    if (!el.dots || !NY) return;
    var html = '';
    for (var i = 0; i < TOTAL; i++) {
      var cls = 'ny-dot';
      if (i < NY.answers.length) cls += NY.answers[i] ? ' is-ok' : ' is-no';
      else if (i === NY.idx && NY.mode === 'quiz') cls += ' is-cur';
      html += '<i class="' + cls + '"></i>';
    }
    el.dots.innerHTML = html;
  }

  /* ---------- 出题界面 ---------- */
  function listenTip() {
    return NY.idx === TOTAL - 1 ? pick(TIP.last) : pick(TIP.quiz);
  }

  function renderQuestion() {
    clearTimers();
    NY.mode = 'quiz';
    NY.locked = false;
    NY.left = Q_TIME;
    var q = NY.qs[NY.idx];
    var qp = NY.pets[0], pp = NY.pets[1];
    el.clock.hidden = false;
    el.clock.classList.remove('is-urgent');
    el.exit.hidden = false;
    el.score.textContent = String(NY.correct);
    el.progTxt.textContent = '第 ' + (NY.idx + 1) + ' / ' + TOTAL + ' 题';
    el.timeNum.textContent = String(Q_TIME);
    el.timeFill.style.width = '100%';
    renderDots();

    var tag = q.dir === 'en2zh' ? '看英文 · 选中文意思' : '看中文 · 选英文单词';
    var promptHtml = q.promptLang === 'en'
      ? '<span class="ny-prompt-en">' + esc(q.prompt) + '</span>' +
        '<button type="button" class="ny-say ny-say-big" data-say="' + esc(q.prompt) + '" aria-label="朗读英文">' + icon('volume') + '</button>'
      : '<span class="ny-prompt-zh">' + esc(q.prompt) + '</span>';

    var optsHtml = q.opts.map(function (o, i) {
      return '<button type="button" class="ny-opt" data-opt="' + i + '" data-lang="' + o.lang + '">' +
        '<span class="ny-opt-key" aria-hidden="true">' + 'ABCD'.charAt(i) + '</span>' +
        '<span class="ny-opt-txt">' + esc(o.text) + '</span>' +
        (o.lang === 'en'
          ? '<span class="ny-say" role="button" tabindex="0" data-say="' + esc(o.text) + '" aria-label="朗读 ' + esc(o.text) + '">' + icon('volume') + '</span>'
          : '') +
      '</button>';
    }).join('');

    el.stage.innerHTML =
      '<div class="ny-quiz">' +
        '<div class="ny-side is-q">' +
          '<div class="ny-petwrap">' +
            '<img class="ny-petimg" id="nyPetQ" src="' + esc(qp.img) + '" alt="' + esc(qp.name) + '" draggable="false">' +
            '<span class="ny-petname">' + esc(qp.name) + '</span>' +
          '</div>' +
        '</div>' +
        '<div class="ny-board">' +
          '<div class="ny-bubble" id="nyBubble">' +
            '<span class="ny-bub-who">' + esc(qp.name) + '</span>' +
            '<span class="ny-bub-tag">' + esc(tag) + '</span>' +
            '<div class="ny-prompt">' + promptHtml + '</div>' +
          '</div>' +
          '<div class="ny-verdict" id="nyVerdict" hidden></div>' +
          '<div class="ny-opts" id="nyOpts" role="group" aria-label="选项">' + optsHtml + '</div>' +
          '<div class="ny-foot">' +
            '<span class="ny-tip" id="nyTip">' + esc(listenTip()) + '</span>' +
            '<button type="button" class="ny-next" id="nyNext" hidden>下一题</button>' +
          '</div>' +
        '</div>' +
        '<div class="ny-side is-p">' +
          '<div class="ny-cheer" id="nyCheer">' + esc(pick(CHEER.listen)) + '</div>' +
          '<div class="ny-petwrap">' +
            '<img class="ny-petimg" id="nyPetP" src="' + esc(pp.img) + '" alt="' + esc(pp.name) + '" draggable="false">' +
            '<span class="ny-petname">' + esc(pp.name) + '</span>' +
          '</div>' +
        '</div>' +
      '</div>';

    el.bubble = byId('nyBubble');
    el.verdict = byId('nyVerdict');
    el.opts = byId('nyOpts');
    el.tip = byId('nyTip');
    el.next = byId('nyNext');
    el.cheer = byId('nyCheer');
    el.petQ = byId('nyPetQ');
    el.petP = byId('nyPetP');
    startTimer();
  }

  function updateClock(left) {
    var secs = Math.max(0, Math.ceil(left - 0.0001));
    if (el.timeNum) el.timeNum.textContent = String(secs);
    if (el.timeFill) el.timeFill.style.width = Math.max(0, Math.min(100, left / Q_TIME * 100)).toFixed(1) + '%';
    if (el.clock) el.clock.classList.toggle('is-urgent', left <= 5 && left > 0);
  }

  function startTimer() {
    NY.startedAt = Date.now();
    clearInterval(NY.tick);
    NY.tick = setInterval(function () {
      if (!NY || NY.locked || NY.mode !== 'quiz') return;
      var left = Q_TIME - (Date.now() - NY.startedAt) / 1000;
      NY.left = left;
      updateClock(left);
      if (left <= 0) {
        clearInterval(NY.tick); NY.tick = 0;
        pickAnswer(-1, true);
      }
    }, 100);
    updateClock(Q_TIME);
  }

  function pickAnswer(i, isTimeout) {
    if (!NY || NY.locked || NY.mode !== 'quiz') return;
    NY.locked = true;
    clearInterval(NY.tick); NY.tick = 0;
    var q = NY.qs[NY.idx];
    var ok = !isTimeout && i === q.answer;
    if (ok) NY.correct++; else NY.wrong++;
    NY.answers.push(ok);

    var optEls = Array.prototype.slice.call(el.stage.querySelectorAll('.ny-opt'));
    optEls.forEach(function (b, k) {
      b.classList.add('is-locked');
      b.setAttribute('aria-disabled', 'true');
      if (k === q.answer) b.classList.add('is-right');
      else if (k === i && !ok) b.classList.add('is-wrong');
      else b.classList.add('is-dim');
    });
    if (ok && optEls[i]) optEls[i].classList.add('is-picked');
    sfx(ok ? 'success' : 'oops');
    el.score.textContent = String(NY.correct);
    if (isTimeout) updateClock(0);
    el.clock.classList.remove('is-urgent');

    var ansTxt = q.opts[q.answer] ? q.opts[q.answer].text : '';
    if (el.verdict) {
      el.verdict.hidden = false;
      el.verdict.className = 'ny-verdict ' + (ok ? 'is-ok' : 'is-no');
      el.verdict.innerHTML = ok
        ? '<b>' + (NY.idx === TOTAL - 1 ? '答对啦，全部答完！' : '答对啦！') + '</b><span>已答对 ' + NY.correct + ' 题</span>'
        : '<b>' + (isTimeout ? '时间到啦～' : '差一点点～') + '</b><span>正确答案：<em>' + esc(ansTxt) + '</em></span>';
    }
    if (el.bubble) {
      el.bubble.classList.toggle('is-happy', ok);
      el.bubble.classList.toggle('is-soft', !ok);
    }
    if (el.cheer) {
      el.cheer.textContent = ok ? pick(CHEER.right) : pick(isTimeout ? CHEER.timeout : CHEER.wrong);
      el.cheer.className = 'ny-cheer ' + (ok ? 'is-happy' : 'is-soft');
    }
    if (el.petP) {
      el.petP.classList.remove('is-jump', 'is-sway');
      void el.petP.offsetWidth;
      el.petP.classList.add(ok ? 'is-jump' : 'is-sway');
    }
    if (el.petQ) {
      el.petQ.classList.remove('is-nod');
      void el.petQ.offsetWidth;
      el.petQ.classList.add('is-nod');
    }
    if (el.tip) el.tip.textContent = NY.idx === TOTAL - 1 ? '最后一题啦，看看这次答对几题～' : '记住这道题，下一题马上来～';
    if (el.next) {
      el.next.hidden = false;
      el.next.textContent = NY.idx === TOTAL - 1 ? '查看成绩 ›' : '下一题 ›';
    }
    renderDots();

    var delay = ok ? 2300 : (isTimeout ? 2600 : 2900);
    clearTimeout(NY.autoNext);
    NY.autoNext = setTimeout(function () {
      if (NY && NY.locked && NY.mode === 'quiz' && !NY.confirmOpen) nextQuestion();
    }, delay);
  }

  function nextQuestion() {
    if (!NY || NY.mode !== 'quiz') return;
    clearTimeout(NY.autoNext); NY.autoNext = 0;
    if (NY.confirmOpen) return;
    if (NY.idx >= TOTAL - 1) { finishRun(); return; }
    NY.idx++;
    renderQuestion();
  }

  function clearTimers() {
    if (!NY) return;
    clearInterval(NY.tick); NY.tick = 0;
    clearTimeout(NY.autoNext); NY.autoNext = 0;
    clearInterval(NY.cdTick); NY.cdTick = 0;
    clearTimeout(NY.hintTimer); NY.hintTimer = 0;
  }

  /* ---------- 点击代理 ---------- */
  function onStageClick(e) {
    if (!NY) return;
    var say = e.target.closest ? e.target.closest('.ny-say') : null;
    if (say) {
      e.preventDefault();
      e.stopPropagation();
      speakEn(say.getAttribute('data-say'));
      return;
    }
    var back = e.target.closest ? e.target.closest('#nyBack') : null;
    if (back) { sfx('tap'); close(); return; }
    var retry = e.target.closest ? e.target.closest('#nyRetry') : null;
    if (retry) { sfx('tap'); submitFinish(NY.lastChoice); return; }
    var okBtn = e.target.closest ? e.target.closest('#nyPickOk') : null;
    if (okBtn) { tryPickOk(); return; }
    var pk = e.target.closest ? e.target.closest('[data-pick]') : null;
    if (pk) { togglePick(pk); return; }
    var opt = e.target.closest ? e.target.closest('.ny-opt') : null;
    if (opt && NY.mode === 'quiz') {
      var i = Number(opt.getAttribute('data-opt'));
      if (!NY.locked) { sfx('tap'); pickAnswer(i, false); }
      return;
    }
    var nx = e.target.closest ? e.target.closest('#nyNext') : null;
    if (nx) { sfx('tap'); nextQuestion(); return; }
  }

  /* ---------- 收尾 ---------- */
  function finishRun() {
    if (!NY || NY.mode !== 'quiz') return;
    clearTimers();
    var stt = NY.status || {};
    var claimed = stt.claimed || {};
    if (NY.correct >= TOTAL && !claimed.t3) { showChoice(); return; }
    submitFinish(null);
  }

  function renderEnding(text) {
    NY.mode = 'ending';
    if (el.clock) el.clock.hidden = true;
    if (el.exit) el.exit.hidden = true;
    el.stage.innerHTML = '<div class="ny-ending"><span class="ny-spin" aria-hidden="true"></span><p>' + esc(text || '正在结算…') + '</p></div>';
  }

  function showSubmitError(res) {
    if (!NY) return;
    NY.mode = 'error';
    if (el.clock) el.clock.hidden = true;
    if (el.exit) el.exit.hidden = false;
    var msg = res && res.reason === 'not_started' ? '活动还没开始哦～'
      : res && res.reason === 'ended' ? '活动已经结束啦，明年再来玩哦～'
      : '成绩还没交上去，可能是网络开小差了';
    el.stage.innerHTML =
      '<div class="ny-ending is-err">' +
        '<span class="ny-end-ic" aria-hidden="true">' + icon('wifi-off') + '</span>' +
        '<h3>本局答对 ' + NY.correct + ' 题</h3>' +
        '<p>' + esc(msg) + '</p>' +
        '<div class="ny-end-btns"><button type="button" class="ny-back" id="nyBack">回到乐园</button>' +
        '<button type="button" class="ny-retry" id="nyRetry">重新提交成绩</button></div>' +
      '</div>';
  }

  function choiceLabel(arr) {
    var map = { star30: '30 星光值', food66: '66 粮食', niangao: '金桂年糕' };
    var list = Array.isArray(arr) ? arr : [];
    var out = [];
    for (var i = 0; i < list.length; i++) if (map[list[i]]) out.push(map[list[i]]);
    return out.join(' + ');
  }

  function showChoice() {
    clearTimers();
    NY.mode = 'choice';
    NY.choice = [];
    NY.submitting = false;
    if (el.clock) el.clock.hidden = true;
    if (el.exit) el.exit.hidden = true;
    renderDots();
    var owns = !!(NY.status && NY.status.owns_niangao);
    var cards = PICKS.map(function (p) {
      var dis = p.key === 'niangao' && owns;
      var inner = '';
      if (p.key === 'niangao') {
        inner = '<span class="ny-pick-img"><img src="assets/pets/niangao.webp" alt="金桂年糕" draggable="false"></span>';
      } else {
        inner = '<span class="ny-pick-ic" aria-hidden="true">' + icon(p.ic) + '</span>';
      }
      return '<button type="button" class="ny-pick' + (dis ? ' is-owned' : '') + '" data-pick="' + p.key + '"' + (dis ? ' disabled' : '') + '>' +
        '<span class="ny-pick-check" aria-hidden="true">' + icon('check') + '</span>' +
        inner +
        '<b>' + esc(p.title) + '</b>' +
        '<em>' + esc(dis ? '你已经拥有金桂年糕啦' : p.sub) + '</em>' +
        (dis ? '<span class="ny-pick-flag">已拥有</span>' : '') +
      '</button>';
    }).join('');
    el.stage.innerHTML =
      '<div class="ny-choice">' +
        '<div class="ny-choice-head">' +
          '<span class="ny-choice-badge">' + icon('trophy') + ' 全部答对 10 / 10</span>' +
          '<h3>从下面三样里选两样带走～</h3>' +
          '<p>选满 2 项后点「确认领取」，奖励马上到账，然后再休息 3 分钟</p>' +
        '</div>' +
        '<div class="ny-choice-grid" id="nyPickGrid">' + cards + '</div>' +
        '<div class="ny-choice-foot">' +
          '<span class="ny-pick-count" id="nyPickTip">已选 0 / 2</span>' +
          '<button type="button" class="ny-pick-ok" id="nyPickOk" disabled>确认领取</button>' +
        '</div>' +
      '</div>';
    el.pickTip = byId('nyPickTip');
    el.pickOk = byId('nyPickOk');
  }

  function togglePick(btn) {
    if (!NY || NY.mode !== 'choice' || btn.disabled) return;
    var key = btn.getAttribute('data-pick');
    var at = NY.choice.indexOf(key);
    if (at >= 0) {
      NY.choice.splice(at, 1);
      btn.classList.remove('is-sel');
    } else {
      if (NY.choice.length >= 2) {
        hint('最多只能选两样，先取消一个吧～');
        sfx('oops');
        return;
      }
      NY.choice.push(key);
      btn.classList.add('is-sel');
    }
    sfx('pick');
    if (el.pickTip) el.pickTip.textContent = '已选 ' + NY.choice.length + ' / 2' + (NY.choice.length === 2 ? ' · 可以领取啦' : '');
    if (el.pickOk) el.pickOk.disabled = NY.choice.length !== 2;
  }

  function tryPickOk() {
    if (!NY || NY.mode !== 'choice' || NY.submitting) return;
    if (NY.choice.length !== 2) { hint('还要再选 ' + (2 - NY.choice.length) + ' 样哦～'); return; }
    sfx('success');
    submitFinish(NY.choice.slice());
  }

  function submitFinish(choice) {
    if (!NY || NY.submitting) return;
    NY.submitting = true;
    NY.lastChoice = choice || null;
    if (el.clock) el.clock.hidden = true;
    if (el.exit) el.exit.hidden = true;
    renderEnding('正在发放奖励…');
    var who = ctx.who || {};
    var correct = NY.correct;
    Promise.resolve().then(function () {
      return ctx.rpc('newyear_event_finish', {
        p_class: who.cls, p_student: who.name, p_correct: correct, p_choice: NY.lastChoice
      });
    }).then(function (res) {
      if (!NY) return;
      NY.submitting = false;
      if (res && res.ok) {
        NY.status.claimed = res.claimed || NY.status.claimed || {};
        NY.status.owns_niangao = !!res.owns_niangao;
        NY.status.choice = res.choice || [];
        NY.status.cooldown_left = Number(res.cooldown_left) || 0;
        NY.status.xp = res.xp;
        NY.status.food = res.food;
        NY.result = res;
        showResult(res);
        if (Array.isArray(res.granted) && res.granted.length) sfx('star'); else sfx('success');
        if (typeof ctx.refresh === 'function') { try { ctx.refresh(); } catch (e) {} }
        return;
      }
      var reason = res && res.reason;
      if (reason === 'cooldown') {
        // 上一局已结算成功（如弱网重试 / 重复提交）：不重复发奖，按已领取展示
        NY.status.cooldown_left = Number(res.cooldown_left) || NY.status.cooldown_left || 180;
        NY.result = { ok: true, correct: correct, granted: [], already: true, cooldown_left: NY.status.cooldown_left };
        showResult(NY.result);
        if (typeof ctx.refresh === 'function') { try { ctx.refresh(); } catch (e) {} }
        return;
      }
      if (reason === 'bad_choice' && res.detail === 'niangao_owned') {
        NY.status.owns_niangao = true;
        showChoice();
        hint('金桂年糕你已经拥有啦，换另外两样吧～');
        return;
      }
      if (reason === 'choice_required') { showChoice(); hint('先选好两样奖励再确认哦～'); return; }
      showSubmitError(res);
    }).catch(function () {
      if (!NY) return;
      NY.submitting = false;
      showSubmitError(null);
    });
  }

  function gainHTML(g) {
    if (!g) return '';
    if (g.type === 'star') {
      return '<div class="ny-gain is-star"><span class="ny-gain-ic" aria-hidden="true">' + icon('star-fill') + '</span>' +
        '<b>+' + Number(g.amount) + ' 星光值</b><em>' + esc(g.tier === 1 ? '答对 3 题奖励' : (g.tier === 2 ? '答对 6 题奖励' : '全部答对奖励')) + '</em></div>';
    }
    if (g.type === 'food') {
      return '<div class="ny-gain is-food"><span class="ny-gain-ic" aria-hidden="true">' + icon('paw') + '</span>' +
        '<b>+' + Number(g.amount) + ' 粮食</b><em>宠物口粮</em></div>';
    }
    if (g.type === 'pet') {
      return '<div class="ny-gain is-pet"><span class="ny-gain-pic"><img src="assets/pets/niangao.webp" alt="金桂年糕" draggable="false"></span>' +
        '<b>' + esc(g.name || '金桂年糕') + '</b><em>' + (g.placed ? '已入住你的星宠乐园' : '乐园满了，先进背包啦') + '</em></div>';
    }
    return '';
  }

  function showResult(res) {
    clearTimers();
    NY.mode = 'result';
    if (el.clock) el.clock.hidden = true;
    if (el.exit) el.exit.hidden = true;
    if (el.progTxt) el.progTxt.textContent = '本局成绩';
    renderDots();
    var granted = Array.isArray(res.granted) ? res.granted : [];
    var stt = NY.status || {};
    var claimed = stt.claimed || {};
    var n = Number(res.correct != null ? res.correct : NY.correct) || 0;
    var tiers = [
      { k: 't1', need: '答对 3 题', got: !!claimed.t1, reward: '9 星光值' },
      { k: 't2', need: '答对 6 题', got: !!claimed.t2, reward: '18 星光值' },
      { k: 't3', need: '全部答对 10 题', got: !!claimed.t3,
        reward: claimed.t3 && Array.isArray(stt.choice) && stt.choice.length ? '三选二：' + choiceLabel(stt.choice) : '三选二（30 星光 / 66 粮食 / 金桂年糕）' }
    ];
    var allClaimed = claimed.t1 && claimed.t2 && claimed.t3;
    var cheer;
    if (granted.length) cheer = '恭喜你！奖励已经到账啦～' + ((!(claimed.t1 && claimed.t2 && claimed.t3) && n < 10) ? ' 还有更高的奖励等你拿哦！' : '');
    else if (res.already) cheer = '这一局之前已经结算过啦，奖励没有重复发放哦～';
    else if (allClaimed) cheer = '三档奖励你都领过啦，这局是巩固练习，真棒！';
    else if (n >= 10) cheer = '全部答对！奖励已经领过啦～';
    else if (n >= 3) cheer = '不错哦！还有更高的奖励等你拿～';
    else cheer = '差一点点就够奖励线啦，休息一下再来挑战吧！';

    var gainsHtml = granted.length
      ? '<div class="ny-gains-t" ' + icon('sparkle') + '>本局新到账</div><div class="ny-gains">' + granted.map(gainHTML).join('') + '</div>'
      : '';
    var tierHtml = tiers.map(function (t) {
      return '<li class="' + (t.got ? 'is-got' : 'is-todo') + '">' +
        '<span class="ny-tier-ic" aria-hidden="true">' + icon(t.got ? 'check-circle' : 'circle-dot') + '</span>' +
        '<span class="ny-tier-tx"><b>' + esc(t.need) + '</b><em>' + esc(t.reward) + '</em></span>' +
        '<span class="ny-tier-flag">' + (t.got ? '已领取' : '未领取') + '</span></li>';
    }).join('');

    el.stage.innerHTML =
      '<div class="ny-result">' +
        '<div class="ny-res-head">' +
          '<div class="ny-res-score"><span>本局答对</span><b>' + n + '</b><i>/ 10</i></div>' +
          '<div class="ny-res-say"><b>' + esc(cheer) + '</b><span>每题 15 秒 · 5 题英译中 + 5 题中译英</span></div>' +
        '</div>' +
        gainsHtml +
        '<ul class="ny-tiers">' + tierHtml + '</ul>' +
        '<div class="ny-cd" id="nyCd"><span class="ny-cd-ic" aria-hidden="true">' + icon('hourglass') + '</span>' +
          '<span id="nyCdTxt">休息一下，<b id="nyCdNum">03:00</b> 后可以再来挑战</span></div>' +
        '<div class="ny-res-foot"><button type="button" class="ny-back" id="nyBack">回到乐园</button></div>' +
      '</div>';

    startCooldown(Number(stt.cooldown_left || res.cooldown_left || 0));
  }

  function startCooldown(left) {
    if (!NY) return;
    var end = Date.now() + Math.max(0, left) * 1000;
    NY.cdEnd = end;
    clearInterval(NY.cdTick);
    var paint = function () {
      if (!NY) return;
      var sec = Math.max(0, Math.ceil((NY.cdEnd - Date.now()) / 1000));
      var num = byId('nyCdNum'), box = byId('nyCd'), txt = byId('nyCdTxt');
      if (num) num.textContent = mmss(sec);
      if (sec <= 0 && box) {
        box.classList.add('is-done');
        if (txt) txt.innerHTML = '休息好啦，回到乐园就又能挑战咯～';
        clearInterval(NY.cdTick); NY.cdTick = 0;
      }
    };
    paint();
    NY.cdTick = setInterval(paint, 500);
  }

  /* ---------- 退出确认 ---------- */
  function closeConfirm() {
    if (!NY) return;
    NY.confirmOpen = false;
    if (el.confirm) {
      el.confirm.hidden = true;
      el.confirm.innerHTML = '';
    }
  }

  function askExit() {
    if (!NY) return false;
    if (NY.confirmOpen) return true;
    if (NY.mode === 'choice') { hint('先把两样奖励选好再走哦～'); sfx('oops'); return true; }
    if (NY.mode === 'result' || NY.mode === 'fatal') { close(); return true; }
    if (NY.mode === 'ending') return true;
    if (NY.mode === 'error') {
      close({ quit: true, cooldown_left: 0 });
      return true;
    }
    // 答题中：警告 + 二次确认
    NY.confirmOpen = true;
    el.confirm.hidden = false;
    el.confirm.innerHTML =
      '<div class="ny-cfm-card" role="alertdialog" aria-modal="true" aria-labelledby="nyCfmTitle" aria-describedby="nyCfmDesc">' +
        '<span class="ny-cfm-ic" aria-hidden="true">' + icon('alert') + '</span>' +
        '<h4 id="nyCfmTitle">现在退出吗？</h4>' +
        '<p id="nyCfmDesc">退出后<strong>本次成绩不保留、不发奖励</strong>，还要休息 <b>3 分钟</b> 才能再参加哦。<br>要不要继续答题呀？</p>' +
        '<div class="ny-cfm-btns">' +
          '<button type="button" class="ny-cfm-cancel" id="nyCfmCancel">继续答题</button>' +
          '<button type="button" class="ny-cfm-ok" id="nyCfmOk">确认退出</button>' +
        '</div>' +
      '</div>';
    var cancel = byId('nyCfmCancel'), ok = byId('nyCfmOk');
    if (cancel) cancel.addEventListener('click', function () { sfx('back'); closeConfirm(); });
    if (ok) ok.addEventListener('click', function () {
      if (!NY || ok.disabled) return;
      ok.disabled = true;
      sfx('oops');
      var who = ctx.who || {};
      clearTimers();
      Promise.resolve().then(function () {
        return ctx.rpc('newyear_event_quit', { p_class: who.cls, p_student: who.name });
      }).then(function (r) {
        var left = r && r.ok ? Number(r.cooldown_left) || 0 : 0;
        close({ quit: true, cooldown_left: left });
      }).catch(function () {
        close({ quit: true, cooldown_left: 0 });
      });
    });
    return true;
  }

  /* ---------- 开 / 关 ---------- */
  function open(c) {
    if (NY) close();
    ctx = c || {};
    var pets = (ctx.pets && ctx.pets.length >= 2) ? ctx.pets.slice(0, 2) : [
      { name: '金桂年糕', img: 'assets/pets/niangao.webp' },
      { name: '月华白泽', img: 'assets/pets/baize-baby.webp' }
    ];
    var qs = buildQuestions();
    if (!qs.length) {
      if (ctx.toast) ctx.toast('词库还没准备好，稍后再试试吧');
      return false;
    }
    NY = {
      theme: pickTheme(),
      status: ctx.status || {},
      pets: pets,
      qs: qs,
      idx: 0, correct: 0, wrong: 0, answers: [],
      mode: 'quiz', locked: false, timer: 0, tick: 0, autoNext: 0, cdTick: 0, hintTimer: 0,
      left: Q_TIME, startedAt: 0,
      choice: [], submitting: false, result: null, confirmOpen: false, lastChoice: null
    };
    if (!NY.status.claimed) NY.status.claimed = { t1: false, t2: false, t3: false };
    buildRoot();
    renderQuestion();
    sfx('pick');
    return true;
  }

  function close(info) {
    if (!NY) return;
    var c = ctx;
    clearTimers();
    closeConfirm();
    if (root && root.parentNode) root.parentNode.removeChild(root);
    root = null; el = {};
    NY = null;
    sfx('back');
    if (c && typeof c.onClosed === 'function') { try { c.onClosed(info || {}); } catch (e) {} }
  }

  function handleBack() {
    if (!NY) return false;
    if (NY.confirmOpen) { closeConfirm(); return true; }
    return askExit();
  }

  window.NewYearParty = {
    open: open,
    close: function () { close(); },
    isOpen: function () { return !!NY; },
    handleBack: handleBack,
    state: function () {
      if (!NY) return null;
      return {
        mode: NY.mode, idx: NY.idx, correct: NY.correct, wrong: NY.wrong,
        answers: NY.answers.slice(), choice: NY.choice.slice(), theme: NY.theme,
        confirmOpen: NY.confirmOpen, qs: NY.qs
      };
    },
    _buildQuestions: buildQuestions
  };
})();
