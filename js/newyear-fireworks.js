/* ============================================================================
 * 星宠元旦词会 · 元旦灯会烟花彩蛋（js/newyear-fireworks.js）
 * ----------------------------------------------------------------------------
 * 来源：跨年烟花独立页（peony / chrys / ring / willow / heart / palm / star /
 *       spiral / strobe / crossette 十种造型 + 升空礼花弹 + 发光/拖尾粒子引擎）。
 * 本次改造：
 *   · 只保留粒子引擎与造型，去掉独立页的夜空 / 月亮 / 湖面倒影 / 光流文字 / 音乐 / 控制条
 *   · 透明画布叠在乐园「元旦灯会」背景图上（lighter 叠加），宠物仍在最上层
 *   · 点击背景图里画出来的烟花位置 → 从雪地地平线升空一枚礼花弹，在点击处炸开
 *   · 新增两种造型：
 *       火树银花 firetree —— 金色树干向上抽出、分出扇形枝条、枝头绽开银白小花
 *       多联爆炸 multi    —— 主爆之后 7 枚子弹向四周飞出、分两波依次炸开
 *   · 限时彩蛋：北京时间 2026-12-31 00:00 ～ 2027-01-06 00:00（与星宠元旦词会同窗口）
 *   · v301：月亮热区 —— 点击背景图里的月亮不开粒子，改为在新标签页打开独立烟花秀
 *       ny-fireworks-2027.html（默认静音，音乐按钮 / M 键可手动开启），仍受活动窗口限制
 * 对外接口：window.NYFireworks { mount, unmount, inWindow, trigger, burst, state, SPOTS }
 *   trigger('moon') 窗口内返回 'ny-fireworks-2027.html'（已打开新标签页），窗口外返回 null
 * ========================================================================== */
