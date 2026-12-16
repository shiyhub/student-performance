/* 宠物表情层——零依赖，直接挂在现有 .pet-fig 上，不改动 pet.js。
 *
 * 两种表情，按 key 分流：
 *   1) 微笑（普通/神话宠物）：3 帧精灵图（半闭眼 → 闭眼笑 → 撒娇笑），只覆盖脸部一小块，
 *      运行时不算任何坐标，只用 CSS 关键帧切帧。
 *   2) 咆哮（天灾凶兽的成长 / 成熟 / 完全体）：不贴表情帧。整只前冲一下（同图复制一层做缩放），
 *      缩放层与原图逐像素同源，边界不会露接缝，也不需要额外资源。
 *
 * 依赖：window.PET_SMILE / window.PET_ROAR（js/pet-smile-data.js）、css/pet-smile.css
 * 资源：assets/pets/smile/<宠物key>.webp（仅微笑用）
 */
(function (g) {
  'use strict';
  var DATA = g.PET_SMILE || {};
  var FULL = g.PET_SMILE_FULL || {};      // 整图四帧（龙 / 凤凰）：assets/pets/smile/mythic/
  var FULL_BASE = 'assets/pets/smile/mythic/';
  var FULL_FRAMES = 4;
  var FULL_STEPS = 7;                     // 去程 1→2→3→4，回程 3→2→1，整轮只播一次
  var fullIdx = {};
  var ROAR = {};
  (function () {
    var arr = g.PET_ROAR || [];
    for (var i = 0; i < arr.length; i++) ROAR[arr[i]] = 1;
  })();
  var BASE = (g.PET_SMILE_BASE || 'assets/pets/smile/');
  var SEQ_MS = 2600;          // 与线上 setTimeout 2600ms 对齐
  var loaded = {};
  var pending = false;

  function keyOf(src) {
    return String(src || '').split('/').pop().replace(/(-s)?\.webp$/i, '');
  }

  function preload(key) {
    if (!key || loaded[key]) return;
    var urls = [];
    if (FULL[key]) {
      var files = FULL[key].files || [];
      for (var i = 0; i < files.length; i++) urls.push(FULL_BASE + files[i] + '.webp');
    } else if (DATA[key]) {
      urls.push(BASE + key + '.webp');
    }
    if (!urls.length) return;
    loaded[key] = true;
    for (var j = 0; j < urls.length; j++) {
      var im = new Image();
      im.decoding = 'async';
      im.src = urls[j];
    }
  }

  /* 咆哮：复制一层同源图做缩放，进攻→带抖→收回；不新增资源、不产生接缝 */
  function roar(fig, on) {
    var cur = fig.querySelector('.pet-roar-layer');
    if (!on) {
      if (cur) cur.remove();
      fig.dataset.roared = '';
      return;
    }
    /* 撤层会触发 MutationObserver 重跑 layout，这里用标记挡住「撤了又加」的死循环：
       一次触发只前冲一次，等 data-smile 归 0 才允许下一次 */
    if (cur || fig.dataset.roared === '1') return;
    var img = fig.querySelector('img');
    if (!img) return;
    var l = document.createElement('img');
    l.className = 'pet-roar-layer';
    l.setAttribute('aria-hidden', 'true');
    l.alt = '';
    l.src = img.getAttribute('src');
    fig.dataset.roared = '1';
    fig.appendChild(l);
    var off = function () {
      l.removeEventListener('animationend', off);
      if (l.parentNode) l.remove();
    };
    l.addEventListener('animationend', off);
    setTimeout(off, 1200);      /* 系统关掉动画时的兜底 */
  }

  /* 把精灵图按 object-fit: contain 的实际内容区贴到图片上 */
  function layout(fig) {
    var img = fig.querySelector('img');
    var svg = fig.querySelector('.pet-smile');
    var sp = fig.querySelector('.pet-smile-sprite');
    var on = fig.getAttribute('data-smile') === '1';
    if (!img) return;
    var key = keyOf(img.getAttribute('src'));
    if (ROAR[key]) {                 /* 凶兽后三阶段：不做微笑，改咆哮 */
      if (sp) sp.remove();
      fig.classList.remove('pet-full-on');
      roar(fig, on);
      return;
    }
    /* 龙 / 凤凰重制版：整图四帧精灵覆盖整个宠物画布（不是只贴脸部），
       一轮：1→2→3→4→3→2→1，只播一次，播完撤层露出主图。
       层在期间给 fig 挂 pet-full-on 隐藏主图：精灵帧里翅膀/嘴巴离开原位时，
       底下若还露着主图，就会看到「原地不动的翅膀」 */
    var full = FULL[key];
    if (full) {
      if (!on) {
        if (sp) { if (sp._fullTimer) { clearTimeout(sp._fullTimer); sp._fullTimer = 0; } sp.remove(); }
        fig.classList.remove('pet-full-on');
        fig._fullDone = '';
        return;
      }
      /* 这一轮已经播完（data-smile 还停在 1 的尾巴里）：别被观察器/resize 重复触发 */
      if (!sp && fig._fullDone === key) { fig.classList.remove('pet-full-on'); return; }
      if (sp && !sp.classList.contains('pet-smile-full')) { sp.remove(); sp = null; }
      if (!img.naturalWidth || !img.naturalHeight) return;
      var fcw = img.clientWidth, fch = img.clientHeight;
      if (!fcw || !fch) return;
      var fnw = img.naturalWidth, fnh = img.naturalHeight;
      var fs = Math.min(fcw / fnw, fch / fnh);
      var fox = (fcw - fnw * fs) / 2, foy = (fch - fnh * fs) / 2;
      if (!sp) {
        sp = document.createElement('span');
        sp.className = 'pet-smile-sprite pet-smile-full';
        var files = full.files || [], fi = fullIdx[key] || 0;
        var fname = files[fi % files.length];
        fullIdx[key] = (fi + 1) % files.length;
        var fdur = (full.ms || 150) * FULL_STEPS;
        sp.style.backgroundImage = 'url("' + FULL_BASE + fname + '.webp")';
        sp.style.animationDuration = fdur + 'ms';
        sp.style.animationIterationCount = '1';
        sp.style.animationFillMode = 'both';
        fig._fullDone = '';
        fig.appendChild(sp);
        fig.classList.add('pet-full-on');
        var fdone = function () {
          if (sp.parentNode !== fig) return;
          if (sp._fullTimer) { clearTimeout(sp._fullTimer); sp._fullTimer = 0; }
          sp.remove();
          fig.classList.remove('pet-full-on');
          fig._fullDone = key;          /* 本轮已播完，剩余 2600ms 内不再重播 */
        };
        sp.addEventListener('animationend', fdone);
        sp._fullTimer = setTimeout(fdone, fdur + 250);   /* 减少动效/后台标签页不派发 animationend 时兜底 */
      }
      sp.style.left = fox.toFixed(1) + 'px';
      sp.style.top = (foy + (full.dy || 0) * fs).toFixed(1) + 'px';   /* dy：对齐主图脚底基线 */
      sp.style.width = (fnw * fs).toFixed(1) + 'px';
      sp.style.height = (fnh * fs).toFixed(1) + 'px';
      sp.style.backgroundSize = (FULL_FRAMES * fnw * fs) + 'px ' + (fnh * fs) + 'px';
      if (svg) { svg.innerHTML = ''; svg.style.display = 'none'; }
      return;
    }
    var d = DATA[key];
    /* 没有精灵图数据（egg / scene-bg 这类非宠物图）时保留 pet.js 的 SVG 贴片兜底，
       不要清空，否则会连原来的微笑一起弄丢 */
    if (!on || !d || !img.naturalWidth) {
      if (sp) sp.remove();
      fig.classList.remove('pet-full-on');
      if (svg && !d) { /* 无数据：不动 SVG，让 pet.js 的贴片继续生效 */ }
      else if (svg && !on) svg.innerHTML = '';
      if (svg) svg.style.display = '';
      return;
    }
    var cw = img.clientWidth, ch = img.clientHeight;
    if (!cw || !ch) return;
    var s = Math.min(cw / img.naturalWidth, ch / img.naturalHeight);
    var ox = (cw - img.naturalWidth * s) / 2;
    var oy = (ch - img.naturalHeight * s) / 2;
    if (!sp) {
      sp = document.createElement('span');
      sp.className = 'pet-smile-sprite';
      fig.appendChild(sp);
    }
    sp.style.left = (ox + d.box[0] * s) + 'px';
    sp.style.top = (oy + d.box[1] * s) + 'px';
    sp.style.width = (d.fw * s) + 'px';
    sp.style.height = (d.fh * s) + 'px';
    sp.style.backgroundImage = 'url("' + BASE + key + '.webp")';
    sp.style.backgroundSize = (d.fw * 3 * s) + 'px ' + (d.fh * s) + 'px';
    sp.style.animationDuration = SEQ_MS + 'ms';
    /* 精灵图一挂上就把 SVG 贴片藏掉（内联 display 比脚本清空更可靠：
       pet.js 之后无论怎么重写 SVG 内容都不会再画出来，杜绝「双眼睛」） */
    if (svg) { svg.innerHTML = ''; svg.style.display = 'none'; }
  }

  function layoutAll() {
    var figs = document.querySelectorAll('.pet-fig');
    for (var i = 0; i < figs.length; i++) layout(figs[i]);
  }

  /* 预热：只把视口附近的精灵图先加载好，避免进宠物页一次拖 57 张（约 2.6MB） */
  function warm() {
    var imgs = document.querySelectorAll('.pet-fig img');
    var vh = window.innerHeight || 800, n = 0;
    for (var i = 0; i < imgs.length && n < 12; i++) {
      var r = imgs[i].getBoundingClientRect();
      if (r.bottom < -240 || r.top > vh + 240) continue;
      preload(keyOf(imgs[i].getAttribute('src')));
      n++;
    }
  }

  function onReady() {
    layoutAll();
    warm();
    document.addEventListener('load', function (e) {
      if (e.target && e.target.tagName === 'IMG' && e.target.closest && e.target.closest('.pet-fig')) {
        layout(e.target.closest('.pet-fig'));
      }
    }, true);
    window.addEventListener('resize', layoutAll);
    var mo = new MutationObserver(function () {
      if (pending) return;
      pending = true;
      /* 用微任务而不是 rAF：在浏览器绘制前就把 pet.js 的 SVG 贴片清掉，
         避免「SVG 表情 + 精灵图」同时出现一帧（双眼睛） */
      (window.queueMicrotask || function (f) { Promise.resolve().then(f); })(function () {
        pending = false; layoutAll(); warm();
      });
    });
    mo.observe(document.body, { subtree: true, attributes: true, attributeFilter: ['data-smile'], childList: true });
    document.addEventListener('pointerdown', function (e) {
      var slot = e.target && e.target.closest ? e.target.closest('.pet-slot') : null;
      if (!slot) return;
      var img = slot.querySelector('.pet-fig img');
      if (img) preload(keyOf(img.getAttribute('src')));
    }, true);
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', onReady);
  else onReady();

  g.PetSmileSprite = { layout: layoutAll, preload: preload };
})(window);
