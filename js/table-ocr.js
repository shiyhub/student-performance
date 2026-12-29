/**
 * 表格拍照识别引擎（v211）
 * 针对「六组并排的成绩登记表」等规则表格照片：
 *   图像预处理（去阴影/二值化） → 倾斜校正（投影方差） → 投影法检测横竖网格线
 *   → 逐单元格切分（支持轻微透视/梯形） → 按列拼条带批量 OCR（本地 tesseract.js）
 *   → 名单约束纠错（Levenshtein） + 分数清洗 + 红字标记 → 结构化分组结果
 *
 * 依赖：window.Tesseract + js/vendor/tesseract/ 下的本地语言包（与 js/exam.js 共用）。
 * 对外只暴露 window.TableOCR，供 teacher.html / exam.js 调用；不直接访问数据库。
 */
(function () {
  'use strict';

  const TESS_DIR = 'js/vendor/tesseract/';
  const TESS_CORE = TESS_DIR + 'tesseract-core-simd.wasm.js';
  const GROUP_RE = /第\s*([一二三四五六七八九十\d]+)\s*组/;
  const HEADER_HINT_RE = /(单元|测试|考试|姓名|分数|科目|总分|成绩|组)/;

  let workerPromise = null;
  let cnWorkerPromise = null;

  function progress(opts, msg, pct) {
    if (opts && typeof opts.onProgress === 'function') opts.onProgress(msg, pct);
  }

  /* ---------- 图像工具 ---------- */
  function makeCanvas(w, h) {
    const c = document.createElement('canvas');
    c.width = Math.max(1, Math.round(w));
    c.height = Math.max(1, Math.round(h));
    return c;
  }

  async function loadImage(src) {
    if (src instanceof HTMLCanvasElement || src instanceof HTMLImageElement || src instanceof ImageBitmap) return src;
    if (src instanceof Blob || src instanceof File) {
      const url = URL.createObjectURL(src);
      try { return await loadImage(url); } finally { setTimeout(() => URL.revokeObjectURL(url), 3000); }
    }
    return new Promise((resolve, reject) => {
      const img = new Image();
      img.onload = () => resolve(img);
      img.onerror = () => reject(new Error('图片加载失败'));
      img.src = String(src);
    });
  }

  function imageToCanvas(img, maxDim) {
    const w0 = img.naturalWidth || img.width;
    const h0 = img.naturalHeight || img.height;
    const scale = Math.min(1, (maxDim || 2200) / Math.max(w0, h0));
    const c = makeCanvas(w0 * scale, h0 * scale);
    const ctx = c.getContext('2d', { willReadFrequently: true });
    ctx.fillStyle = '#fff';
    ctx.fillRect(0, 0, c.width, c.height);
    ctx.drawImage(img, 0, 0, c.width, c.height);
    return c;
  }

  function rotateCanvas(src, deg) {
    if (!deg) return src;
    const rad = deg * Math.PI / 180;
    const cw = src.width, ch = src.height;
    const bw = Math.ceil(Math.abs(cw * Math.cos(rad)) + Math.abs(ch * Math.sin(rad)));
    const bh = Math.ceil(Math.abs(cw * Math.sin(rad)) + Math.abs(ch * Math.cos(rad)));
    const c = makeCanvas(bw, bh);
    const ctx = c.getContext('2d', { willReadFrequently: true });
    ctx.fillStyle = '#fff';
    ctx.fillRect(0, 0, bw, bh);
    ctx.imageSmoothingEnabled = true;
    ctx.imageSmoothingQuality = 'high';
    ctx.translate(bw / 2, bh / 2);
    ctx.rotate(rad);
    ctx.drawImage(src, -cw / 2, -ch / 2);
    return c;
  }

  /** 灰度 + 背景归一化二值化（抑制拍照阴影/光照不均） */
  function binarize(src) {
    const w = src.width, h = src.height;
    const ctx = src.getContext('2d', { willReadFrequently: true });
    const data = ctx.getImageData(0, 0, w, h).data;
    const gray = new Uint8Array(w * h);
    for (let i = 0, p = 0; i < gray.length; i++, p += 4) {
      gray[i] = (data[p] * 77 + data[p + 1] * 150 + data[p + 2] * 29) >> 8;
    }
    // 用降采样再放大模拟大尺度背景亮度（Box blur 近似）
    const small = makeCanvas(Math.max(8, w >> 4), Math.max(8, h >> 4));
    const sctx = small.getContext('2d');
    const tmp = makeCanvas(small.width, small.height);
    const tctx = tmp.getContext('2d');
    const tmpImg = tctx.createImageData(small.width, small.height);
    const bw = small.width, bh = small.height;
    for (let y = 0; y < bh; y++) {
      const sy = Math.min(h - 1, Math.floor((y + 0.5) * h / bh));
      for (let x = 0; x < bw; x++) {
        const sx = Math.min(w - 1, Math.floor((x + 0.5) * w / bw));
        const g = gray[sy * w + sx];
        const p = (y * bw + x) * 4;
        tmpImg.data[p] = tmpImg.data[p + 1] = tmpImg.data[p + 2] = g;
        tmpImg.data[p + 3] = 255;
      }
    }
    tctx.putImageData(tmpImg, 0, 0);
    sctx.imageSmoothingEnabled = true;
    sctx.drawImage(tmp, 0, 0, bw, bh);
    const bgCanvas = makeCanvas(w, h);
    const bgctx = bgCanvas.getContext('2d', { willReadFrequently: true });
    bgctx.imageSmoothingEnabled = true;
    bgctx.drawImage(small, 0, 0, w, h);
    const bg = bgctx.getImageData(0, 0, w, h).data;

    // 归一化灰度 0..255：darkness = 255 * gray / bg（255 = 与背景同亮，0 = 全黑）
    const norm = new Uint8Array(w * h);
    const hist = new Uint32Array(256);
    for (let i = 0; i < norm.length; i++) {
      const b = Math.max(80, bg[i * 4]);
      const v = Math.min(255, Math.round(gray[i] * 255 / b));
      norm[i] = v;
      hist[v]++;
    }
    // Otsu 求阈值，限制在合理区间，防止纯空白图把噪点当线
    let total = norm.length, sum = 0;
    for (let t = 0; t < 256; t++) sum += t * hist[t];
    let sumB = 0, wB = 0, best = 0, thr = 168;
    for (let t = 0; t < 256; t++) {
      wB += hist[t];
      if (!wB) continue;
      const wF = total - wB;
      if (!wF) break;
      sumB += t * hist[t];
      const mB = sumB / wB, mF = (sum - sumB) / wF;
      const between = wB * wF * (mB - mF) * (mB - mF);
      if (between > best) { best = between; thr = t; }
    }
    thr = Math.max(118, Math.min(206, thr));
    const bin = new Uint8Array(w * h);
    for (let i = 0; i < norm.length; i++) bin[i] = norm[i] < thr ? 1 : 0;
    return { w, h, bin, gray, rgb: data, thr };
  }

  /** 一维闭运算：把拍照造成的短断裂线连起来 */
  function close1d(arr, radius) {
    const n = arr.length;
    const out = new Uint8Array(n);
    for (let i = 0; i < n; i++) {
      let hit = 0;
      const a = Math.max(0, i - radius), b = Math.min(n - 1, i + radius);
      for (let j = a; j <= b; j++) if (arr[j]) { hit = 1; break; }
      out[i] = hit;
    }
    const res = new Uint8Array(n);
    for (let i = 0; i < n; i++) {
      let all = 1;
      const a = Math.max(0, i - radius), b = Math.min(n - 1, i + radius);
      for (let j = a; j <= b; j++) if (!out[j]) { all = 0; break; }
      res[i] = all;
    }
    return res;
  }

  /** 从密度数组里找连续峰并聚类为线坐标（容许 1px 细线与拍照断线） */
  function linesFromDensity(density, threshold, minRun, mergeGap) {
    const raw = Array.from(density, v => v >= threshold ? 1 : 0);
    // 仅膨胀：把断线连起来，同时保留 1px 细线不被腐蚀掉
    const hit = new Uint8Array(raw.length);
    const r = 2;
    for (let i = 0; i < raw.length; i++) {
      let any = 0;
      const a = Math.max(0, i - r), b = Math.min(raw.length - 1, i + r);
      for (let j = a; j <= b; j++) if (raw[j]) { any = 1; break; }
      hit[i] = any;
    }
    const runs = [];
    let s = -1;
    for (let i = 0; i <= hit.length; i++) {
      const on = i < hit.length && hit[i] === 1;
      if (on && s < 0) s = i;
      else if (!on && s >= 0) {
        if (i - s >= Math.min(2, minRun || 2)) {
          let sw = 0, wsum = 0;
          for (let j = s; j < i; j++) { const w = density[j]; sw += j * w; wsum += w; }
          runs.push({ pos: wsum ? sw / wsum : (s + i - 1) / 2, start: s, end: i - 1, strength: wsum / (i - s) });
        }
        s = -1;
      }
    }
    // 合并过近的峰（粗线两侧边缘）
    const merged = [];
    for (const r of runs) {
      const last = merged[merged.length - 1];
      if (last && r.pos - last.pos <= (mergeGap || 8)) {
        last.end = r.end;
        last.pos = (last.pos + r.pos) / 2;
        last.strength = Math.max(last.strength, r.strength);
      } else merged.push(r);
    }
    return merged;
  }

  /** 投影分数：用于估计倾斜角（横线越水平，行密度平方和越大） */
  function skewScore(bin, w, h) {
    let score = 0;
    for (let y = 2; y < h - 2; y++) {
      let c = 0;
      const off = y * w;
      for (let x = 0; x < w; x++) c += bin[off + x];
      if (c > w * 0.25) score += c * c;
    }
    return score;
  }

  function deskew(src) {
    // 缩到 900px 内快速扫角
    const small = imageToCanvas(src, 900);
    const base = binarize(small);
    let bestAngle = 0, bestScore = -1;
    for (let a = -7; a <= 7; a += 0.5) {
      const r = rotateCanvas(small, a);
      const b = binarize(r);
      const s = skewScore(b.bin, b.w, b.h);
      if (s > bestScore) { bestScore = s; bestAngle = a; }
    }
    for (let a = bestAngle - 0.5; a <= bestAngle + 0.5; a += 0.1) {
      const r = rotateCanvas(small, a);
      const b = binarize(r);
      const s = skewScore(b.bin, b.w, b.h);
      if (s > bestScore) { bestScore = s; bestAngle = a; }
    }
    return { angle: Math.round(bestAngle * 10) / 10, canvas: Math.abs(bestAngle) < 0.15 ? src : rotateCanvas(src, bestAngle) };
  }

  /** 检测横向网格线 + 每个行带内的竖线（逐带检测可容忍轻微透视） */
  function detectGrid(bin) {
    const { w, h, gray } = bin;
    const rowDens = new Float32Array(h);
    const colDens = new Float32Array(w);
    for (let y = 0; y < h; y++) {
      let c = 0;
      for (let x = 0; x < w; x++) c += gray[y * w + x] < 150 ? 1 : 0;
      rowDens[y] = c / w;
    }
    for (let x = 0; x < w; x++) {
      let c = 0;
      for (let y = 0; y < h; y++) c += gray[y * w + x] < 150 ? 1 : 0;
      colDens[x] = c / h;
    }
    const maxRow = Math.max.apply(null, Array.from(rowDens));
    const hThr = Math.max(0.35, Math.min(0.75, maxRow * 0.58));
    const ys = linesFromDensity(rowDens, hThr, 12, 6).map(r => Math.round(r.pos));
    if (ys.length < 3) return null;

    // 在整体表格纵向范围内求全局竖线位置（用作每行的对齐参照）
    const y0 = ys[0], y1 = ys[ys.length - 1];
    const globalCol = new Float32Array(w);
    for (let x = 0; x < w; x++) {
      let c = 0;
      for (let y = y0; y <= y1; y++) c += gray[y * w + x] < 150 ? 1 : 0;
      globalCol[x] = c / (y1 - y0 + 1);
    }
    const globalX = linesFromDensity(globalCol, 0.45, 30, 6).map(r => Math.round(r.pos));

    const bands = [];
    for (let r = 0; r < ys.length - 1; r++) {
      const top = ys[r], bottom = ys[r + 1], bh = bottom - top;
      if (bh < 20) continue;
      const dens = new Float32Array(w);
      for (let x = 0; x < w; x++) {
        let c = 0;
        for (let y = top + 1; y < bottom; y++) c += gray[y * w + x] < 150 ? 1 : 0;
        dens[x] = c / (bh - 1);
      }
      let xs = linesFromDensity(dens, 0.65, Math.max(12, bh * 0.55), 6).map(o => Math.round(o.pos));
      // 若本行带检测到的竖线数与全局不一致，优先与全局网格对齐
      if (globalX.length >= 3 && (xs.length < 3 || Math.abs(xs.length - globalX.length) > 1)) {
        xs = globalX.slice();
      } else if (globalX.length >= 3 && xs.length === globalX.length) {
        xs = xs.map((v, i) => Math.abs(v - globalX[i]) <= 10 ? Math.round((v + globalX[i]) / 2) : v);
      }
      if (xs.length < 2) continue;
      bands.push({ y0: top, y1: bottom, xs });
    }
    if (bands.length < 2) return null;
    return { ys, globalX, bands };
  }

  /* ---------- Tesseract worker（与 exam.js 同款本地配置） ---------- */
  function getWorker() {
    if (workerPromise) return workerPromise;
    workerPromise = (async () => {
      if (!window.Tesseract) throw new Error('OCR 组件未加载');
      const worker = await window.Tesseract.createWorker('chi_sim+eng', 1, {
        workerPath: TESS_DIR + 'worker.min.js',
        corePath: TESS_CORE,
        langPath: TESS_DIR,
        gzip: true
      });
      await worker.setParameters({ tessedit_pageseg_mode: '6' });
      return worker;
    })().catch(err => { workerPromise = null; throw err; });
    return workerPromise;
  }

  /** 中文单语 worker：姓名格只允许输出汉字，避免 chi_sim+eng 把「杨/谢/卿」读成 WEE/EE */
  function getChineseWorker() {
    if (cnWorkerPromise) return cnWorkerPromise;
    cnWorkerPromise = (async () => {
      if (!window.Tesseract) throw new Error('OCR 组件未加载');
      const worker = await window.Tesseract.createWorker('chi_sim', 1, {
        workerPath: TESS_DIR + 'worker.min.js',
        corePath: TESS_CORE,
        langPath: TESS_DIR,
        gzip: true
      });
      await worker.setParameters({ tessedit_pageseg_mode: '7' });
      return worker;
    })().catch(err => { cnWorkerPromise = null; throw err; });
    return cnWorkerPromise;
  }

  function wordsOf(data) {
    if (data && Array.isArray(data.words) && data.words.length) return data.words;
    const out = [];
    (data && data.blocks || []).forEach(b => (b.lines || []).forEach(l => (l.words || []).forEach(w => out.push(w))));
    if (out.length) return out;
    (data && data.lines || []).forEach(l => (l.words || []).forEach(w => out.push(w)));
    return out;
  }

  /** 提取单元格：缩放增强 + 白边，避免裁到表格线；variant='bw' 输出高对比二值版 */
  function cellCanvas(src, r, c, ocrOpts) {
    ocrOpts = ocrOpts || {};
    const b = r.band;
    const insetX = Math.max(2, Math.min(6, (b.xs[c + 1] - b.xs[c]) * 0.035));
    const insetY = Math.max(2, Math.min(6, (b.y1 - b.y0) * 0.06));
    const sx = b.xs[c] + insetX, sy = b.y0 + insetY;
    const sw = Math.max(4, b.xs[c + 1] - b.xs[c] - insetX * 2);
    const sh = Math.max(4, b.y1 - b.y0 - insetY * 2);
    const targetH = ocrOpts.targetH || 72;
    const scale = ocrOpts.scale || Math.max(1.3, Math.min(2.6, targetH / sh));
    const pad = 20;
    const cw = Math.round(sw * scale) + pad * 2;
    const ch = Math.round(sh * scale) + pad * 2;
    const out = makeCanvas(cw, ch);
    const ctx = out.getContext('2d');
    ctx.fillStyle = '#fff';
    ctx.fillRect(0, 0, cw, ch);
    ctx.imageSmoothingEnabled = true;
    ctx.imageSmoothingQuality = 'high';
    ctx.drawImage(src, sx, sy, sw, sh, pad, pad, cw - pad * 2, ch - pad * 2);
    // 仅做温和灰度化：过度二值化会打碎汉字抗锯齿笔画，反而拉低中文识别率
    const img = ctx.getImageData(0, 0, cw, ch);
    const d = img.data;
    for (let i = 0; i < d.length; i += 4) {
      const g = (d[i] * 77 + d[i + 1] * 150 + d[i + 2] * 29) >> 8;
      const v = ocrOpts.variant === 'bw'
        ? (g < 165 ? 0 : 255)
        : Math.max(0, Math.min(255, (g - 128) * 1.12 + 128));
      d[i] = d[i + 1] = d[i + 2] = v;
    }
    ctx.putImageData(img, 0, 0);
    return out;
  }

  /** 单个单元格 OCR（PSM 7 单行），返回文本与置信度 */
  async function ocrOneCell(worker, src, r, c, isNumeric, variant) {
    if (!isNumeric) worker = await getChineseWorker();
    const canvas = cellCanvas(src, r, c, { scale: 2.2, variant });
    const params = { tessedit_pageseg_mode: '7' };
    if (isNumeric) params.tessedit_char_whitelist = '0123456789.。-/';
    await worker.setParameters(params);
    const { data } = await worker.recognize(await canvasToBlob(canvas));
    const words = wordsOf(data).filter(w => w && w.text && String(w.text).trim());
    const text = words.map(w => String(w.text).trim()).join('').replace(/\s+/g, '');
    const conf = words.length ? Math.round(words.reduce((a, w) => a + (Number(w.confidence) || 0), 0) / words.length) : 0;
    return { text, conf, raw: String(data.text || '').trim() };
  }

  function cellHasInk(src, r, c) {
    const b = r.band;
    const x0 = b.xs[c] + 5, x1 = b.xs[c + 1] - 5;
    const y0 = b.y0 + 5, y1 = b.y1 - 5;
    if (x1 <= x0 || y1 <= y0) return false;
    const ctx = src.getContext('2d', { willReadFrequently: true });
    const d = ctx.getImageData(x0, y0, x1 - x0, y1 - y0).data;
    let dark = 0, total = 0;
    for (let i = 0; i < d.length; i += 16) { // 每 4 像素采样一次
      total++;
      if (d[i] < 190 && d[i + 1] < 190 && d[i + 2] < 190) dark++;
    }
    return dark >= 4 && dark / total >= 0.004;
  }

  /** 红字检测：整图一次取像素；红字 G/B 很低不算「暗色」，改用 ink=暗色∪红色 */
  function buildRedInfo(src) {
    const ctx = src.getContext('2d', { willReadFrequently: true });
    const d = ctx.getImageData(0, 0, src.width, src.height).data;
    const w = src.width, h = src.height;
    const red = new Uint8Array(w * h), ink = new Uint8Array(w * h);
    for (let i = 0, p = 0; i < red.length; i++, p += 4) {
      const R = d[p], G = d[p + 1], B = d[p + 2];
      const isRed = (R - G > 65 && R - B > 65 && R > 110 && G < 190) ? 1 : 0;
      red[i] = isRed;
      ink[i] = (isRed || (R < 210 && G < 200 && B < 200)) ? 1 : 0;
    }
    return { red, ink, w, h };
  }

  function isRedCell(info, r, c) {
    const b = r.band;
    const x0 = b.xs[c] + 4, x1 = b.xs[c + 1] - 4;
    const y0 = b.y0 + 4, y1 = b.y1 - 4;
    if (x1 <= x0 || y1 <= y0) return false;
    let red = 0, ink = 0;
    for (let y = y0; y < y1; y += 2) {
      for (let x = x0; x < x1; x += 2) {
        const i = y * info.w + x;
        ink += info.ink[i];
        red += info.red[i];
      }
    }
    return ink >= 8 && red >= 6 && red / ink >= 0.70;
  }

  function canvasToBlob(canvas) {
    return new Promise((resolve, reject) => {
      canvas.toBlob(b => b ? resolve(b) : reject(new Error('画布导出失败')), 'image/png');
    });
  }

  /** 把一整列单元格纵排成条带，一次 OCR，再按 y 中心映射回各行 */
  async function ocrColumn(worker, src, col, rowIndices, isNumeric) {
    const cells = rowIndices.map(ri => cellCanvas(src, ri, col, { targetH: isNumeric ? 64 : 76 }));
    const gap = 26;
    const stripW = Math.max.apply(null, cells.map(c => c.width));
    const stripH = cells.reduce((a, c) => a + c.height + gap, gap);
    const strip = makeCanvas(stripW, stripH);
    const ctx = strip.getContext('2d');
    ctx.fillStyle = '#fff';
    ctx.fillRect(0, 0, stripW, stripH);
    const slots = [];
    let y = gap;
    cells.forEach((c, i) => {
      ctx.drawImage(c, Math.round((stripW - c.width) / 2), y);
      slots.push({ y0: y - gap / 2, y1: y + c.height + gap / 2, canvas: c });
      y += c.height + gap;
    });
    const params = { tessedit_pageseg_mode: '6' };
    if (isNumeric) params.tessedit_char_whitelist = '0123456789.。·-/';
    await worker.setParameters(params);
    const { data } = await worker.recognize(await canvasToBlob(strip));
    const words = wordsOf(data).filter(w => w && w.text && String(w.text).trim());
    const results = slots.map(() => ({ text: '', conf: 0, raw: '' }));
    words.forEach(w => {
      const b = w.bbox || (w.line && w.line.bbox);
      if (!b) return;
      const cy = (b.y0 + b.y1) / 2;
      const idx = slots.findIndex(s => cy >= s.y0 && cy < s.y1);
      if (idx < 0) return;
      const t = String(w.text).trim();
      if (!t) return;
      const prev = results[idx];
      // 同一格的多个词按 x 排序后由下方排序统一拼接
      (prev.parts || (prev.parts = [])).push({ x: b.x0, text: t, conf: Number(w.confidence) || 0 });
    });
    results.forEach(res => {
      if (!res.parts) return;
      res.parts.sort((a, b) => a.x - b.x);
      res.raw = res.parts.map(p => p.text).join('');
      res.text = isNumeric ? res.raw.replace(/[。·，,\s]/g, '') : res.raw.replace(/\s+/g, '');
      res.conf = Math.round(res.parts.reduce((a, p) => a + p.conf, 0) / res.parts.length);
      delete res.parts;
    });
    return results;
  }

  /* ---------- 清洗与名单纠错 ---------- */
  function cleanScore(raw) {
    const s = String(raw || '').replace(/[。·，,\s]/g, '');
    const m = s.match(/(\d{1,3}(?:\.\d+)?)/);
    if (!m) return null;
    const n = Number(m[1]);
    if (!isFinite(n) || n < 0 || n > 150) return null;
    return String(Math.round(n * 10) / 10);
  }

  function normName(s) {
    return String(s || '').replace(/[\s·•.。、,，:：\-—_()（）]/g, '');
  }

  function levenshtein(a, b) {
    const m = a.length, n = b.length;
    if (!m) return n;
    if (!n) return m;
    let prev = new Array(n + 1), cur = new Array(n + 1);
    for (let j = 0; j <= n; j++) prev[j] = j;
    for (let i = 1; i <= m; i++) {
      cur[0] = i;
      for (let j = 1; j <= n; j++) {
        cur[j] = Math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
      }
      const t = prev; prev = cur; cur = t;
    }
    return prev[n];
  }

  function matchRoster(raw, roster) {
    const q = normName(raw);
    if (!q || !roster || !roster.length) return { name: q, conf: 0, corrected: false };
    let best = null, bestD = 99, secondD = 99;
    for (const cand of roster) {
      const c = normName(cand);
      if (!c) continue;
      const d = levenshtein(q, c);
      if (d < bestD) { secondD = bestD; bestD = d; best = cand; }
      else if (d < secondD) secondD = d;
    }
    if (!best) return { name: q, conf: 0, corrected: false };
    const bc = normName(best);
    // 1 字误差或「同姓同长度且唯一接近」的 2 字误差可纠错，并标记为低置信供复核
    const ok1 = bestD === 1 && (q.length >= 3 || Math.abs(bc.length - q.length) <= 1);
    const ok2 = bestD === 2 && q.length >= 3 && bc.length === q.length && bc[0] === q[0] && secondD >= 3;
    if ((ok1 || ok2) && bc !== q) {
      return { name: best, conf: ok2 ? 45 : 62, corrected: true, ocrRaw: raw };
    }
    return { name: q, conf: 0, corrected: false };
  }

  function confGood(conf) { return Number(conf) >= 75; }

  /** 给候选 OCR 结果打分：名单命中优先，其次中文完整度与置信度 */
  function candidateScore(text, conf, roster) {
    const q = normName(text);
    if (!q) return -1000;
    const zh = (q.match(/[\u4e00-\u9fa5]/g) || []).length / q.length;
    let s = conf + zh * 35;
    if (roster && roster.length) {
      let bestD = 99;
      for (const n of roster) bestD = Math.min(bestD, levenshtein(q, normName(n)));
      s += Math.max(0, 4 - bestD) * 28;
    }
    return s;
  }

  function textCell(raw, roster) {
    const m = matchRoster(raw.text || '', roster);
    const zhCount = (normName(m.name).match(/[\u4e00-\u9fa5]/g) || []).length;
    const valid = zhCount >= 2 || /(组|单元|测试|考试|姓名|分数|科目|总分)/.test(m.name);
    const inRoster = !roster.length || roster.some(n => normName(n) === normName(m.name));
    return {
      kind: 'text', text: valid ? m.name : '',
      conf: m.corrected ? Math.max(raw.conf || 0, m.conf) : (raw.conf || 0),
      ocrRaw: raw.raw || raw.text || '', corrected: !!m.corrected,
      needsReview: (!valid && !!normName(raw.text)) || (valid && !inRoster && !/(组|单元|测试|考试)/.test(m.name)),
      isRed: false
    };
  }

  /* ---------- 结构解析 ---------- */
  async function parseStructure(worker, src, grid, opts) {
    const bands = grid.bands.map((b, i) => ({ band: b, row: i }));
    const ncols = Math.min.apply(null, bands.map(r => r.band.xs.length - 1));

    // ① 识别标题（第一条横线上方区域）
    let title = '';
    if (grid.ys[0] > 24) {
      const tc = makeCanvas(src.width, grid.ys[0] - 2);
      const tctx = tc.getContext('2d');
      tctx.fillStyle = '#fff';
      tctx.fillRect(0, 0, tc.width, tc.height);
      tctx.drawImage(src, 0, 0, src.width, grid.ys[0] - 2, 0, 0, src.width, grid.ys[0] - 2);
      try {
        await worker.setParameters({ tessedit_pageseg_mode: '6' });
        const { data } = await worker.recognize(await canvasToBlob(tc));
        title = String(data.text || '').replace(/\s+/g, ' ').trim();
      } catch (e) {}
    }

    // ② 逐列 OCR 所有行（含表头行）：先通用识别判定数字列/姓名列
    progress(opts, '正在切分并识别单元格…', 55);
    const allRows = bands.map(() => ({ cells: new Array(ncols).fill(null) }));
    const roster = opts.roster || [];
    const colRaw = [];
    for (let c = 0; c < ncols; c++) {
      colRaw[c] = await ocrColumn(worker, src, c, bands, false);
      progress(opts, `已识别第 ${c + 1}/${ncols} 列`, 55 + Math.round(18 * (c + 1) / ncols));
    }
    // 数字列：去掉表头行后，非空单元格中 ≥60% 是纯数字
    const isNumericCol = colRaw.map(res => {
      let nonEmpty = 0, numeric = 0;
      for (let r = 1; r < res.length; r++) {
        const t = String(res[r].text || '').replace(/[\s。·，,]/g, '');
        if (!t) continue;
        nonEmpty++;
        if (/^\d{1,3}(?:\.\d+)?$/.test(t)) numeric++;
      }
      return nonEmpty >= 3 && numeric / nonEmpty >= 0.6;
    });
    // 先按通用识别结果找出表头行（含「第X组」或科目/姓名关键词）
    const headerRows = [];
    allRows.forEach((row, r) => {
      const joined = colRaw.map(res => res[r] ? normName(res[r].text) : '').join(' ');
      if (GROUP_RE.test(joined) || /姓名|单元|测试|考试|总分|分数|科目/.test(joined)) headerRows.push(r);
    });
    // 数字列：数字白名单条带识别（表头行保留通用中文识别结果）
    for (let c = 0; c < ncols; c++) {
      if (!isNumericCol[c]) continue;
      const numRes = await ocrColumn(worker, src, c, bands, true);
      numRes.forEach((x, r) => { if (x.text && !headerRows.includes(r)) colRaw[c][r] = x; });
    }
    // 姓名/文字列：逐格 PSM 7 识别（中文单行在条带模式下误识别为拉丁字母）
    for (let c = 0; c < ncols; c++) {
      if (isNumericCol[c]) continue;
      for (let r = 0; r < bands.length; r++) {
        const prev = colRaw[c][r] || { text: '', conf: 0, raw: '' };
        const looksChinese = /^[\u4e00-\u9fa5]{2,8}$/.test(normName(prev.text));
        const dist = roster.length ? Math.min.apply(null, roster.map(n => levenshtein(normName(prev.text), normName(n)))) : 0;
        if (looksChinese && (dist <= 1 || confGood(prev.conf))) {
          allRows[r].cells[c] = textCell(prev, roster);
          continue;
        }
        if (!cellHasInk(src, bands[r], c)) {
          allRows[r].cells[c] = null;
          continue;
        }
        const variants = ['plain', 'bw'];
        let best = prev;
        let bestScore = candidateScore(prev.text, prev.conf, roster);
        for (const v of variants) {
          const cand = await ocrOneCell(worker, src, bands[r], c, false, v);
          const s = candidateScore(cand.text, cand.conf, roster);
          if (s > bestScore) { bestScore = s; best = cand; }
          if (cand.text && roster.length && roster.some(n => normName(n) === normName(cand.text)) && cand.conf >= 85) break;
        }
        allRows[r].cells[c] = textCell(best, roster);
      }
      progress(opts, `文字列识别 ${c + 1}/${ncols}`, 73 + Math.round(10 * (c + 1) / Math.max(1, ncols)));
    }
    // 补齐数字列单元格对象（表头行当文字处理，保留科目名）
    for (let c = 0; c < ncols; c++) {
      if (!isNumericCol[c]) continue;
      for (let r = 0; r < bands.length; r++) {
        const x = colRaw[c][r] || { text: '', conf: 0, raw: '' };
        if (headerRows.includes(r)) {
          allRows[r].cells[c] = textCell(x, []);
          continue;
        }
        let best = x, sc = cleanScore(x.text);
        // 单位数/低置信往往漏识十位，改用单格 PSM 7 重识别
        if (cellHasInk(src, bands[r], c) && (sc === null || Number(sc) < 10 || x.conf < 75)) {
          for (const v of ['plain', 'bw']) {
            const cand = await ocrOneCell(worker, src, bands[r], c, true, v);
            const cs = cleanScore(cand.text);
            if (cs !== null && (Number(cs) >= 10 || sc === null || cand.conf > best.conf)) {
              best = cand; sc = cs;
            }
          }
        }
        allRows[r].cells[c] = { kind: 'score', score: sc, conf: best.conf, ocrRaw: best.raw, isRed: false };
      }
    }
    progress(opts, '单元格识别完成', 83);

    // ③ 标红字（仅中文姓名列，且文本像 2~4 字姓名，降低误标）
    const redInfo = buildRedInfo(src);
    for (let r = 0; r < bands.length; r++) {
      for (let c = 0; c < ncols; c++) {
        const cell = allRows[r].cells[c];
        if (cell && cell.kind === 'text' && /^[\u4e00-\u9fa5]{2,4}$/.test(normName(cell.text))) {
          cell.isRed = isRedCell(redInfo, bands[r], c);
        }
      }
    }

    // ⑤ 以表头行中的「第X组」为起点切分组块
    const blocks = [];
    const groupStarts = [];
    headerRows.forEach(r => {
      allRows[r].cells.forEach((cell, c) => {
        if (cell && cell.kind === 'text') {
          const m = String(cell.text || '').match(GROUP_RE);
          if (m) groupStarts.push({ row: r, col: c, group: '第' + m[1] + '组', num: cnToNum(m[1]) });
        }
      });
    });
    groupStarts.sort((a, b) => a.row - b.row || a.col - b.col);
    // 表头某个「第X组」被拍糊时按列位置补齐（成排组的列起点保持一致、组号连续递增）
    if (groupStarts.length >= 2) {
      const bandRows = headerRows.filter(r => groupStarts.some(g => g.row === r));
      const colPositions = [...new Set(groupStarts.map(g => g.col))].sort((a, b) => a - b);
      if (bandRows.length >= 2 && colPositions.length >= 2) {
        let seq = 1;
        bandRows.forEach(r => colPositions.forEach(c => {
          if (!groupStarts.some(g => g.row === r && g.col === c)) {
            groupStarts.push({ row: r, col: c, group: '第' + numToCn(seq) + '组', num: seq, inferred: true });
          }
          seq++;
        }));
        groupStarts.sort((a, b) => a.row - b.row || a.col - b.col);
      }
    }

    if (groupStarts.length) {
      groupStarts.forEach((gs, i) => {
        const next = groupStarts[i + 1];
        const sameRowNext = next && next.row === gs.row ? next.col : ncols;
        const endCol = Math.min(ncols, sameRowNext);
        const span = endCol - gs.col;
        const subLabels = span >= 2
          ? allRows[gs.row].cells.slice(gs.col + 1, endCol).map((x, k) => ({
              col: gs.col + 1 + k,
              label: x.kind === 'text' && x.text ? x.text : '分数列' + (k + 1)
            }))
          : [];
        const dataRows = [];
        // 本块纵向范围：并排行块按「下一个多行组表头」截断；纵向堆叠块按下一同列组表头截断
        const rowGroupCounts = {};
        groupStarts.forEach(g => { rowGroupCounts[g.row] = (rowGroupCounts[g.row] || 0) + 1; });
        let rowEnd = allRows.length - 1;
        if (rowGroupCounts[gs.row] >= 2) {
          const nextBand = groupStarts.find(g => g.row > gs.row && rowGroupCounts[g.row] >= 2);
          if (nextBand) rowEnd = nextBand.row - 1;
        } else {
          const nextSameCol = groupStarts.find(g => g.col === gs.col && g.row > gs.row);
          if (nextSameCol) rowEnd = nextSameCol.row - 1;
        }
        for (let r = gs.row + 1; r <= rowEnd; r++) {
          if (headerRows.includes(r)) continue;
          const row = allRows[r];
          const nameCell = row.cells[gs.col];
          if (!nameCell || nameCell.kind !== 'text' || (!nameCell.text && !nameCell.needsReview)) continue;
          dataRows.push({
            row: r,
            name: nameCell.text,
            nameConf: nameCell.conf,
            nameOcrRaw: nameCell.ocrRaw,
            corrected: nameCell.corrected,
            needsReview: !!nameCell.needsReview,
            isRed: nameCell.isRed,
            scores: subLabels.map(sl => ({
              col: sl.col,
              label: sl.label,
              score: row.cells[sl.col] ? row.cells[sl.col].score : null,
              conf: row.cells[sl.col] ? row.cells[sl.col].conf : 0,
              ocrRaw: row.cells[sl.col] ? row.cells[sl.col].ocrRaw : ''
            }))
          });
        }
        blocks.push({ group: gs.group, groupNum: gs.num, headerRow: gs.row, nameCol: gs.col, scoreCols: subLabels, rows: dataRows });
      });
    } else {
      // 无分组表头的普通表格：第一列姓名，其余列分数（表头行给出列名）
      const hdr = headerRows.length ? allRows[headerRows[0]] : null;
      const scoreCols = [];
      for (let c = 1; c < ncols; c++) {
        const h = hdr && hdr.cells[c];
        scoreCols.push({ col: c, label: h && h.kind === 'text' && h.text ? h.text : '分数列' + c });
      }
      const dataRows = [];
      allRows.forEach((row, r) => {
        if (headerRows.includes(r)) return;
        const nc = row.cells[0];
        if (!nc || nc.kind !== 'text' || !nc.text) return;
        dataRows.push({
          row: r, name: nc.text, nameConf: nc.conf, nameOcrRaw: nc.ocrRaw,
          corrected: nc.corrected, needsReview: !!nc.needsReview, isRed: nc.isRed,
          scores: scoreCols.map(sl => ({
            col: sl.col, label: sl.label, score: row.cells[sl.col] ? row.cells[sl.col].score : null,
            conf: row.cells[sl.col] ? row.cells[sl.col].conf : 0,
            ocrRaw: row.cells[sl.col] ? row.cells[sl.col].ocrRaw : ''
          }))
        });
      });
      blocks.push({ group: '全班', groupNum: 0, headerRow: headerRows[0] || -1, nameCol: 0, scoreCols, rows: dataRows });
    }

    normalizeHeaderLabels(blocks);
    return {
      title, grid: { rows: allRows.length, cols: ncols, ys: grid.ys, globalX: grid.globalX },
      blocks,
      scoreColumnOptions: collectScoreCols(blocks)
    };
  }

  function collectScoreCols(blocks) {
    const out = [];
    blocks.forEach(b => (b.scoreCols || []).forEach(sc => {
      let hit = out.find(o => o.label === sc.label);
      if (!hit) { hit = { label: sc.label, cols: [] }; out.push(hit); }
      if (!hit.cols.includes(sc.col)) hit.cols.push(sc.col);
    }));
    return out;
  }

  function cnToNum(s) {
    const map = { 一: 1, 二: 2, 三: 3, 四: 4, 五: 5, 六: 6, 七: 7, 八: 8, 九: 9, 十: 10 };
    return map[s] || Number(s) || 0;
  }

  function numToCn(n) {
    return ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九', '十'][n] || String(n);
  }

  /** 各组的同一科目列名 OCR 可能有 1 字差异，按编辑距离聚类并取多数票统一列名 */
  function normalizeHeaderLabels(blocks) {
    const labels = new Map();
    blocks.forEach(b => (b.scoreCols || []).forEach(sc => {
      labels.set(sc.label, (labels.get(sc.label) || 0) + 1);
    }));
    const arr = Array.from(labels.keys()).filter(l => !/^分数列/.test(l));
    const clusters = [];
    arr.sort((a, b) => (labels.get(b) - labels.get(a))).forEach(label => {
      const hit = clusters.find(cl => cl.some(x => levenshtein(x, label) <= 2));
      if (hit) hit.push(label); else clusters.push([label]);
    });
    const mapping = new Map();
    clusters.forEach(cl => {
      const canonical = cl.slice().sort((a, b) => labels.get(b) - labels.get(a) || b.length - a.length)[0];
      cl.forEach(x => mapping.set(x, canonical));
    });
    blocks.forEach(b => (b.scoreCols || []).forEach(sc => {
      sc.label = mapping.get(sc.label) || sc.label;
    }));
    blocks.forEach(b => b.rows.forEach(r => r.scores.forEach(s => {
      s.label = mapping.get(s.label) || s.label;
    })));
  }

  function pixelInkStats(canvas) {
    const ctx = canvas.getContext('2d', { willReadFrequently: true });
    const d = ctx.getImageData(0, 0, canvas.width, canvas.height).data;
    let dark = 0, thin = 0;
    for (let i = 0; i < d.length; i += 4) if (d[i] < 150) dark++;
    // 数字笔画相较汉字更细、墨占比更小
    const ratio = dark / (canvas.width * canvas.height);
    thin = ratio < 0.035 ? 1 : 0;
    return { dark, ratio, thinRatio: thin };
  }

  /** 取某一分数列的 (姓名, 分数) 列表；label 传 null 时取第一列 */
  function pairsForColumn(result, label) {
    const opt = label
      ? (result.scoreColumnOptions.find(o => o.label === label) || result.scoreColumnOptions[0])
      : result.scoreColumnOptions[0];
    if (!opt) return [];
    const out = [];
    const cols = new Set(opt.cols);
    result.blocks.forEach(b => b.rows.forEach(r => {
      r.scores.forEach(s => {
        if (cols.has(s.col) && s.score !== null) {
          out.push({ name: r.name, score: s.score, group: b.group, conf: s.conf, isRed: r.isRed, ocrRaw: s.ocrRaw });
        }
      });
    }));
    return out;
  }

  /** 主入口 */
  async function recognize(src, opts) {
    opts = opts || {};
    progress(opts, '正在加载图片…', 5);
    const img = await loadImage(src);
    let canvas = imageToCanvas(img, opts.maxDim || 2200);
    progress(opts, '正在校正倾斜与光照…', 15);
    const dk = deskew(canvas);
    canvas = dk.canvas;
    const bin = binarize(canvas);
    progress(opts, '正在检测表格网格…', 35);
    const grid = detectGrid(bin);
    if (!grid) throw new Error('NO_GRID');
    progress(opts, '正在初始化中文识别引擎…', 45);
    const worker = await getWorker();
    const result = await parseStructure(worker, canvas, grid, opts);
    result.angle = dk.angle;
    result.imageWidth = canvas.width;
    result.imageHeight = canvas.height;
    result.pairsForColumn = label => pairsForColumn(result, label);
    progress(opts, '识别完成', 100);
    return result;
  }

  window.TableOCR = {
    recognize, detectGrid, binarize, deskew, getWorker, pairsForColumn,
    imageToCanvas, ocrColumn, cellCanvas, ocrOneCell, getChineseWorker,
    version: '211'
  };
})();
