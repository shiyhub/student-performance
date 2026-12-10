/* ============================================================================
 * 宠物养成 · js/pet.js
 * ----------------------------------------------------------------------------
 * 学生端宠物模块：领养 / 喂养 / 外观切换 / 抚摸鼓励 / 买粮食 / 开蛋。
 *
 * 依赖由 student.js 注入（init），本文件不直接碰 supabase：
 *   rpc(fn, args) -> Promise<data>     getWho() -> {cls, name}
 *   online() -> bool                   toast(msg)   sfx   esc(s)
 *   onBalance(balance)                 余额变化时让主页身份卡跟着刷新
 *   getShopItems() -> 商店目录数组     onShopChanged()  买完让商店刷新钱包/目录
 *
 * 口径（与 database/158-pet-module.sql 一致，前端不得自行推导）：
 *   · 等级、粮食、是否解锁外观全部以服务端返回为准
 *   · 一次喂养最多升一级；升级**不自动换外观**，由学生自己选
 *   · 抚摸每天 5 次，不改等级不改粮食，只根据当天表现给鼓励
 *   · 本模块不改 student_info.xp，买粮食/买蛋只消耗可消费星光值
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
    onShopChanged: null
  };

  var EGG_SRC = 'assets/pets/egg.webp';

  var st = {
    open: false,
    home: null,        // pet_get_home 的返回
    seq: 0,            // 换人后丢弃上一位同学的迟到响应
    pick: '',          // 领养页当前选中的物种
    busy: false,       // 正在提交，避免连点
    bubbleTimer: 0,
    modalKind: '',     // 当前弹窗类型（空 = 无弹窗）
    shopSeq: 0
  };
  var el = {};

  function $(id) { return document.getElementById(id); }
  function sound(name) { if (D.sfx && typeof D.sfx[name] === 'function') { try { D.sfx[name](); } catch (e) {} } }
  function say(msg) { D.toast(msg); }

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
  function ruleOf(level) {
    var list = (st.home && st.home.levels) || [];
    for (var i = 0; i < list.length; i++) if (Number(list[i].level) === Number(level)) return list[i];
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

  /* 升到下一级还差多少粮食（满级返回 0） */
  function needFood(p) {
    if (!p || p.level >= 5) return 0;
    var r = ruleOf(p.level);
    if (!r) return 0;
    return Math.max(0, (Number(r.need_food) || 0) - (Number(p.food_fed) || 0));
  }

  function scaleOf(level) {
    var r = ruleOf(level);
    var s = r ? Number(r.scale) : 1;
    return isFinite(s) && s > 0 ? s : 1;
  }

  /* ---------- 加载 ---------- */
  function load() {
    var who = D.getWho();
    if (!who.cls || !who.name) { st.home = null; render(); return Promise.resolve(null); }
    if (!D.online()) { st.home = null; render(); return Promise.resolve(null); }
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
    /* 宠物页没打开时（商店分类在读图鉴）不重画页面，避免无谓的 DOM 写入 */
    if (!st.open) return;
    var h = st.home;
    if (!h) {
      el.body.innerHTML = D.online()
        ? '<div class="empty">宠物信息暂时读不到，请稍后刷新重试</div>'
        : '';
      return;
    }
    if (el.starLabel) el.starLabel.textContent = '我的星光值：' + (Number(h.star) || 0);
    if (!h.adopted) { renderAdopt(h); return; }
    renderMain(h);
  }

  /* ---------- 渲染：领养 ---------- */
  function renderAdopt(h) {
    var list = (h.species || []).filter(function (s) { return !s.is_hidden; });
    var cur = speciesOf(st.pick);
    var html = '' +
      '<section class="card">' +
        '<div class="pet-card-title">选一只伙伴</div>' +
        '<div class="pet-adopt-tip">' +
          '第一次来，先挑一只喜欢的伙伴吧。<br>' +
          '<b>只能领养一次</b>，选好它就会一直陪着你。' +
        '</div>' +
        '<div class="pet-adopt-grid">' +
          list.map(function (s) {
            return '<button type="button" class="pet-adopt-item' + (s.pet_key === st.pick ? ' on' : '') + '" data-adopt="' + D.esc(s.pet_key) + '">' +
              '<img src="' + D.esc(s.baby_img) + '" alt="" loading="lazy">' +
              '<span class="pet-adopt-name">' + D.esc(s.name) + '</span>' +
              '<span class="pet-adopt-trait">' + D.esc(s.trait) + '</span>' +
              '<span class="pet-adopt-copy">' + D.esc(s.copy) + '</span>' +
            '</button>';
          }).join('') +
        '</div>' +
        '<div class="pet-adopt-foot">' +
          '<button type="button" class="btn btn-primary" id="petAdoptGo"' + (cur && !st.busy ? '' : ' disabled') + '>' +
            (cur ? '就选「' + D.esc(cur.name) + '」' : '先点一只喜欢的') +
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

  /* ---------- 渲染：主界面 ---------- */
  function renderMain(h) {
    var p = activePet();
    if (!p) { el.body.innerHTML = '<div class="empty">还没有伙伴，请刷新重试</div>'; return; }
    var sp = speciesOf(p.pet_key) || {};
    var food = h.food || {};
    var foodBal = Number(food.balance) || 0;
    var max = p.level >= 5;
    var need = needFood(p);
    var fed = Number(p.food_fed) || 0;
    var needAll = max ? 0 : (Number((ruleOf(p.level) || {}).need_food) || 0);
    var pct = max ? 100 : (needAll > 0 ? Math.min(100, Math.round(fed / needAll * 100)) : 0);
    var touchLeft = Number((h.touch || {}).left) || 0;
    var canFeed = !max && foodBal > 0 && need > 0;

    var html = '';

    /* 顶部状态条 */
    html += '<div class="pet-top">' +
      '<span class="pet-top-chip">星光值 <b>' + (Number(h.star) || 0) + '</b></span>' +
      '<span class="pet-top-chip food">粮食 <b>' + foodBal + '</b></span>' +
      '<span class="pet-top-chip touch">今日抚摸 <b>' + touchLeft + '</b>/5</span>' +
    '</div>';

    /* 舞台 */
    html += '<section class="card">' +
      '<div class="pet-stage" style="--pet-bg:' + D.esc(sp.color_alt || '#fdf6ea') + ';--pet-bg2:#fff">' +
        '<div class="pet-stage-name">' + D.esc(sp.name || p.name || p.pet_key) +
          (sp.trait ? '<span class="pet-stage-trait">' + D.esc(sp.trait) + '</span>' : '') +
          (p.is_hidden ? '<span class="pet-stage-hidden">隐藏伙伴</span>' : '') +
        '</div>' +
        '<div class="pet-figure-wrap">' +
          '<div class="pet-hearts" id="petHearts"></div>' +
          '<div class="pet-bubble" id="petBubble" hidden></div>' +
          '<div class="pet-ground"></div>' +
          '<img class="pet-figure" id="petFigure" src="' + D.esc(imgOf(sp, p.form)) + '" alt="" ' +
            'style="--pet-scale:' + scaleOf(p.level) + '">' +
        '</div>' +
        '<div class="pet-lv-row">' +
          '<span class="pet-lv-badge' + (max ? ' max' : '') + '">' + (max ? 'Lv.5 已成熟' : 'Lv.' + p.level) + '</span>' +
          '<span class="pet-lv-text">' +
            (max ? '它已经长成最厉害的样子了' : '再喂 ' + Math.max(0, needAll - fed) + ' 份粮食升到 Lv.' + (p.level + 1)) +
          '</span>' +
        '</div>' +
        '<div class="pet-bar' + (max ? ' max' : '') + '"><i style="width:' + pct + '%"></i></div>' +
        '<div class="pet-actions">' +
          '<button type="button" class="pet-btn feed" id="petFeedOne"' + (canFeed && !st.busy ? '' : ' disabled') + '>喂 1 份</button>' +
          '<button type="button" class="pet-btn feed" id="petFeedFull"' + (canFeed && !st.busy ? '' : ' disabled') + '>喂到升级</button>' +
          '<button type="button" class="pet-btn touch" id="petTouch"' + (touchLeft > 0 && !st.busy ? '' : ' disabled') + '>摸摸它</button>' +
        '</div>' +
        (max ? '' : '<div class="pet-bar-tip">' +
          (foodBal <= 0 ? '粮食用完了，可以用星光值到下面换一点' : '每得到 1 点星光值，就同步得到 1 份粮食') +
        '</div>') +
      '</div>' +
    '</section>';

    /* 外观切换 */
    html += '<section class="card">' +
      '<div class="pet-card-title">外观<span class="pet-card-sub">已解锁的可以随时换</span></div>' +
      '<div class="pet-forms">' +
        (h.forms || []).map(function (f) {
          var locked = p.level < Number(f.unlock_level);
          return '<button type="button" class="pet-form-item' + (Number(f.form) === Number(p.form) ? ' on' : '') + (locked ? ' locked' : '') + '"' +
            (locked ? ' disabled' : '') + ' data-form="' + Number(f.form) + '">' +
            '<img src="' + D.esc(imgOf(sp, f.form, true)) + '" alt="" loading="lazy">' +
            '<span class="pet-form-label">' + D.esc(f.label) + '</span>' +
            (locked
              ? '<span class="pet-form-lock">Lv.' + Number(f.unlock_level) + ' 解锁</span>'
              : (Number(f.form) === Number(p.form) ? '<span class="pet-form-lock">当前</span>' : '<span class="pet-form-lock">点我换上</span>')) +
          '</button>';
        }).join('') +
      '</div>' +
    '</section>';

    /* 粮食 */
    html += '<section class="card">' +
      '<div class="pet-card-title">粮食<span class="pet-card-sub">1 星光值 = 1 份</span></div>' +
      '<div class="pet-food-grid">' +
        '<div class="pet-food-cell"><b>' + foodBal + '</b><span>现有</span></div>' +
        '<div class="pet-food-cell"><b>' + (Number(food.total_gained) || 0) + '</b><span>星光值换来</span></div>' +
        '<div class="pet-food-cell"><b>' + (Number(food.total_bought) || 0) + '</b><span>商店换的</span></div>' +
        '<div class="pet-food-cell"><b>' + (Number(food.total_fed) || 0) + '</b><span>已喂</span></div>' +
      '</div>' +
      '<div class="pet-btn-row">' +
        '<button type="button" class="pet-btn ghost" data-buyfood="1"' + (st.busy ? ' disabled' : '') + '>换 1 份</button>' +
        '<button type="button" class="pet-btn ghost" data-buyfood="10"' + (st.busy ? ' disabled' : '') + '>换 10 份</button>' +
        '<button type="button" class="pet-btn ghost" data-buyfood="50"' + (st.busy ? ' disabled' : '') + '>换 50 份</button>' +
      '</div>' +
      '<div class="pet-rule">' +
        '· 每获得 <b>1 点星光值</b>，宠物同步得到 <b>1 份粮食</b><br>' +
        '· 粮食不够时，可以用星光值按 <b>1:1</b> 换<br>' +
        '· 换粮食只花可用的星光值，不会减少累计获得' +
      '</div>' +
    '</section>';

    /* 今日表现 */
    html += '<section class="card">' +
      '<div class="pet-card-title">今天的表现<span class="pet-card-sub">摸摸它会给你反馈</span></div>' +
      todayHTML(h.today) +
    '</section>';

    /* 我的伙伴 */
    html += '<section class="card">' +
      '<div class="pet-card-title">我的伙伴<span class="pet-card-sub">已拥有 ' + (h.pets || []).length + ' / ' + (h.species || []).length + '</span></div>' +
      '<div class="pet-roster">' +
        (h.species || []).map(function (s) {
          var own = ownedOf(s.pet_key);
          var on = own && p.pet_key === s.pet_key;
          return '<button type="button" class="pet-roster-item' + (on ? ' on' : '') + (own ? '' : ' locked') + (s.is_hidden ? ' hidden-pet' : '') + '"' +
            (own ? ' data-active="' + D.esc(s.pet_key) + '"' : ' disabled') + '>' +
            (own ? '<span class="pet-roster-lv">Lv.' + own.level + '</span>' : '') +
            '<img src="' + D.esc(own ? imgOf(s, own.form, true) : smallSrc(s.baby_img)) + '" alt="" loading="lazy">' +
            '<span class="pet-roster-name">' + D.esc(s.name) + '</span>' +
            (own ? '' : '<span class="pet-roster-lock">' + (s.is_hidden ? '盲盒才出' : '还没有') + '</span>') +
          '</button>';
        }).join('') +
      '</div>' +
      '<div class="pet-rule">想多一位伙伴？到星光商店的「宠物」分类可以买宠物蛋，盲盒蛋还有机会开出隐藏伙伴。</div>' +
    '</section>';

    el.body.innerHTML = html;

    /* 事件 */
    var b1 = $('petFeedOne'); if (b1) b1.addEventListener('click', function () { feed(1); });
    var b2 = $('petFeedFull'); if (b2) b2.addEventListener('click', function () { feed(need); });
    var b3 = $('petTouch'); if (b3) b3.addEventListener('click', touch);

    Array.prototype.forEach.call(el.body.querySelectorAll('[data-form]'), function (b) {
      b.addEventListener('click', function () { setForm(Number(b.getAttribute('data-form'))); });
    });
    Array.prototype.forEach.call(el.body.querySelectorAll('[data-buyfood]'), function (b) {
      b.addEventListener('click', function () { buyFood(Number(b.getAttribute('data-buyfood'))); });
    });
    Array.prototype.forEach.call(el.body.querySelectorAll('[data-active]'), function (b) {
      b.addEventListener('click', function () { setActive(b.getAttribute('data-active')); });
    });
  }

  function todayHTML(t) {
    if (!t) return '<div class="pet-today-note">今天还没有记录。</div>';
    if (!t.has_record && !(Number(t.star_today) > 0)) {
      return '<div class="pet-today-note">今天还没有写小日记，伙伴在等你回来分享今天的事。</div>';
    }
    var chips = '';
    if (t.self_eval != null) {
      chips += '<span class="pet-today-chip' + (Number(t.self_eval) >= 4 ? ' good' : '') + '">自评 <b>' + Number(t.self_eval) + '</b> 星</span>';
    }
    chips += '<span class="pet-today-chip' + (Number(t.positive) >= 2 ? ' good' : '') + '">积极的事 <b>' + (Number(t.positive) || 0) + '</b></span>';
    chips += '<span class="pet-today-chip">要改的事 <b>' + (Number(t.negative) || 0) + '</b></span>';
    chips += '<span class="pet-today-chip' + (Number(t.star_today) >= 4 ? ' good' : '') + '">今日星光值 <b>' + (Number(t.star_today) || 0) + '</b></span>';
    return '<div class="pet-today">' + chips + '</div>' +
      '<div class="pet-today-note">表现好的时候摸摸它，它会给你一句鼓励。</div>';
  }

  /* ---------- 喂养 ---------- */
  function feed(amount) {
    var p = activePet();
    if (!p || st.busy) return;
    var qty = Math.max(1, Math.floor(Number(amount) || 1));
    var who = D.getWho();
    st.busy = true;
    render();
    D.rpc('pet_feed', { p_class: who.cls, p_student: who.name, p_pet_key: p.pet_key, p_amount: qty })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'not_enough_food') say('粮食不够，先换一点再喂');
          else if (r && r.reason === 'max_level') say('它已经长成最厉害的样子了');
          else say('喂养失败，请稍后再试');
          return load();
        }
        var up = Number(r.level) > Number(r.level_before);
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
    var fig = $('petFigure');
    if (fig) { fig.classList.remove('jump'); void fig.offsetWidth; fig.classList.add('jump'); }
    if (!up) {
      sound('tap');
      bubble('吃得好香，还差 ' + Math.max(0, needFood(ownedOf(r.pet_key))) + ' 份升级', false);
      return;
    }
    sound('success');
    var unlock = Number(r.unlocked_form) || 0;
    if (unlock > 0) {
      var f = formOf(unlock) || { label: '新外观' };
      openModal({
        kind: 'levelup',
        shiny: true,
        title: '升到 Lv.' + r.level + ' 了',
        sub: r.max_level ? '「' + D.esc(sp.name) + '」已经长成最厉害的样子。' : '「' + D.esc(sp.name) + '」长大了一圈。',
        img: imgOf(sp, unlock),
        tag: '解锁新外观 · ' + D.esc(f.label),
        actions: [
          { label: '保持现在的样子', cls: 'btn-ghost', fn: function () { closeModal(); bubble('好的，就保持现在这个样子', false); } },
          { label: '换成「' + D.esc(f.label) + '」', cls: 'btn-primary', fn: function () { closeModal(); setForm(unlock); } }
        ]
      });
    } else {
      openModal({
        kind: 'levelup',
        shiny: true,
        title: '升到 Lv.' + r.level + ' 了',
        sub: r.max_level ? '「' + D.esc(sp.name) + '」已经长成最厉害的样子。' : '「' + D.esc(sp.name) + '」长大了一圈。',
        img: imgOf(sp, r.form),
        tag: r.max_level ? '已成熟' : '继续加油',
        actions: [{ label: '太棒了', cls: 'btn-primary', fn: closeModal }]
      });
    }
  }

  /* ---------- 外观 / 当前宠物 ---------- */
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
          if (r && r.reason === 'locked') say('这个外观还没解锁，要到 Lv.' + Number(r.need_level) + ' 才行');
          else say('换外观失败，请稍后再试');
          return load();
        }
        sound('pick');
        return load().then(function () {
          var fig = $('petFigure');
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

  function setActive(key) {
    var p = activePet();
    if (!p || st.busy || p.pet_key === key) return;
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_set_active', { p_class: who.cls, p_student: who.name, p_pet_key: key })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) { sound('oops'); say('切换失败，请稍后再试'); return load(); }
        sound('pick');
        return load();
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('切换失败，请检查网络后重试');
        render();
      });
  }

  /* ---------- 抚摸 ---------- */
  function touch() {
    if (st.busy) return;
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_touch', { p_class: who.cls, p_student: who.name })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'touch_limit') say('今天摸够啦，明天再来');
          else if (r && r.reason === 'not_adopted') say('先领养一只伙伴吧');
          else say('摸摸失败，请稍后再试');
          return load();
        }
        var p = activePet();
        var sp = p ? speciesOf(p.pet_key) || {} : {};
        var name = sp.name || '伙伴';
        var t = r.today || {};
        var text = '';
        if (r.cheer) {
          sound('success');
          if (r.cheer_reason === 'self_eval') {
            text = '你今天给自己打了 ' + Number(t.self_eval) + ' 颗星，' + name + '为你骄傲！';
          } else if (r.cheer_reason === 'positive') {
            text = '今天做到了 ' + Number(t.positive) + ' 件积极的事，' + name + '都看见了！';
          } else {
            text = '今天已经拿到 ' + Number(t.star_today) + ' 点星光值，' + name + '吃得饱饱的！';
          }
        } else {
          sound('tap');
          text = t.has_record ? name + '陪你一起加油，明天会更好' : name + '在等你写今天的小日记';
        }
        // 先重画（拿到最新的抚摸次数），再放气泡与飘心 —— 顺序反了会被重画清掉
        return load().then(function () {
          var fig = $('petFigure');
          if (fig) { fig.classList.remove('wiggle'); void fig.offsetWidth; fig.classList.add('wiggle'); }
          if (r.cheer) hearts();
          bubble(text, !!r.cheer);
        });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('摸摸失败，请检查网络后重试');
        render();
      });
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

  /* ---------- 买粮食 ---------- */
  function buyFood(qty) {
    if (st.busy) return Promise.resolve();
    var who = D.getWho();
    var n = Math.max(1, Math.floor(Number(qty) || 1));
    st.busy = true;
    render();
    return D.rpc('pet_buy_food', { p_class: who.cls, p_student: who.name, p_qty: n })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'not_enough') say('还差 ' + Math.max(0, Number(r.price || 0) - Number(r.balance || 0)) + ' 星光值');
          else say('换粮食失败，请稍后再试');
          return load();
        }
        sound('success');
        if (D.onBalance && r.balance != null) D.onBalance(Number(r.balance) || 0);
        say('换到 ' + n + ' 份粮食');
        // 先重拉宠物主页（粮食数），再让商店刷新目录并重画
        return load().then(function () { if (D.onShopChanged) D.onShopChanged(); });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('换粮食失败，请检查网络后重试');
        render();
      });
  }

  /* ---------- 商店：宠物分类 ---------- */
  function renderShop(box) {
    if (!box) return;
    var items = (D.getShopItems() || []).filter(function (x) {
      return x.item_type === 'pet_food' || x.item_type === 'pet_egg';
    });
    if (!items.length) {
      box.removeAttribute('data-pet-shop');
      box.innerHTML = '<div class="empty">宠物商品还没上架，请联系老师</div>';
      return;
    }
    /* 物种图鉴来自 pet_get_home：没读过就先读一次，读完重画。
       用 data-pet-shop 标记「这块是宠物分类画的」，避免用户已切到别的分类时被覆盖 */
    if (!st.home && D.online() && D.getWho().cls) {
      box.setAttribute('data-pet-shop', '1');
      box.innerHTML = '<div class="loading-row"><span class="spinner"></span>正在加载宠物商品…</div>';
      var seq = ++st.shopSeq;
      load().then(function () {
        if (seq !== st.shopSeq) return;
        var again = document.getElementById('shopGroups');
        if (again && !again.hidden && again.getAttribute('data-pet-shop') === '1') renderShop(again);
      });
      return;
    }
    var h = st.home;

    var foodItem = items.filter(function (x) { return x.item_type === 'pet_food'; })[0];
    var eggs = items.filter(function (x) { return x.item_type === 'pet_egg'; });
    var blind = eggs.filter(function (x) { return x.item_key === 'egg:blind'; })[0];
    var named = eggs.filter(function (x) { return x.item_key !== 'egg:blind'; });
    var star = D.getBalance() || (h ? Number(h.star) || 0 : 0);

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
             '<button type="button" class="shop-btn buy" data-pet-food="10">换 10 份</button>'
      });
    }
    html += '</div></section>';

    if (blind) {
      html += '<section class="shop-group"><div class="shop-group-title">盲盒宠物蛋<span class="shop-group-tip">有机会开出隐藏伙伴</span></div><div class="shop-grid">' +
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
            thumb: '<span class="shop-thumb is-img"><img src="' + D.esc(sp ? smallSrc(sp.baby_img) : EGG_SRC) + '" alt="" loading="lazy"></span>',
            name: it.name,
            note: it.note || '',
            btn: it.owned
              ? '<span class="shop-btn equipped">已拥有</span>'
              : buyBtnHTML(it, star, '孵化')
          });
        }).join('') +
      '</div></section>';
    }

    html += '<div class="pet-rule">· 宠物蛋孵出的是 <b>Lv.1</b> 的新伙伴，之后照样用粮食养大<br>' +
            '· 盲盒蛋开出已拥有的伙伴时，会折算成 <b>15 份粮食</b><br>' +
            '· 宠物类商品不参与首次兑换半价</div>';

    box.setAttribute('data-pet-shop', '1');
    box.innerHTML = html;

    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-food]'), function (b) {
      b.addEventListener('click', function () { shopBuyFood(Number(b.getAttribute('data-pet-food')), b); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-egg]'), function (b) {
      b.addEventListener('click', function () { shopBuyEgg(b.getAttribute('data-pet-egg'), b); });
    });
  }

  function tileHTML(o) {
    return '<div class="shop-item">' + o.thumb +
      '<div class="shop-name">' + D.esc(o.name) + '</div>' +
      (o.note ? '<div class="shop-note">' + D.esc(o.note) + '</div>' : '') +
      '<div class="shop-btn-row">' + o.btn + '</div>' +
    '</div>';
  }

  function buyBtnHTML(it, star, label) {
    var price = Number(it.pay_price == null ? it.price : it.pay_price) || 0;
    var poor = star < price;
    return '<button type="button" class="shop-btn buy' + (poor ? ' poor' : '') + '" data-pet-egg="' + D.esc(it.item_key) + '">' +
      label + ' ' + (window.I ? I.star() : '') + price +
    '</button>';
  }

  function shopBuyFood(qty, btn) {
    if (st.busy) return;
    if (btn) btn.disabled = true;
    /* st.busy 已防连点；成功时 onShopChanged 会整块重画（按钮重建），
       失败时按钮留在原地，这里兜底恢复可点 */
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
          if (res && res.reason === 'not_enough') say('还差 ' + Math.max(0, Number(res.price || 0) - Number(res.balance || 0)) + ' 星光值');
          else if (res && res.reason === 'owned') say('这只伙伴已经拥有啦');
          else say('孵化失败，请稍后再试');
          if (D.onShopChanged) D.onShopChanged();
          return null;
        }
        if (D.onBalance && res.balance != null) D.onBalance(Number(res.balance) || 0);
        sound('success');
        // 先重拉宠物主页（拿到新伙伴与粮食），再让商店刷新目录（已拥有状态），最后揭晓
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
    if (egg.is_hidden) { tag = '隐藏伙伴'; tagCls = ' hidden-tag'; }
    else if (egg.duplicated) { tag = '重复 · 折算 ' + (Number(egg.food_compensation) || 15) + ' 份粮食'; tagCls = ' dup-tag'; }
    else { tag = '新伙伴'; }

    openModal({
      kind: 'egg',
      shiny: !!egg.is_hidden,
      eggFirst: true,
      title: egg.duplicated ? '又孵出一只「' + D.esc(name) + '」' : '孵出了「' + D.esc(name) + '」',
      sub: egg.duplicated
        ? '这只你已经有了，' + (Number(egg.food_compensation) || 15) + ' 份粮食已经放进背包。'
        : (sp.copy ? D.esc(sp.copy) : '它来到你身边啦。'),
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
      (o.eggFirst ? EGG_SRC : D.esc(o.img || '')) + '" alt="">';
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
  }

  function open() {
    st.open = true;
    st.pick = '';
    st.busy = false;
    if (el.banner) el.banner.hidden = !!D.online();
    if (el.body) el.body.innerHTML = '<div class="loading-row"><span class="spinner"></span>正在找你的伙伴…</div>';
    return load();
  }

  function close() {
    st.open = false;
    st.busy = false;
    clearTimeout(st.bubbleTimer);
    closeModal();
  }

  /* 浏览器返回键：先收弹窗。返回 true 表示已处理 */
  function handleBack() {
    if (el.modal && el.modal.classList.contains('show')) { closeModal(); return true; }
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
