/* ============================================================================
 * 宠物养成 · js/pet.js（v239 乐园版 · 背包 / 孵化 / 共同生活区）
 * ----------------------------------------------------------------------------
 * 学生端宠物模块：领养 / 喂养 / 外观切换 / 抚摸微笑 / 买粮食 / 买蛋 / 背包 / 孵化。
 *
 * 界面结构：
 *   左侧常驻返回按钮（fixed，任何页面、任何滚动位置都在）
 *   右侧常驻背包入口（fixed，带蛋数 / 道具数角标）
 *   顶部：品牌 + 菜单（只有「培养」「商店」）+ 星光值 / 粮食
 *   左侧绿色信息卡：切换学生（正在看着）/ 宠物名 / XX 的伙伴 / LV + 喂食进度 /
 *                   粮食·抚摸·伙伴三个真实数据 / 外观切换 / 今日表现
 *   中间共同生活区：所有「已摆放」的宠物站在同一片草地上，按 slot 排队，
 *                   体型随等级长大、彼此挨在一起；点哪只就看着哪只并摸它
 *   底部：只有「喂食」一个按钮（一次 10 粮食）
 *   背包弹窗：伙伴（摆放 / 收回）/ 蛋（孵化 / 加速）/ 道具
 *
 * 依赖由 student.js 注入（init），本文件不直接碰 supabase：
 *   rpc(fn, args) -> Promise<data>     getWho() -> {cls, name}
 *   online() -> bool                   toast(msg)   sfx   esc(s)
 *   onBalance(balance)                 getShopItems()   getBalance()
 *   onShopChanged()                    买完让平台商店刷新
 *   getRoster() -> [姓名]              switchStudent(name)  换人（走 pickName）
 *   openPicker(cb)                     名单读不到时的兜底点名面板
 *   openSeatPicker(opts)               座位表换人浮层（点外部自动收起）
 *   isSeatPickerOpen() / closeSeatPicker()
 *   avatarOf(name) -> 图片地址或 ''    onBack()  返回个人主页
 *
 * 口径（与 database/158-pet-module.sql 一致，前端不得自行推导）：
 *   · 等级、粮食、是否解锁外观全部以服务端返回为准
 *   · 一次喂食 = 10 份粮食；普通宠物每级 4/6/8/10 次，神话宠物 6/8/10/12 次
 *   · 升级**不自动换外观**，由学生自己选
 *   · 抚摸每天 5 次，不改等级不改粮食，只根据当天表现给鼓励
 *   · 微笑是叠加的表情层：数据来自 js/pet-face.js（window.PET_FACE）
 *   · 买蛋**不当场开**：蛋先进背包
 *       - 指定蛋（40 星光值）：背包里用小型孵蛋器直接打开（永久道具，不消耗）
 *       - 盲盒蛋（20 星光值）：孵化 6 小时；时空孵化箱 / 镊子各加速 3 小时（各 5 星光值）
 * ========================================================================== */