(function () {
  'use strict';

  var TAU = Math.PI * 2;
  var IMG_W = 1600, IMG_H = 900;

  /* 活动窗口（毫秒）：与 SQL 218 newyear_event_config 一致；可用 window.__nyNow 打桩 */
  var WIN_START = Date.parse('2026-12-31T00:00:00+08:00');
  var WIN_END = Date.parse('2027-01-06T00:00:00+08:00');

  /* 背景图（assets/pets/scene/newyear.webp）里画出来的烟花位置，坐标基于 1600×900 原图。
     r 为点击热区半径（原图像素）。plans 是连点循环：每次点击播放下一个造型，
     保证每个位置前四次内都能看到「经典造型 + 火树银花 / 多联爆炸」。 */
  var SPOTS = [
    { id: 'gold', x: 565, y: 182, r: 136, dim: ['gold', 'peach', 'coral'], plans: [
      { type: 'peony', color: ['gold', 'peach', 'coral'], radius: 112, count: 108, inner: 'champagne' },
      { type: 'firetree' },
      { type: 'chrys', color: ['gold', 'champagne', 'amber'], radius: 108, count: 96 },
      { type: 'multi', palette: ['gold', 'coral', 'cyan', 'rose', 'champagne'], radius: 104 }
    ] },
    { id: 'cyan', x: 1012, y: 228, r: 144, dim: ['cyan', 'teal', 'ice'], plans: [
      { type: 'ring', color: ['cyan', 'teal', 'white'], radius: 102, count: 88 },
      { type: 'multi', palette: ['cyan', 'violet', 'white', 'teal', 'rose'], radius: 104 },
      { type: 'spiral', color: ['cyan', 'teal', 'ice'], radius: 104, count: 96, arms: 3 },
      { type: 'firetree' }
    ] },
    { id: 'pink', x: 478, y: 296, r: 80, dim: ['rose', 'magenta', 'violet'], plans: [
      { type: 'chrys', color: ['rose', 'magenta', 'pink'], radius: 78, count: 82 },
      { type: 'firetree' },
      { type: 'peony', color: ['rose', 'magenta', 'white'], radius: 78, count: 90, inner: 'champagne' },
      { type: 'multi', palette: ['rose', 'magenta', 'gold', 'cyan', 'white'], radius: 80 }
    ] },
    { id: 'small-gold', x: 662, y: 318, r: 66, dim: ['gold', 'champagne'], plans: [
      { type: 'star', color: ['gold', 'champagne', 'white'], radius: 72, count: 96 },
      { type: 'multi', palette: ['gold', 'amber', 'white', 'coral', 'cyan'], radius: 78 },
      { type: 'palm', color: ['gold', 'champagne'], radius: 78, arms: 8 },
      { type: 'firetree' }
    ] },
    { id: 'small-jade', x: 912, y: 333, r: 62, dim: ['teal', 'cyan'], plans: [
      { type: 'ring', color: ['teal', 'cyan', 'jade'], radius: 68, count: 72, squash: 0.88 },
      { type: 'firetree' },
      { type: 'strobe', color: ['teal', 'jade', 'white'], radius: 66, count: 96 },
      { type: 'multi', palette: ['teal', 'jade', 'cyan', 'white', 'gold'], radius: 74 }
    ] },
    { id: 'top-gold', x: 651, y: 64, r: 48, dim: ['gold', 'rose'], plans: [
      { type: 'willow', color: ['gold', 'champagne'], radius: 82, count: 70 },
      { type: 'multi', palette: ['gold', 'rose', 'cyan', 'white', 'violet'], radius: 66 },
      { type: 'strobe', color: ['gold', 'champagne', 'white'], radius: 62, count: 88 },
      { type: 'multi', palette: ['rose', 'gold', 'teal', 'white', 'coral'], radius: 66 }
    ] },
    { id: 'top-cyan', x: 960, y: 90, r: 54, dim: ['cyan', 'ice'], plans: [
      { type: 'peony', color: ['cyan', 'ice', 'white'], radius: 80, count: 92, inner: 'teal' },
      { type: 'multi', palette: ['cyan', 'teal', 'white', 'violet', 'rose'], radius: 68 },
      { type: 'chrys', color: ['cyan', 'teal', 'white'], radius: 76, count: 80 },
      { type: 'multi', palette: ['ice', 'cyan', 'champagne', 'rose', 'violet'], radius: 68 }
    ] },
    /* v301：月亮 —— 不开粒子，点击在新标签页打开独立跨年烟花秀（坐标取背景图月亮中心实测值） */
    { id: 'moon', x: 801, y: 157, r: 92, href: 'ny-fireworks-2027.html', dim: ['gold', 'champagne', 'ice'], plans: [] }
  ];

  var COLORS = {
    gold:      [255, 202, 105],
    champagne: [255, 230, 180],
    white:     [255, 246, 228],
    amber:     [255, 158, 72],
    coral:     [255, 118, 92],
    crimson:   [255, 84, 84],
    rose:      [255, 120, 155],
    magenta:   [255, 105, 185],
    pink:      [255, 152, 190],
    violet:    [190, 145, 255],
    cyan:      [105, 225, 255],
    teal:      [100, 245, 210],
    jade:      [150, 248, 208],
    ice:       [182, 232, 255],
    silver:    [228, 240, 255],
    peach:     [255, 188, 142]
  };

  /* =====================================================================
     1. 工具函数
     ===================================================================== */
  function clamp(v, a, b) { return Math.max(a, Math.min(b, v)); }
  function lerp(a, b, t) { return a + (b - a) * t; }
  function rand(a, b) { if (a === undefined) return Math.random(); if (b === undefined) return Math.random() * a; return a + Math.random() * (b - a); }
  function pick(arr) { return arr[(Math.random() * arr.length) | 0]; }
  function rgbStr(c) { return 'rgb(' + c[0] + ',' + c[1] + ',' + c[2] + ')'; }
  function rgba(c, a) { return 'rgba(' + c[0] + ',' + c[1] + ',' + c[2] + ',' + a + ')'; }
  function easeOutCubic(t) { return 1 - Math.pow(1 - t, 3); }

  function hslToRgb(h, s, l) {
    h = ((h % 360) + 360) % 360;
    var c = (1 - Math.abs(2 * l - 1)) * s;
    var x = c * (1 - Math.abs(((h / 60) % 2) - 1));
    var m = l - c / 2;
    var r = 0, g = 0, b = 0;
    if (h < 60) { r = c; g = x; }
    else if (h < 120) { r = x; g = c; }
    else if (h < 180) { g = c; b = x; }
    else if (h < 240) { g = x; b = c; }
    else if (h < 300) { r = x; b = c; }
    else { r = c; b = x; }
    return [Math.round((r + m) * 255), Math.round((g + m) * 255), Math.round((b + m) * 255)];
  }

  function colorList(c) {
    var names = Array.isArray(c) ? c : [c];
    return names.map(function (n) { return COLORS[n] || COLORS.gold; });
  }

  /* =====================================================================
     2. 运行状态
     ===================================================================== */
  var host = null;           // .pet-scene 元素
  var canvas = null;
  var ctx = null;
  var hotsEl = null;         // 热区层：每个背景烟花的透明圆形按钮
  var hotBtns = [];
  var ro = null;
  var W = 0, H = 0, dpr = 1;
  var posSpec = { x: 0.5, y: 0.2 };
  var layout = { S: 0.78, Q: 0.75, maxSparks: 1400 };
  var particles = [];
  var rockets = [];
  var flashes = [];
  var running = false;
  var raf = 0;
  var lastTs = 0;
  var simNow = 0;
  var lastType = '';
  var spotSeq = {};
  var winResizeBound = false;
  var visBound = false;

  function activeNow() {
    return (typeof window.__nyNow === 'number') ? window.__nyNow : Date.now();
  }
  function inWindow() {
    var t = activeNow();
    return t >= WIN_START && t < WIN_END;
  }
  function hasContent() {
    return particles.length > 0 || rockets.length > 0 || flashes.length > 0;
  }

  /* =====================================================================
     3. 发光贴图与拖尾（同独立页）
     ===================================================================== */
  var glowCache = {};
  function glowSprite(color) {
    var key = color.join(',');
    var sprite = glowCache[key];
    if (sprite) return sprite;
    sprite = document.createElement('canvas');
    sprite.width = sprite.height = 64;
    var c = sprite.getContext('2d');
    var g = c.createRadialGradient(32, 32, 0, 32, 32, 32);
    g.addColorStop(0, 'rgba(255,255,255,0.92)');
    g.addColorStop(0.07, 'rgba(255,255,255,0.82)');
    g.addColorStop(0.17, rgba(color, 0.88));
    g.addColorStop(0.40, rgba(color, 0.34));
    g.addColorStop(0.72, rgba(color, 0.085));
    g.addColorStop(1, rgba(color, 0));
    c.fillStyle = g;
    c.fillRect(0, 0, 64, 64);
    glowCache[key] = sprite;
    return sprite;
  }
  function drawGlow(c, x, y, radius, color, alpha) {
    if (alpha <= 0.004 || radius <= 0) return;
    c.globalAlpha = Math.min(1, alpha);
    c.drawImage(glowSprite(color), x - radius, y - radius, radius * 2, radius * 2);
  }
  function strokeTrail(c, trail, x, y, css, width, alpha) {
    var n = trail.length;
    if (!n) return;
    c.strokeStyle = css;
    c.lineCap = 'round';
    var px = trail[0][0], py = trail[0][1];
    for (var i = 1; i < n; i++) {
      var f = i / n;
      c.globalAlpha = Math.min(1, alpha * f * f);
      c.lineWidth = Math.max(0.4, width * (0.3 + 0.7 * f));
      c.beginPath();
      c.moveTo(px, py);
      c.lineTo(trail[i][0], trail[i][1]);
      c.stroke();
      px = trail[i][0];
      py = trail[i][1];
    }
    c.globalAlpha = Math.min(1, alpha);
    c.lineWidth = width;
    c.beginPath();
    c.moveTo(px, py);
    c.lineTo(x, y);
    c.stroke();
  }
  function pushTrail(p, dt) {
    p.trailClock += dt;
    if (p.trailClock < p.trailEvery) return;
    p.trailClock = 0;
    p.trail.push([p.x, p.y]);
    if (p.trail.length > p.trailMax) p.trail.shift();
  }

  /* =====================================================================
     4. 粒子 / 闪光 / 分裂
     ===================================================================== */
  function addSpark(o) {
    if (particles.length >= layout.maxSparks) return null;
    o.age = 0;
    o.css = rgbStr(o.color);
    if (o.alpha === undefined) o.alpha = 1;
    if (o.fadePow === undefined) o.fadePow = 1.35;
    if (o.twinkle === undefined) o.twinkle = 0;
    if (o.twPhase === undefined) o.twPhase = rand(TAU);
    if (o.twSpeed === undefined) o.twSpeed = rand(9, 22);
    if (o.trailMax === undefined) o.trailMax = 0;
    if (o.trailEvery === undefined) o.trailEvery = 0.04;
    if (o.trailWidth === undefined) o.trailWidth = o.size * 0.8;
    o.trailClock = 0;
    o.trail = o.trailMax > 0 ? [] : null;
    particles.push(o);
    return o;
  }

  function addFlash(x, y, radius, color, alpha) {
    if (alpha === undefined) alpha = 0.7;
    flashes.push({ x: x, y: y, age: 0, life: 0.3, radius: radius, color: color, alpha: alpha });
  }

  /* 分裂：在原引擎基础上支持 spread（扇形）、follow（沿父粒子速度方向）、inherit（继承速度）、
     以及给子粒子挂下一级 split（火树银花：树干 → 枝条 → 银花）。 */
  function fireSplit(p, sp) {
    var baseDir = sp.follow ? Math.atan2(p.vy, p.vx) : (sp.rot === undefined ? 0 : sp.rot);
    var k = Math.max(1, sp.k | 0);
    for (var j = 0; j < k; j++) {
      var a;
      if (sp.spread === undefined) a = baseDir + (j / k) * TAU + rand(-0.16, 0.16);
      else a = baseDir + (k === 1 ? 0 : (j / (k - 1) - 0.5) * sp.spread) + rand(-0.07, 0.07);
      var v = sp.speed * (0.85 + Math.random() * 0.3);
      var inh = sp.inherit || 0;
      var child = {
        x: p.x, y: p.y,
        vx: p.vx * inh + Math.cos(a) * v,
        vy: p.vy * inh + Math.sin(a) * v,
        drag: sp.drag === undefined ? 2.1 : sp.drag,
        gravity: sp.gravity === undefined ? 26 : sp.gravity,
        life: sp.life + Math.random() * (sp.lifeVar === undefined ? 0.35 : sp.lifeVar),
        size: sp.size * (0.85 + Math.random() * 0.3),
        color: pick(sp.cols),
        alpha: sp.alpha === undefined ? 0.92 : sp.alpha,
        twinkle: sp.twinkle === undefined ? 0.45 : sp.twinkle,
        twSpeed: sp.twSpeed ? rand(sp.twSpeed[0], sp.twSpeed[1]) : undefined,
        fadePow: sp.fadePow === undefined ? 1.3 : sp.fadePow,
        trailMax: sp.trailMax === undefined ? 4 : sp.trailMax,
        trailEvery: sp.trailEvery || 0.03,
        trailWidth: sp.trailWidth === undefined ? 1.2 * layout.S : sp.trailWidth
      };
      if (sp.split) {
        if (sp.splitAtVar) {
          var sp2 = {};
          for (var kk in sp.split) if (Object.prototype.hasOwnProperty.call(sp.split, kk)) sp2[kk] = sp.split[kk];
          sp2.at = sp.split.at + rand(-sp.splitAtVar, sp.splitAtVar);
          child.split = sp2;
        } else {
          child.split = sp.split;
        }
      }
      addSpark(child);
    }
    addFlash(p.x, p.y, sp.flashR || 18, pick(sp.flashCols || sp.cols), sp.flashAlpha === undefined ? 0.4 : sp.flashAlpha);
  }

  function updateParticles(dt) {
    for (var i = particles.length - 1; i >= 0; i--) {
      var p = particles[i];
      p.age += dt;
      if (p.age >= p.life) {
        particles[i] = particles[particles.length - 1];
        particles.pop();
        continue;
      }
      var f = Math.exp(-p.drag * dt);
      p.vx *= f;
      p.vy = p.vy * f + p.gravity * dt;
      p.x += p.vx * dt;
      p.y += p.vy * dt;
      if (p.trail) pushTrail(p, dt);
      /* 持续发射器（火树银花的主干沿路甩出枝条） */
      if (p.emit) {
        if (p.emitClock === undefined) p.emitClock = 0;
        if (p.age >= p.emit.start) {
          p.emitClock += dt;
          while (p.emitClock >= p.emit.every && p.age <= p.emit.end + p.emit.every) {
            p.emitClock -= p.emit.every;
            p.emit.n = (p.emit.n || 0) + 1;
            p.emit.fn(p, p.emit.n);
          }
        }
      }
      if (p.split && !p.splitDone && p.age >= p.split.at) {
        p.splitDone = true;
        fireSplit(p, p.split);
      }
    }
  }

  function updateFlashes(dt) {
    for (var i = flashes.length - 1; i >= 0; i--) {
      var f = flashes[i];
      f.age += dt;
      if (f.age >= f.life) {
        flashes[i] = flashes[flashes.length - 1];
        flashes.pop();
      }
    }
  }

  function drawSpark(c, p) {
    var t = p.age / p.life;
    var a = p.alpha * Math.pow(Math.max(0, 1 - t), p.fadePow);
    if (p.twinkle > 0 && t > 0.22) {
      var tw = 0.5 + 0.5 * Math.sin(p.twPhase + p.age * p.twSpeed);
      a *= 1 - p.twinkle * (1 - tw * tw);
    }
    if (a <= 0.006) return;
    if (p.trail && p.trail.length > 1) {
      strokeTrail(c, p.trail, p.x, p.y, p.css, p.trailWidth, a * 0.68);
    }
    drawGlow(c, p.x, p.y, p.size * 4.0, p.color, a);
  }

  /* =====================================================================
     5. 烟花造型（独立页原版十种）
     ===================================================================== */
  function burstPeony(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 100 : o.radius) * S * 1.16;
    var drag = o.drag === undefined ? 2.05 : o.drag;
    var count = Math.round((o.count === undefined ? 105 : o.count) * Q * 1.08);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || 'gold');
    var life = o.life === undefined ? 1.9 : o.life;
    var twk = o.twinkle === undefined ? 0.28 : o.twinkle;
    var shell = o.shell === undefined ? 0.36 : o.shell;
    for (var i = 0; i < n; i++) {
      var a = Math.random() * TAU;
      var edge = shell + (1 - shell) * Math.sqrt(Math.random());
      var sp = R * drag * edge * (0.86 + Math.random() * 0.16);
      var tone = o.rainbow ? hslToRgb((a / TAU) * 360 + 170 + (o.rainbow === true ? 0 : o.rainbow), 0.95, 0.62) : pick(cols);
      addSpark({
        x: x, y: y, vx: Math.cos(a) * sp, vy: Math.sin(a) * sp,
        drag: drag, gravity: (o.gravity === undefined ? 30 : o.gravity) * S,
        life: life + Math.random() * 0.65,
        size: (o.size === undefined ? 1.85 : o.size) * S * (0.72 + Math.random() * 0.55),
        color: tone, alpha: 0.86,
        twinkle: Math.random() < twk ? 0.45 + Math.random() * 0.45 : 0,
        trailMax: o.trailMax || 0, trailEvery: 0.035, trailWidth: 1.5 * S, fadePow: 1.35
      });
    }
    addFlash(x, y, R * 1.25, o.rainbow ? COLORS.white : pick(cols), 0.55);
    if (o.inner) {
      burstPeony(x, y, {
        radius: (o.radius === undefined ? 100 : o.radius) * 0.44 * 1.16,
        count: (o.count === undefined ? 105 : o.count) * 0.42 * 1.08,
        color: o.inner, life: 1.35, twinkle: 0.35, shell: 0.55,
        size: (o.size === undefined ? 1.85 : o.size) * 0.86,
        drag: 2.3, gravity: o.gravity === undefined ? 30 : o.gravity
      });
    }
  }

  function burstChrys(x, y, o) {
    burstPeony(x, y, Object.assign({}, o, {
      drag: o.drag === undefined ? 1.65 : o.drag,
      gravity: o.gravity === undefined ? 40 : o.gravity,
      trailMax: o.trailMax || 5,
      life: o.life === undefined ? 2.05 : o.life,
      twinkle: o.twinkle === undefined ? 0.36 : o.twinkle,
      size: o.size === undefined ? 1.75 : o.size,
      shell: o.shell === undefined ? 0.45 : o.shell
    }));
  }

  function burstRing(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 95 : o.radius) * S * 1.14;
    var drag = o.drag === undefined ? 1.95 : o.drag;
    var count = Math.round((o.count === undefined ? 84 : o.count) * Q * 1.06);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || 'cyan');
    var squash = o.squash === undefined ? 1 : o.squash;
    for (var i = 0; i < n; i++) {
      var a = (i / Math.max(1, n)) * TAU + rand(-0.016, 0.016);
      var sp = R * drag * (0.955 + Math.random() * 0.07);
      addSpark({
        x: x, y: y, vx: Math.cos(a) * sp, vy: Math.sin(a) * sp * squash,
        drag: drag, gravity: (o.gravity === undefined ? 10 : o.gravity) * S,
        life: 1.75 + Math.random() * 0.55,
        size: (o.size === undefined ? 1.85 : o.size) * S * (0.85 + Math.random() * 0.35),
        color: pick(cols), alpha: 0.9,
        twinkle: Math.random() < 0.42 ? 0.4 + Math.random() * 0.4 : 0, fadePow: 1.5
      });
    }
    addFlash(x, y, R * 1.1, pick(cols), 0.45);
  }

  function burstWillow(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 140 : o.radius) * S * 1.15;
    var drag = o.drag === undefined ? 1.12 : o.drag;
    var count = Math.round((o.count === undefined ? 92 : o.count) * Q * 1.06);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || 'gold');
    for (var i = 0; i < n; i++) {
      var a = Math.random() * TAU;
      var edge = 0.5 + 0.5 * Math.sqrt(Math.random());
      var sp = R * drag * 1.02 * edge * (0.86 + Math.random() * 0.2);
      addSpark({
        x: x, y: y, vx: Math.cos(a) * sp, vy: Math.sin(a) * sp - 12 * S,
        drag: drag, gravity: (o.gravity === undefined ? 66 : o.gravity) * S,
        life: 2.65 + Math.random() * 1.15,
        size: (o.size === undefined ? 1.6 : o.size) * S * (0.8 + Math.random() * 0.4),
        color: pick(cols), alpha: 0.88,
        twinkle: Math.random() < (o.twinkle === undefined ? 0.35 : o.twinkle) ? 0.45 + Math.random() * 0.45 : 0,
        trailMax: 12, trailEvery: 0.048, trailWidth: 1.35 * S, fadePow: 1.1
      });
    }
    addFlash(x, y, R * 1.2, pick(cols), 0.52);
  }

  function burstHeart(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 100 : o.radius) * S * 1.14;
    var drag = o.drag === undefined ? 2.0 : o.drag;
    var count = Math.round((o.count === undefined ? 120 : o.count) * Q * 1.08);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || 'rose');
    for (var i = 0; i < n; i++) {
      var t = (i / Math.max(1, n)) * TAU + rand(-0.012, 0.012);
      var st = Math.sin(t);
      var hx = 16 * st * st * st;
      var hy = 2.54 - (13 * Math.cos(t) - 5 * Math.cos(2 * t) - 2 * Math.cos(3 * t) - Math.cos(4 * t));
      var k = i % 7 === 0 ? 0.68 + Math.random() * 0.24 : 1;
      var tx = (hx / 16) * R * k;
      var ty = (hy / 16) * R * k;
      addSpark({
        x: x, y: y, vx: tx * drag / 0.9, vy: ty * drag / 0.9,
        drag: drag, gravity: (o.gravity === undefined ? 9 : o.gravity) * S,
        life: (o.life === undefined ? 2.35 : o.life) + Math.random() * 0.55,
        size: (o.size === undefined ? 1.85 : o.size) * S * (0.8 + Math.random() * 0.4),
        color: pick(cols), alpha: 0.88,
        twinkle: Math.random() < (o.twinkle === undefined ? 0.35 : o.twinkle) ? 0.45 + Math.random() * 0.45 : 0,
        trailMax: o.trailMax || 0, trailEvery: 0.035, trailWidth: 1.4 * S, fadePow: 1.45
      });
    }
    addFlash(x, y, R * 1.1, pick(cols), 0.45);
  }

  function burstPalm(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 130 : o.radius) * S * 1.12;
    var drag = o.drag === undefined ? 1.22 : o.drag;
    var arms = o.arms === undefined ? 9 : o.arms;
    var per = Math.max(2, Math.round(8 * Q));
    var cols = colorList(o.color || 'gold');
    var room = layout.maxSparks - particles.length;
    var allowed = Math.min(arms * per, Math.max(0, room));
    var added = 0;
    for (var a = 0; a < arms && added < allowed; a++) {
      var ang = -Math.PI + ((a + 0.5) / arms) * Math.PI + rand(-0.06, 0.06);
      for (var j = 0; j < per && added < allowed; j++) {
        var frac = 0.55 + 0.45 * (j / Math.max(1, per - 1));
        var sp = R * drag * 1.02 * frac * (0.92 + Math.random() * 0.14);
        addSpark({
          x: x, y: y, vx: Math.cos(ang) * sp, vy: Math.sin(ang) * sp,
          drag: drag, gravity: (o.gravity === undefined ? 72 : o.gravity) * S,
          life: (o.life === undefined ? 2.6 : o.life) + Math.random() * 0.8,
          size: (o.size === undefined ? 1.8 : o.size) * S * (0.8 + Math.random() * 0.4),
          color: pick(cols), alpha: 0.88,
          twinkle: Math.random() < 0.4 ? 0.45 + Math.random() * 0.4 : 0,
          trailMax: 12, trailEvery: 0.045, trailWidth: 1.55 * S, fadePow: 1.1
        });
        added++;
      }
    }
    addFlash(x, y, R * 1.2, pick(cols), 0.55);
  }

  function burstStar(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 100 : o.radius) * S * 1.12;
    var drag = o.drag === undefined ? 2.0 : o.drag;
    var count = Math.round((o.count === undefined ? 112 : o.count) * Q * 1.06);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || 'gold');
    var rot = -Math.PI / 2;
    var verts = [];
    for (var k = 0; k < 10; k++) {
      var rr = k % 2 === 0 ? 1 : 0.44;
      verts.push([Math.cos(rot + k * Math.PI / 5) * rr * R, Math.sin(rot + k * Math.PI / 5) * rr * R]);
    }
    var segLen = [];
    var perim = 0;
    for (k = 0; k < 10; k++) {
      var ax = verts[k][0], ay = verts[k][1], bx = verts[(k + 1) % 10][0], by = verts[(k + 1) % 10][1];
      var len = Math.hypot(bx - ax, by - ay);
      segLen.push(len);
      perim += len;
    }
    for (var i = 0; i < n; i++) {
      var tx, ty;
      if (i % 6 === 5) {
        var a = Math.random() * TAU, rr2 = Math.sqrt(Math.random()) * 0.5 * R;
        tx = Math.cos(a) * rr2;
        ty = Math.sin(a) * rr2;
      } else {
        var dist = (i / Math.max(1, n)) * perim;
        var kk = 0;
        while (kk < 9 && dist > segLen[kk]) { dist -= segLen[kk]; kk++; }
        var f = dist / segLen[kk];
        tx = lerp(verts[kk][0], verts[(kk + 1) % 10][0], f);
        ty = lerp(verts[kk][1], verts[(kk + 1) % 10][1], f);
      }
      addSpark({
        x: x, y: y, vx: tx * drag / 0.9, vy: ty * drag / 0.9,
        drag: drag, gravity: (o.gravity === undefined ? 9 : o.gravity) * S,
        life: (o.life === undefined ? 2.0 : o.life) + Math.random() * 0.5,
        size: (o.size === undefined ? 1.85 : o.size) * S * (0.8 + Math.random() * 0.4),
        color: pick(cols), alpha: 0.9,
        twinkle: Math.random() < (o.twinkle === undefined ? 0.35 : o.twinkle) ? 0.45 + Math.random() * 0.45 : 0,
        trailMax: o.trailMax || 0, trailEvery: 0.035, trailWidth: 1.4 * S, fadePow: 1.45
      });
    }
    addFlash(x, y, R * 1.1, pick(cols), 0.45);
  }

  function burstSpiral(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 110 : o.radius) * S * 1.14;
    var drag = o.drag === undefined ? 1.7 : o.drag;
    var arms = o.arms === undefined ? 3 : Math.max(2, o.arms);
    var count = Math.round((o.count === undefined ? 96 : o.count) * Q * 1.06);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || 'cyan');
    var spin = o.spin === undefined ? 2.4 : o.spin;
    var base = o.rot === undefined ? -Math.PI / 2 : o.rot;
    for (var i = 0; i < n; i++) {
      var arm = i % arms;
      var f = Math.pow(i / Math.max(1, n), 0.72);
      var rr = 0.12 + 0.88 * f;
      var ang = base + (arm / arms) * TAU + spin * Math.pow(f, 0.85) + rand(-0.03, 0.03);
      var sp = R * drag * rr * (0.95 + Math.random() * 0.1);
      var tone = o.rainbow ? hslToRgb(((arm / arms) * 300 + f * 60 + 180) % 360, 0.95, 0.66) : pick(cols);
      addSpark({
        x: x, y: y, vx: Math.cos(ang) * sp, vy: Math.sin(ang) * sp,
        drag: drag, gravity: (o.gravity === undefined ? 22 : o.gravity) * S,
        life: (o.life === undefined ? 1.85 : o.life) + Math.random() * 0.55,
        size: (o.size === undefined ? 1.75 : o.size) * S * (0.78 + Math.random() * 0.42),
        color: tone, alpha: 0.88,
        twinkle: Math.random() < (o.twinkle === undefined ? 0.32 : o.twinkle) ? 0.45 + Math.random() * 0.4 : 0,
        trailMax: o.trailMax || 3, trailEvery: 0.035, trailWidth: 1.3 * S, fadePow: 1.35
      });
    }
    addFlash(x, y, R * 0.9, o.rainbow ? COLORS.white : pick(cols), 0.45);
  }

  function burstStrobe(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 95 : o.radius) * S * 1.1;
    var drag = o.drag === undefined ? 2.6 : o.drag;
    var count = Math.round((o.count === undefined ? 130 : o.count) * Q * 1.05);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || ['white', 'champagne', 'gold']);
    for (var i = 0; i < n; i++) {
      var a = Math.random() * TAU;
      var rr = Math.pow(Math.random(), 0.6);
      var sp = R * drag * rr * (0.9 + Math.random() * 0.16);
      addSpark({
        x: x, y: y, vx: Math.cos(a) * sp, vy: Math.sin(a) * sp,
        drag: drag, gravity: (o.gravity === undefined ? 16 : o.gravity) * S,
        life: (o.life === undefined ? 1.5 : o.life) + Math.random() * 0.9,
        size: (o.size === undefined ? 1.5 : o.size) * S * (0.75 + Math.random() * 0.5),
        color: pick(cols), alpha: 0.95, twinkle: 0.94, twSpeed: rand(26, 44), fadePow: 1.1
      });
    }
    addFlash(x, y, R * 1.15, pick(cols), 0.42);
  }

  function burstCrossette(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 110 : o.radius) * S * 1.14;
    var drag = o.drag === undefined ? 1.55 : o.drag;
    var count = Math.round((o.count === undefined ? 11 : o.count) * Q * 1.05);
    var room = layout.maxSparks - particles.length;
    var n = Math.min(count, Math.max(0, room));
    var cols = colorList(o.color || 'gold');
    var cols2 = colorList(o.inner || o.color || 'champagne');
    var splitAt = o.splitAt === undefined ? 0.42 : o.splitAt;
    var pieces = o.pieces || 4;
    for (var i = 0; i < n; i++) {
      var a = (i / Math.max(1, n)) * TAU + rand(-0.05, 0.05);
      var sp = R * drag * (0.92 + Math.random() * 0.12);
      addSpark({
        x: x, y: y + rand(-2, 2), vx: Math.cos(a) * sp, vy: Math.sin(a) * sp,
        drag: drag, gravity: (o.gravity === undefined ? 26 : o.gravity) * S,
        life: splitAt + 0.16,
        size: (o.size === undefined ? 2.3 : o.size) * S,
        color: pick(cols), alpha: 0.95,
        trailMax: 8, trailEvery: 0.028, trailWidth: 1.9 * S, fadePow: 0.6,
        split: {
          at: splitAt + rand(-0.03, 0.04), k: pieces, rot: a + Math.PI / 4,
          speed: R * drag * 0.58, cols: cols2, size: 1.85 * S, life: 0.95,
          gravity: (o.gravity === undefined ? 26 : o.gravity) * S, flashR: R * 0.18
        }
      });
    }
    addFlash(x, y, R * 1.1, pick(cols), 0.5);
  }

  /* =====================================================================
     6. 新增造型：火树银花
     ---------------------------------------------------------------------
     金色主干向上抽出 → 顶部散成扇形枝条（仍带长拖尾）→ 每条枝头绽开一簇
     银白偏冷的小花，受重力缓缓垂落、高频闪烁。三级 split 全部由
     fireSplit 的空间位置 + 继承速度自动衔接，不需要预定动画时间轴。
     ===================================================================== */
  function burstFireTree(x, y, o) {
    var S = layout.S, Q = layout.Q;
    var R = (o.radius === undefined ? 150 : o.radius) * S;
    var rootY = y + R * 0.04;
    var gold = colorList(o.color || ['gold', 'amber', 'champagne']);
    var silver = colorList(o.silver || ['white', 'silver', 'ice', 'white']);
    addFlash(x, rootY, R * 0.9, COLORS.gold, 0.5);
    addFlash(x, rootY, R * 0.42, COLORS.white, 0.6);

    /* 树根喷出的金色小火星 */
    var baseN = Math.round(30 * Q);
    for (var i = 0; i < baseN; i++) {
      var a = -Math.PI / 2 + rand(-0.95, 0.95);
      var sp = R * (1.25 + Math.random() * 0.85);
      addSpark({
        x: x + rand(-R * 0.05, R * 0.05), y: rootY,
        vx: Math.cos(a) * sp, vy: Math.sin(a) * sp,
        drag: 2.0, gravity: 46 * S,
        life: rand(0.55, 1.05),
        size: rand(1.05, 1.7) * S, color: pick(gold), alpha: 0.95,
        trailMax: 6, trailEvery: 0.03, trailWidth: 1.2 * S,
        twinkle: 0.55, fadePow: 1.15
      });
    }

    /* 银花：每条金色枝条飞到半途就绽开一簇银白小花（只舍不沾地，缓缓垂落、高频闪烁） */
    function blossomSpec() {
      return {
        at: 0.25 + rand(0, 0.11), follow: true, spread: 2.05, k: 6,
        speed: R * (0.78 + Math.random() * 0.3), inherit: 0.42,
        drag: 0.86, gravity: 132 * S, life: 1.15, lifeVar: 0.9,
        size: 2.8 * S, cols: silver, alpha: 1, twinkle: 0.84,
        twSpeed: [24, 42], fadePow: 0.9,
        trailMax: 10, trailEvery: 0.03, trailWidth: 1.9 * S,
        flashR: R * 0.16, flashCols: silver, flashAlpha: 0.72
      };
    }

    /* 枝条由主干沿路甩出：越靠下越水平、张得越开；越靠上越收拢 → 形成一棵向下垂落的火树 */
    function emitBranch(p, n) {
      var side = (n % 2 === 1) ? 1 : -1;
      var prog = clamp((p.age - p.emit.start) / Math.max(0.001, p.emit.end - p.emit.start), 0, 1);
      var spread = lerp(1.52, 0.66, prog);
      var ang = -Math.PI / 2 + side * spread + rand(-0.06, 0.06);
      var spd = R * lerp(2.45, 1.4, prog) * (0.94 + Math.random() * 0.12);
      var b = {
        x: p.x, y: p.y,
        vx: p.vx * 0.05 + Math.cos(ang) * spd,
        vy: p.vy * 0.07 + Math.sin(ang) * spd,
        drag: 1.38, gravity: 86 * S,
        life: 1.24 + Math.random() * 0.26,
        size: 2.55 * S * (0.9 + Math.random() * 0.22),
        color: pick(gold), alpha: 1, twinkle: 0.2,
        fadePow: 0.88, trailMax: 14, trailEvery: 0.024, trailWidth: 2.3 * S,
        split: blossomSpec()
      };
      addSpark(b);
      addFlash(p.x, p.y, R * 0.05, COLORS.champagne, 0.22);
    }

    /* 火树主干：一根明亮金色光柱从树根直冲而上，沿途持续甩出左右枝条 */
    addSpark({
      x: x, y: rootY, vx: rand(-0.03, 0.03) * R, vy: R * (2.95 + rand(-0.08, 0.08)),
      drag: 1.85, gravity: 6 * S,
      life: 1.45, size: 3.9 * S, color: COLORS.white, alpha: 1, twinkle: 0,
      fadePow: 0.7, trailMax: 22, trailEvery: 0.015, trailWidth: 4.2 * S,
      emit: { start: 0.07, end: 0.68, every: 0.030, fn: emitBranch }
    });
    /* 主干两侧添两缕更细的金色副干，让树身更有层次 */
    for (var q = -1; q <= 1; q += 2) {
      addSpark({
        x: x + q * R * 0.035, y: rootY, vx: q * R * 0.14, vy: R * (2.7 + rand(-0.08, 0.08)),
        drag: 2.0, gravity: 8 * S,
        life: 0.9, size: 2.3 * S, color: COLORS.champagne, alpha: 0.95, twinkle: 0.2,
        fadePow: 1.05, trailMax: 10, trailEvery: 0.022, trailWidth: 2.2 * S
      });
    }

    /* 缓缓飘落的金色余烬 */
    var emberN = Math.round(20 * Q);
    for (var e = 0; e < emberN; e++) {
      var ea = -Math.PI / 2 + rand(-1.3, 1.3);
      var es = R * rand(0.5, 1.15);
      addSpark({
        x: x + rand(-R * 0.22, R * 0.22), y: rootY - R * rand(0.12, 0.45),
        vx: Math.cos(ea) * es, vy: Math.sin(ea) * es,
        drag: 1.7, gravity: 40 * S,
        life: rand(1.2, 2.15),
        size: rand(0.95, 1.5) * S, color: pick(gold), alpha: 0.86,
        twinkle: 0.85, fadePow: 1.05
      });
    }
  }

  /* =====================================================================
     7. 新增造型：多联爆炸
     ---------------------------------------------------------------------
     第一爆：金白核心 + 细光环；随后 7 枚子礼花（4 枚第一波、3 枚第二波）
     沿不同方向飞散，各自到达后依次炸开成牡丹 / 圆环 / 菊花 / 星尘 / 旋风 /
     五角星 / 十字裂变。子礼花用带延迟的 SkyRocket（air 模式）实现。
     ===================================================================== */
  function burstMulti(x, y, o) {
    var S = layout.S;
    var baseR = o.radius === undefined ? 104 : o.radius;
    var R = baseR * S * 1.12;
    var palNames = o.palette || ['gold', 'coral', 'cyan', 'rose', 'violet', 'champagne'];
    var pal = colorList(palNames);

    /* 主爆：核心 + 细环 */
    burstPeony(x, y, { radius: baseR * 0.46, count: 46, color: [palNames[0], 'white', 'champagne'], life: 1.05, drag: 2.25, size: 1.55, twinkle: 0.45, gravity: 12 });
    burstRing(x, y, { radius: baseR * 0.72, count: 40, color: [palNames[0], 'white'], squash: 0.92, gravity: 8, size: 1.45, life: 1.25 });
    addFlash(x, y, R * 1.45, COLORS.white, 0.62);
    addFlash(x, y, R * 1.15, pal[0], 0.55);

    function childSpec(type, c1, c2, small) {
      var k = small ? 0.92 : 1;
      switch (type) {
        case 'ring': return { type: 'ring', color: [c1, 'white'], radius: 46 * k, count: 42, squash: 0.85, life: 1.2, gravity: 12, size: 1.5 };
        case 'chrys': return { type: 'chrys', color: [c1, c2], radius: 48 * k, count: 46, life: 1.25, trailMax: 4, gravity: 28, size: 1.55 };
        case 'strobe': return { type: 'strobe', color: [c1, 'white', 'champagne'], radius: 42 * k, count: 54, life: 0.9, gravity: 12, size: 1.35 };
        case 'spiral': return { type: 'spiral', color: [c1, c2], radius: 44 * k, count: 44, arms: 2, trailMax: 3, life: 1.1, gravity: 18, size: 1.55 };
        case 'star': return { type: 'star', color: [c1, 'white', c2], radius: 42 * k, count: 54, life: 1.15, gravity: 10, size: 1.55 };
        case 'crossette': return { type: 'crossette', color: [c1, c2], inner: ['white', c2], radius: 44 * k, count: 5, pieces: 4, splitAt: 0.34, life: 1.5, gravity: 20, size: 1.9 };
        default: return { type: 'peony', color: [c1, c2], radius: 46 * k, count: 48, inner: c2, life: 1.15, gravity: 20, size: 1.6, twinkle: 0.45 };
      }
    }

    /* 第一波：4 枚，偏上下左右对角，飞行 0.28–0.36 秒 */
    var waveA = ['peony', 'ring', 'chrys', 'strobe'];
    for (var i = 0; i < 4; i++) {
      var ang = -Math.PI / 2 + (i / 4) * TAU + 0.62 + rand(-0.08, 0.08);
      var dist = R * rand(0.84, 1.02);
      var tx = clamp(x + Math.cos(ang) * dist, W * 0.05, W * 0.95);
      var ty = clamp(y + Math.sin(ang) * dist * 0.92, H * 0.10, H * 0.58);
      var c1 = pal[i % pal.length], c2 = pal[(i + 2) % pal.length];
      rockets.push(new SkyRocket(tx, ty, childSpec(waveA[i], palNames[i % palNames.length], palNames[(i + 2) % palNames.length], false), {
        fromX: x, fromY: y, duration: rand(0.27, 0.35), delay: 0.03 + i * 0.035,
        air: true, color: c1
      }));
    }
    /* 第二波：3 枚，更远一点，晚 0.12–0.2 秒出发 */
    var waveB = ['spiral', 'star', 'crossette'];
    for (var j = 0; j < 3; j++) {
      var ang2 = -Math.PI / 2 + (j / 3) * TAU + 2.05 + rand(-0.1, 0.1);
      var dist2 = R * rand(1.12, 1.32);
      var tx2 = clamp(x + Math.cos(ang2) * dist2, W * 0.05, W * 0.95);
      var ty2 = clamp(y + Math.sin(ang2) * dist2 * 0.9, H * 0.09, H * 0.56);
      var c3 = pal[(j + 1) % pal.length], c4 = pal[(j + 3) % pal.length];
      rockets.push(new SkyRocket(tx2, ty2, childSpec(waveB[j], palNames[(j + 1) % palNames.length], palNames[(j + 3) % palNames.length], true), {
        fromX: x, fromY: y, duration: rand(0.38, 0.48), delay: 0.16 + j * 0.05,
        air: true, color: c3
      }));
    }
  }

  function explode(spec, x, y) {
    switch (spec.type) {
      case 'peony': burstPeony(x, y, spec); break;
      case 'chrys': burstChrys(x, y, spec); break;
      case 'ring': burstRing(x, y, spec); break;
      case 'willow': burstWillow(x, y, spec); break;
      case 'heart': burstHeart(x, y, spec); break;
      case 'palm': burstPalm(x, y, spec); break;
      case 'star': burstStar(x, y, spec); break;
      case 'spiral': burstSpiral(x, y, spec); break;
      case 'strobe': burstStrobe(x, y, spec); break;
      case 'crossette': burstCrossette(x, y, spec); break;
      case 'firetree': burstFireTree(x, y, spec); break;
      case 'multi': burstMulti(x, y, spec); break;
      default: burstPeony(x, y, spec); break;
    }
  }

  /* =====================================================================
     8. 升空礼花弹 / 空中子礼花
     ===================================================================== */
  function SkyRocket(toX, toY, spec, o) {
    o = o || {};
    this.spec = spec;
    this.air = !!o.air;
    this.delay = o.delay || 0;
    this.x0 = o.fromX !== undefined ? o.fromX : toX;
    this.y0 = o.fromY !== undefined ? o.fromY : H * 0.60;
    this.x1 = toX;
    this.y1 = toY;
    this.duration = o.duration || 0.58;
    this.t = 0;
    this.x = this.px = this.x0;
    this.y = this.py = this.y0;
    this.vx = 0;
    this.vy = 0;
    this.emitClock = 0;
    this.color = o.color || COLORS.champagne;
  }

  SkyRocket.prototype.update = function (dt) {
    if (this.delay > 0) {
      this.delay -= dt;
      return true;
    }
    var S = layout.S;
    this.px = this.x;
    this.py = this.y;
    this.t += dt;
    var u = Math.min(1, this.t / this.duration);
    var ey = 1 - Math.pow(1 - u, this.air ? 2.0 : 2.5);
    var nx = lerp(this.x0, this.x1, this.air ? ey : u);
    var ny = lerp(this.y0, this.y1, ey);
    this.vx = dt > 0 ? (nx - this.x) / dt : 0;
    this.vy = dt > 0 ? (ny - this.y) / dt : 0;
    this.x = nx;
    this.y = ny;

    /* 拖尾火星 */
    this.emitClock += dt;
    var step = this.air ? 0.0065 : 0.0085;
    while (this.emitClock >= step) {
      this.emitClock -= step;
      var c;
      if (this.air) c = Math.random() < 0.6 ? this.color : pick([COLORS.white, this.color, COLORS.gold]);
      else c = Math.random() < 0.55 ? COLORS.gold : (Math.random() < 0.5 ? COLORS.amber : COLORS.champagne);
      addSpark({
        x: this.x + rand(-1.3, 1.3) * S,
        y: this.y + rand(-0.5, 2.2) * S,
        vx: this.vx * 0.07 + rand(-16, 16) * S,
        vy: this.vy * 0.06 + rand(4, 36) * S,
        drag: 1.9, gravity: 26 * S,
        life: this.air ? rand(0.22, 0.5) : rand(0.28, 0.68),
        size: (this.air ? rand(0.8, 1.4) : rand(0.7, 1.3)) * S,
        color: c, alpha: rand(0.42, 0.86),
        twinkle: 0.4, fadePow: 1.2
      });
    }

    if (u >= 1) {
      explode(this.spec, this.x, this.y);
      return false;
    }
    return true;
  };

  SkyRocket.prototype.draw = function (c) {
    if (this.delay > 0) return;
    var S = layout.S;
    c.globalAlpha = 0.82;
    c.strokeStyle = rgbStr(this.color);
    c.lineWidth = (this.air ? 1.8 : 2.1) * S;
    c.lineCap = 'round';
    c.beginPath();
    c.moveTo(this.x - this.vx * 0.028, this.y - this.vy * 0.028);
    c.lineTo(this.x, this.y);
    c.stroke();
    drawGlow(c, this.x, this.y, (this.air ? 16 : 18) * S, this.color, 0.9);
    drawGlow(c, this.x, this.y, (this.air ? 6 : 7) * S, COLORS.white, 0.9);
  };

  /* =====================================================================
     9. 模拟与渲染循环
     ===================================================================== */
  function update(dt) {
    simNow += dt;
    for (var i = rockets.length - 1; i >= 0; i--) {
      if (!rockets[i].update(dt)) {
        rockets[i] = rockets[rockets.length - 1];
        rockets.pop();
      }
    }
    updateParticles(dt);
    updateFlashes(dt);
  }

  function render() {
    if (!ctx) return;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.globalCompositeOperation = 'source-over';
    ctx.globalAlpha = 1;
    ctx.clearRect(0, 0, W, H);
    ctx.globalCompositeOperation = 'lighter';
    ctx.globalAlpha = 1;
    var i;
    for (i = 0; i < flashes.length; i++) {
      var f = flashes[i];
      var ft = f.age / f.life;
      if (ft >= 1) continue;
      drawGlow(ctx, f.x, f.y, f.radius * (0.55 + 0.65 * easeOutCubic(ft)), f.color, f.alpha * Math.pow(1 - ft, 2.2));
    }
    for (i = 0; i < particles.length; i++) drawSpark(ctx, particles[i]);
    for (i = 0; i < rockets.length; i++) rockets[i].draw(ctx);
    ctx.globalAlpha = 1;
    ctx.globalCompositeOperation = 'source-over';
  }

  function tick(ts) {
    if (!running) return;
    if (!canvas || !canvas.isConnected || !canvas.offsetWidth || (typeof document !== 'undefined' && document.hidden)) {
      stopLoop();
      return;
    }
    raf = requestAnimationFrame(tick);
    if (!lastTs) lastTs = ts;
    var dt = Math.min(0.034, Math.max(0, (ts - lastTs) / 1000));
    lastTs = ts;
    if (dt <= 0) return;
    update(dt);
    render();
    if (!hasContent()) stopLoop();
  }

  function wake() {
    if (!ctx || running) return;
    if (typeof document !== 'undefined' && document.hidden) return;
    running = true;
    lastTs = 0;
    raf = requestAnimationFrame(tick);
  }

  function stopLoop() {
    running = false;
    lastTs = 0;
    if (raf) { cancelAnimationFrame(raf); raf = 0; }
  }

  function clearAll() {
    particles.length = 0;
    rockets.length = 0;
    flashes.length = 0;
    if (ctx) {
      ctx.setTransform(1, 0, 0, 1, 0, 0);
      ctx.clearRect(0, 0, canvas ? canvas.width : 0, canvas ? canvas.height : 0);
    }
  }

  /* =====================================================================
     10. 尺寸、坐标映射与点击
     ===================================================================== */
  function parsePos(pos) {
    var p = { x: 0.5, y: 0.2 };
    if (!pos) return p;
    var parts = String(pos).trim().split(/\s+/);
    function one(tok, fallback) {
      if (tok === 'left' || tok === 'top') return 0;
      if (tok === 'center') return 0.5;
      if (tok === 'right' || tok === 'bottom') return 1;
      if (/%$/.test(tok)) { var n = parseFloat(tok); return isFinite(n) ? clamp(n / 100, 0, 1) : fallback; }
      return fallback;
    }
    if (parts[0]) p.x = one(parts[0], 0.5);
    if (parts[1]) p.y = one(parts[1], 0.5);
    return p;
  }

  function resizeCanvas() {
    if (!canvas || !host) return;
    var r = host.getBoundingClientRect();
    var w = Math.round(r.width), h = Math.round(r.height);
    if (!w || !h) return;
    var ndpr = Math.min(window.devicePixelRatio || 1, 2);
    if (w === W && h === H && ndpr === dpr && canvas.width === Math.max(1, Math.round(w * ndpr))) return;
    W = w;
    H = h;
    dpr = ndpr;
    canvas.width = Math.max(1, Math.round(W * dpr));
    canvas.height = Math.max(1, Math.round(H * dpr));
    layout.S = clamp(Math.min(W, H) / 640, 0.62, 1.25);
    layout.Q = clamp(Math.sqrt((W * H) / (1100 * 760)), 0.58, 1.05);
    layout.maxSparks = Math.round(1500 * clamp(layout.Q, 0.68, 1));
    positionHotspots();
    render();
  }

  /* 背景图 cover 铺满 .pet-scene 后，原图坐标 → 场景内 CSS 坐标 */
  function coverMap() {
    var sc = Math.max(W / IMG_W, H / IMG_H);
    var dw = IMG_W * sc, dh = IMG_H * sc;
    return { sc: sc, ox: (W - dw) * posSpec.x, oy: (H - dh) * posSpec.y };
  }
  function imgToScene(ix, iy) {
    var m = coverMap();
    return { x: m.ox + ix * m.sc, y: m.oy + iy * m.sc, k: m.sc };
  }

  /* 透明热区按钮：按 cover 映射摆到背景图里画出来的烟花上。
     放在 .pet-scene 内 z-index 3（宠物层 2 之上、场景按钮 4 之下），
     这样即使宠物按钮的透明包围盒盖住了天空，点烟花仍然先命中热区。 */
  function positionHotspots() {
    if (!hotsEl) return;
    var m = coverMap();
    for (var i = 0; i < hotBtns.length && i < SPOTS.length; i++) {
      var s = SPOTS[i];
      var cx = m.ox + s.x * m.sc;
      var cy = m.oy + s.y * m.sc;
      var rr = s.r * m.sc * 1.02;
      var b = hotBtns[i];
      b.style.left = (cx - rr).toFixed(1) + 'px';
      b.style.top = (cy - rr).toFixed(1) + 'px';
      b.style.width = (rr * 2).toFixed(1) + 'px';
      b.style.height = (rr * 2).toFixed(1) + 'px';
    }
  }

  /* 解析点击位置对应的造型（连点循环） */
  function nextPlan(spot) {
    var n = spotSeq[spot.id] || 0;
    var plan = spot.plans[n % spot.plans.length];
    spotSeq[spot.id] = n + 1;
    return plan;
  }

  function planToSpec(plan) {
    var spec = {};
    for (var k in plan) if (Object.prototype.hasOwnProperty.call(plan, k)) spec[k] = plan[k];
    return spec;
  }

  /* v301：月亮热区 → 新标签页打开独立烟花秀页（不传 opener，防弹窗拦截需在 click 内同步调用） */
  function openShow(spot) {
    if (!spot || !spot.href || !inWindow()) return false;
    try { window.open(spot.href, '_blank', 'noopener,noreferrer'); } catch (e) {}
    return true;
  }

  function launchSpot(spot) {
    if (!spot || !spot.plans || !spot.plans.length) return null;
    if (!ctx || !W || !H) return null;
    if (!inWindow()) return null;
    var plan = nextPlan(spot);
    var spec = planToSpec(plan);
    var p = imgToScene(spot.x, spot.y);
    var cx = clamp(p.x, W * 0.10, W * 0.90);
    var cy = clamp(p.y, H * 0.11, H * 0.56);
    /* 火树银花要向上长出树冠：按落点离画面顶部的距离收一收尺寸，避免树顶被裁掉太多 */
    if (spec.type === 'firetree') {
      var maxBase = (cy + H * 0.06) / (0.78 * layout.S);
      spec.radius = Math.min(spec.radius === undefined ? 150 : spec.radius, Math.max(86, maxBase));
    }
    var fromX = clamp(cx + rand(-W * 0.035, W * 0.035), W * 0.06, W * 0.94);
    var fromY = H * 0.60;   // 背景图雪地地平线：礼花弹从村子前升起
    var dur = clamp(0.40 + ((fromY - cy) / H) * 0.55, 0.40, 0.72);
    var trailCol = COLORS.gold;
    if (spot.dim && COLORS[spot.dim[0]]) trailCol = COLORS[spot.dim[0]];
    if (spec.type === 'firetree') trailCol = COLORS.gold;
    rockets.push(new SkyRocket(cx, cy, spec, { fromX: fromX, fromY: fromY, duration: dur, color: trailCol }));
    addFlash(fromX, fromY, 16 * layout.S, COLORS.champagne, 0.32);
    lastType = spec.type;
    wake();
    return spec.type;
  }

  /* =====================================================================
     11. 挂载 / 卸载
     ===================================================================== */
  function ensureLayers(scene) {
    var cv = scene.querySelector('canvas.ny-fw-canvas');
    if (!cv) {
      cv = document.createElement('canvas');
      cv.className = 'ny-fw-canvas';
      cv.setAttribute('aria-hidden', 'true');
      scene.insertBefore(cv, scene.firstChild);
    }
    var hs = scene.querySelector('.ny-fw-hots');
    if (!hs) {
      hs = document.createElement('div');
      hs.className = 'ny-fw-hots';
      hs.setAttribute('aria-hidden', 'true');
      scene.appendChild(hs);
    }
    if (canvas !== cv || hotsEl !== hs) {
      canvas = cv;
      ctx = cv.getContext('2d');
      hotsEl = hs;
      W = 0; H = 0; dpr = 1;
      hotsEl.innerHTML = '';
      hotBtns = [];
      SPOTS.forEach(function (spot, idx) {
        var b = document.createElement('button');
        b.type = 'button';
        b.className = 'ny-fw-hot';
        b.setAttribute('aria-label', spot.href ? '看跨年烟花秀' : '放烟花');
        b.setAttribute('tabindex', '-1');
        b.setAttribute('data-fw', spot.id);
        b.addEventListener('click', function (e) {
          e.preventDefault();
          e.stopPropagation();
          if (!inWindow()) return;
          if (spot.href) { openShow(spot); return; }
          launchSpot(SPOTS[idx]);
        });
        hotsEl.appendChild(b);
        hotBtns.push(b);
      });
    }
  }

  function observeHost() {
    if (ro && host) {
      try { ro.disconnect(); ro.observe(host); } catch (e) {}
    }
  }

  function bindGlobal() {
    if (!winResizeBound) {
      winResizeBound = true;
      window.addEventListener('resize', function () {
        if (!host || !canvas) return;
        resizeCanvas();
        if (hasContent()) wake();
      });
    }
    if (!visBound && typeof document !== 'undefined') {
      visBound = true;
      document.addEventListener('visibilitychange', function () {
        if (document.hidden) { stopLoop(); return; }
        if (host && canvas && hasContent()) wake();
      });
    }
    if (!ro && typeof ResizeObserver !== 'undefined') {
      ro = new ResizeObserver(function () {
        if (!host || !canvas) return;
        resizeCanvas();
        if (hasContent()) wake();
      });
    }
  }

  function mount(scene, opts) {
    if (!scene || !inWindow()) {
      unmount(true);
      return false;
    }
    bindGlobal();
    if (host !== scene) {
      if (host) {
        if (ro) { try { ro.disconnect(); } catch (e) {} }
      }
      host = scene;
      posSpec = parsePos(opts && opts.pos);
      ensureLayers(scene);
      resizeCanvas();
      observeHost();
    } else if (!scene.querySelector('canvas.ny-fw-canvas') || !scene.querySelector('.ny-fw-hots')) {
      ensureLayers(scene);
      resizeCanvas();
    }
    if (hasContent()) wake();
    return true;
  }

  function unmount(clear) {
    if (ro) { try { ro.disconnect(); } catch (e) {} }
    stopLoop();
    if (clear !== false) clearAll();
    if (canvas && canvas.parentNode) {
      try { canvas.parentNode.removeChild(canvas); } catch (e) {}
    }
    if (hotsEl && hotsEl.parentNode) {
      try { hotsEl.parentNode.removeChild(hotsEl); } catch (e) {}
    }
    host = null;
    canvas = null;
    ctx = null;
    hotsEl = null;
    hotBtns = [];
    W = 0; H = 0;
  }

  /* =====================================================================
     12. 对外接口
     ===================================================================== */
  function trigger(spotIdOrIndex) {
    var s = null;
    if (typeof spotIdOrIndex === 'number') s = SPOTS[spotIdOrIndex] || null;
    else {
      for (var i = 0; i < SPOTS.length; i++) if (SPOTS[i].id === spotIdOrIndex) { s = SPOTS[i]; break; }
    }
    if (!s) return null;
    if (s.href) return openShow(s) ? s.href : null;
    if (!host) return null;
    return launchSpot(s);
  }

  /* 调试 / 截图：在画布归一化坐标（0..1）立刻放一枚指定造型，不经过升空 */
  function burst(type, nx, ny, opts) {
    if (!ctx || !W || !H) return false;
    var spec = planToSpec(opts || {});
    spec.type = type;
    if (type === 'firetree' && spec.radius === undefined) spec.radius = 132;
    if (type === 'multi' && spec.radius === undefined) spec.radius = 104;
    explode(spec, nx * W, ny * H);
    lastType = type;
    wake();
    return true;
  }

  function state() {
    var silver = 0, gold = 0, i, c;
    for (i = 0; i < particles.length; i++) {
      c = particles[i].color;
      if (!c) continue;
      if (c[2] >= c[0] + 6 && c[2] > 200) silver++;
      if (c[0] > c[2] + 30) gold++;
    }
    return {
      mounted: !!host,
      silverParticles: silver,
      goldParticles: gold,
      inWindow: inWindow(),
      running: running,
      w: W, h: H, dpr: dpr,
      particles: particles.length,
      rockets: rockets.length,
      flashes: flashes.length,
      lastType: lastType,
      spotSeq: JSON.parse(JSON.stringify(spotSeq)),
      spots: SPOTS.length,
      hotspots: hotBtns.length,
      maxSparks: layout.maxSparks
    };
  }

  window.NYFireworks = {
    mount: mount,
    unmount: unmount,
    inWindow: inWindow,
    trigger: trigger,
    burst: burst,
    state: state,
    SPOTS: SPOTS,
    WINDOW: { start: WIN_START, end: WIN_END }
  };
})();
