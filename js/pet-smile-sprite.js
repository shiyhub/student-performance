/* 宠物微笑精灵图（预渲染关键帧）——零依赖，直接挂在现有 .pet-fig 上，不改动 pet.js。
 *
 * 原理：每只宠物一张 3 帧精灵图（半闭眼 → 闭眼笑 → 撒娇笑），只覆盖脸部一小块，
 * 运行时不做任何计算，只用 CSS 关键帧来回切帧；不微笑时这层是隐藏的，显示原图。
 *
 * 依赖：window.PET_SMILE（js/pet-smile-data.js）、css/pet-smile.css
 * 资源：assets/pets/smile/<宠物key>.webp
 */
(function (g) {
  'use strict';
  var DATA = g.PET_SMILE || {};
  var BASE = (g.PET_SMILE_BASE || 'assets/pets/smile/');
  var SEQ_MS = 2600;          // 与线上 setTimeout 2600ms 对齐
  var loaded = {};
  var pending = false;

  function keyOf(src) {
    return String(src || '').split('/').pop().replace(/(-s)?\.webp$/i, '');
  }

  function preload(key) {
    if (!key || loaded[key] || !DATA[key]) return;
    loaded[key] = true;
    var im = new Image();
    im.decoding = 'async';
    im.src = BASE + key + '.webp';
  }

  /* 把精灵图按 object-fit: contain 的实际内容区贴到图片上 */
  function layout(fig) {
    var img = fig.querySelector('img');
    var svg = fig.querySelector('.pet-smile');
    var sp = fig.querySelector('.pet-smile-sprite');
    var on = fig.getAttribute('data-smile') === '1';
    if (!img) return;
    var key = keyOf(img.getAttribute('src'));
    var d = DATA[key];
    /* 没有精灵图数据（egg / scene-bg 这类非宠物图）时保留 pet.js 的 SVG 贴片兜底，
       不要清空，否则会连原来的微笑一起弄丢 */
    if (!on || !d || !img.naturalWidth) {
      if (sp) sp.remove();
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