(function () {
  'use strict';

  var D = {
    rpc: function () { return Promise.reject(new Error('no rpc')); },
    getWho: function () { return { cls: '', name: '' }; },
    online: function () { return false; },
    toast: function () {},
    sfx: null,
    esc: function (s) { return String(s == null ? '' : s); },
    onBalance: null,
    getShopItems: function () { return []; },
    refreshShop: null,                     // 刷新商店目录（背包里的种子数量要用）
    getBalance: function () { return 0; },
    onShopChanged: null,
    getRoster: function () { return []; },
    switchStudent: null,
    openPicker: null,
    openSeatPicker: null,
    isSeatPickerOpen: null,
    closeSeatPicker: null,
    avatarOf: function () { return ''; },
    onBack: null
  };

  var EGG_SRC = 'assets/pets/egg.webp';

  /* 抚摸次数用完后的台词：先讨要食物；讨要不成 → 撒娇 + 夸主人（多套，轮着来不连重） */
  var BEG_LINES = [
    '主人～我肚子咕咕叫啦，赏我一口粮食嘛！',
    '摸我可以，但能顺便喂我一口吗？我饿得直晃悠～',
    '今天还没吃饱呢，喂我一口好不好？',
    '闻到粮食的香味了！主人最好了，赏一口嘛～',
    '肚子都瘪下去啦，求投喂！',
    '我这么乖，不值得一口粮食吗？'
  ];
  var FLATTER_LINES = [
    '没吃到也没关系～谁让主人今天这么好看，我不忍心生气。',
    '哼～不给就不给，反正我家主人是全班最棒的！',
    '主人今天表现超赞，我饿着肚子也开心～',
    '不给粮食我就……就夸你一句吧：主人最聪明啦！',
    '好吧好吧～主人这么努力，我陪你一起加油！',
    '虽然肚子咕咕叫，但主人笑起来真好看，我不生气～',
    '主人是不是把粮食偷偷藏起来啦？算啦，你那么厉害，藏哪儿我都服气～',
    '撒娇也没用的话……那我就继续夸你，夸到你不好意思喂我为止！'
  ];
  var FIG_ANIMS = ['jump', 'wiggle', 'squash', 'shake', 'coquettish'];

  var st = {
    open: false,
    home: null,        // pet_get_home 的返回
    bag: null,         // pet_get_bag 的返回
    seq: 0,            // 换人后丢弃上一位同学的迟到响应
    bagSeq: 0,
    pick: '',          // 领养页当前选中的物种
    busy: false,       // 正在提交，避免连点
    tab: 'grow',       // grow 培养 / shop 商店
    whoOpen: false,    // 左上角学生下拉是否展开
    smileKey: '',      // 正在微笑的宠物
    smileTimer: 0,
    bubbleTimer: 0,
    modalKind: '',     // 当前弹窗类型（空 = 无弹窗）
    bagOpen: false,    // 背包弹窗
    bagTab: 'pets',    // pets 伙伴 / eggs 蛋 / items 道具
    tickTimer: 0,      // 孵化倒计时
    shopSeq: 0,
    beg: null,         // { key, stage }  stage 1 = 讨要中 / 2 = 撒娇
    begTimer: 0,
    lastLine: { beg: -1, flat: -1 }
  };
  var el = {};

  function $(id) { return document.getElementById(id); }
  /* 给某只宠物播一段动画：先清掉上一段，播完回到待机呼吸 */
  function animFig(key, cls) {
    if (!el.body) return null;
    var slot = key
      ? el.body.querySelector('.pet-slot[data-pet="' + key + '"]')
      : el.body.querySelector('.pet-slot.on');
    var fig = slot && slot.querySelector('.pet-fig');
    if (!fig) return null;
    FIG_ANIMS.forEach(function (c) { fig.classList.remove(c); });
    fig.classList.remove('idle');
    void fig.offsetWidth;
    fig.classList.add(cls);
    return fig;
  }

  function pickLine(arr, kind) {
    var last = st.lastLine[kind];
    var i = Math.floor(Math.random() * arr.length);
    if (i === last) i = (i + 1) % arr.length;   // 不连着重同一句
    st.lastLine[kind] = i;
    return arr[i];
  }

  /* 讨要食物：抖动 + 讨要台词；3 秒内没喂上 → 自动转撒娇 */
  function begFood(key) {
    if (!ownedOf(key)) return;
    st.beg = { key: key, stage: 1 };
    animFig(key, 'shake');
    sound('tap');
    bubble(pickLine(BEG_LINES, 'beg'), false);
    clearTimeout(st.begTimer);
    st.begTimer = setTimeout(function () {
      if (!st.beg || st.beg.key !== key || st.beg.stage !== 1) return;
      flatter(key);
    }, 3000);
  }

  /* 讨要没成功：撒娇 + 夸主人 */
  function flatter(key) {
    st.beg = { key: key, stage: 2 };
    clearTimeout(st.begTimer);
    animFig(key, 'coquettish');
    sound('pick');
    hearts();
    bubble(pickLine(FLATTER_LINES, 'flat'), true);
  }

  function endBeg() {
    clearTimeout(st.begTimer);
    st.beg = null;
  }

  function sound(name) { if (D.sfx && typeof D.sfx[name] === 'function') { try { D.sfx[name](); } catch (e) {} } }
  function say(msg) { D.toast(msg); }
  function esc(s) { return D.esc(s); }
  function num(v) { var n = Number(v); return isFinite(n) ? n : 0; }
  function ico(name, cls) { return window.I && window.I[name] ? window.I[name](cls) : ''; }

  /* ---------- 小工具 ---------- */
  function smallSrc(src) { return String(src || '').replace(/\.webp$/, '-s.webp'); }

  /* 剩余时间文案：5 小时 59 分 / 12 分 30 秒 / 8 秒 */
  function fmtLeft(sec) {
    var s = Math.max(0, Math.floor(num(sec)));
    var hh = Math.floor(s / 3600), mm = Math.floor(s % 3600 / 60), ss = s % 60;
    function p(n) { return (n < 10 ? '0' : '') + n; }
    if (hh > 0) return hh + ' 小时 ' + p(mm) + ' 分';
    if (mm > 0) return mm + ' 分 ' + p(ss) + ' 秒';
    return ss + ' 秒';
  }

  function speciesOf(key) {
    var list = (st.home && st.home.species) || [];
    for (var i = 0; i < list.length; i++) if (list[i].pet_key === key) return list[i];
    return null;
  }
  function ownedOf(key) {
    var list = (st.home && st.home.pets) || [];
    for (var i = 0; i < list.length; i++) if (list[i].pet_key === key) return list[i];
    return null;
  }
  /* 等级规则按 tier（normal / mythic）取；老数据没有 tier 时退化为只看等级 */
  function ruleOf(level, tier) {
    var list = (st.home && st.home.levels) || [];
    var lv = Number(level), tr = String(tier || 'normal');
    var i;
    for (i = 0; i < list.length; i++) {
      if (Number(list[i].level) === lv && String(list[i].tier || 'normal') === tr) return list[i];
    }
    for (i = 0; i < list.length; i++) if (Number(list[i].level) === lv) return list[i];
    return null;
  }
  /* 外观表按 tier 取：普通/神话 3 个，天灾级 4 个（baby / grow / mature / ultimate） */
  function formTable(tier) {
    var h = st.home || {};
    var tr = String(tier || 'normal');
    var list = tr === 'disaster' ? (h.forms_disaster || []) : null;
    if (!list || !list.length) list = h.forms || [];
    return list;
  }
  function formOf(form, tier) {
    var list = formTable(tier);
    for (var i = 0; i < list.length; i++) if (Number(list[i].form) === Number(form)) return list[i];
    return null;
  }
  /* 老数据里没有 stages 映射时，按阶段名回退到三张老字段 */
  function stageSrc(sp, stage) {
    var s = String(stage || 'baby');
    var map = sp.stages || null;
    var src = (map && map[s]) || '';
    if (src) return src;
    if (s === 'baby') src = sp.baby_img || sp.adult_img || '';
    else if (s === 'grow' || s === 'adult') src = sp.adult_img || sp.baby_img || '';
    else src = sp.skin_img || sp.adult_img || sp.baby_img || '';
    return src;
  }

  /* 某个物种在某个外观下用哪张图：优先 stages 映射，缺失时回退老字段 */
  function imgOf(sp, form, sm) {
    if (!sp) return '';
    var f = formOf(form, sp.tier) || { stage: 'baby' };
    var src = stageSrc(sp, f.stage);
    return sm ? smallSrc(src) : src;
  }

  /* 乐园里只显示「已摆放」的宠物；老数据没有 placed 字段时按已摆放处理 */
  function placedPets(h) {
    return (h.pets || []).filter(function (o) { return o.placed !== false; })
      .sort(function (a, b) { return (num(a.slot) || 999) - (num(b.slot) || 999); });
  }

  function activePet() {
    if (!st.home) return null;
    var list = placedPets(st.home);
    if (!list.length) return (st.home.pets && st.home.pets[0]) || null;
    var key = st.home.active_pet;
    for (var i = 0; i < list.length; i++) if (list[i].pet_key === key) return list[i];
    return list[0];
  }

  function feedCost() { return num(st.home && st.home.feed_cost) || 10; }

  /* 升到下一级还差多少粮食（满级返回 0） */
  function needFood(p) {
    if (!p || Number(p.level) >= 5) return 0;
    var r = ruleOf(p.level, p.tier);
    if (!r) return 0;
    return Math.max(0, num(r.need_food) - num(p.food_fed));
  }
  /* 换算成「还差几次喂食」 */
  function needTimes(p) { return Math.ceil(needFood(p) / feedCost()); }
  /* 本级一共要喂几次 */
  function levelTimes(p) {
    if (!p || Number(p.level) >= 5) return 0;
    var r = ruleOf(p.level, p.tier);
    return Math.ceil(num(r && r.need_food) / feedCost());
  }
  function fedTimes(p) { return Math.floor(num(p && p.food_fed) / feedCost()); }

  function scaleOf(level, tier) {
    var r = ruleOf(level, tier);
    var s = r ? num(r.scale) : 1;
    return isFinite(s) && s > 0 ? s : 1;
  }

  /* ---------- 背包小工具 ---------- */
  function bagItem(key) {
    var list = (st.bag && st.bag.items) || [];
    for (var i = 0; i < list.length; i++) if (list[i].item_key === key) return num(list[i].qty);
    return 0;
  }
  function bagEggs() { return (st.bag && st.bag.eggs) || []; }
  function bagEggCount() { return bagEggs().length; }
  function toolCount() { return bagItem('timebox') + bagItem('tweezers'); }

  /* ---------- 微笑表情层 ---------- */
  function faceKeyOf(src) {
    return String(src || '').split('/').pop().replace(/(-s)?\.webp$/i, '');
  }
  function faceOf(src) {
    var t = window.PET_FACE;
    if (!t) return null;
    return t[faceKeyOf(src)] || null;
  }

  /* 画一只眼睛的笑眼 + 遮盖 + 腮红（坐标 = 图片真实像素）
     注意：e[0]/e[1] 是这只眼睛的**中心**（百分比），e[2]/e[3] 是它的宽高，
     与 pgtest/petface_build.py 生成数据时的口径一致 */
  function smileParts(face, W, H) {
    var out = '';
    var A0 = 200 * Math.PI / 180, A1 = 340 * Math.PI / 180;
    for (var idx = 0; idx < face.e.length; idx++) {
      var e = face.e[idx];
      var ew = e[2] / 100 * W, eh = e[3] / 100 * H;
      var cx = e[0] / 100 * W, cy = e[1] / 100 * H;
      /* 1) 用脸部底色盖住原来的眼睛 */
      out += '<ellipse cx="' + cx.toFixed(2) + '" cy="' + cy.toFixed(2) + '" rx="' + (ew * 0.66).toFixed(2) +
        '" ry="' + (eh * 0.66).toFixed(2) + '" fill="' + face.f + '"/>';
      /* 2) 笑眼弧：椭圆上半段 200°→340° */
      var ax = ew * 0.40, ry = eh * 0.34 + eh * 0.06;
      var x0 = cx + ax * Math.cos(A0), y0 = cy + ry * Math.sin(A0);
      var x1 = cx + ax * Math.cos(A1), y1 = cy + ry * Math.sin(A1);
      out += '<path d="M' + x0.toFixed(2) + ' ' + y0.toFixed(2) + ' A' + ax.toFixed(2) + ' ' + ry.toFixed(2) +
        ' 0 0 1 ' + x1.toFixed(2) + ' ' + y1.toFixed(2) + '" fill="none" stroke="' + face.i +
        '" stroke-width="' + Math.max(2, Math.max(ew, eh) * 0.17).toFixed(2) + '" stroke-linecap="round"/>';
      /* 3) 腮红：左眼往外（左），右眼往外（右） */
      var dir = idx === 0 ? -1 : 1;
      out += '<ellipse cx="' + (cx + dir * ew * 0.9).toFixed(2) + '" cy="' + (cy + eh * 0.9).toFixed(2) +
        '" rx="' + (ew * 0.32).toFixed(2) + '" ry="' + (eh * 0.18).toFixed(2) + '" fill="#FF8A9E"/>';
    }
    return out;
  }

  /* 把表情层贴到图片真正画出来的那块矩形上（object-fit: contain 的实际内容区） */
  function layoutSmile(fig) {
    if (!fig) return;
    var img = fig.querySelector('img');
    var svg = fig.querySelector('.pet-smile');
    if (!img || !svg) return;
    if (fig.getAttribute('data-smile') !== '1') { svg.innerHTML = ''; return; }
    var face = faceOf(img.getAttribute('src'));
    if (!face) { svg.innerHTML = ''; return; }
    var nw = img.naturalWidth || 512, nh = img.naturalHeight || 512;
    var bw = img.clientWidth, bh = img.clientHeight;
    if (!bw || !bh) return;
    var k = Math.min(bw / nw, bh / nh);
    var dw = nw * k, dh = nh * k;
    var dx = img.offsetLeft + (bw - dw) / 2;
    var dy = img.offsetTop + (bh - dh) / 2;
    svg.style.left = dx.toFixed(1) + 'px';
    svg.style.top = dy.toFixed(1) + 'px';
    svg.style.width = dw.toFixed(1) + 'px';
    svg.style.height = dh.toFixed(1) + 'px';
    svg.setAttribute('viewBox', '0 0 ' + dw.toFixed(1) + ' ' + dh.toFixed(1));
    svg.innerHTML = smileParts(face, dw, dh);
  }
  function layoutAllSmiles() {
    var root = el.body || document;
    var figs = root.querySelectorAll('.pet-fig');
    for (var i = 0; i < figs.length; i++) layoutSmile(figs[i]);
  }

  /* ---------- 加载 ---------- */
  function load() {
    var who = D.getWho();
    if (!who.cls || !who.name || !D.online()) { st.home = null; st.bag = null; render(); return Promise.resolve(null); }
    var seq = ++st.seq;
    return D.rpc('pet_get_home', { p_class: who.cls, p_student: who.name })
      .then(function (d) {
        if (seq !== st.seq) return null;          // 换人了，丢弃旧响应
        st.home = d && d.ok !== false ? d : null;
        render();
        return st.home;
      })
      .catch(function () {
        if (seq !== st.seq) return null;
        st.home = null;
        render();
        return null;
      });
  }

  function loadBag() {
    var who = D.getWho();
    if (!who.cls || !who.name || !D.online()) { st.bag = null; return Promise.resolve(null); }
    var seq = ++st.bagSeq;
    return D.rpc('pet_get_bag', { p_class: who.cls, p_student: who.name })
      .then(function (d) {
        if (seq !== st.bagSeq) return null;
        st.bag = d && d.ok !== false ? d : null;
        if (st.bagOpen) renderBag();
        paintBagBadge();
        return st.bag;
      })
      .catch(function () {
        if (seq !== st.bagSeq) return null;
        st.bag = null;
        return null;
      });
  }

  /* 背包里的种子：数量来自商店目录（get_shop_catalog 的 held），不另开接口 */
  function bagSeeds() {
    return (D.getShopItems() || []).filter(function (x) {
      return x.item_type === 'plant_seed' && num(x.held) > 0;
    });
  }
  function seedCount() {
    return bagSeeds().reduce(function (n, x) { return n + num(x.held); }, 0);
  }

  /* 素材缺失时逐级退到低阶图；最底层也失败就隐藏图片，避免破图占位 */
  function bindImgFallback() {
    var root = el.body;
    if (!root || root.dataset.imgfb === '1') return;
    root.dataset.imgfb = '1';
    root.addEventListener('error', function (ev) {
      var img = ev.target;
      if (!img || img.tagName !== 'IMG') return;
      var n = Number(img.dataset.fb || 0);
      if (n >= 4) { img.style.visibility = 'hidden'; return; }
      img.dataset.fb = String(n + 1);
      var cur = img.getAttribute('src') || '';
      var alt = cur
        .replace(/-ultimate\.webp$/i, '-mature.webp')
        .replace(/-mature\.webp$/i, '-grow.webp')
        .replace(/-grow\.webp$/i, '-baby.webp')
        .replace(/-skin\.webp$/i, '-adult.webp')
        .replace(/-s\.webp$/i, '.webp');
      if (alt === cur) { img.style.visibility = 'hidden'; return; }
      img.setAttribute('src', alt);
    }, true);
  }

  /* ---------- 渲染：入口 ---------- */
  function render() {
    if (!el.body) return;
    bindImgFallback();
    if (el.banner) el.banner.hidden = !!D.online();
    /* 宠物页没打开时（平台商店的宠物分类在读图鉴）不重画页面 */
    if (!st.open) return;
    var h = st.home;
    if (!h) {
      el.body.innerHTML = shellHTML() + (D.online()
        ? '<div class="empty">宠物信息暂时读不到，请稍后刷新重试</div>'
        : '');
      bindShell();
      return;
    }
    if (!h.adopted || !(h.pets || []).length) { renderAdopt(h); return; }
    renderPark(h);
  }

  /* 左侧常驻返回 + 右侧常驻背包入口：任何页面（含领养页、商店页）都在 */
  function shellHTML() {
    var eggs = bagEggCount(), tools = toolCount();
    return '' +
      '<button type="button" class="pet-rail pet-rail-back" id="petBackBtn" aria-label="返回个人主页" title="返回个人主页">' +
        '<span class="pet-rail-ico">‹</span><span class="pet-rail-txt">返回</span>' +
      '</button>' +
      '<button type="button" class="pet-rail pet-rail-bag" id="petBagBtn" aria-label="宠物背包" title="宠物背包">' +
        '<span class="pet-rail-ico">' + ico('box') + '</span>' +
        '<span class="pet-rail-txt">背包</span>' +
        '<span class="pet-rail-badge" id="petBagBadge"' + (eggs + tools > 0 ? '' : ' hidden') + '>' + (eggs + tools) + '</span>' +
      '</button>';
  }
  function bindShell() {
    var b = $('petBackBtn');
    if (b) b.addEventListener('click', function () { if (typeof D.onBack === 'function') D.onBack(); });
    var g = $('petBagBtn');
    if (g) g.addEventListener('click', openBag);
  }
  function paintBagBadge() {
    var b = $('petBagBadge');
    if (!b) return;
    var n = bagEggCount() + toolCount();
    b.textContent = n;
    b.hidden = n <= 0;
  }

  /* ---------- 渲染：领养 ---------- */
  function renderAdopt(h) {
    var list = (h.species || []).filter(function (s) { return !s.is_hidden; });
    var cur = speciesOf(st.pick);
    var who = D.getWho();
    var html = shellHTML() +
      '<section class="card pet-adopt">' +
        '<div class="pet-card-title">选一只伙伴<span class="pet-card-sub">' + esc(who.name) + ' 的第一只伙伴</span></div>' +
        '<div class="pet-adopt-tip">' +
          '第一次来，先挑一只喜欢的伙伴吧。<br>' +
          '<b>只能领养一次</b>，选好它就会一直陪着你。' +
        '</div>' +
        '<div class="pet-adopt-grid">' +
          list.map(function (s) {
            return '<button type="button" class="pet-adopt-item' + (s.pet_key === st.pick ? ' on' : '') + '" data-adopt="' + esc(s.pet_key) + '">' +
              '<img src="' + esc(s.baby_img) + '" alt="" loading="lazy">' +
              '<span class="pet-adopt-name">' + esc(s.name) + '</span>' +
              '<span class="pet-adopt-trait">' + esc(s.trait) + '</span>' +
              '<span class="pet-adopt-copy">' + esc(s.copy) + '</span>' +
            '</button>';
          }).join('') +
        '</div>' +
        '<div class="pet-adopt-foot">' +
          '<button type="button" class="btn btn-primary" id="petAdoptGo"' + (cur && !st.busy ? '' : ' disabled') + '>' +
            (cur ? '就选「' + esc(cur.name) + '」' : '先点一只喜欢的') +
          '</button>' +
        '</div>' +
      '</section>';
    el.body.innerHTML = html;
    bindShell();

    Array.prototype.forEach.call(el.body.querySelectorAll('[data-adopt]'), function (b) {
      b.addEventListener('click', function () {
        st.pick = b.getAttribute('data-adopt');
        sound('pick');
        render();
      });
    });
    var go = $('petAdoptGo');
    if (go) go.addEventListener('click', adopt);
  }

  function adopt() {
    if (st.busy || !st.pick) return;
    var who = D.getWho();
    var sp = speciesOf(st.pick);
    st.busy = true;
    render();
    D.rpc('pet_adopt', { p_class: who.cls, p_student: who.name, p_pet_key: st.pick })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          say(r && r.reason === 'already_adopted' ? '已经领养过伙伴啦' : '领养失败，请稍后再试');
          return load();
        }
        sound('success');
        st.pick = '';
        st.tab = 'grow';
        say('「' + (r.name || (sp && sp.name) || '伙伴') + '」来到你身边啦');
        return load().then(function () { return loadBag(); });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('领养失败，请检查网络后重试');
        render();
      });
  }

  /* ---------- 渲染：乐园 ---------- */
  function renderPark(h) {
    var p = activePet();
    var html = shellHTML() + topBarHTML(h) +
      (st.tab === 'shop'
        ? shopPageHTML()
        : '<div class="pet-main">' + sideHTML(h, p) + stageHTML(h, p) + '</div>');
    el.body.innerHTML = html;

    bindShell();
    bindPark(h, p);
    if (st.tab === 'shop') renderShop($('petShopBox'), { petPage: true });
    layoutAllSmiles();
  }

  function topBarHTML(h) {
    var food = (h.food || {});
    return '' +
      '<div class="pet-topbar">' +
        '<div class="pet-brand"><span class="pet-brand-dot"></span>班级宠物乐园</div>' +
        '<nav class="pet-menu" id="petMenu">' +
          '<button type="button" data-tab="grow"' + (st.tab === 'grow' ? ' class="on"' : '') + '>培养</button>' +
          '<button type="button" data-tab="shop"' + (st.tab === 'shop' ? ' class="on"' : '') + '>商店</button>' +
        '</nav>' +
        '<div class="pet-chips">' +
          '<span class="pet-chip x-star">星光值 <b>' + num(h.star) + '</b></span>' +
          '<span class="pet-chip x-food">粮食 <b>' + num(food.balance) + '</b></span>' +
        '</div>' +
      '</div>';
  }

  function sideHTML(h, p) {
    var who = D.getWho();
    var av = D.avatarOf(who.name) || '';
    var html = '';
    html += '<aside class="pet-side">';
    html += '<div class="pet-side-cap">正在看着</div>';

    /* 左上角：切换学生 —— 点开座位表（点座位表以外区域自动收起） */
    html += '<div class="pet-who-wrap">' +
      '<button type="button" class="pet-who" id="petWhoBtn" title="点开座位表切换同学">' +
        '<span class="pet-who-av">' + (av ? '<img src="' + esc(av) + '" alt="">' : '<i>' + esc((who.name || '?').slice(0, 1)) + '</i>') + '</span>' +
        '<span class="pet-who-txt"><em>当前同学</em><b>' + esc(who.name) + '</b></span>' +
        '<span class="pet-who-caret">▾</span>' +
      '</button>' +
      '<div class="pet-who-hint">点一下换人 · 按座位找最快</div>' +
    '</div>';

    /* 乐园里一只都没摆：只提示去背包 */
    if (!p) {
      html += '<div class="pet-petname">还没有伙伴在乐园里</div>' +
        '<div class="pet-owner">' + esc(who.name) + ' 的乐园</div>' +
        '<div class="pet-lv-tip">伙伴都收回背包了，打开背包把想见的那只摆出来吧。</div>' +
        '<button type="button" class="pet-side-btn" id="petSideBag">打开背包</button>';
      html += '</aside>';
      return html;
    }

    var sp = speciesOf(p.pet_key) || {};
    var max = Number(p.level) >= 5;
    var all = levelTimes(p), fed = fedTimes(p);
    var pct = max ? 100 : (all > 0 ? Math.min(100, Math.round(fed / all * 100)) : 0);
    var touchLeft = num((h.touch || {}).left);
    var ownedN = (h.pets || []).length, allN = (h.species || []).length;

    html += '<div class="pet-petname">' + esc(sp.name || p.name || p.pet_key) + '</div>';
    html += '<div class="pet-owner">' + esc(who.name) + ' 的伙伴' +
      (p.is_hidden
        ? '<span class="' + (String(p.tier) === 'disaster' ? 'pet-tag-disaster">天灾' : 'pet-tag-mythic">神话') + '</span>'
        : '') + '</div>';

    html += '<div class="pet-lvline">' +
      '<span class="pet-lv">LV.' + num(p.level) + '</span>' +
      '<span class="pet-lv-cap">喂食进度</span>' +
      '<span class="pet-lv-num">' + (max ? '已满级' : fed + ' / ' + all + ' 次') + '</span>' +
    '</div>';
    html += '<div class="pet-bar' + (max ? ' max' : '') + '"><i style="width:' + pct + '%"></i></div>';
    html += '<div class="pet-lv-tip">' +
      (max ? '它已经长成最厉害的样子了' : '再喂 <b>' + needTimes(p) + '</b> 次（' + needFood(p) + ' 粮食）升到 LV.' + (num(p.level) + 1)) +
    '</div>';

    /* 三个真实数据（不做假数值） */
    html += '<div class="pet-stats">' +
      '<div class="pet-stat"><b>' + num((h.food || {}).balance) + '</b><span>粮食</span></div>' +
      '<div class="pet-stat"><b>' + touchLeft + '<i>/5</i></b><span>今日抚摸</span></div>' +
      '<div class="pet-stat"><b>' + ownedN + '<i>/' + allN + '</i></b><span>伙伴</span></div>' +
    '</div>';

    /* 外观切换 */
    html += '<div class="pet-formchips">' +
      formTable(p.tier).map(function (f) {
        var locked = num(p.level) < num(f.unlock_level);
        var on = Number(f.form) === Number(p.form);
        return '<button type="button" class="pet-formchip' + (on ? ' on' : '') + (locked ? ' locked' : '') + '"' +
          (locked ? ' disabled' : '') + ' data-form="' + num(f.form) + '">' +
          esc(f.label) + (locked ? '<i>LV.' + num(f.unlock_level) + '</i>' : '') +
        '</button>';
      }).join('') +
    '</div>';

    /* 今日表现（真实数据） */
    html += '<div class="pet-todaybox">' + todayHTML(h.today) + '</div>';

    html += '</aside>';
    return html;
  }

  /* 中间：共同生活区 —— 所有「已摆放」的宠物站在同一片草地上 */
  function stageHTML(h, p) {
    var pets = placedPets(h);
    var n = pets.length;
    /* 宠物越多，基础体型越小；负外边距让它们挨在一起，像住在一起。
       档位按「共同生活区一行能放几只」倒推：舞台内容宽约 716 个 --u 单位
       （左信息卡 320 + 间距 14 + 舞台内边距 28 + 群组内边距 36），
       每只占 base+8 个单位，相邻两只重叠 16 个单位。
       一行放得下就放一行，放不下由 .pet-crowd 自动换行。 */
    var base = n <= 1 ? 420 : (n <= 2 ? 330 : (n <= 3 ? 220 : (n <= 4 ? 166 : (n <= 8 ? 166 : (n <= 18 ? 110 : 82)))));
    var gap = n <= 1 ? 0 : -8;
    var cost = feedCost();
    var foodBal = num((h.food || {}).balance);

    var html = '<section class="pet-stagecard">';
    html += '<div class="pet-scene">';
    html += '<div class="pet-crowd" style="--crowd-gap:' + gap + '">';
    if (!n) {
      html += '<div class="pet-crowd-empty">乐园里还空着。<br>打开背包，把想见的伙伴摆出来吧。</div>';
    }
    pets.forEach(function (o, idx) {
      var sp = speciesOf(o.pet_key) || {};
      var on = p && o.pet_key === p.pet_key;
      var src = imgOf(sp, o.form);
      html += '<button type="button" class="pet-slot' + (on ? ' on' : '') + '" data-pet="' + esc(o.pet_key) + '"' +
        ' style="--figw:' + Math.round(base * scaleOf(o.level, o.tier)) + ';--i:' + idx + '">' +
        '<span class="pet-slot-lv">Lv.' + num(o.level) + '</span>' +
        (on ? '<span class="pet-bubble" id="petBubble" hidden></span><span class="pet-hearts" id="petHearts"></span>' : '') +
        '<span class="pet-fig idle" data-smile="' + (st.smileKey === o.pet_key ? '1' : '0') + '">' +
          '<img src="' + esc(src) + '" alt="' + esc(sp.name || o.pet_key) + '">' +
          '<svg class="pet-smile" aria-hidden="true"></svg>' +
        '</span>' +
        '<span class="pet-slot-name">' + esc(sp.name || o.pet_key) + '</span>' +
      '</button>';
    });
    html += '</div>';
    html += '</div>';

    if (p) {
      var max = Number(p.level) >= 5;
      var canFeed = !max && foodBal >= cost && needFood(p) > 0 && !st.busy;
      html += '<div class="pet-feedbar">' +
        '<button type="button" class="pet-feedbtn" id="petFeedBtn"' + (canFeed ? '' : ' disabled') + '>' +
          (max ? '已满级' : (foodBal < cost ? '粮食不够' : '喂食')) +
          (max ? '' : '<i>一次 ' + cost + ' 粮食</i>') +
        '</button>' +
        '<div class="pet-feedtip">' +
          (max ? '它已经长成最厉害的样子了'
            : (foodBal < cost
                ? '还差 ' + (cost - foodBal) + ' 份粮食，<button type="button" class="pet-linkbtn" data-goto="shop">去商店换一点</button>'
                : '点一下宠物可以摸摸它，它会对你笑')) +
        '</div>' +
      '</div>';
    }
    html += '</section>';
    return html;
  }

  function shopPageHTML() {
    var eggs = bagEggCount();
    return '<div class="pet-shopwrap">' +
      '<div class="pet-shophead">' +
        '<div class="pet-shoptitle">宠物商店</div>' +
        '<div class="pet-shopsub">用星光值换粮食、宠物蛋和孵化道具；买回来的蛋会放进背包</div>' +
        (eggs ? '<button type="button" class="pet-shop-bagbtn" id="petShopBag">' + ico('box') +
          '背包里有 ' + eggs + ' 颗蛋，去孵化</button>' : '') +
      '</div>' +
      '<div id="petShopBox"></div>' +
    '</div>';
  }

  function todayHTML(t) {
    if (!t) return '<div class="pet-today-note">今天还没有记录。</div>';
    if (!t.has_record && !(num(t.star_today) > 0)) {
      return '<div class="pet-today-note">今天还没写小日记，伙伴在等你回来分享。</div>';
    }
    var chips = '';
    if (t.self_eval != null) {
      chips += '<span class="pet-today-chip' + (num(t.self_eval) >= 4 ? ' good' : '') + '">自评 <b>' + num(t.self_eval) + '</b> 星</span>';
    }
    chips += '<span class="pet-today-chip' + (num(t.positive) >= 2 ? ' good' : '') + '">积极 <b>' + num(t.positive) + '</b></span>';
    chips += '<span class="pet-today-chip">要改 <b>' + num(t.negative) + '</b></span>';
    chips += '<span class="pet-today-chip' + (num(t.star_today) >= 4 ? ' good' : '') + '">今日星光 <b>' + num(t.star_today) + '</b></span>';
    return '<div class="pet-today">' + chips + '</div>';
  }

  function bindPark(h, p) {
    var menu = $('petMenu');
    if (menu) {
      menu.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-tab]') : null;
        if (!b) return;
        var tab = b.getAttribute('data-tab');
        if (tab === st.tab) return;
        st.tab = tab;
        st.whoOpen = false;
        sound('tap');
        render();
      });
    }

    var whoBtn = $('petWhoBtn');
    if (whoBtn) {
      whoBtn.addEventListener('click', function () {
        sound('tap');
        var w = D.getWho();
        if (typeof D.openSeatPicker === 'function') {
          D.openSeatPicker({
            title: '切换同学',
            sub: (w.cls ? w.cls + ' · ' : '') + '点座位上的名字',
            me: w.name,
            roster: (typeof D.getRoster === 'function' && D.getRoster()) || [],
            onPick: function (nm) { switchStudent(nm); }
          });
        } else if (typeof D.openPicker === 'function') {
          D.openPicker();
        }
      });
    }

    var sideBag = $('petSideBag');
    if (sideBag) sideBag.addEventListener('click', openBag);
    var shopBag = $('petShopBag');
    if (shopBag) shopBag.addEventListener('click', openBag);

    Array.prototype.forEach.call(el.body.querySelectorAll('[data-form]'), function (b) {
      b.addEventListener('click', function () { setForm(Number(b.getAttribute('data-form'))); });
    });

    Array.prototype.forEach.call(el.body.querySelectorAll('[data-pet]'), function (b) {
      b.addEventListener('click', function () { tapPet(b.getAttribute('data-pet')); });
    });
    Array.prototype.forEach.call(el.body.querySelectorAll('[data-goto]'), function (b) {
      b.addEventListener('click', function () {
        st.tab = 'shop';
        sound('tap');
        render();
      });
    });

    var fb = $('petFeedBtn');
    if (fb) fb.addEventListener('click', feed);

    /* 图片加载完要重新贴一次表情层 */
    Array.prototype.forEach.call(el.body.querySelectorAll('.pet-fig img'), function (im) {
      im.addEventListener('load', function () { layoutSmile(im.parentNode); });
    });

    /* 一次性动画播完 → 回到待机呼吸（否则会一直停在最后一帧） */
    Array.prototype.forEach.call(el.body.querySelectorAll('.pet-fig'), function (fig) {
      fig.addEventListener('animationend', function (e) {
        if (e.target !== fig) return;
        if (!FIG_ANIMS.some(function (c) { return fig.classList.contains(c); })) return;
        FIG_ANIMS.forEach(function (c) { fig.classList.remove(c); });
        fig.classList.add('idle');
      });
    });
  }

  function switchStudent(name) {
    st.whoOpen = false;
    st.smileKey = '';
    endBeg();
    if (typeof D.switchStudent === 'function') { D.switchStudent(name); return; }
    say('请先在主页选择名字');
  }

  /* ---------- 点宠物 = 看着它 + 摸它 ---------- */
  function tapPet(key) {
    var h = st.home;
    if (!h || st.busy) return;
    if (!ownedOf(key)) return;
    if (h.active_pet !== key) {
      h.active_pet = key;      // 先本地切「正在看着」，服务端由 pet_touch 落库
      st.smileKey = '';
      render();
    }
    /* 今天已经摸够了：不再打扰服务器，直接「讨要食物 → 讨要不成继续撒娇」 */
    if (h.touch && num(h.touch.left) <= 0) {
      if (st.beg && st.beg.key === key) flatter(key);   // 讨要中 / 撒娇中再点一次：换一句继续撒娇
      else begFood(key);
      return;
    }
    touch(key);
  }

  function touch(key) {
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_touch', { p_class: who.cls, p_student: who.name, p_pet_key: key })
      .then(function (r) {
        st.busy = false;
        var h = st.home;
        if (!h) return null;
        if (h.active_pet !== key) h.active_pet = key;
        if (!r || r.ok === false) {
          if (r && r.reason === 'touch_limit') {
            if (h.touch) h.touch.left = 0;
            render();
            begFood(key);
          } else if (r && r.reason === 'not_adopted') {
            say('先领养一只伙伴吧');
            return load();
          } else {
            sound('oops');
            say('摸摸失败，请稍后再试');
            return load();
          }
          return null;
        }
        if (h.touch) h.touch.left = num(r.left);
        st.smileKey = key;
        render();
        startSmile(key);
        animFig(key, 'squash');
        var sp = speciesOf(key) || {};
        var name = sp.name || '伙伴';
        var t = r.today || {};
        var text = '';
        if (r.cheer) {
          sound('success');
          if (r.cheer_reason === 'self_eval') text = '你今天给自己打了 ' + num(t.self_eval) + ' 颗星，' + name + '为你骄傲！';
          else if (r.cheer_reason === 'positive') text = '今天做到了 ' + num(t.positive) + ' 件积极的事，' + name + '都看见了！';
          else text = '今天已经拿到 ' + num(t.star_today) + ' 点星光值，' + name + '吃得饱饱的！';
        } else {
          sound('tap');
          text = t.has_record ? name + '陪你一起加油，明天会更好' : name + '在等你写今天的小日记';
        }
        if (r.cheer) hearts();
        bubble(text, !!r.cheer);
        return null;
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('摸摸失败，请检查网络后重试');
        render();
      });
  }

  function startSmile(key) {
    clearTimeout(st.smileTimer);
    st.smileTimer = setTimeout(function () {
      if (st.smileKey !== key) return;
      st.smileKey = '';
      var fig = el.body && el.body.querySelector('.pet-slot.on .pet-fig');
      if (fig) { fig.setAttribute('data-smile', '0'); layoutSmile(fig); }
    }, 2600);
  }

  function bubble(text, cheer) {
    var b = $('petBubble');
    if (!b) return;
    b.textContent = text;
    b.className = 'pet-bubble' + (cheer ? ' cheer' : '');
    b.hidden = false;
    clearTimeout(st.bubbleTimer);
    st.bubbleTimer = setTimeout(function () { if (b) b.hidden = true; }, cheer ? 4200 : 2600);
  }

  function hearts() {
    var box = $('petHearts');
    if (!box) return;
    var marks = ['♥', '♥', '✦', '♥', '♥'];
    marks.forEach(function (m, i) {
      setTimeout(function () {
        if (!box) return;
        var s = document.createElement('span');
        s.className = 'pet-heart';
        s.textContent = m;
        s.style.left = (18 + i * 15) + '%';
        s.style.animationDelay = (i * 0.05) + 's';
        box.appendChild(s);
        setTimeout(function () { if (s.parentNode) s.parentNode.removeChild(s); }, 1500);
      }, i * 110);
    });
  }

  /* ---------- 喂食（一次 10 粮食） ---------- */
  function feed() {
    var p = activePet();
    if (!p || st.busy) return;
    var who = D.getWho();
    st.busy = true;
    render();
    D.rpc('pet_feed', { p_class: who.cls, p_student: who.name, p_pet_key: p.pet_key, p_amount: 1 })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'not_enough_food') say('粮食不够，先去商店换一点');
          else if (r && r.reason === 'max_level') say('它已经长成最厉害的样子了');
          else say('喂养失败，请稍后再试');
          return load();
        }
        var up = num(r.level) > num(r.level_before);
        endBeg();   // 讨要成功，别再撒娇了
        return load().then(function () { afterFeed(r, up); });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('喂养失败，请检查网络后重试');
        render();
      });
  }

  function afterFeed(r, up) {
    var sp = speciesOf(r.pet_key) || {};
    animFig(r.pet_key, 'jump');
    if (!up) {
      sound('tap');
      var left = needTimes(ownedOf(r.pet_key));
      bubble('吃得好香，再喂 ' + left + ' 次就升级', false);
      return;
    }
    sound('success');
    var unlock = num(r.unlocked_form);
    if (unlock > 0) {
      var f = formOf(unlock, sp.tier) || { label: '新外观' };
      openModal({
        kind: 'levelup',
        shiny: true,
        title: '升到 Lv.' + num(r.level) + ' 了',
        sub: r.max_level ? '「' + esc(sp.name) + '」已经长成最厉害的样子。' : '「' + esc(sp.name) + '」长大了一圈。',
        img: imgOf(sp, unlock),
        tag: '解锁新外观 · ' + esc(f.label),
        actions: [
          { label: '保持现在的样子', cls: 'btn-ghost', fn: function () { closeModal(); bubble('好的，就保持现在这个样子', false); } },
          { label: '换成「' + esc(f.label) + '」', cls: 'btn-primary', fn: function () { closeModal(); setForm(unlock); } }
        ]
      });
    } else {
      openModal({
        kind: 'levelup',
        shiny: true,
        title: '升到 Lv.' + num(r.level) + ' 了',
        sub: r.max_level ? '「' + esc(sp.name) + '」已经长成最厉害的样子。' : '「' + esc(sp.name) + '」长大了一圈。',
        img: imgOf(sp, r.form),
        tag: r.max_level ? '已成熟' : '继续加油',
        actions: [{ label: '太棒了', cls: 'btn-primary', fn: closeModal }]
      });
    }
  }

  /* ---------- 外观 ---------- */
  function setForm(form) {
    var p = activePet();
    if (!p || st.busy) return;
    if (Number(p.form) === Number(form)) return;
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_set_form', { p_class: who.cls, p_student: who.name, p_pet_key: p.pet_key, p_form: form })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'locked') say('这个外观还没解锁，要到 Lv.' + num(r.need_level) + ' 才行');
          else say('换外观失败，请稍后再试');
          return load();
        }
        sound('pick');
        return load().then(function () {
          animFig(null, 'wiggle');
          bubble('换上「' + (r.label || '') + '」啦', false);
        });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('换外观失败，请检查网络后重试');
        render();
      });
  }

  /* ---------- 买粮食 ---------- */
  function buyFood(qty) {
    if (st.busy) return Promise.resolve();
    var who = D.getWho();
    var n = Math.max(1, Math.floor(num(qty) || 1));
    st.busy = true;
    return D.rpc('pet_buy_food', { p_class: who.cls, p_student: who.name, p_qty: n })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'not_enough') say('还差 ' + Math.max(0, num(r.price) - num(r.balance)) + ' 星光值');
          else say('换粮食失败，请稍后再试');
          return load();
        }
        sound('success');
        if (D.onBalance && r.balance != null) D.onBalance(num(r.balance));
        say('换到 ' + n + ' 份粮食');
        return load().then(function () { if (D.onShopChanged) D.onShopChanged(); });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('换粮食失败，请检查网络后重试');
        render();
      });
  }

  /* ---------- 商店：宠物分类（平台商店 / 乐园「商店」页共用） ---------- */
  function renderShop(box, opts) {
    if (!box) return;
    opts = opts || {};
    var mark = opts.petPage ? 'data-pet-page' : 'data-pet-shop';
    var items = (D.getShopItems() || []).filter(function (x) {
      return x.item_type === 'pet_food' || x.item_type === 'pet_egg' ||
             x.item_type === 'pet_tool' || x.item_type === 'plant_seed';
    });
    if (!items.length) {
      box.removeAttribute(mark);
      box.innerHTML = '<div class="empty">宠物商品还没上架，请联系老师</div>';
      return;
    }
    /* 物种图鉴来自 pet_get_home：没读过就先读一次，读完重画。
       用 mark 标记「这块是宠物分类画的」，避免用户已切走时被覆盖 */
    if (!st.home && D.online() && D.getWho().cls) {
      box.setAttribute(mark, '1');
      box.innerHTML = '<div class="loading-row"><span class="spinner"></span>正在加载宠物商品…</div>';
      var seq = ++st.shopSeq;
      load().then(function () {
        if (seq !== st.shopSeq) return;
        if (opts.petPage) {
          if (st.tab === 'shop') render();
          return;
        }
        var again = document.getElementById('shopGroups');
        if (again && !again.hidden && again.getAttribute(mark) === '1') renderShop(again, opts);
      });
      return;
    }
    var h = st.home;

    var foodItem = items.filter(function (x) { return x.item_type === 'pet_food'; })[0];
    var eggs = items.filter(function (x) { return x.item_type === 'pet_egg'; });
    var tools = items.filter(function (x) { return x.item_type === 'pet_tool'; });
    var seeds = items.filter(function (x) { return x.item_type === 'plant_seed'; });
    var blind = eggs.filter(function (x) { return x.item_key === 'egg:blind'; })[0];
    var named = eggs.filter(function (x) { return x.item_key !== 'egg:blind'; });
    var star = D.getBalance() || (h ? num(h.star) : 0);

    var html = '';
    if (!h || !h.adopted) {
      html += '<div class="pet-adopt-tip">还没有领养伙伴。先到「我的宠物」挑一只，宠物蛋才能孵出来。</div>';
    }

    /* 班级等级折扣提示（等级 > 7 才有；数据来自 get_shop_catalog） */
    var meta = D.getShopMeta ? D.getShopMeta() : null;
    var lvl = meta ? num(meta.class_level) : 0;
    var rate = meta ? Number(meta.discount_rate) : 1;
    if (lvl > 7 && rate > 0 && rate < 1) {
      html += '<div class="pet-discount-tip">班级 ' + lvl + ' 级 · 高于 10 星光值的商品打 ' + zheOf(rate) + ' 折</div>';
    }

    html += '<section class="shop-group"><div class="shop-group-title">宠物粮食</div><div class="shop-grid">';
    if (foodItem) {
      html += tileHTML({
        thumb: '<span class="shop-thumb" style="background:#fffaf2;color:#b8781a">' + ico('leaf', 'ico-2x') + '</span>',
        name: foodItem.name,
        price: priceTagHTML(foodItem),
        btn: '<button type="button" class="shop-btn buy" data-pet-food="1">换 1 份</button>' +
             '<button type="button" class="shop-btn buy" data-pet-food="10">换 10 份</button>' +
             '<button type="button" class="shop-btn buy" data-pet-food="50">换 50 份</button>'
      });
    }
    html += '</div></section>';

    if (blind) {
      html += '<section class="shop-group"><div class="shop-group-title">盲盒宠物蛋' +
        '<span class="shop-group-tip">需孵化 6 小时，可用道具加速</span></div><div class="shop-grid">' +
        tileHTML({
          thumb: '<span class="shop-thumb is-img"><img src="' + EGG_SRC + '" alt="" loading="lazy"></span>',
          name: blind.name,
          price: priceTagHTML(blind),
          btn: buyBtnHTML(blind, star, '买进背包')
        }) +
      '</div></section>';
    }

    if (named.length) {
      html += '<section class="shop-group"><div class="shop-group-title">指定宠物蛋' +
        '<span class="shop-group-tip">' + named.length + ' 种 · 背包里用孵蛋器直接打开</span></div><div class="shop-grid">' +
        named.map(function (it) {
          var key = String(it.item_key).replace(/^egg:/, '');
          var sp = speciesOf(key);
          return tileHTML({
            thumb: '<span class="shop-thumb is-img"><img src="' + esc(sp ? smallSrc(sp.baby_img) : EGG_SRC) + '" alt="" loading="lazy"></span>',
            name: it.name,
            price: priceTagHTML(it),
            btn: it.owned
              ? '<span class="shop-btn equipped">已拥有</span>'
              : buyBtnHTML(it, star, '买进背包')
          });
        }).join('') +
      '</div></section>';
    }

    if (tools.length) {
      html += '<section class="shop-group"><div class="shop-group-title">孵化道具' +
        '<span class="shop-group-tip">各加速 3 小时，可重复购买</span></div><div class="shop-grid">' +
        tools.map(function (it) {
          var held = num(it.held);
          return tileHTML({
            thumb: '<span class="shop-thumb" style="background:#eef4ff;color:#3b6fd6">' +
              ico(/tweezers/.test(it.item_key) ? 'key' : 'hourglass', 'ico-2x') + '</span>',
            name: it.name,
            price: priceTagHTML(it),
            btn: buyBtnHTML(it, star, '购买') +
              (held > 0 ? '<span class="shop-btn equipped">背包里有 ' + held + ' 个</span>' : '')
          });
        }).join('') +
      '</div></section>';
    }

    if (seeds.length) {
      html += '<section class="shop-group"><div class="shop-group-title">植物种子' +
        '<span class="shop-group-tip">每颗 5 星光值 · 买回来放进背包</span></div><div class="shop-grid">' +
        seeds.map(function (it) {
          var held = num(it.held);
          var src = it.img_small || it.img || '';
          return tileHTML({
            thumb: src
              ? '<span class="shop-thumb is-img"><img src="' + esc(src) + '" alt="" loading="lazy"></span>'
              : '<span class="shop-thumb" style="background:#eef8ea;color:#4c9a3f">' + ico('leaf', 'ico-2x') + '</span>',
            name: it.name,
            note: it.note || '',
            price: priceTagHTML(it),
            btn: buyBtnHTML(it, star, '买种子') +
              (held > 0 ? '<span class="shop-btn equipped">背包里有 ' + held + ' 颗</span>' : '')
          });
        }).join('') +
      '</div></section>';
    }

    html += '<div class="pet-rule">盲盒蛋开出已拥有的伙伴时，会折算成 <b>15 份粮食</b></div>';

    box.setAttribute(mark, '1');
    box.innerHTML = html;

    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-food]'), function (b) {
      b.addEventListener('click', function () { shopBuyFood(num(b.getAttribute('data-pet-food')), b); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-egg]'), function (b) {
      b.addEventListener('click', function () { shopBuyItem(b.getAttribute('data-pet-egg'), b); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-tool]'), function (b) {
      b.addEventListener('click', function () { shopBuyItem(b.getAttribute('data-pet-tool'), b); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-seed]'), function (b) {
      b.addEventListener('click', function () { shopBuyItem(b.getAttribute('data-pet-seed'), b); });
    });
  }

  function tileHTML(o) {
    return '<div class="shop-item">' + o.thumb +
      '<div class="shop-name">' + esc(o.name) + '</div>' +
      (o.note ? '<div class="pet-shop-note">' + esc(o.note) + '</div>' : '') +
      (o.price || '') +
      '<div class="shop-btn-row">' + o.btn + '</div>' +
    '</div>';
  }

  /* 折扣率 → 「9.5 折」这种写法（最多两位小数，去掉多余的 0） */
  function zheOf(rate) {
    var z = Math.round(rate * 1000) / 100;
    return String(z);
  }

  /* 每种商品单独标出价格；有折扣时折后价在前、原价划掉在后 */
  function priceTagHTML(it) {
    var price = num(it.price);
    var pay = num(it.pay_price == null ? it.price : it.pay_price);
    var off = pay < price;
    return '<div class="pet-pricetag' + (off ? ' is-off' : '') + '">' + ico('star') +
      '<b>' + pay + '</b><span>星光值</span>' +
      (off ? '<s class="pet-price-old">' + price + '</s>' : '') +
    '</div>';
  }

  function buyBtnHTML(it, star, label) {
    var price = num(it.pay_price == null ? it.price : it.pay_price);
    var poor = star < price;
    var attr = it.item_type === 'pet_tool' ? 'data-pet-tool'
             : it.item_type === 'plant_seed' ? 'data-pet-seed'
             : 'data-pet-egg';
    return '<button type="button" class="shop-btn buy' + (poor ? ' poor' : '') + '" ' + attr + '="' + esc(it.item_key) + '">' +
      label +
    '</button>';
  }

  function shopBuyFood(qty, btn) {
    if (st.busy) return;
    if (btn) btn.disabled = true;
    /* st.busy 已防连点；成功时整块重画（按钮重建），失败时兜底恢复可点 */
    buyFood(qty).then(function () { if (btn) btn.disabled = false; });
  }

  /* 买蛋 / 买道具：都进背包，不当场开 */
  function shopBuyItem(itemKey, btn) {
    if (st.busy) return;
    var who = D.getWho();
    if (!who.cls || !who.name) { say('请先选择你的名字'); return; }
    st.busy = true;
    if (btn) btn.disabled = true;
    D.rpc('buy_shop_item', { p_class: who.cls, p_student: who.name, p_item_key: itemKey })
      .then(function (res) {
        st.busy = false;
        if (btn) btn.disabled = false;
        if (!res || res.ok === false) {
          sound('oops');
          if (res && res.reason === 'not_enough') say('还差 ' + Math.max(0, num(res.price) - num(res.balance)) + ' 星光值');
          else if (res && res.reason === 'owned') say('这只伙伴已经拥有啦');
          else if (res && res.reason === 'in_bag') say('背包里已经有这颗蛋了');
          else say('购买失败，请稍后再试');
          if (D.onShopChanged) D.onShopChanged();
          return null;
        }
        if (D.onBalance && res.balance != null) D.onBalance(num(res.balance));
        sound('success');
        return load().then(function () {
          return loadBag();
        }).then(function () {
          if (D.onShopChanged) D.onShopChanged();
          if (res.item_type === 'pet_egg') {
            say(res.is_blind ? '盲盒蛋已放进背包，孵化 6 小时后可以打开' : '指定蛋已放进背包，打开背包就能孵化');
          } else if (res.item_type === 'plant_seed') {
            say('「' + (res.name || '种子') + '」已放进背包');
          } else {
            say('「' + (res.name || '道具') + '」已放进背包');
          }
        });
      })
      .catch(function () {
        st.busy = false;
        if (btn) btn.disabled = false;
        sound('oops');
        say('购买失败，请检查网络后重试');
      });
  }

  /* 开蛋结果弹窗（先晃蛋，再揭晓） */
  function showEgg(egg) {
    var sp = speciesOf(egg.pet_key) || {};
    var name = egg.name || sp.name || '新伙伴';
    var img = (sp.stages ? imgOf(sp, 1) : '') || sp.adult_img || sp.baby_img || EGG_SRC;
    var tag = '', tagCls = '';
    if (egg.is_hidden) {
      if (String(sp.tier) === 'disaster') { tag = '天灾伙伴'; tagCls = ' disaster-tag'; }
      else { tag = '神话伙伴'; tagCls = ' hidden-tag'; }
    }
    else if (egg.duplicated) { tag = '重复 · 折算 ' + (num(egg.food_compensation) || 15) + ' 份粮食'; tagCls = ' dup-tag'; }
    else { tag = '新伙伴'; }

    openModal({
      kind: 'egg',
      shiny: !!egg.is_hidden,
      eggFirst: true,
      title: egg.duplicated ? '又孵出一只「' + esc(name) + '」' : '孵出了「' + esc(name) + '」',
      sub: egg.duplicated
        ? '这只你已经有了，' + (num(egg.food_compensation) || 15) + ' 份粮食已经放进背包。'
        : (sp.copy ? esc(sp.copy) : '它来到你身边啦，已排到乐园的下一个位置。'),
      img: img,
      tag: tag,
      tagCls: tagCls,
      actions: [{ label: '收下', cls: 'btn-primary', fn: closeModal }]
    });
  }

  /* ---------- 背包弹窗 ---------- */
  function openBag() {
    if (!st.home || !st.home.adopted) { say('先领养一只伙伴吧'); return; }
    st.bagOpen = true;
    sound('tap');
    if (el.bagModal) el.bagModal.classList.add('show');
    /* 蛋数多时默认落在「蛋」页签 */
    if (bagEggCount() > 0) st.bagTab = 'eggs';
    renderBag();
    /* 种子数量来自商店目录，先刷新目录再读背包，读完重画（数量才是最新的） */
    Promise.resolve(D.refreshShop ? D.refreshShop() : null)
      .then(function () { return loadBag(); })
      .then(function () { if (st.bagOpen) renderBag(); })
      .catch(function () {});
  }
  function closeBag() {
    st.bagOpen = false;
    if (el.bagModal) el.bagModal.classList.remove('show');
    stopTick();
  }

  function renderBag() {
    if (!el.bagCard) return;
    var b = st.bag;
    var pets = (b && b.pets) || [];
    var eggs = bagEggs();
    var inc = bagItem('incubator');
    var tbox = bagItem('timebox');
    var twz = bagItem('tweezers');

    var html = '' +
      '<div class="pet-bag-head">' +
        '<div class="pet-bag-title">' + ico('box') + '宠物背包</div>' +
        '<button type="button" class="pet-bag-x" id="petBagX" aria-label="关闭">×</button>' +
      '</div>' +
      '<div class="pet-bag-tabs" id="petBagTabs">' +
        '<button type="button" data-bagtab="pets"' + (st.bagTab === 'pets' ? ' class="on"' : '') + '>伙伴 <i>' + pets.length + '</i></button>' +
        '<button type="button" data-bagtab="eggs"' + (st.bagTab === 'eggs' ? ' class="on"' : '') + '>蛋 <i>' + eggs.length + '</i></button>' +
        '<button type="button" data-bagtab="items"' + (st.bagTab === 'items' ? ' class="on"' : '') + '>道具·种子 <i>' + (inc + tbox + twz + seedCount()) + '</i></button>' +
      '</div>' +
      '<div class="pet-bag-body" id="petBagBody"></div>';

    el.bagCard.innerHTML = html;

    var x = $('petBagX');
    if (x) x.addEventListener('click', closeBag);
    var tabs = $('petBagTabs');
    if (tabs) {
      tabs.addEventListener('click', function (e) {
        var t = e.target.closest ? e.target.closest('[data-bagtab]') : null;
        if (!t) return;
        st.bagTab = t.getAttribute('data-bagtab');
        sound('tap');
        renderBag();
      });
    }
    renderBagBody();
  }

  function renderBagBody() {
    var box = $('petBagBody');
    if (!box) return;
    var b = st.bag;
    if (!b) {
      box.innerHTML = '<div class="loading-row"><span class="spinner"></span>正在打开背包…</div>';
      return;
    }
    var html = '';
    if (st.bagTab === 'pets') html = bagPetsHTML(b);
    else if (st.bagTab === 'eggs') html = bagEggsHTML(b);
    else html = bagItemsHTML(b);
    box.innerHTML = html;

    /* 伙伴：摆放 / 收回 */
    Array.prototype.forEach.call(box.querySelectorAll('[data-place]'), function (btn) {
      btn.addEventListener('click', function () {
        setPlaced(btn.getAttribute('data-place'), btn.getAttribute('data-put') === '1');
      });
    });
    /* 蛋：孵化 / 加速 */
    Array.prototype.forEach.call(box.querySelectorAll('[data-hatch]'), function (btn) {
      btn.addEventListener('click', function () { hatchEgg(btn.getAttribute('data-hatch')); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-speed]'), function (btn) {
      btn.addEventListener('click', function () {
        speedupEgg(btn.getAttribute('data-egg'), btn.getAttribute('data-speed'));
      });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-bag-goto]'), function (btn) {
      btn.addEventListener('click', function () {
        closeBag();
        st.tab = 'shop';
        render();
      });
    });
    startTick();
  }

  function bagPetsHTML(b) {
    var pets = (b.pets || []);
    if (!pets.length) {
      return '<div class="pet-bag-empty">背包里还没有伙伴。</div>';
    }
    return '<div class="pet-bag-hint">摆在乐园里的伙伴会出现在共同生活区；收回背包的伙伴只留在这里。</div>' +
      '<div class="pet-bag-grid">' +
      pets.map(function (o) {
        var sp = { baby_img: o.baby_img, adult_img: o.adult_img, skin_img: o.skin_img,
                   stages: o.stages, tier: o.tier };
        var put = o.placed !== false;
        return '<div class="pet-bag-pet' + (put ? ' on' : '') + '">' +
          '<span class="pet-bag-lv">Lv.' + num(o.level) + '</span>' +
          '<span class="pet-bag-fig"><img src="' + esc(imgOf(sp, o.form)) + '" alt="" loading="lazy"></span>' +
          '<span class="pet-bag-name">' + esc(o.name || o.pet_key) +
            (o.is_hidden ? '<em class="' + (String(o.tier) === 'disaster' ? 'pet-tag-disaster">天灾' : 'pet-tag-mythic">神话') + '</em>' : '') + '</span>' +
          '<button type="button" class="pet-bag-btn' + (put ? ' off' : '') + '" data-place="' + esc(o.pet_key) + '" data-put="' + (put ? '0' : '1') + '">' +
            (put ? '收回背包' : '摆到乐园') +
          '</button>' +
        '</div>';
      }).join('') +
      '</div>';
  }

  function bagEggsHTML(b) {
    var eggs = bagEggs();
    if (!eggs.length) {
      return '<div class="pet-bag-empty">背包里没有蛋。<br>' +
        '<button type="button" class="pet-bag-btn" data-bag-goto="1">去商店买一颗</button></div>';
    }
    var tbox = bagItem('timebox'), twz = bagItem('tweezers');
    return '<div class="pet-bag-hint">指定蛋用小型孵蛋器直接打开；盲盒蛋要孵化 6 小时，可以用道具加速。</div>' +
      '<div class="pet-bag-eggs">' +
      eggs.map(function (e) {
        var ready = !!e.ready;
        var left = num(e.remain_sec);
        var html = '<div class="pet-bag-egg' + (ready ? ' ready' : '') + '">' +
          '<span class="pet-bag-eggfig">' +
            (e.is_blind || !e.img
              ? '<img src="' + EGG_SRC + '" alt="" loading="lazy">'
              : '<img src="' + esc(e.img) + '" alt="" loading="lazy">') +
          '</span>' +
          '<div class="pet-bag-eggmain">' +
            '<div class="pet-bag-eggname">' + esc(e.name || '宠物蛋') +
              (e.is_blind ? '<em class="pet-tag-blind">盲盒</em>' : '<em class="pet-tag-named">指定</em>') +
            '</div>';
        if (e.is_blind) {
          html += '<div class="pet-bag-eggstate" data-egg-state="' + esc(e.id) + '">' +
            (ready ? '孵化完成，可以打开了' : '孵化中，还需 <b data-egg-left="' + esc(e.id) + '">' + fmtLeft(left) + '</b>') +
          '</div>';
          if (!ready) {
            html += '<div class="pet-bag-eggtip">已加速 ' + Math.round(num(e.speedup_sec) / 3600) + ' 小时</div>';
          }
        } else {
          html += '<div class="pet-bag-eggstate">用小型孵蛋器可以直接打开</div>';
        }
        html += '</div><div class="pet-bag-eggacts">';
        if (ready) {
          html += '<button type="button" class="pet-bag-btn primary" data-hatch="' + esc(e.id) + '">' +
            (e.is_blind ? '打开' : '用孵蛋器打开') + '</button>';
        } else {
          html += '<button type="button" class="pet-bag-btn" data-speed="timebox" data-egg="' + esc(e.id) + '"' +
            (tbox > 0 ? '' : ' disabled') + '>时空孵化箱 ×' + tbox + '</button>' +
            '<button type="button" class="pet-bag-btn" data-speed="tweezers" data-egg="' + esc(e.id) + '"' +
            (twz > 0 ? '' : ' disabled') + '>镊子 ×' + twz + '</button>' +
            (tbox + twz === 0 ? '<button type="button" class="pet-bag-btn ghost" data-bag-goto="1">去买加速道具</button>' : '');
        }
        html += '</div></div>';
        return html;
      }).join('') +
      '</div>';
  }

  function bagItemsHTML() {
    var inc = bagItem('incubator'), tbox = bagItem('timebox'), twz = bagItem('tweezers');
    var seeds = bagSeeds();
    return '<div class="pet-bag-items">' +
      '<div class="pet-bag-item">' +
        '<span class="pet-bag-itemico" style="background:#fff5e3;color:#c98a1b">' + ico('home', 'ico-2x') + '</span>' +
        '<div class="pet-bag-itemmain">' +
          '<div class="pet-bag-itemname">小型孵蛋器 <em class="pet-tag-perm">永久</em></div>' +
          '<div class="pet-bag-itemnote">每人一个，打开指定蛋时使用，不会消耗</div>' +
        '</div>' +
        '<span class="pet-bag-qty">×' + inc + '</span>' +
      '</div>' +
      '<div class="pet-bag-item">' +
        '<span class="pet-bag-itemico" style="background:#eef4ff;color:#3b6fd6">' + ico('hourglass', 'ico-2x') + '</span>' +
        '<div class="pet-bag-itemmain">' +
          '<div class="pet-bag-itemname">时空孵化箱</div>' +
          '<div class="pet-bag-itemnote">让孵化中的盲盒蛋提前 3 小时出壳</div>' +
        '</div>' +
        '<span class="pet-bag-qty">×' + tbox + '</span>' +
      '</div>' +
      '<div class="pet-bag-item">' +
        '<span class="pet-bag-itemico" style="background:#eef4ff;color:#3b6fd6">' + ico('key', 'ico-2x') + '</span>' +
        '<div class="pet-bag-itemmain">' +
          '<div class="pet-bag-itemname">镊子</div>' +
          '<div class="pet-bag-itemnote">让孵化中的盲盒蛋提前 3 小时出壳</div>' +
        '</div>' +
        '<span class="pet-bag-qty">×' + twz + '</span>' +
      '</div>' +
      (seeds.length
        ? '<div class="pet-bag-sub">植物种子</div>' +
          seeds.map(function (s) {
            var src = s.img_small || s.img || '';
            return '<div class="pet-bag-item">' +
              '<span class="pet-bag-itemico is-img">' +
                (src ? '<img src="' + esc(src) + '" alt="" loading="lazy">' : ico('leaf', 'ico-2x')) +
              '</span>' +
              '<div class="pet-bag-itemmain">' +
                '<div class="pet-bag-itemname">' + esc(s.name) + '</div>' +
                '<div class="pet-bag-itemnote">' + esc(s.note || '') + '</div>' +
              '</div>' +
              '<span class="pet-bag-qty">×' + num(s.held) + '</span>' +
            '</div>';
          }).join('')
        : '') +
      (tbox + twz === 0
        ? '<button type="button" class="pet-bag-btn ghost" data-bag-goto="1">去商店买加速道具</button>'
        : '') +
    '</div>';
  }

  /* 孵化倒计时：每秒把剩余秒数减一，只改文字，不整块重画 */
  function startTick() {
    stopTick();
    if (!st.bagOpen || st.bagTab !== 'eggs') return;
    var eggs = bagEggs();
    if (!eggs.some(function (e) { return !e.ready; })) return;
    st.tickTimer = setInterval(function () {
      if (!st.bagOpen) { stopTick(); return; }
      var becameReady = false;
      eggs.forEach(function (e) {
        if (e.ready) return;
        e.remain_sec = Math.max(0, num(e.remain_sec) - 1);
        if (e.remain_sec <= 0) { e.ready = true; becameReady = true; }
      });
      if (becameReady) { renderBagBody(); return; }
      eggs.forEach(function (e) {
        if (e.ready) return;
        var n = el.bagCard && el.bagCard.querySelector('[data-egg-left="' + e.id + '"]');
        if (n) n.textContent = fmtLeft(e.remain_sec);
      });
    }, 1000);
  }
  function stopTick() {
    if (st.tickTimer) { clearInterval(st.tickTimer); st.tickTimer = 0; }
  }

  function setPlaced(key, put) {
    if (st.busy) return;
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_set_placed', { p_class: who.cls, p_student: who.name, p_pet_key: key, p_placed: !!put })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          say(r && r.reason === 'no_pet' ? '背包里没有这只伙伴' : '操作失败，请稍后再试');
          return loadBag();
        }
        sound('pick');
        say(put ? '已经摆到乐园里啦' : '已经收回背包');
        return load().then(function () { return loadBag(); });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('操作失败，请检查网络后重试');
      });
  }

  function hatchEgg(eggId) {
    if (st.busy) return;
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_bag_hatch', { p_class: who.cls, p_student: who.name, p_egg_id: eggId })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'not_ready') say('还没孵化好，还要 ' + fmtLeft(r.remain_sec));
          else if (r && r.reason === 'already_used') say('这颗蛋已经打开过了');
          else if (r && r.reason === 'no_incubator') say('背包里没有小型孵蛋器');
          else say('孵化失败，请稍后再试');
          return loadBag();
        }
        sound('success');
        return load().then(function () { return loadBag(); }).then(function () {
          if (D.onShopChanged) D.onShopChanged();
          showEgg(r);
        });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('孵化失败，请检查网络后重试');
      });
  }

  function speedupEgg(eggId, tool) {
    if (st.busy) return;
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_bag_speedup', { p_class: who.cls, p_student: who.name, p_egg_id: eggId, p_tool: tool })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'no_tool') say('背包里没有这个道具，先去商店买一个');
          else if (r && r.reason === 'already_ready') say('已经孵化完成了，不用再加速');
          else if (r && r.reason === 'not_needed') say('指定蛋不用加速，直接打开就行');
          else say('加速失败，请稍后再试');
          return loadBag();
        }
        sound('pick');
        say(r.ready ? '孵化完成，可以打开了' : '加速 3 小时，还需 ' + fmtLeft(r.remain_sec));
        return loadBag();
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('加速失败，请检查网络后重试');
      });
  }

  /* ---------- 弹窗 ---------- */
  function openModal(o) {
    if (!el.modal || !el.card) return;
    st.modalKind = o.kind || '';
    var html = '';
    if (o.tag) html += '<span class="pet-modal-tag' + (o.tagCls || '') + '">' + o.tag + '</span>';
    html += '<h3>' + o.title + '</h3>';
    if (o.sub) html += '<div class="pet-modal-sub">' + o.sub + '</div>';
    html += '<img id="petModalImg" class="' + (o.eggFirst ? 'pet-modal-egg' : '') + '" src="' +
      (o.eggFirst ? EGG_SRC : esc(o.img || '')) + '" alt="">';
    html += '<div class="pet-modal-actions" id="petModalActions"></div>';
    el.card.className = 'modal pet-modal' + (o.shiny ? ' shiny' : '');
    el.card.innerHTML = html;
    var box = $('petModalActions');
    (o.actions || []).forEach(function (a) {
      var b = document.createElement('button');
      b.type = 'button';
      b.className = 'btn ' + (a.cls || 'btn-primary');
      b.textContent = a.label;
      b.addEventListener('click', a.fn);
      box.appendChild(b);
    });
    el.modal.classList.add('show');

    if (o.eggFirst) {
      setTimeout(function () {
        var im = $('petModalImg');
        if (im && el.modal.classList.contains('show') && st.modalKind === 'egg') {
          im.classList.remove('pet-modal-egg');
          im.src = o.img || EGG_SRC;
        }
      }, 900);
    }
  }

  function closeModal() {
    if (!el.modal) return;
    el.modal.classList.remove('show');
    st.modalKind = '';
  }

  /* ---------- 生命周期 ---------- */
  function init(dep) {
    for (var k in dep) if (Object.prototype.hasOwnProperty.call(dep, k)) D[k] = dep[k];
    el.body = $('petBody');
    el.banner = $('petBanner');
    el.starLabel = $('petStarLabel');
    el.modal = $('petModal');
    el.card = $('petModalCard');
    el.bagModal = $('petBagModal');
    el.bagCard = $('petBagCard');
    if (el.modal) {
      el.modal.addEventListener('click', function (e) { if (e.target === el.modal) closeModal(); });
    }
    if (el.bagModal) {
      el.bagModal.addEventListener('click', function (e) { if (e.target === el.bagModal) closeBag(); });
    }
    /* 窗口尺寸变了，宠物格子大小跟着变，表情层要重新贴 */
    var timer = 0;
    window.addEventListener('resize', function () {
      if (!st.open) return;
      clearTimeout(timer);
      timer = setTimeout(layoutAllSmiles, 120);
    });
  }

  function open() {
    st.open = true;
    st.pick = '';
    st.busy = false;
    st.tab = 'grow';
    st.whoOpen = false;
    st.smileKey = '';
    st.bag = null;
    clearTimeout(st.smileTimer);
    if (el.banner) el.banner.hidden = !!D.online();
    if (el.body) el.body.innerHTML = shellHTML() +
      '<div class="loading-row"><span class="spinner"></span>正在找你的伙伴…</div>';
    bindShell();
    return load().then(function (h) {
      if (h && h.adopted) return loadBag();
      return null;
    });
  }

  function close() {
    st.open = false;
    st.busy = false;
    st.whoOpen = false;
    st.smileKey = '';
    st.bag = null;
    clearTimeout(st.bubbleTimer);
    clearTimeout(st.smileTimer);
    stopTick();
    closeModal();
    closeBag();
  }

  /* 浏览器返回键：先收弹窗 / 背包 / 下拉 / 商店页。返回 true 表示已处理 */
  function handleBack() {
    if (el.modal && el.modal.classList.contains('show')) { closeModal(); return true; }
    if (st.bagOpen) { closeBag(); return true; }
    if (typeof D.isSeatPickerOpen === 'function' && D.isSeatPickerOpen()) {
      if (typeof D.closeSeatPicker === 'function') D.closeSeatPicker();
      return true;
    }
    if (st.open && st.tab === 'shop') { st.tab = 'grow'; render(); return true; }
    return false;
  }

  window.PetPark = {
    init: init,
    open: open,
    close: close,
    isOpen: function () { return st.open; },
    handleBack: handleBack,
    refresh: function () {
      if (!st.open) return Promise.resolve(null);
      return load().then(function (h) { if (h && h.adopted) return loadBag(); return null; });
    },
    renderShop: renderShop,
    showEgg: showEgg,
    openBag: openBag
  };
})();
