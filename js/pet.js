/* ============================================================================
 * 宠物养成 · js/pet.js（v238 乐园版）
 * ----------------------------------------------------------------------------
 * 学生端宠物模块：领养 / 喂养 / 外观切换 / 抚摸微笑 / 买粮食 / 开蛋。
 *
 * 界面结构（参考「班级宠物乐园」）：
 *   顶部：品牌 + 菜单（只有「培养」「商店」）+ 星光值/粮食
 *   左侧绿色信息卡：切换学生（正在看着）/ 宠物名 / XX 的伙伴 / LV + 喂食进度 /
 *                   粮食·抚摸·伙伴三个真实数据 / 外观切换 / 返回
 *   右侧白色舞台：每只宠物一个固定位置（slot），点哪只就看着哪只并摸它
 *   底部：只有「喂食」一个按钮（一次 10 粮食）
 *
 * 依赖由 student.js 注入（init），本文件不直接碰 supabase：
 *   rpc(fn, args) -> Promise<data>     getWho() -> {cls, name}
 *   online() -> bool                   toast(msg)   sfx   esc(s)
 *   onBalance(balance)                 getShopItems()   getBalance()
 *   onShopChanged()                    买完让平台商店刷新
 *   getRoster() -> [姓名]              switchStudent(name)  换人（走 pickName）
 *   openPicker(cb)                     名单读不到时的兜底点名面板
 *   avatarOf(name) -> 图片地址或 ''    onBack()  返回个人主页
 *
 * 口径（与 database/158-pet-module.sql 一致，前端不得自行推导）：
 *   · 等级、粮食、是否解锁外观全部以服务端返回为准
 *   · 一次喂食 = 10 份粮食；普通宠物每级 4/6/8/10 次，神话宠物 6/8/10/12 次
 *   · 升级**不自动换外观**，由学生自己选
 *   · 抚摸每天 5 次，不改等级不改粮食，只根据当天表现给鼓励
 *   · 微笑是叠加的表情层：数据来自 js/pet-face.js（window.PET_FACE）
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
    getBalance: function () { return 0; },
    onShopChanged: null,
    getRoster: function () { return []; },
    switchStudent: null,
    openPicker: null,
    avatarOf: function () { return ''; },
    onBack: null
  };

  var EGG_SRC = 'assets/pets/egg.webp';

  var st = {
    open: false,
    home: null,        // pet_get_home 的返回
    seq: 0,            // 换人后丢弃上一位同学的迟到响应
    pick: '',          // 领养页当前选中的物种
    busy: false,       // 正在提交，避免连点
    tab: 'grow',       // grow 培养 / shop 商店
    whoOpen: false,    // 左上角学生下拉是否展开
    smileKey: '',      // 正在微笑的宠物
    smileTimer: 0,
    bubbleTimer: 0,
    modalKind: '',     // 当前弹窗类型（空 = 无弹窗）
    shopSeq: 0
  };
  var el = {};

  function $(id) { return document.getElementById(id); }
  function sound(name) { if (D.sfx && typeof D.sfx[name] === 'function') { try { D.sfx[name](); } catch (e) {} } }
  function say(msg) { D.toast(msg); }
  function esc(s) { return D.esc(s); }
  function num(v) { var n = Number(v); return isFinite(n) ? n : 0; }

  /* ---------- 小工具 ---------- */
  function smallSrc(src) { return String(src || '').replace(/\.webp$/, '-s.webp'); }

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
  function formOf(form) {
    var list = (st.home && st.home.forms) || [];
    for (var i = 0; i < list.length; i++) if (Number(list[i].form) === Number(form)) return list[i];
    return null;
  }

  /* 某个物种在某个外观下用哪张图：skin 缺失时回退成年体 */
  function imgOf(sp, form, sm) {
    if (!sp) return '';
    var f = formOf(form) || { stage: 'baby' };
    var src = '';
    if (f.stage === 'skin') src = sp.skin_img || sp.adult_img || sp.baby_img;
    else if (f.stage === 'adult') src = sp.adult_img || sp.baby_img;
    else src = sp.baby_img || sp.adult_img;
    return sm ? smallSrc(src) : src;
  }

  function activePet() {
    if (!st.home) return null;
    var key = st.home.active_pet;
    var p = key ? ownedOf(key) : null;
    return p || (st.home.pets && st.home.pets[0]) || null;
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
    if (!el.body) return;
    var figs = el.body.querySelectorAll('.pet-fig');
    for (var i = 0; i < figs.length; i++) layoutSmile(figs[i]);
  }

  /* ---------- 加载 ---------- */
  function load() {
    var who = D.getWho();
    if (!who.cls || !who.name || !D.online()) { st.home = null; render(); return Promise.resolve(null); }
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

  /* ---------- 渲染：入口 ---------- */
  function render() {
    if (!el.body) return;
    if (el.banner) el.banner.hidden = !!D.online();
    /* 宠物页没打开时（平台商店的宠物分类在读图鉴）不重画页面 */
    if (!st.open) return;
    var h = st.home;
    if (!h) {
      el.body.innerHTML = D.online()
        ? '<div class="empty">宠物信息暂时读不到，请稍后刷新重试</div>'
        : '';
      return;
    }
    if (!h.adopted || !(h.pets || []).length) { renderAdopt(h); return; }
    renderPark(h);
  }

  /* ---------- 渲染：领养 ---------- */
  function renderAdopt(h) {
    var list = (h.species || []).filter(function (s) { return !s.is_hidden; });
    var cur = speciesOf(st.pick);
    var who = D.getWho();
    var html = '' +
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
        return load();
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
    if (!p) { el.body.innerHTML = '<div class="empty">还没有伙伴，请刷新重试</div>'; return; }
    var html = '' +
      topBarHTML(h) +
      (st.tab === 'shop'
        ? '<div class="pet-shopwrap"><div class="pet-shophead">' +
            '<div class="pet-shoptitle">宠物商店</div>' +
            '<div class="pet-shopsub">用星光值换粮食、孵宠物蛋；新伙伴会自己排到乐园的下一个位置</div>' +
          '</div><div id="petShopBox"></div></div>'
        : '<div class="pet-main">' + sideHTML(h, p) + stageHTML(h, p) + '</div>');
    el.body.innerHTML = html;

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
    var sp = speciesOf(p.pet_key) || {};
    var who = D.getWho();
    var max = Number(p.level) >= 5;
    var all = levelTimes(p), fed = fedTimes(p);
    var pct = max ? 100 : (all > 0 ? Math.min(100, Math.round(fed / all * 100)) : 0);
    var touchLeft = num((h.touch || {}).left);
    var ownedN = (h.pets || []).length, allN = (h.species || []).length;
    var av = D.avatarOf(who.name) || '';

    var html = '';
    html += '<aside class="pet-side">';
    html += '<div class="pet-side-cap">正在看着</div>';

    /* 左上角：切换学生 */
    html += '<div class="pet-who-wrap">' +
      '<button type="button" class="pet-who" id="petWhoBtn" aria-expanded="' + (st.whoOpen ? 'true' : 'false') + '">' +
        '<span class="pet-who-av">' + (av ? '<img src="' + esc(av) + '" alt="">' : '<i>' + esc((who.name || '?').slice(0, 1)) + '</i>') + '</span>' +
        '<span class="pet-who-txt"><em>当前同学</em><b>' + esc(who.name) + '</b></span>' +
        '<span class="pet-who-caret">' + (st.whoOpen ? '▴' : '▾') + '</span>' +
      '</button>';
    if (st.whoOpen) {
      var roster = (D.getRoster() || []).filter(function (n) { return n && n !== who.name; });
      html += '<div class="pet-who-list" id="petWhoList">';
      if (roster.length) {
        html += '<div class="pet-who-grid">' + roster.map(function (n) {
          return '<button type="button" class="pet-who-item" data-who="' + esc(n) + '">' + esc(n) + '</button>';
        }).join('') + '</div>';
      } else {
        html += '<div class="pet-who-empty">名单还没加载出来</div>';
      }
      html += '<button type="button" class="pet-who-more" id="petWhoMore">打开全班点名面板</button>';
      html += '</div>';
    }
    html += '</div>';

    html += '<div class="pet-petname">' + esc(sp.name || p.name || p.pet_key) + '</div>';
    html += '<div class="pet-owner">' + esc(who.name) + ' 的伙伴' +
      (p.is_hidden ? '<span class="pet-tag-mythic">神话</span>' : '') + '</div>';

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
      (h.forms || []).map(function (f) {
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

    html += '<button type="button" class="pet-backlink" id="petBackLink">返回个人主页<span>↗</span></button>';
    html += '</aside>';
    return html;
  }

  function stageHTML(h, p) {
    var pets = (h.pets || []).slice().sort(function (a, b) {
      return (num(a.slot) || 999) - (num(b.slot) || 999);
    });
    var n = pets.length;
    var cols = n <= 1 ? 1 : (n <= 4 ? 2 : (n <= 9 ? 3 : (n <= 16 ? 4 : 5)));
    var base = n <= 1 ? 460 : (n <= 2 ? 300 : (n <= 4 ? 240 : (n <= 9 ? 170 : (n <= 16 ? 130 : 104))));
    var cost = feedCost();
    var foodBal = num((h.food || {}).balance);
    var max = Number(p.level) >= 5;
    var canFeed = !max && foodBal >= cost && needFood(p) > 0 && !st.busy;

    var html = '<section class="pet-stagecard">';
    html += '<div class="pet-grid" style="--cols:' + cols + '">';
    pets.forEach(function (o) {
      var sp = speciesOf(o.pet_key) || {};
      var on = o.pet_key === p.pet_key;
      var src = imgOf(sp, o.form);
      html += '<button type="button" class="pet-slot' + (on ? ' on' : '') + '" data-pet="' + esc(o.pet_key) + '"' +
        ' style="--figw:' + Math.round(base * scaleOf(o.level, o.tier)) + 'px">' +
        '<span class="pet-slot-lv">Lv.' + num(o.level) + '</span>' +
        (on ? '<span class="pet-bubble" id="petBubble" hidden></span><span class="pet-hearts" id="petHearts"></span>' : '') +
        '<span class="pet-fig" data-smile="' + (st.smileKey === o.pet_key ? '1' : '0') + '">' +
          '<img src="' + esc(src) + '" alt="' + esc(sp.name || o.pet_key) + '">' +
          '<svg class="pet-smile" aria-hidden="true"></svg>' +
        '</span>' +
        '<span class="pet-slot-name">' + esc(sp.name || o.pet_key) + '</span>' +
      '</button>';
    });
    /* 还能再摆：点一下去商店 */
    if (n < (h.species || []).length) {
      html += '<button type="button" class="pet-slot is-empty" data-goto="shop">' +
        '<span class="pet-slot-plus">＋</span>' +
        '<span class="pet-slot-name">再添一位伙伴</span>' +
      '</button>';
    }
    html += '</div>';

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
    html += '</section>';
    return html;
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
        st.whoOpen = !st.whoOpen;
        sound('tap');
        render();
      });
    }
    var whoList = $('petWhoList');
    if (whoList) {
      whoList.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-who]') : null;
        if (b) { switchStudent(b.getAttribute('data-who')); return; }
        if (e.target && e.target.id === 'petWhoMore') {
          st.whoOpen = false;
          render();
          if (typeof D.openPicker === 'function') D.openPicker();
        }
      });
    }

    var back = $('petBackLink');
    if (back) back.addEventListener('click', function () { if (typeof D.onBack === 'function') D.onBack(); });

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

    /* 图片加载完 / 窗口变化都要重新贴一次表情层 */
    Array.prototype.forEach.call(el.body.querySelectorAll('.pet-fig img'), function (im) {
      im.addEventListener('load', function () { layoutSmile(im.parentNode); });
    });
  }

  function switchStudent(name) {
    st.whoOpen = false;
    st.smileKey = '';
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
            sound('tap');
            render();
            bubble('今天摸够啦，明天再来', false);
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
    var slot = el.body && el.body.querySelector('.pet-slot.on');
    var fig = slot && slot.querySelector('.pet-fig');
    if (fig) { fig.classList.remove('jump'); void fig.offsetWidth; fig.classList.add('jump'); }
    if (!up) {
      sound('tap');
      var left = needTimes(ownedOf(r.pet_key));
      bubble('吃得好香，再喂 ' + left + ' 次就升级', false);
      return;
    }
    sound('success');
    var unlock = num(r.unlocked_form);
    if (unlock > 0) {
      var f = formOf(unlock) || { label: '新外观' };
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
          var fig = el.body && el.body.querySelector('.pet-slot.on .pet-fig');
          if (fig) { fig.classList.remove('wiggle'); void fig.offsetWidth; fig.classList.add('wiggle'); }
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
      return x.item_type === 'pet_food' || x.item_type === 'pet_egg';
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
    var blind = eggs.filter(function (x) { return x.item_key === 'egg:blind'; })[0];
    var named = eggs.filter(function (x) { return x.item_key !== 'egg:blind'; });
    var star = D.getBalance() || (h ? num(h.star) : 0);

    var html = '';
    if (!h || !h.adopted) {
      html += '<div class="pet-adopt-tip">还没有领养伙伴。先到「我的宠物」挑一只，宠物蛋才能孵出来。</div>';
    }

    html += '<section class="shop-group"><div class="shop-group-title">宠物粮食</div><div class="shop-grid">';
    if (foodItem) {
      html += tileHTML({
        thumb: '<span class="shop-thumb" style="background:#fffaf2;color:#b8781a">' + (window.I ? I.leaf('ico-2x') : '') + '</span>',
        name: foodItem.name,
        note: foodItem.note || '1 星光值换 1 份粮食',
        btn: '<button type="button" class="shop-btn buy" data-pet-food="1">换 1 份</button>' +
             '<button type="button" class="shop-btn buy" data-pet-food="10">换 10 份</button>' +
             '<button type="button" class="shop-btn buy" data-pet-food="50">换 50 份</button>'
      });
    }
    html += '</div></section>';

    if (blind) {
      html += '<section class="shop-group"><div class="shop-group-title">盲盒宠物蛋<span class="shop-group-tip">有机会开出神话伙伴</span></div><div class="shop-grid">' +
        tileHTML({
          thumb: '<span class="shop-thumb is-img"><img src="' + EGG_SRC + '" alt="" loading="lazy"></span>',
          name: blind.name,
          note: blind.note || '',
          btn: buyBtnHTML(blind, star, '孵化')
        }) +
      '</div></section>';
    }

    if (named.length) {
      html += '<section class="shop-group"><div class="shop-group-title">指定宠物蛋<span class="shop-group-tip">' + named.length + ' 种</span></div><div class="shop-grid">' +
        named.map(function (it) {
          var key = String(it.item_key).replace(/^egg:/, '');
          var sp = speciesOf(key);
          return tileHTML({
            thumb: '<span class="shop-thumb is-img"><img src="' + esc(sp ? smallSrc(sp.baby_img) : EGG_SRC) + '" alt="" loading="lazy"></span>',
            name: it.name,
            note: it.note || '',
            btn: it.owned
              ? '<span class="shop-btn equipped">已拥有</span>'
              : buyBtnHTML(it, star, '孵化')
          });
        }).join('') +
      '</div></section>';
    }

    html += '<div class="pet-rule">· 宠物蛋孵出的是 <b>Lv.1</b> 的新伙伴，会排到乐园的下一个位置<br>' +
            '· 盲盒蛋开出已拥有的伙伴时，会折算成 <b>15 份粮食</b><br>' +
            '· 宠物类商品不参与首次兑换半价</div>';

    box.setAttribute(mark, '1');
    box.innerHTML = html;

    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-food]'), function (b) {
      b.addEventListener('click', function () { shopBuyFood(num(b.getAttribute('data-pet-food')), b); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-egg]'), function (b) {
      b.addEventListener('click', function () { shopBuyEgg(b.getAttribute('data-pet-egg'), b); });
    });
  }

  function tileHTML(o) {
    return '<div class="shop-item">' + o.thumb +
      '<div class="shop-name">' + esc(o.name) + '</div>' +
      (o.note ? '<div class="shop-note">' + esc(o.note) + '</div>' : '') +
      '<div class="shop-btn-row">' + o.btn + '</div>' +
    '</div>';
  }

  function buyBtnHTML(it, star, label) {
    var price = num(it.pay_price == null ? it.price : it.pay_price);
    var poor = star < price;
    return '<button type="button" class="shop-btn buy' + (poor ? ' poor' : '') + '" data-pet-egg="' + esc(it.item_key) + '">' +
      label + ' ' + (window.I ? I.star() : '') + price +
    '</button>';
  }

  function shopBuyFood(qty, btn) {
    if (st.busy) return;
    if (btn) btn.disabled = true;
    /* st.busy 已防连点；成功时整块重画（按钮重建），失败时兜底恢复可点 */
    buyFood(qty).then(function () { if (btn) btn.disabled = false; });
  }

  function shopBuyEgg(itemKey, btn) {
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
          else say('孵化失败，请稍后再试');
          if (D.onShopChanged) D.onShopChanged();
          return null;
        }
        if (D.onBalance && res.balance != null) D.onBalance(num(res.balance));
        sound('success');
        /* 先重拉宠物主页（拿到新伙伴与粮食），再让平台商店刷新目录，最后揭晓 */
        return load().then(function () {
          if (D.onShopChanged) D.onShopChanged();
          showEgg(res.egg || {});
        });
      })
      .catch(function () {
        st.busy = false;
        if (btn) btn.disabled = false;
        sound('oops');
        say('孵化失败，请检查网络后重试');
      });
  }

  /* 开蛋结果弹窗（先晃蛋，再揭晓） */
  function showEgg(egg) {
    var sp = speciesOf(egg.pet_key) || {};
    var name = egg.name || sp.name || '新伙伴';
    var img = sp.adult_img || sp.baby_img || EGG_SRC;
    var tag = '', tagCls = '';
    if (egg.is_hidden) { tag = '神话伙伴'; tagCls = ' hidden-tag'; }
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
    if (el.modal) {
      el.modal.addEventListener('click', function (e) { if (e.target === el.modal) closeModal(); });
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
    clearTimeout(st.smileTimer);
    if (el.banner) el.banner.hidden = !!D.online();
    if (el.body) el.body.innerHTML = '<div class="loading-row"><span class="spinner"></span>正在找你的伙伴…</div>';
    return load();
  }

  function close() {
    st.open = false;
    st.busy = false;
    st.whoOpen = false;
    st.smileKey = '';
    clearTimeout(st.bubbleTimer);
    clearTimeout(st.smileTimer);
    closeModal();
  }

  /* 浏览器返回键：先收弹窗 / 下拉 / 商店页。返回 true 表示已处理 */
  function handleBack() {
    if (el.modal && el.modal.classList.contains('show')) { closeModal(); return true; }
    if (st.open && st.whoOpen) { st.whoOpen = false; render(); return true; }
    if (st.open && st.tab === 'shop') { st.tab = 'grow'; render(); return true; }
    return false;
  }

  window.PetPark = {
    init: init,
    open: open,
    close: close,
    isOpen: function () { return st.open; },
    handleBack: handleBack,
    refresh: function () { if (st.open) return load(); return Promise.resolve(null); },
    renderShop: renderShop,
    showEgg: showEgg
  };
})();
