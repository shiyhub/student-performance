/* ============================================================================
 * 宠物养成 · js/pet.js（v239 乐园版 · 背包 / 孵化 / 共同生活区）
 * ----------------------------------------------------------------------------
 * 学生端宠物模块：领养 / 喂养 / 外观切换 / 抚摸微笑 / 买粮食 / 买蛋 / 背包 / 孵化。
 *
 * 界面结构：
 *   左侧常驻返回按钮（fixed，任何页面、任何滚动位置都在）
 *   右侧常驻背包入口（fixed，带蛋数 / 道具数角标）
 *   顶部：品牌 + 菜单（「培养」「商店」「公告」）+ 星光值 / 粮食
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
 *       - 指定蛋（40 星光值）：背包里用星宠孵化器直接打开（永久道具，不消耗）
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
  var BRAND_SRC = 'assets/brand/xingchong-logo-1024.webp';

  /* 背包道具图标：线上 512 位图，key 与素材文件名并非一一对应 */
  var ITEM_ICON = {
    decoder: 'decoder',
    incubator: 'incubator',
    dna_cloner: 'cloner',
    reset: 'reset',
    gene: 'gene',
    timebox: 'timebox',
    tweezers: 'tweezers'
  };

  /* 回收价目只用于界面预估，实际到账以 pet_recycle 的返回为准
     207 口径：盲盒蛋孵出的宠物（source=egg_blind）普通 10 能量 + 10 粮食，神话与天灾 20 + 20；
     其他来源普通 15 + 15，神话与天灾 25 + 25。优先读服务端下发的 recycle_energy / recycle_food */
  var RESET_PRICE = { normal: 15, mythic: 25, disaster: 25 };
  var RESET_FOOD  = { normal: 15, mythic: 25, disaster: 25 };
  var RESET_COOL = 28800;

  /* ---------- 艺术铭牌（2027 元旦版） ----------
     神话 / 天灾 / 2027 元旦限定（金桂年糕）三枚铭牌，替换原来的纯汉字小标签（神话 / 天灾）。
     资源在 assets/pets/plates/：webp = 1330×443 高清，-s.webp = 665×222 缩略（小卡片用）。
     数据库 213 会给 pet_species.plate 写值；这里保留按 key / tier 的兜底，
     即使 SQL 还没执行，神话 / 天灾宠也能立刻显示新铭牌。 */
  var PLATE_BASE = 'assets/pets/plates/';
  var PLATES = {
    newyear:  { src: PLATE_BASE + 'newyear-2027.webp',  small: PLATE_BASE + 'newyear-2027-s.webp',  label: '2027 元旦限定' },
    mythic:   { src: PLATE_BASE + 'mythic.webp',       small: PLATE_BASE + 'mythic-s.webp',        label: '神话' },
    disaster: { src: PLATE_BASE + 'disaster.webp',     small: PLATE_BASE + 'disaster-s.webp',      label: '天灾' }
  };
  /* 限定宠物：只能在限时商店买到（不进盲盒 / 不能领养 / 不能克隆 / 不能回收）；单形态 */
  var EXCLUSIVE_KEYS = { niangao: 1 };
  var SINGLE_FORM_KEYS = { niangao: 1 };

  function plateKindOf(o) {
    if (!o) return '';
    if (o.plate && PLATES[o.plate]) return String(o.plate);
    var k = String(o.pet_key || '');
    if (EXCLUSIVE_KEYS[k]) return 'newyear';
    var tr = String(o.tier || '');
    if (tr === 'mythic') return 'mythic';
    if (tr === 'disaster') return 'disaster';
    if (!tr && k) {
      var sp = speciesOf(k);
      if (sp) return plateKindOf(sp);
    }
    return '';
  }
  function isExclusive(o) {
    return !!(o && (o.exclusive || EXCLUSIVE_KEYS[String(o.pet_key || '')]));
  }
  /* opt: { small: 用 -s 缩略, cls: 追加类名, lazy: 延迟加载 } */
  function plateHTML(kind, opt) {
    var pl = PLATES[kind];
    if (!pl) return '';
    opt = opt || {};
    return '<span class="pet-plate' + (opt.cls ? ' ' + opt.cls : '') + '">' +
      '<img src="' + (opt.small ? pl.small : pl.src) + '" alt="' + pl.label + '" title="' + pl.label + '"' +
      (opt.lazy === false ? '' : ' loading="lazy"') + '>' +
    '</span>';
  }
  /* 把数据库返回的 timestamptz 写成北京时间「12月30日 06:00」 */
  function fmtBj(iso) {
    if (!iso) return '';
    var d = new Date(iso);
    if (isNaN(d.getTime())) return '';
    var t = new Date(d.getTime() + 8 * 3600 * 1000);
    function p(n) { return (n < 10 ? '0' : '') + n; }
    return (t.getUTCMonth() + 1) + '月' + t.getUTCDate() + '日 ' + p(t.getUTCHours()) + ':' + p(t.getUTCMinutes());
  }

  /* 基因码单价：以服务端 pet_shop_catalog().gene_cost 为准（现在 40），
     这里只做兜底与图鉴页文案用，避免把数字写死在句子里 */
  function genePrice() { return num(st && st.geneCost) || 40; }

  /* 星宠能量：服务端 pet_get_home 未下发 energy 时，退回商店目录里的余额（188 号 SQL 上线后以 home 为准） */
  function homeEnergy(h) {
    h = h || st.home;
    if (h && h.energy != null) return num(h.energy);
    if (st.catalog && st.catalog.energy != null) return num(st.catalog.energy);
    return 0;
  }

  function itemIcon(key) {
    var k = ITEM_ICON[key] || key;
    return '<img class="pet-item-ico" src="assets/items/' + k + '-512.webp" alt="" loading="lazy">';
  }

  function resetPrice(tier) {
    return RESET_PRICE[String(tier)] || RESET_PRICE.normal;
  }
  function resetFood(tier) {
    return RESET_FOOD[String(tier)] || RESET_FOOD.normal;
  }
  /* 单只宠物的回收收益：服务端 pet_get_bag 给了 recycle_energy / recycle_food 就用它（盲盒来源 10+10），读不到再按 tier 兜底 */
  function resetEnergyOf(p) {
    if (p && p.recycle_energy != null) return num(p.recycle_energy);
    return resetPrice(p && p.tier);
  }
  function resetFoodOf(p) {
    if (p && p.recycle_food != null) return num(p.recycle_food);
    return resetFood(p && p.tier);
  }
  /* 乐园只有第一行三个栏位。服务端 165 号补丁是硬上限，这里是兜底与显示 */
  var PARK_MAX = 3;

  /* ---------- 乐园场景（v186） ----------
     统一构图口径「上景下空」：景物只在上半幅和左右两侧，下方约 40% 是干净的地面，
     宠物站在地面上，名字标签不会被背景花纹吃掉。
     · src   1600×900 主图（cover 铺满 .pet-scene）
     · thumb 320 宽缩略图，只给场景选择面板用
     · pos   background-position：竖屏裁掉两侧时往上偏一点，别把地面裁没了
     · shadow 脚下投影的 rgb 三元组：雪地、沙滩不能沿用草地的绿影 */
  var SCENES = [
    { key: 'meadow', name: '晴空草地', src: 'assets/pets/scene-bg.webp',        thumb: 'assets/pets/scene/meadow-s.webp', pos: 'center 15%', shadow: '50,82,30' },
    { key: 'spring', name: '樱花庭院', src: 'assets/pets/scene/spring.webp',    thumb: 'assets/pets/scene/spring-s.webp', pos: 'center 20%', shadow: '60,88,40' },
    { key: 'sea',    name: '夏日海边', src: 'assets/pets/scene/sea.webp',       thumb: 'assets/pets/scene/sea-s.webp',    pos: 'center 20%', shadow: '120,92,48' },
    { key: 'forest', name: '森林空地', src: 'assets/pets/scene/forest.webp',    thumb: 'assets/pets/scene/forest-s.webp', pos: 'center 20%', shadow: '40,70,30' },
    { key: 'autumn', name: '金秋枫林', src: 'assets/pets/scene/autumn.webp',    thumb: 'assets/pets/scene/autumn-s.webp', pos: 'center 20%', shadow: '110,74,24' },
    { key: 'snow',   name: '冬日雪原', src: 'assets/pets/scene/snow.webp',      thumb: 'assets/pets/scene/snow-s.webp',   pos: 'center 20%', shadow: '70,90,130' },
    { key: 'sky',    name: '云端浮岛', src: 'assets/pets/scene/sky.webp',       thumb: 'assets/pets/scene/sky-s.webp',    pos: 'center 20%', shadow: '44,92,62' },
    /* v296：元旦灯会（12-31 当天默认选中；不进「每天换一个」随机池；1-1 后仍可在场景面板手动选） */
    { key: 'newyear', name: '元旦灯会', src: 'assets/pets/scene/newyear.webp',  thumb: 'assets/pets/scene/newyear-s.webp', pos: 'center 20%', shadow: '70,90,130', festival: true }
  ];
  var SCENE_AUTO = 'auto';        // 「每天换一个」：按 日期 + 同学 算哈希，同一天同一位同学不变
  var SCENE_STORE = 'sp-pet-scene';
  var SCENE_DAY = 'sp-pet-scene-day';   // v296：记录某位同学今天手动选过场景（北京日期），12-31 据此让「默认元旦」让位于手动选择
  var SCENE_FESTIVAL = 'newyear';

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
  /* 一次性动画的时长（与 pet.css 对齐）：连点保护要靠它判断"这段还播完没有" */
  var ANIM_MS = { jump: 560, wiggle: 700, squash: 460, shake: 520, coquettish: 900 };

  /* 防狂点（v279）：1 秒内对宠物/喂食连点 8 次先警告；警告后 8 秒内再犯 →「晕乎乎」暂停互动。
     惩罚逐次升级 5 → 10 → 20 秒；60 秒没再犯回第一档。纯前端，不扣星光/粮食、不改数据库 */
  var FAST_TAP_WIN = 1000;
  var FAST_TAP_LIMIT = 8;
  var FAST_TAP_HINT_MS = 1500;     // 晕乎乎期间重复点的提示最多 1.5 秒一次
  var FAST_WARN_MEMORY = 8000;     // 警告后 8 秒内再狂点算再犯
  var DIZZY_STEPS = [5, 10, 20];   // 晕乎乎秒数（第 1 / 2 / 3 次及以后）
  var DIZZY_FORGET = 60000;        // 60 秒内再点晕才升档

  /* 浮层层级栈：后打开的永远在上层，业务里不要再手写 z-index */
  var layerZ = 800;
  function raiseLayer(node, base) {
    if (!node) return;
    layerZ = Math.max(layerZ + 10, base);
    node.style.zIndex = String(layerZ);
  }

  var st = {
    open: false,
    home: null,        // pet_get_home 的返回
    homeWho: '',       // st.home 属于哪位同学（cls\u0001name）：同一位同学重拉数据时保住当前选中的伙伴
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
    bagTab: 'pets',    // pets 伙伴 / eggs 蛋 / items 道具 / codex 图鉴
    bagTabShown: '',   // 上一次 renderBag 画出的页签；换页签才把滚动条归零
    tickTimer: 0,      // 孵化倒计时
    shopSeq: 0,
    /* v296：星宠元旦词会 —— 入口状态（newyear_event_status）、归属学生、冷却截止（本地毫秒）与轮询句柄 */
    nyStatus: null,
    nyFor: '',
    nySeq: 0,
    nyTick: 0,
    nyCdUntil: 0,
    resetSel: [],      // 重置弹窗里已选中的 pet_key（最多 2）
    pendingEgg: null,  // 正在确认回收的蛋 id
    catalog: null,     // pet_shop_catalog：能量价目录
    catSeq: 0,
    catalogErr: false, // 目录加载失败（与「未加载」区分，避免渲染层反复重发）
    catalogLoading: false,
    catalogPromise: null,
    codex: null,       // pet_get_codex：图鉴
    codexSeq: 0,
    codexErr: false,   // 图鉴加载失败
    codexLoading: false,
    codexPromise: null,
    staleHome: false,  // 最近一次刷新失败，界面沿用上次数据
    beg: null,         // { key, stage }  stage 1 = 讨要中 / 2 = 撒娇
    begTimer: 0,
    lastLine: { beg: -1, flat: -1 },
    /* v279 防狂点状态 */
    fastTaps: [],      // 滑动窗口内的点击时间戳
    fastWarnAt: 0,     // 上次警告时间
    dizzyUntil: 0,     // 晕乎乎结束时间戳；> Date.now() 即正在晕
    dizzyAt: 0,        // 上次进入晕乎乎的时间（算惩罚档位用）
    dizzyLv: 0,        // 惩罚档位 0=5s 1=10s 2=20s
    dizzyTimer: 0,     // 倒计时刷新句柄
    dizzyHintAt: 0     // 晕乎乎时提示节流
  };
  var el = {};

  function $(id) { return document.getElementById(id); }
  /* 给某只宠物播一段动画：先清掉上一段，播完回到待机呼吸。
     连点时同一种动画正在播就跳过，避免反复重排把动画卡在中间帧 */
  function animFig(key, cls) {
    if (!el.body) return null;
    var slot = key
      ? el.body.querySelector('.pet-slot[data-pet="' + key + '"]')
      : el.body.querySelector('.pet-slot.on');
    var fig = slot && slot.querySelector('.pet-fig');
    if (!fig) return null;
    var now = Date.now();
    if (fig.dataset.animName === cls && Number(fig.dataset.animUntil) > now) return fig;
    FIG_ANIMS.forEach(function (c) { fig.classList.remove(c); });
    fig.classList.remove('idle');
    /* 内联 none → 强制重排 → 清空：只靠 offsetWidth 在连续点击时不一定会触发样式重算，
       动画就会停在上一帧（看起来像卡死），这三步都要有 */
    fig.style.animation = 'none';
    void fig.offsetWidth;
    fig.style.animation = '';
    fig.classList.add(cls);
    fig.dataset.animName = cls;
    fig.dataset.animUntil = String(now + (ANIM_MS[cls] || 600));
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

  /* ---------- v186：乐园场景（选择 / 记忆 / 每日轮换） ---------- */
  function sceneByKey(k) {
    for (var i = 0; i < SCENES.length; i++) if (SCENES[i].key === k) return SCENES[i];
    return null;
  }
  /* 场景偏好按「班级 + 姓名」分人存：一台设备多个同学换着用，互不干扰。
     localStorage 可能被禁用（隐私模式 / file://），读写都兜住，读不到就当「每天换一个」 */
  function sceneWho() { var w = D.getWho() || {}; return (w.cls || '') + '\u0001' + (w.name || ''); }
  function sceneStore() {
    try { return JSON.parse(window.localStorage.getItem(SCENE_STORE) || '{}') || {}; } catch (e) { return {}; }
  }
  function scenePref() {
    var v = sceneStore()[sceneWho()];
    return (v === SCENE_AUTO || sceneByKey(v)) ? v : SCENE_AUTO;
  }
  function sceneSave(v) {
    try {
      var all = sceneStore();
      all[sceneWho()] = v;
      window.localStorage.setItem(SCENE_STORE, JSON.stringify(all));
    } catch (e) {}
    /* v296：同时记下「今天手动选过」，12-31 当天手动选其他场景就不再被默认元旦盖回去 */
    try {
      var day = sceneDayStore();
      day[sceneWho()] = nyBjDate(nyNow());
      window.localStorage.setItem(SCENE_DAY, JSON.stringify(day));
    } catch (e) {}
  }
  function sceneDayStore() {
    try { return JSON.parse(window.localStorage.getItem(SCENE_DAY) || '{}') || {}; } catch (e) { return {}; }
  }
  /* 元旦活动 / 默认场景共用的「现在」：可用 window.__nyNow（测试打桩）覆盖，未设置就用真实时间 */
  function nyNow() { return (typeof window.__nyNow === 'number') ? window.__nyNow : Date.now(); }
  function nyBjDate(ts) {
    var d = new Date((typeof ts === 'number' ? ts : Date.now()) + 8 * 3600 * 1000);
    function p2(n) { return (n < 10 ? '0' : '') + n; }
    return d.getUTCFullYear() + '-' + p2(d.getUTCMonth() + 1) + '-' + p2(d.getUTCDate());
  }
  function isNewYearDay() { return nyBjDate(nyNow()) === '2026-12-31'; }
  function sceneToday() { var d = new Date(); return d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate(); }
  function sceneHash(s) { var h = 0; for (var i = 0; i < s.length; i++) h = (h * 31 + s.charCodeAt(i)) >>> 0; return h; }
  function autoScenes() {
    var out = [];
    for (var i = 0; i < SCENES.length; i++) if (!SCENES[i].festival) out.push(SCENES[i]);
    return out;
  }
  /* 手动选定的场景优先；「每天换一个」按 日期|同学 的哈希取模（只在非节日场景里轮换），今天内不会跳来跳去。
     v296：12-31 当天还没手动选择过的同学，默认显示「元旦灯会」。 */
  function currentScene() {
    var pref = scenePref();
    if (isNewYearDay()) {
      var day = sceneDayStore();
      if (day[sceneWho()] !== nyBjDate(nyNow())) {
        var fest = sceneByKey(SCENE_FESTIVAL);
        if (fest) return fest;
      }
    }
    if (pref !== SCENE_AUTO && sceneByKey(pref)) return sceneByKey(pref);
    var pool = autoScenes();
    return pool[sceneHash(sceneToday() + '|' + sceneWho()) % pool.length];
  }

  /* ---------- v279：防狂点（警告 + 晕乎乎惩罚） ---------- */
  function isDizzy() { return Date.now() < st.dizzyUntil; }
  function dizzyLeft() { return Math.max(1, Math.ceil((st.dizzyUntil - Date.now()) / 1000)); }

  function paintDizzy(sec) {
    if (!el.body) return;
    Array.prototype.forEach.call(el.body.querySelectorAll('[data-dizzy-left]'), function (n) { n.textContent = sec; });
  }

  /* 记录一次宠物互动点击。返回 true = 这次已升级成「晕乎乎」，调用方应停下
     （不再播表情、不发请求）；false = 按原逻辑继续（首次只是警告，不打断抚摸） */
  function noteFastTap() {
    if (st.modalKind || st.bagOpen) return false;   // 弹窗里的点击都有明确目的，不计数
    if (isDizzy()) return false;                    // 晕乎乎期间由 dizzyHint 接管
    var now = Date.now();
    var q = st.fastTaps;
    while (q.length && now - q[0] > FAST_TAP_WIN) q.shift();
    q.push(now);
    if (q.length < FAST_TAP_LIMIT) return false;
    q.length = 0;
    if (st.fastWarnAt && now - st.fastWarnAt <= FAST_WARN_MEMORY) {
      startDizzy(now);
      return true;
    }
    st.fastWarnAt = now;
    sound('oops');
    say('慢一点哦，小家伙会晕的～再这样点要让它歇一会儿');
    return false;
  }

  function startDizzy(now) {
    st.fastWarnAt = 0;
    st.fastTaps = [];
    /* 60 秒内再次点晕才升级；隔久了从最短档重新算 */
    st.dizzyLv = (st.dizzyAt && now - st.dizzyAt <= DIZZY_FORGET)
      ? Math.min(st.dizzyLv + 1, DIZZY_STEPS.length - 1)
      : 0;
    var sec = DIZZY_STEPS[st.dizzyLv];
    st.dizzyAt = now;
    st.dizzyUntil = now + sec * 1000;
    endBeg();
    clearTimeout(st.smileTimer);
    clearTimeout(st.bubbleTimer);
    var bb = $('petBubble');
    if (bb) bb.hidden = true;
    st.smileKey = '';
    sound('oops');
    say('点晕啦！小家伙要缓 ' + sec + ' 秒，慢一点它才愿意理你～');
    render();
    clearInterval(st.dizzyTimer);
    st.dizzyTimer = setInterval(function () {
      if (!st.dizzyUntil) { clearInterval(st.dizzyTimer); st.dizzyTimer = 0; return; }
      var left = st.dizzyUntil - Date.now();
      if (left <= 0) { finishDizzy(); return; }
      paintDizzy(Math.ceil(left / 1000));
    }, 250);
  }

  /* 晕乎乎期间点宠物/喂食：只给节流提示，不播动画、不发请求 */
  function dizzyHint() {
    if (!isDizzy()) return;
    var now = Date.now();
    if (now - st.dizzyHintAt < FAST_TAP_HINT_MS) return;
    st.dizzyHintAt = now;
    sound('oops');
    say('它还晕乎乎的，等 ' + dizzyLeft() + ' 秒再陪它玩吧');
  }

  function finishDizzy() {
    clearInterval(st.dizzyTimer);
    st.dizzyTimer = 0;
    st.dizzyUntil = 0;
    st.fastTaps = [];
    st.fastWarnAt = 0;
    if (!st.open) return;
    if (st.home && st.home.adopted) {
      render();
      sound('pick');
      bubble('缓过来啦～慢慢点，我会笑给你看');
    }
  }

  function resetFastTap() {
    clearInterval(st.dizzyTimer);
    st.dizzyTimer = 0;
    st.fastTaps = [];
    st.fastWarnAt = 0;
    st.dizzyUntil = 0;
    st.dizzyAt = 0;
    st.dizzyLv = 0;
    st.dizzyHintAt = 0;
  }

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
  /* 神话四阶段物种（龙 / 凤凰 / 麒麟 / 穷奇 / 狻猊 / 白泽）的四阶段图：
     DB stages 尚未写入（177 / 178 未执行）时前端兜底，保证外观栏先显示四档且图片正确；
     DB 已写 stages 时以 DB 为准（逐键覆盖兜底） */
  var MYTHIC_STAGES = {
    dragon: {
      baby: 'assets/pets/dragon-baby.webp', adult: 'assets/pets/dragon-adult.webp',
      skin: 'assets/pets/dragon-skin.webp', ultimate: 'assets/pets/dragon-ultimate.webp'
    },
    phoenix: {
      baby: 'assets/pets/phoenix-baby.webp', adult: 'assets/pets/phoenix-adult.webp',
      skin: 'assets/pets/phoenix-skin.webp', ultimate: 'assets/pets/phoenix-ultimate.webp'
    },
    qilin: {
      baby: 'assets/pets/qilin-baby.webp', adult: 'assets/pets/qilin-adult.webp',
      skin: 'assets/pets/qilin-skin.webp', ultimate: 'assets/pets/qilin-ultimate.webp'
    },
    qiongqi: {
      baby: 'assets/pets/qiongqi-baby.webp', adult: 'assets/pets/qiongqi-adult.webp',
      skin: 'assets/pets/qiongqi-skin.webp', ultimate: 'assets/pets/qiongqi-ultimate.webp'
    },
    suanni: {
      baby: 'assets/pets/suanni-baby.webp', adult: 'assets/pets/suanni-adult.webp',
      skin: 'assets/pets/suanni-skin.webp', ultimate: 'assets/pets/suanni-ultimate.webp'
    },
    baize: {
      baby: 'assets/pets/baize-baby.webp', adult: 'assets/pets/baize-adult.webp',
      skin: 'assets/pets/baize-skin.webp', ultimate: 'assets/pets/baize-ultimate.webp'
    }
  };

  /* 外观表：普通 3 档；神话取本档规则（4 档），但第 4 档「完全体」只给有 ultimate 立绘的物种
     （龙 / 凤凰 / 麒麟 / 穷奇 / 狻猊 / 白泽，按 stages.ultimate 或内置兜底判断）；天灾级走 forms_disaster（4 档） */
  function formTable(tier, sp) {
    var h = st.home || {};
    var tr = String(tier || 'normal');
    /* 单形态限定宠（金桂年糕）：只有一张立绘，不出现幼体/成年体/成熟体切换 */
    if (sp && SINGLE_FORM_KEYS[sp.pet_key]) {
      return [{ form: 1, unlock_level: 1, stage: 'baby', label: 'Q弹年糕' }];
    }
    if (tr === 'disaster') {
      var dl = h.forms_disaster || [];
      if (dl.length) return dl.slice();
    }
    /* 优先服务端按档位分好的 forms_mythic；旧接口只在 forms 里混着 normal/mythic 两套规则 */
    var raw = (tr === 'mythic' && h.forms_mythic && h.forms_mythic.length) ? h.forms_mythic : (h.forms || []);
    var list = [], seen = {}, four = null;
    for (var i = 0; i < raw.length; i++) {
      var f = raw[i], n = Number(f && f.form);
      if (!(n >= 1) || n > 4 || seen[n]) continue;
      if (n === 4) { if (!four) four = f; continue; }
      seen[n] = 1;
      list.push(f);
    }
    var sm = tr === 'mythic' ? stagesOf(sp) : null;
    if (sm && sm.ultimate) {
      list.push(four || { form: 4, unlock_level: 5, stage: 'ultimate', label: '完全体' });
    }
    return list;
  }
  function formOf(form, tier, sp) {
    var list = formTable(tier, sp);
    for (var i = 0; i < list.length; i++) if (Number(list[i].form) === Number(form)) return list[i];
    return null;
  }
  function stagesOf(sp) {
    if (!sp) return null;
    var map = sp.stages || null, fb = MYTHIC_STAGES[sp.pet_key] || null;
    if (!fb) return map;
    if (!map) return fb;
    var out = {}, k;
    for (k in fb) out[k] = fb[k];
    for (k in map) if (map[k]) out[k] = map[k];
    return out;
  }
  /* 老数据里没有 stages 映射时，先取内置四阶段兜底，再按阶段名回退到三张老字段。
     outfit：成熟体（stage === 'skin'）专用 —— 2 = 新装（skin2_img），缺省 / 1 = 经典装（skin_img）；
     只有普通基础宠有 skin2_img，神话 / 天灾此字段为空串，自动走原逻辑 */
  function stageSrc(sp, stage, outfit) {
    var s = String(stage || 'baby');
    var map = stagesOf(sp) || {};
    if (s === 'skin' && Number(outfit) === 2) {
      var s2 = sp.skin2_img || map.skin2 || '';
      if (s2) return s2;
    }
    var src = map[s] || '';
    if (src) return src;
    if (s === 'baby') src = sp.baby_img || sp.adult_img || '';
    else if (s === 'grow' || s === 'adult') src = sp.adult_img || sp.baby_img || '';
    else src = sp.skin_img || sp.adult_img || sp.baby_img || '';
    return src;
  }

  /* 某个物种在某个外观下用哪张图：优先 stages 映射，缺失时回退老字段；
     outfit 只在成熟体（skin）档生效，见 stageSrc */
  function imgOf(sp, form, sm, outfit) {
    if (!sp) return '';
    var f = formOf(form, sp.tier, sp);
    if (!f) {
      /* 请求的外观不在该物种可用表里（例如无第四形态的神话被落库成 form 4）：退到不高于它的最高外观 */
      var list = formTable(sp.tier, sp), best = null;
      for (var i = 0; i < list.length; i++) {
        var n = Number(list[i].form);
        if (n <= Number(form) && (!best || n > Number(best.form))) best = list[i];
      }
      f = best || { stage: 'baby' };
    }
    var src = stageSrc(sp, f.stage, outfit);
    return sm ? smallSrc(src) : src;
  }

  /* 有没有「换装」：物种带新衣 + 当前外观就是成熟体（skin 档） */
  function canOutfit(sp, p) {
    if (!sp || !p || !sp.skin2_img) return null;
    var f = formOf(p.form, p.tier || sp.tier, sp);
    return f && f.stage === 'skin' ? f : null;
  }

  /* 乐园里只显示「已摆放」的宠物，且最多 PARK_MAX 只（第一行）；老数据没有 placed 字段时按已摆放处理 */
  function parkMax() { return Math.max(1, num(st.home && st.home.park_max) || PARK_MAX); }
  function placedPets(h) {
    return (h.pets || []).filter(function (o) { return o.placed !== false; })
      .sort(function (a, b) { return (num(a.slot) || 999) - (num(b.slot) || 999); })
      .slice(0, parkMax());
  }

  function activePet() {
    if (!st.home) return null;
    var list = placedPets(st.home);
    /* 一只都没摆：没有「正在看着」的对象，左侧走空态提示，不要退到背包里的那只 */
    if (!list.length) return null;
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
    var fk = faceKeyOf(src);
    /* 整图四帧精灵（龙 / 凤凰重制版）自带表情，不再贴 SVG 脸部 */
    if (window.PET_SMILE_FULL && window.PET_SMILE_FULL[fk]) return null;
    /* 有微笑精灵图数据的立绘（含 22 只基础宠全部阶段）以精灵图为准，SVG 贴片只给没有精灵的老素材兜底 */
    if (window.PET_SMILE && window.PET_SMILE[fk]) return null;
    return t[fk] || null;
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
    if (!who.cls || !who.name || !D.online()) { st.home = null; st.homeWho = ''; st.bag = null; render(); return Promise.resolve(null); }
    var whoKey = who.cls + '\u0001' + who.name;
    var cur = st.home && st.homeWho === whoKey ? activePet() : null;
    var keepKey = cur ? cur.pet_key : '';
    var seq = ++st.seq;
    return D.rpc('pet_get_home', { p_class: who.cls, p_student: who.name })
      .then(function (d) {
        if (seq !== st.seq) return null;          // 换人了，丢弃旧响应
        st.home = d && d.ok !== false ? d : null;
        st.homeWho = st.home ? whoKey : '';
        st.staleHome = false;
        /* 外观切换 / 喂食等操作会整包重拉首页；服务端 active_pet 可能是旧值
           （摸满 5 次后再点选别的伙伴不会走 pet_touch），这里按当前画面把选中对象钉住 */
        if (st.home && keepKey) {
          var list = placedPets(st.home);
          for (var i = 0; i < list.length; i++) {
            if (list[i].pet_key === keepKey) { st.home.active_pet = keepKey; break; }
          }
        }
        render();
        return st.home;
      })
      .catch(function () {
        if (seq !== st.seq) return null;
        /* 刷新失败保留上次数据，避免弱网时整页被清空；从未加载成功才显示空态 */
        if (st.home && st.homeWho === whoKey) {
          st.staleHome = true;
          if (D.toast) D.toast('刷新失败，先显示上次的数据');
          render();
          return st.home;
        }
        st.home = null;
        st.homeWho = '';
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
    /* 监听整页而不只是乐园主体：背包、图鉴里的缩略图（-s.webp）也要能逐级兜底 */
    var root = document.body;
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
        .replace(/-skin2\.webp$/i, '-skin.webp')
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
    /* 领养只能一次：领养过就进乐园，哪怕伙伴都回收了一只不剩，也不能再回领养页 */
    if (!h.adopted) { renderAdopt(h); return; }
    renderPark(h);
  }

  /* 左侧常驻返回 + 右侧常驻背包入口：任何页面（含领养页、商店页）都在 */
  function shellHTML() {
    var eggs = bagEggCount(), tools = toolCount();
    return '' +
      '<button type="button" class="pet-rail pet-rail-back" id="petBackBtn" aria-label="返回个人主页" title="返回个人主页">' +
        '<span class="pet-rail-ico">‹</span><span class="pet-rail-txt">返回</span>' +
      '</button>' +
      '<button type="button" class="pet-rail pet-rail-bag" id="petBagBtn" aria-label="星宠背包" title="星宠背包">' +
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
    /* 领养只能选普通档伙伴：隐藏款（神话 / 天灾）与限时限定宠（金桂年糕）不进领养池 */
    var list = (h.species || []).filter(function (s) {
      return !s.is_hidden && String(s.tier || 'normal') === 'normal' && !isExclusive(s);
    });
    var cur = speciesOf(st.pick);
    var who = D.getWho();
    /* v296：还没领养、一只宠物都没有的学生也要能进「星宠元旦词会」（用元旦嘉宾出题） */
    var html = shellHTML() +
      '<div class="pet-adopt-nybar">' +
        '<button type="button" id="petNewYearBtn" class="pet-ny-btn" aria-haspopup="dialog" title="星宠元旦词会" hidden>' +
          ico('lantern') + '<span class="pet-ny-tx" id="petNewYearTxt">元旦词会</span></button>' +
      '</div>' +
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
          '<div class="pet-adopt-picked">' + (cur
            ? '已选：<b>' + esc(cur.name) + '</b>'
            : '还没选，点一张卡片吧') + '</div>' +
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
    var nyBtn = $('petNewYearBtn');
    if (nyBtn) nyBtn.addEventListener('click', onNewYearClick);
    nyAfterRender();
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
    if (el.starLabel) el.starLabel.textContent = '我的星光值：' + num(h.star);
    var html = shellHTML() + topBarHTML(h) +
      (st.tab === 'shop'
        ? shopPageHTML()
        : '<div class="pet-main">' + sideHTML(h, p) + stageHTML(h, p) + '</div>');
    el.body.innerHTML = html;

    bindShell();
    bindPark(h, p);
    if (st.tab === 'shop') renderShop($('petShopBox'), { petPage: true });
    fitCrowd();
    layoutAllSmiles();
    nyAfterRender();
  }

  /* 三只必须挤在同一行：按舞台实际可用宽度把 --figw 收一收。
     在 innerHTML 之后同步测量——此时浏览器还没绘制，用户看不到中间态 */
  function fitCrowd() {
    var crowd = el.body && el.body.querySelector('.pet-crowd.is3');
    if (!crowd) return;
    var slots = [].slice.call(crowd.querySelectorAll('.pet-slot'));
    if (slots.length !== 3) return;
    var avail = crowd.clientWidth;
    if (!avail) return;
    for (var pass = 0; pass < 8; pass++) {
      var total = 0, w = [];
      for (var i = 0; i < slots.length; i++) {
        w[i] = slots[i].getBoundingClientRect().width;
        total += w[i];
      }
      if (total <= avail) return;
      var k = (avail - 8) / total;
      for (var j = 0; j < slots.length; j++) {
        var fw = parseFloat(slots[j].style.getPropertyValue('--figw')) || 220;
        slots[j].style.setProperty('--figw', Math.max(40, Math.floor(fw * k)));
      }
    }
  }

  function topBarHTML(h) {
    var food = (h.food || {});
    var en = homeEnergy(h), fb = num(food.balance);
    return '' +
      '<div class="pet-topbar">' +
        '<div class="pet-brand"><span class="pet-brand-dot"></span>' +
          '<img class="pet-brand-img" src="' + BRAND_SRC + '" alt="星宠乐园">' +
        '</div>' +
        '<nav class="pet-menu" id="petMenu">' +
          '<button type="button" data-tab="grow"' + (st.tab === 'grow' ? ' class="on"' : '') + '>培养</button>' +
          '<button type="button" data-tab="shop"' + (st.tab === 'shop' ? ' class="on"' : '') + '>商店</button>' +
          '<button type="button" id="petNoticeBtn" class="pet-notice-btn" aria-haspopup="dialog" title="查看本期公告">公告</button>' +
          /* v296：星宠元旦词会入口，紧挨在「公告」右侧；显示状态 / 冷却倒计时由 nyPaintBtn() 统一维护 */
          '<button type="button" id="petNewYearBtn" class="pet-ny-btn" aria-haspopup="dialog" title="星宠元旦词会" hidden>' +
            ico('lantern') + '<span class="pet-ny-tx" id="petNewYearTxt">元旦词会</span></button>' +
        '</nav>' +
        '<div class="pet-chips">' +
          '<span class="pet-chip x-energy">星宠能量 <b id="petEnergyNum"' +
            (en < 0 ? ' class="pet-neg" title="星宠能量欠账中：认真表现获得星光值可抵扣"' : '') + '>' + en + '</b></span>' +
          '<button type="button" class="pet-chip-btn" id="petExchangeBtn">兑换</button>' +
          '<span class="pet-chip x-food">粮食 <b' +
            (fb < 0 ? ' class="pet-neg" title="粮食欠账中：认真表现获得星光值可抵扣"' : '') + '>' + fb + '</b></span>' +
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

    /* 乐园里一只都没摆：有伙伴只是都收回背包 → 去背包摆；一只伙伴都不剩 → 去商店换蛋孵 */
    if (!p) {
      var ownedAll = (h.pets || []).length;
      if (!ownedAll) {
        var eggsLeft = bagEggCount();
        html += '<div class="pet-petname">乐园里还没有伙伴</div>' +
          '<div class="pet-owner">' + esc(who.name) + ' 的星宠乐园</div>' +
          '<div class="pet-lv-tip">' + (eggsLeft > 0
            ? '背包里还有 ' + eggsLeft + ' 颗星宠蛋，孵出来就能来乐园陪你啦。'
            : '伙伴都不在身边了。去商店换一枚星宠蛋，孵出来就能来乐园陪你啦。') + '</div>' +
          (eggsLeft > 0
            ? '<button type="button" class="pet-side-btn" id="petSideBag">打开背包</button>'
            : '<button type="button" class="pet-side-btn" id="petSideShop">去商店</button>');
      } else {
        html += '<div class="pet-petname">还没有伙伴在乐园里</div>' +
          '<div class="pet-owner">' + esc(who.name) + ' 的星宠乐园</div>' +
          '<div class="pet-lv-tip">伙伴都收回背包了，打开背包把想见的那只摆出来吧。</div>' +
          '<button type="button" class="pet-side-btn" id="petSideBag">打开背包</button>';
      }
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
    /* 艺术铭牌：神话 / 天灾 / 2027 元旦限定（金桂年糕）——替换原来的「神话 / 天灾」纯文字小标签 */
    var sidePlate = plateKindOf(p) || plateKindOf(sp);
    if (sidePlate) html += plateHTML(sidePlate, { cls: 'pet-plate-hero', lazy: false });
    html += '<div class="pet-owner">' + esc(who.name) + ' 的伙伴' + '</div>';

    html += '<div class="pet-lvline">' +
      '<span class="pet-lv">LV.' + num(p.level) + '</span>' +
      '<span class="pet-lv-cap">喂食进度</span>' +
      '<span class="pet-lv-num">' + (max ? '已满级' : fed + ' / ' + all + ' 次') + '</span>' +
    '</div>';
    html += '<div class="pet-bar' + (max ? ' max' : '') + '"><i style="width:' + pct + '%"></i></div>';
    html += '<div class="pet-lv-tip">' +
      (max ? '已满级 · 外观可自由切换' : '再喂 <b>' + needTimes(p) + '</b> 次（' + needFood(p) + ' 粮食）升到 LV.' + (num(p.level) + 1)) +
    '</div>';

    /* 三个真实数据（不做假数值） */
    var sideFood = num((h.food || {}).balance);
    html += '<div class="pet-stats">' +
      '<div class="pet-stat"><b' + (sideFood < 0 ? ' class="pet-neg" title="粮食欠账中：认真表现获得星光值可抵扣"' : '') + '>' + sideFood + '</b><span>' + (sideFood < 0 ? '粮食·欠账' : '粮食') + '</span></div>' +
      '<div class="pet-stat"><b id="petTouchLeft">' + touchLeft + '<i>/5</i></b><span>今日抚摸</span></div>' +
      '<div class="pet-stat"><b>' + ownedN + '<i>/' + allN + '</i></b><span>伙伴</span></div>' +
    '</div>';

    /* 外观切换（单形态限定宠只有一档立绘，不出切换条） */
    var sideForms = formTable(p.tier, sp);
    if (sideForms.length > 1) {
      html += '<div class="pet-formchips">' +
        sideForms.map(function (f) {
          var locked = num(p.level) < num(f.unlock_level);
          var on = Number(f.form) === Number(p.form);
          return '<button type="button" class="pet-formchip' + (on ? ' on' : '') + (locked ? ' locked' : '') + '"' +
            (locked ? ' disabled' : '') + ' data-form="' + num(f.form) + '">' +
            esc(f.label) + (locked ? '<i>LV.' + num(f.unlock_level) + '</i>' : '') +
          '</button>';
        }).join('') +
      '</div>';
    }

    /* 成熟体换装：只有带新衣的物种、且当前外观停在成熟体（skin 档）时出现；默认经典装 */
    if (canOutfit(sp, p)) {
      var oNow = Number(p.outfit) === 2 ? 2 : 1;
      html += '<div class="pet-outfitrow">' +
        '<span class="pet-outfitcap">成熟体换装</span>' +
        '<div class="pet-outfitchips" role="group" aria-label="成熟体换装">' +
          '<button type="button" class="pet-outfitbtn' + (oNow === 1 ? ' on' : '') + '" data-outfit="1">经典装</button>' +
          '<button type="button" class="pet-outfitbtn' + (oNow === 2 ? ' on' : '') + '" data-outfit="2">新装</button>' +
        '</div>' +
      '</div>';
    }

    /* 今日表现（真实数据） */
    html += '<div class="pet-side-cap pet-side-cap-today">今日表现</div>';
    html += '<div class="pet-todaybox">' + todayHTML(h.today) + '</div>';

    html += '</aside>';
    return html;
  }

  /* 中间：共同生活区 —— 只摆第一行的三只，站在同一片草地上 */
  function stageHTML(h, p) {
    var pets = placedPets(h);
    var n = pets.length;
    /* 最多三只，档位只留三档：1 只放大、2 只并排、3 只三等分（负外边距让它们挨着）。
       三只并排要按屏宽再收一档：固定 220 在 1180 / 390 宽的屏上会顶出舞台 */
    var vw = window.innerWidth || 1280;
    var base3 = vw < 560 ? 150 : (vw < 900 ? 172 : (vw < 1360 ? 178 : 220));
    var base = n <= 1 ? 420 : (n === 2 ? 330 : base3);
    /* 三只不再用负外边距：卡片本身已收窄，再叠 16 个单位会压住旁边的名字 */
    var gap = n <= 1 ? 0 : (n === 3 ? 3 : -8);
    var cost = feedCost();
    var foodBal = num((h.food || {}).balance);
    var dizzy = isDizzy();

    var html = '<section class="pet-stagecard">';
    var sc = currentScene();
    /* 背景图必须写在内联 style 里：CSS 里的 url() 按「样式表所在位置」解析，
       放进 pet.css 的自定义属性会变成 css/assets/... 而 404；内联 style 按文档解析才对。
       位置 / 投影仍走自定义属性（不含 url，样式表里可以安全继承）。 */
    html += '<div class="pet-scene" style="background-image:url(\'' + sc.src + '\'),var(--scene-fallback);' +
      '--scene-pos:' + sc.pos + ';--scene-shadow:' + sc.shadow + '">';
    html += '<button type="button" class="pet-scene-btn" id="petSceneBtn" aria-label="更换乐园场景" title="更换乐园场景">' +
      ico('image') + '<span>场景</span></button>';
    if (dizzy) {
      html += '<div class="pet-dizzy-tag" id="petDizzyTag" role="status">' +
        '<i class="pet-dizzy-ico" aria-hidden="true"></i>' +
        '晕乎乎 · <b data-dizzy-left>' + dizzyLeft() + '</b> 秒后缓过来' +
      '</div>';
    }
    html += '<div class="pet-crowd' + (n === 3 ? ' is3' : '') + (dizzy ? ' is-dizzy' : '') + '" style="--crowd-gap:' + gap + '">';
    if (!n) {
      var emptyEggs = bagEggCount();
      html += '<div class="pet-crowd-empty">' + ((h.pets || []).length
        ? '乐园里还空着。<br>打开背包，把想见的伙伴摆出来吧。'
        : (emptyEggs > 0
            ? '乐园里还空着。<br>背包里有 ' + emptyEggs + ' 颗星宠蛋，孵出来就能来乐园陪你。'
            : '乐园里还空着。<br>去商店换一枚星宠蛋，孵出来就能来乐园陪你。')) + '</div>';
    }
    pets.forEach(function (o, idx) {
      var sp = speciesOf(o.pet_key) || {};
      var on = p && o.pet_key === p.pet_key;
      var src = imgOf(sp, o.form, false, o.outfit);
      html += '<button type="button" class="pet-slot' + (on ? ' on' : '') + '" data-pet="' + esc(o.pet_key) + '"' +
        ' style="--figw:' + Math.round(base * scaleOf(o.level, o.tier)) + ';--i:' + idx + '">' +
        '<span class="pet-slot-lv">Lv.' + num(o.level) + '</span>' +
        (on ? '<span class="pet-bubble" id="petBubble" hidden></span><span class="pet-hearts" id="petHearts"></span>' : '') +
        '<span class="pet-fig idle" data-smile="' + (st.smileKey === o.pet_key ? '1' : '0') + '">' +
          '<img src="' + esc(src) + '" alt="' + esc(sp.name || o.pet_key) + '">' +
          '<svg class="pet-smile" aria-hidden="true"></svg>' +
        '</span>' +
        (function () {
          var pk = plateKindOf(o) || plateKindOf(sp);
          return pk ? plateHTML(pk, { small: true, cls: 'pet-plate-slot' }) : '';
        })() +
        '<span class="pet-slot-name">' + esc(sp.name || o.pet_key) + '</span>' +
      '</button>';
    });
    html += '</div>';
    html += '</div>';

    if (p) {
      var max = Number(p.level) >= 5;
      var canFeed = !max && foodBal >= cost && needFood(p) > 0 && !st.busy && !dizzy;
      html += '<div class="pet-feedbar' + (max ? ' is-max' : '') + '">' +
        '<button type="button" class="pet-feedbtn" id="petFeedBtn"' + (canFeed ? '' : ' disabled') + '>' +
          (dizzy ? '晕乎乎的' : (max ? '已满级' : (foodBal < 0 ? '粮食欠账' : (foodBal < cost ? '粮食不够' : '喂食')))) +
          (dizzy ? '<i>等它缓一缓</i>' : (max ? '' : '<i>一次 ' + cost + ' 粮食</i>')) +
        '</button>' +
        '<div class="pet-feedtip">' +
          (dizzy
            ? '它被点晕啦，等 <b data-dizzy-left>' + dizzyLeft() + '</b> 秒再陪它玩'
            : (max ? '想换换口味？<button type="button" class="pet-linkbtn" data-goto="shop">去商店看看新伙伴</button>'
              : (foodBal < 0
                  ? '粮食欠账 <b>' + (-foodBal) + '</b> 份，认真表现获得星光值可抵扣'
                  : (foodBal < cost
                      ? '还差 ' + (cost - foodBal) + ' 份粮食，<button type="button" class="pet-linkbtn" data-goto="shop">去商店换一点</button>'
                      : '点一下宠物可以摸摸它，它会对你笑')))) +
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
        '<div class="pet-shophead-main">' +
          '<div class="pet-shoptitle">星宠商店</div>' +
          '<div class="pet-shopsub">用星宠能量换粮食、星宠蛋和孵化道具。星光值可在右上角按 1:1 兑换。</div>' +
        '</div>' +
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

    var noticeBtn = $('petNoticeBtn');
    if (noticeBtn) noticeBtn.addEventListener('click', openNotice);
    var nyBtn = $('petNewYearBtn');
    if (nyBtn) nyBtn.addEventListener('click', onNewYearClick);

    var sceneBtn = $('petSceneBtn');
    if (sceneBtn) sceneBtn.addEventListener('click', openScenePicker);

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
    var sideShop = $('petSideShop');
    if (sideShop) sideShop.addEventListener('click', function () { st.tab = 'shop'; sound('tap'); render(); });
    var shopBag = $('petShopBag');
    if (shopBag) shopBag.addEventListener('click', openBag);
    var exBtn = $('petExchangeBtn');
    if (exBtn) exBtn.addEventListener('click', openExchange);

    Array.prototype.forEach.call(el.body.querySelectorAll('[data-form]'), function (b) {
      b.addEventListener('click', function () { setForm(Number(b.getAttribute('data-form'))); });
    });
    Array.prototype.forEach.call(el.body.querySelectorAll('[data-outfit]'), function (b) {
      b.addEventListener('click', function () { setOutfit(Number(b.getAttribute('data-outfit'))); });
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
        fig.dataset.animName = '';
        fig.dataset.animUntil = '';
      });
    });
  }

  function switchStudent(name) {
    st.whoOpen = false;
    st.smileKey = '';
    resetFastTap();
    endBeg();
    if (typeof D.switchStudent === 'function') { D.switchStudent(name); return; }
    say('请先在主页选择名字');
  }

  /* ---------- 点宠物 = 看着它 + 摸它 ---------- */
  function tapPet(key) {
    var h = st.home;
    if (!h) return;
    if (!ownedOf(key)) return;
    if (isDizzy()) { dizzyHint(); return; }
    if (noteFastTap()) return;     // 再犯：进入「晕乎乎」，这一下不再播表情
    /* 表情与动作先本地执行：不等网络、也不看今天还剩几次抚摸，
       这样学生每点一下都能看到回应（原来是 RPC 成功才笑，摸满 5 次就再也不笑） */
    pulseSmile(key);
    animFig(key, 'squash');
    if (h.active_pet !== key) {
      h.active_pet = key;      // 先本地切「正在看着」，服务端由 pet_touch 落库
      st.smileKey = '';
      render();                // 左侧信息卡要换人，这一步躲不掉
      pulseSmile(key);         // 重画换掉了 DOM，补一次表情
      /* 摸满 5 次 / 上一次抚摸还在路上时不会走 pet_touch，这里单独把「正在看着」落库，
         否则接着换外观重拉首页，选中对象会跳回旧的那只 */
      var w0 = D.getWho();
      D.rpc('pet_set_active', { p_class: w0.cls, p_student: w0.name, p_pet_key: key }).catch(function () {
        if (D.toast) D.toast('切换伙伴失败，请检查网络');
      });
    }
    /* 上一次抚摸还没回来：这次只给表情和动作，不再发请求（连点保护，不是把点击吞掉） */
    if (st.busy) return;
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
        /* 只改数字，不整页重画：重画会把正在播的动画元素销毁，连点就会看起来"卡死" */
        var tl = $('petTouchLeft');
        if (tl) tl.innerHTML = num(r.left) + '<i>/5</i>';
        pulseSmile(key);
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

  /* 微笑：本地立刻播，不等服务端、也不受「今日抚摸」额度限制。
     重播前先把精灵图层删掉——只有重建元素才会让关键帧从头跑，
     否则第二下点击看不出任何变化（这是原来"笑一次就没了"的根因之一）。 */
  var smileTimers = {};
  function smileFig(key) {
    var slot = el.body && el.body.querySelector('.pet-slot[data-pet="' + key + '"]');
    return slot && slot.querySelector('.pet-fig');
  }
  function pulseSmile(key, ms) {
    var fig = smileFig(key);
    if (!fig) return null;
    fig.setAttribute('data-smile', '0');
    fig._fullDone = '';
    fig.classList.remove('pet-full-on');
    var sp = fig.querySelector('.pet-smile-sprite');
    if (sp) sp.remove();
    void fig.offsetWidth;
    fig.setAttribute('data-smile', '1');
    st.smileKey = key;
    layoutSmile(fig);                                  /* 无精灵图的老宠物走 SVG 贴片 */
    if (window.PetSmileSprite) window.PetSmileSprite.layout();
    clearTimeout(smileTimers[key]);
    smileTimers[key] = setTimeout(function () {
      var cur = smileFig(key);
      if (!cur || cur.getAttribute('data-smile') !== '1') return;
      cur.setAttribute('data-smile', '0');
      layoutSmile(cur);
      if (window.PetSmileSprite) window.PetSmileSprite.layout();
    }, ms || 2600);
    return fig;
  }

  function bubble(text, cheer) {
    if (isDizzy()) return;   // 晕乎乎时不吐字（迟到的抚摸响应也不打断惩罚）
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
    if (isDizzy()) { dizzyHint(); return; }
    var p = activePet();
    if (!p || st.busy) return;
    if (noteFastTap()) return;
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
    var op = ownedOf(r.pet_key);
    var oOutfit = op ? op.outfit : 1;
    if (unlock > 0) {
      /* 只提示该物种真实拥有的外观：没有第四形态的神话（后端统一按 mythic 档给到 4）退回最高可用档 */
      var avail = formTable(sp.tier, sp), mapped = 0;
      for (var ai = 0; ai < avail.length; ai++) {
        var fn = Number(avail[ai].form);
        if (fn <= unlock && fn > mapped) mapped = fn;
      }
      unlock = mapped;
    }
    if (unlock > 0) {
      var f = formOf(unlock, sp.tier, sp) || { label: '新外观' };
      openModal({
        kind: 'levelup',
        shiny: true,
        title: '升到 Lv.' + num(r.level) + ' 了',
        sub: r.max_level ? '「' + esc(sp.name) + '」已经长成最厉害的样子。' : '「' + esc(sp.name) + '」长大了一圈。',
        img: imgOf(sp, unlock, false, oOutfit),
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
        img: imgOf(sp, r.form, false, oOutfit),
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
          else if (r && r.reason === 'bad_form') say('这个成长阶段还没开放，请稍后再试');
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

  /* ---------- 换装（成熟体：经典装 / 新装）---------- */
  function setOutfit(outfit) {
    var p = activePet();
    if (!p || st.busy) return;
    var cur = Number(p.outfit) === 2 ? 2 : 1;
    var next = Number(outfit) === 2 ? 2 : 1;
    if (cur === next) return;
    var who = D.getWho();
    st.busy = true;
    D.rpc('pet_set_outfit', { p_class: who.cls, p_student: who.name, p_pet_key: p.pet_key, p_outfit: next })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'no_outfit') say('这只伙伴还没有新装');
          else if (r && r.reason === 'bad_outfit') say('没有这套服装，请刷新后重试');
          else say('换装失败，请稍后再试');
          return load();
        }
        sound('pick');
        return load().then(function () {
          animFig(null, 'wiggle');
          bubble(next === 2 ? '换上新装啦，看看合不合身' : '换回经典装啦', false);
        });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('换装失败，请检查网络后重试');
        render();
      });
  }

  /* ---------- 商店：宠物分类（平台商店 / 乐园「商店」页共用） ---------- */
  /* ---------- 星宠商店（星宠能量结算） ---------- */

  /* 目录来自 pet_shop_catalog：{ energy, gene, cloner, gene_cost, items[] } */
  function loadCatalog(force) {
    if (st.catalog && !force) return Promise.resolve(st.catalog);
    if (!force && st.catalogLoading && st.catalogPromise) return st.catalogPromise;
    var who = D.getWho();
    if (!who.cls || !who.name || !D.online()) {
      st.catalog = null; st.catalogErr = false; st.catalogLoading = false; st.catalogPromise = null;
      return Promise.resolve(null);
    }
    var seq = ++st.catSeq;
    st.catalogLoading = true;
    st.catalogErr = false;
    st.catalogPromise = D.rpc('pet_shop_catalog', { p_class: who.cls, p_student: who.name })
      .then(function (d) {
        if (seq !== st.catSeq) return null;
        st.catalogLoading = false;
        st.catalogPromise = null;
        st.catalog = d && d.ok !== false ? d : null;
        if (!st.catalog) st.catalogErr = true;
        return st.catalog;
      })
      .catch(function () {
        if (seq !== st.catSeq) return null;
        st.catalogLoading = false;
        st.catalogPromise = null;
        st.catalog = null;
        st.catalogErr = true;
        return null;
      });
    return st.catalogPromise;
  }

  function renderShop(box, opts) {
    if (!box) return;
    opts = opts || {};
    var mark = opts.petPage ? 'data-pet-page' : 'data-pet-shop';

    if (!st.catalog) {
      box.setAttribute(mark, '1');
      if (st.catalogErr && !st.catalogLoading) {
        box.innerHTML = '<div class="empty">星宠商品加载失败，请检查网络后重试 ' +
          '<button type="button" class="btn btn-ghost btn-sm" id="petShopRetry">重新加载</button></div>';
        var rb = document.getElementById('petShopRetry');
        if (rb) rb.addEventListener('click', function () {
          if (st.catalogLoading) return;
          loadCatalog(true).then(function (c) {
            if (opts.petPage) { if (st.tab === 'shop') render(); return; }
            var again = document.getElementById('shopGroups');
            if (again && !again.hidden) renderShop(again, opts);
          });
        });
        return;
      }
      box.innerHTML = '<div class="loading-row"><span class="spinner"></span>正在加载星宠商品…</div>';
      /* 只发一次请求（复用进行中的 Promise）；失败后由上面的错误态接管，不再自动重发 */
      var seq = ++st.shopSeq;
      loadCatalog().then(function (c) {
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

    var cat = st.catalog;
    var items = cat.items || [];
    if (!items.length) {
      box.removeAttribute(mark);
      box.innerHTML = '<div class="empty">星宠商品还没上架，请联系老师</div>';
      return;
    }

    var energy = num(cat.energy);
    var gene = num(cat.gene);
    var geneCost = num(cat.gene_cost) || 40;
    st.geneCost = geneCost;
    var foodItem = items.filter(function (x) { return x.item_type === 'pet_food'; })[0];
    var eggs = items.filter(function (x) { return x.item_type === 'pet_egg'; });
    var tools = items.filter(function (x) { return x.item_type === 'pet_tool'; });
    var blind = eggs.filter(function (x) { return x.item_key === 'egg:blind'; })[0];
    var named = eggs.filter(function (x) { return x.item_key !== 'egg:blind'; });

    var html = '';

    /* 顶部：能量余额 + 基因码兑换 */
    html += '<div class="pet-energybar">' +
      '<span class="pet-energybar-main">星宠能量 <b id="petShopEnergy">' + energy + '</b></span>' +
      '<span class="pet-energybar-gene">星宠基因码 <b>' + gene + '</b> 枚</span>' +
      '<button type="button" class="pet-energybar-btn" id="petGeneBtn"' +
        (energy < geneCost ? ' disabled title="还差 ' + (geneCost - energy) + ' 星宠能量"' : '') + '>' +
        '兑基因码 <i>' + geneCost + '</i></button>' +
    '</div>';
    html += flowHTML(0);

    /* 口粮：横向一条，价格和三档数量并排，不再让单张卡片把整行撑空 */
    if (foodItem) {
      html += '<section class="shop-group pet-shop-food">' +
        '<div class="shop-group-title">星宠口粮<span class="shop-group-tip">喂食一次 10 份，按需补充</span></div>' +
        '<div class="pet-foodrow">' +
          '<div class="pet-foodinfo">' +
            '<span class="pet-foodico">' + ico('leaf', 'ico-2x') + '</span>' +
            '<div class="pet-foodtxt">' +
              '<div class="pet-foodname">' + esc(foodItem.name) + '</div>' +
              '<div class="pet-foodprice">' + priceTagHTML(foodItem) + '</div>' +
            '</div>' +
          '</div>' +
          '<div class="pet-foodacts">' +
            '<button type="button" class="shop-btn buy" data-pet-food="1">换 1 份</button>' +
            '<button type="button" class="shop-btn buy" data-pet-food="10">换 10 份</button>' +
            '<button type="button" class="shop-btn buy" data-pet-food="50">换 50 份</button>' +
          '</div>' +
        '</div>' +
      '</section>';
    }

    /* 星宠蛋：盲盒与指定蛋合成一个网格，卡片宽度一致、按可用宽度自动排行数 */
    var eggCards = [];
    if (blind) {
      eggCards.push(tileHTML({
        thumb: '<span class="shop-thumb is-img"><img src="' + EGG_SRC + '" alt="" loading="lazy"></span>',
        name: blind.name,
        note: '孵化 6 小时',
        price: priceTagHTML(blind),
        btn: buyBtnHTML(blind, energy, '换一颗')
      }));
    }
    named.forEach(function (it) {
      var key = String(it.item_key).replace(/^egg:/, '');
      var sp = speciesOf(key);
      /* 限时限量只看服务端下发的 limited 布尔值（普通商品的 sale_state 也是 'on'，不能用它判断） */
      var limited = it.limited === true;
      var btn, note = '', badge = '', plate = '', boxCls = '';
      if (limited) {
        /* 限时限量商品（2027 元旦限定 · 金桂年糕）：服务端给 sale_state = before / on / ended、限购数与已购数 */
        boxCls = 'pet-limited-egg';
        var stt = String(it.sale_state || 'on');
        var lim = num(it.limit_per_student) || 1;
        var bought = num(it.bought);
        var startTxt = fmtBj(it.sale_start), endTxt = fmtBj(it.sale_end);
        badge = '<span class="pet-limited-ribbon">2027 元旦限定</span>';
        plate = plateHTML(plateKindOf(sp || { pet_key: key }), { small: true, cls: 'pet-plate-shop' });
        if (it.owned) { btn = '<span class="shop-btn equipped">已拥有</span>'; note = '每人限 ' + lim + ' 只 · 已获得'; }
        else if (it.in_bag) { btn = '<span class="shop-btn equipped">蛋在背包</span>'; note = '去背包孵化 · 每人限 ' + lim + ' 只'; }
        else if (bought >= lim) { btn = '<span class="shop-btn equipped">已限量购完</span>'; note = '每人限 ' + lim + ' 只 · 你已购买'; }
        else if (stt === 'ended') { btn = '<span class="shop-btn equipped">限时已结束</span>'; note = '每人限 ' + lim + ' 只'; }
        else if (stt === 'before') {
          btn = '<button type="button" class="shop-btn buy is-wait" disabled>' + (startTxt ? startTxt + ' 开售' : '即将开售') + '</button>';
          note = '每人限 ' + lim + ' 只 · 即将开售';
        } else {
          btn = buyBtnHTML(it, energy, '限时兑换');
          note = (endTxt ? '限时至 ' + endTxt : '限时') + ' · 每人限 ' + lim + ' 只';
        }
      } else if (it.owned) btn = '<span class="shop-btn equipped">已拥有</span>';
      else if (it.in_bag) btn = '<span class="shop-btn equipped">蛋在背包</span>';
      else btn = buyBtnHTML(it, energy, '克隆这只');
      eggCards.push(tileHTML({
        cls: boxCls,
        badge: badge,
        thumb: '<span class="shop-thumb is-img"><img src="' + esc(sp ? smallSrc(sp.baby_img) : EGG_SRC) + '" alt="" loading="lazy"></span>',
        plate: plate,
        name: it.name,
        note: note,
        price: priceTagHTML(it),
        btn: btn
      }));
    });
    if (eggCards.length) {
      html += '<section class="shop-group pet-shop-eggs">' +
        '<div class="shop-group-title">星宠蛋<span class="shop-group-tip">盲盒需孵化 6 小时；指定蛋用孵化器直接打开</span></div>' +
        '<div class="shop-grid pet-egg-grid">' + eggCards.join('') + '</div>' +
      '</section>';
    }

    if (tools.length) {
      html += '<section class="shop-group pet-shop-tools">' +
        '<div class="shop-group-title">孵化道具<span class="shop-group-tip">各加速 3 小时，可重复买</span></div>' +
        '<div class="shop-grid pet-tool-grid">' +
        tools.map(function (it) {
          var held = num(it.held);
          var isTw = /tweezers/.test(it.item_key);
          return '<div class="shop-item pet-tool-card">' +
            '<span class="pet-tool-ico' + (isTw ? ' is-blue' : '') + '">' +
              ico(isTw ? 'key' : 'hourglass', 'ico-2x') + '</span>' +
            '<div class="pet-tool-main">' +
              '<div class="shop-name">' + esc(it.name) + '</div>' +
              priceTagHTML(it) +
              (held > 0 ? '<span class="pet-tool-held">背包里有 ' + held + ' 个</span>' : '') +
            '</div>' +
            '<div class="pet-tool-act">' + buyBtnHTML(it, energy, '换') + '</div>' +
          '</div>';
        }).join('') +
        '</div>' +
      '</section>';
    }

    html += '<div class="pet-rule">盲盒蛋开出已拥有的伙伴时，会折算成 <b>15 份粮食</b></div>';

    box.setAttribute(mark, '1');
    box.innerHTML = html;

    var geneBtn = $('petGeneBtn');
    if (geneBtn) geneBtn.addEventListener('click', function () { redeemGene(geneBtn); });

    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-food]'), function (b) {
      b.addEventListener('click', function () { buyEnergy('pet_food', num(b.getAttribute('data-pet-food')), b); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-pet-buy]'), function (b) {
      b.addEventListener('click', function () {
        buyEnergy(b.getAttribute('data-pet-buy'), 1, b);
      });
    });
  }

  function tileHTML(o) {
    return '<div class="shop-item' + (o.cls ? ' ' + o.cls : '') + '">' + (o.badge || '') + o.thumb +
      (o.plate || '') +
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

  /* 每种商品单独标出价格：折后价在前，原价划掉在后（单位是星宠能量） */
  function priceTagHTML(it) {
    var price = num(it.price);
    var pay = num(it.pay_price == null ? it.price : it.pay_price);
    var off = pay < price;
    return '<div class="pet-pricetag' + (off ? ' is-off' : '') + '">' + ico('star') +
      '<b>' + pay + '</b><span>星宠能量</span>' +
      (off ? '<s class="pet-price-old">' + price + '</s>' : '') +
    '</div>';
  }

  function buyBtnHTML(it, energy, label) {
    var price = num(it.pay_price == null ? it.price : it.pay_price);
    var poor = energy < price;
    return '<button type="button" class="shop-btn buy' + (poor ? ' poor' : '') + '" data-pet-buy="' +
      esc(it.item_key) + '">' + label + '</button>';
  }

  /* 用星宠能量买：粮 / 蛋 / 道具 */
  function buyEnergy(itemKey, qty, btn) {
    if (st.busy) return;
    var who = D.getWho();
    if (!who.cls || !who.name) { say('请先选择你的名字'); return; }
    st.busy = true;
    if (btn) btn.disabled = true;
    D.rpc('pet_buy_energy_item', {
      p_class: who.cls, p_student: who.name, p_item_key: itemKey, p_qty: qty || 1
    }).then(function (res) {
      st.busy = false;
      if (btn) btn.disabled = false;
      if (!res || res.ok === false) {
        sound('oops');
        if (res && res.reason === 'not_enough') {
          say('还差 ' + Math.max(0, num(res.price) - num(res.energy)) + ' 星宠能量');
        } else if (res && res.reason === 'owned') {
          say('这只伙伴已经拥有啦');
        } else if (res && res.reason === 'in_bag') {
          say('背包里已经有这颗星宠蛋了');
        } else if (res && res.reason === 'not_started') {
          say('元旦限定 ' + (fmtBj(res.start_at) || '12月30日 06:00') + ' 才开售，再等一等哦');
        } else if (res && res.reason === 'ended') {
          say('2027 元旦限定已经结束啦');
        } else if (res && res.reason === 'limit') {
          say('每人限量 ' + (num(res.limit) || 1) + ' 只，你已经买过啦');
        } else {
          say('兑换失败，请稍后再试');
        }
        return null;
      }
      sound('success');
      if (st.home) st.home.energy = num(res.energy);
      if (st.catalog) {
        st.catalog.energy = num(res.energy);
        /* 先在本地把刚买到的商品标上，商店立刻重画时不闪旧状态；随后再拉一次服务端目录校准 */
        (st.catalog.items || []).forEach(function (x) {
          if (x.item_key !== res.item_key) return;
          if (x.limited) x.bought = num(x.bought) + 1;
          if (res.item_type === 'pet_egg') x.in_bag = true;
          if (res.item_type === 'pet_tool') x.held = num(x.held) + num(res.qty || 1);
        });
      }
      var badge = $('petEnergyNum');
      if (badge) badge.textContent = num(res.energy);
      return load().then(function () { return loadBag(); }).then(function () {
        if (st.tab === 'shop') render();
        if (res.item_type === 'pet_egg') {
          say(res.is_blind ? '盲盒星宠蛋已放进背包，孵化 6 小时后可以打开' : '星宠蛋已放进背包，用星宠孵化器打开');
        } else if (res.item_type === 'pet_tool') {
          say('「' + (res.name || '道具') + '」已放进背包');
        } else {
          say('换到 ' + num(res.qty) + ' 份粮食');
        }
        loadCatalog(true).then(function () {
          if (st.open && st.tab === 'shop') render();
        }).catch(function () {});
      });
    }).catch(function () {
      st.busy = false;
      if (btn) btn.disabled = false;
      sound('oops');
      say('兑换失败，请检查网络后重试');
    });
  }

  /* 兑换星宠基因码（40 能量 / 枚，与指定蛋同价，不限次数） */
  function redeemGene(btn) {
    if (st.busy) return;
    var who = D.getWho();
    if (!who.cls || !who.name) return;
    st.busy = true;
    if (btn) btn.disabled = true;
    D.rpc('pet_gene_redeem', { p_class: who.cls, p_student: who.name })
      .then(function (r) {
        st.busy = false;
        if (btn) btn.disabled = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'not_enough') {
            say('星宠能量还差 ' + num(r.short) + ' 才够兑 1 枚基因码');
          } else {
            say('兑换失败，请稍后再试');
          }
          return null;
        }
        sound('success');
        if (st.home) { st.home.energy = num(r.energy); st.home.gene = num(r.gene); }
        if (st.catalog) { st.catalog.energy = num(r.energy); st.catalog.gene = num(r.gene); }
        var badge = $('petEnergyNum');
        if (badge) badge.textContent = num(r.energy);
        say('拿到 1 枚星宠基因码，去图鉴里克隆想要的星宠吧');
        if (st.bagOpen) st.codex = null;
        if (st.tab === 'shop') render();
        return loadBag();
      })
      .catch(function () {
        st.busy = false;
        if (btn) btn.disabled = false;
        sound('oops');
        say('兑换失败，请检查网络后重试');
      });
  }

  /* 开蛋结果弹窗（先晃蛋，再揭晓） */
  function showEgg(egg) {
    var sp = speciesOf(egg.pet_key) || {};
    var name = egg.name || sp.name || '新伙伴';
    var img = (sp.stages ? imgOf(sp, 1) : '') || sp.adult_img || sp.baby_img || EGG_SRC;
    var tag = '', tagCls = '', plateKind = '';
    /* 艺术铭牌优先：神话 / 天灾 / 2027 元旦限定（金桂年糕），替代原来的「神话伙伴 / 天灾伙伴」文字胶囊 */
    var pk = plateKindOf({ pet_key: egg.pet_key, tier: sp.tier, plate: sp.plate });
    if (pk) plateKind = pk;
    if (egg.duplicated) { tag = '重复 · 折算 ' + (num(egg.food_compensation) || 15) + ' 份粮食'; tagCls = ' dup-tag'; }
    else if (!pk) { tag = '新伙伴'; }

    openModal({
      kind: 'egg',
      shiny: !!egg.is_hidden || !!plateKind,
      eggFirst: true,
      title: egg.duplicated ? '又孵出一只「' + esc(name) + '」' : '孵出了「' + esc(name) + '」',
      sub: egg.duplicated
        ? '这只你已经有了，' + (num(egg.food_compensation) || 15) + ' 份粮食已经放进背包。'
        : (egg.placed === false
            ? '乐园已经满 ' + parkMax() + ' 只，它先住进背包，想见它就去背包里摆出来。'
            : (sp.copy ? esc(sp.copy) : '它来到你身边啦，已排到乐园的下一个位置。')),
      img: img,
      tag: tag,
      tagCls: tagCls,
      plate: plateKind,
      actions: [{ label: '收下', cls: 'btn-primary', fn: closeModal }]
    });
  }

  /* ---------- 背包弹窗 ---------- */
  function openBag() {
    if (!st.home || !st.home.adopted) { say('先领养一只伙伴吧'); return; }
    st.bagOpen = true;
    sound('tap');
    if (el.bagModal) {
      if (el.bagModal.parentNode && el.bagModal.parentNode !== document.body) document.body.appendChild(el.bagModal);
      raiseLayer(el.bagModal, 300);
      el.bagModal.classList.add('show');
    }
    /* 蛋数多时默认落在「蛋」页签 */
    if (bagEggCount() > 0) st.bagTab = 'eggs';
    st.bagTabShown = '';   /* 重新打开背包：滚动条回到顶部 */
    renderBag();
    /* 目录（能量价）与背包并行刷新；图鉴页签再单独读一次，避免串行等待 */
    var jobs = [loadCatalog(true), loadBag()];
    if (st.bagTab === 'codex') jobs.push(loadCodex(true));
    Promise.all(jobs)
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
    /* 同一页签重绘（解析基因 / 刷新背包 / 道具数量变化）保留滚动位置；
       换页签或重新打开背包才回到顶部。取旧 #petBagBody 的 scrollTop，重绘后恢复。 */
    var prevBody = $('petBagBody');
    var keepTop = (prevBody && st.bagTabShown === st.bagTab) ? prevBody.scrollTop : 0;
    var b = st.bag;
    var pets = (b && b.pets) || [];
    var eggs = bagEggs();
    var inc = bagItem('incubator');
    var tbox = bagItem('timebox');
    var twz = bagItem('tweezers');

    var html = '' +
      '<div class="pet-bag-head">' +
        '<div class="pet-bag-title">' + ico('box') + '星宠背包</div>' +
        '<button type="button" class="pet-bag-x" id="petBagX" aria-label="关闭">×</button>' +
      '</div>' +
      '<div class="pet-bag-tabs" id="petBagTabs">' +
        '<button type="button" data-bagtab="pets"' + (st.bagTab === 'pets' ? ' class="on"' : '') + '>伙伴 <i>' + pets.length + '</i></button>' +
        '<button type="button" data-bagtab="eggs"' + (st.bagTab === 'eggs' ? ' class="on"' : '') + '>蛋 <i>' + eggs.length + '</i></button>' +
        '<button type="button" data-bagtab="items"' + (st.bagTab === 'items' ? ' class="on"' : '') + '>道具 <i>' + (inc + tbox + twz + num(st.home && st.home.gene) +
            bagItem('decoder') + bagItem('reset') + bagItem('dna_cloner')) + '</i></button>' +
        '<button type="button" data-bagtab="codex"' + (st.bagTab === 'codex' ? ' class="on"' : '') + '>图鉴 <i>' + codexCount() + '</i></button>' +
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
        if (st.bagTab === 'codex' && !st.codex) loadCodex().then(function () { renderBagBody(); });
      });
    }
    st.bagTabShown = st.bagTab;
    renderBagBody(keepTop);
  }

  function renderBagBody(keepTop) {
    var box = $('petBagBody');
    if (!box) return;
    /* 未显式传入时沿用当前滚动位置（loadBag / 图鉴加载 / 倒计时到点等原地重绘） */
    var top = (typeof keepTop === 'number') ? keepTop : box.scrollTop;
    var b = st.bag;
    if (!b) {
      box.innerHTML = '<div class="loading-row"><span class="spinner"></span>正在打开背包…</div>';
      return;
    }
    var html = '';
    if (st.bagTab === 'pets') html = bagPetsHTML(b);
    else if (st.bagTab === 'eggs') html = bagEggsHTML(b);
    else if (st.bagTab === 'codex') html = codexHTML();
    else html = bagItemsHTML(b);
    box.innerHTML = html;
    /* 恢复滚动位置：innerHTML 整块替换会把滚动条打回 0，连续解析多颗蛋时要一直重滑 */
    if (top > 0) box.scrollTop = top;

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
    /* 蛋：解析基因 / 回收蛋 / 打开重置编码器 */
    Array.prototype.forEach.call(box.querySelectorAll('[data-decode]'), function (btn) {
      btn.addEventListener('click', function () { decodeEgg(btn.getAttribute('data-decode'), btn); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-recycle-egg]'), function (btn) {
      btn.addEventListener('click', function () {
        askRecycleEgg(btn.getAttribute('data-recycle-egg'), num(btn.getAttribute('data-gain')));
      });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-open-reset]'), function (nd) {
      nd.addEventListener('click', openReset);
    });

    /* 图鉴：克隆 / 领里程碑 */
    Array.prototype.forEach.call(box.querySelectorAll('[data-clone]'), function (btn) {
      btn.addEventListener('click', function () { openClone(btn.getAttribute('data-clone')); });
    });
    Array.prototype.forEach.call(box.querySelectorAll('[data-claim]'), function (btn) {
      btn.addEventListener('click', function () {
        claimMilestone(num(btn.getAttribute('data-claim')), btn);
      });
    });
    var geneBuy = $('petCodexGene');
    if (geneBuy) geneBuy.addEventListener('click', function () { redeemGene(geneBuy); });
    var codexRetry = $('petCodexRetry');
    if (codexRetry) codexRetry.addEventListener('click', function () {
      if (st.codexLoading) return;
      loadCodex(true).then(function () { if (st.bagOpen && st.bagTab === 'codex') renderBagBody(); });
    });
    startTick();
  }

  function bagPetsHTML(b) {
    var pets = (b.pets || []);
    if (!pets.length) {
      return '<div class="pet-bag-empty">背包里还没有伙伴。</div>';
    }
    var max = parkMax();
    var used = pets.filter(function (o) { return o.placed !== false; }).length;
    var full = used >= max;
    return '<div class="pet-bag-hint">乐园只有 ' + max + ' 个栏位（已摆 ' + used + '/' + max + '）；摆着的会出现在共同生活区，收回的只留在这里。</div>' +
      resetBarHTML() +
      '<div class="pet-bag-grid">' +
      pets.map(function (o) {
        var sp = { baby_img: o.baby_img, adult_img: o.adult_img, skin_img: o.skin_img,
                   skin2_img: o.skin2_img, stages: o.stages, tier: o.tier };
        var put = o.placed !== false;
        var lock = !put && full;
        var bagPlate = plateKindOf(o);
        return '<div class="pet-bag-pet' + (put ? ' on' : '') + '">' +
          '<span class="pet-bag-lv">Lv.' + num(o.level) + '</span>' +
          '<span class="pet-bag-fig"><img src="' + esc(imgOf(sp, o.form, false, o.outfit)) + '" alt="" loading="lazy"></span>' +
          '<span class="pet-bag-name">' + esc(o.name || o.pet_key) + '</span>' +
          (bagPlate ? plateHTML(bagPlate, { small: true, cls: 'pet-plate-mini' }) : '') +
          '<button type="button" class="pet-bag-btn' + (put ? ' off' : '') + (lock ? ' full' : '') + '" data-place="' + esc(o.pet_key) + '" data-put="' + (put ? '0' : '1') + '"' +
            (lock ? ' disabled title="乐园已满 ' + max + ' 只，先收回一只再摆"' : '') + '>' +
            (put ? '收回背包' : (lock ? '乐园已满' : '摆到乐园')) +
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
    var dec = bagItem('decoder'), rst = bagItem('reset');

    return flowHTML(1) +
      '<div class="pet-bag-hint">盲盒蛋先「解析基因」再等孵化；指定蛋用星宠孵化器直接打开。</div>' +
      '<div class="pet-bag-eggs">' +
      eggs.map(function (e) {
        var ready = !!e.ready;
        var left = num(e.remain_sec);
        var known = !e.is_blind || (!!e.revealed && !e.rare);
        var rare = !!e.is_blind && !!e.revealed && !!e.rare;
        var fig = e.is_blind ? (known ? (e.reveal_img || EGG_SRC) : EGG_SRC) : (e.img || EGG_SRC);
        var nm = e.is_blind
          ? (known ? (e.reveal_name || '已识别星宠') : (rare ? '？？？' : '盲盒星宠蛋'))
          : (e.name || '星宠蛋');
        var tag = e.is_blind
          ? (rare ? '<em class="pet-tag-blind">稀有基因</em>'
                  : (known ? '<em class="pet-tag-known">已识别</em>' : '<em class="pet-tag-blind">盲盒</em>'))
          : '<em class="pet-tag-named">指定</em>';

        var html = '<div class="pet-bag-egg' + (ready ? ' ready' : '') +
            (rare ? ' is-rare' : '') + (e.is_blind && known ? ' is-known' : '') + '">' +
          '<span class="pet-bag-eggfig' + (rare ? ' is-q' : '') + '">' +
            (rare ? '' : '<img src="' + esc(fig) + '" alt="" loading="lazy">') +
            (rare ? '<span class="pet-egg-q" aria-hidden="true">？</span>' : '') +
          '</span>' +
          '<div class="pet-bag-eggmain">' +
            '<div class="pet-bag-eggname">' + esc(nm) + tag + '</div>';

        if (e.is_blind && !e.revealed) {
          html += '<div class="pet-bag-eggstate">基因未解析</div>';
        } else if (rare) {
          html += '<div class="pet-bag-eggstate">稀有基因 · 形象未知</div>';
        } else if (e.is_blind) {
          html += '<div class="pet-bag-eggstate">基因已解析</div>';
        } else {
          html += '<div class="pet-bag-eggstate">用星宠孵化器可以直接打开</div>';
        }

        if (e.is_blind) {
          html += '<div class="pet-bag-eggstate" data-egg-state="' + esc(e.id) + '">' +
            (ready ? '孵化完成，可以打开了'
                   : '孵化中，还需 <b data-egg-left="' + esc(e.id) + '">' + fmtLeft(left) + '</b>') +
          '</div>';
          if (!ready) {
            html += '<div class="pet-bag-eggtip">已加速 ' + Math.round(num(e.speedup_sec) / 3600) + ' 小时</div>';
          }
        }

        html += '</div><div class="pet-bag-eggacts">';
        if (e.is_blind && !e.revealed) {
          html += '<button type="button" class="pet-bag-btn primary" data-decode="' + esc(e.id) + '"' +
            (dec > 0 ? '' : ' disabled') + '>' + (dec > 0 ? '解析基因' : '需要解码仪') + '</button>';
          if (ready) {
            html += '<button type="button" class="pet-bag-btn ghost mini" data-hatch="' + esc(e.id) + '">直接打开</button>';
          } else {
            /* v191：未解析的盲盒蛋也能用时空孵化箱与镊子加速（之前只渲染时空孵化箱，
               背包里有镊子却永远点不到 → 学生反馈「镊子无法使用」） */
            html += '<button type="button" class="pet-bag-btn ghost mini" data-speed="timebox" data-egg="' + esc(e.id) + '"' +
              (tbox > 0 ? '' : ' disabled') + '>加速 ×' + tbox + '</button>' +
              '<button type="button" class="pet-bag-btn ghost mini" data-speed="tweezers" data-egg="' + esc(e.id) + '"' +
              (twz > 0 ? '' : ' disabled') + '>镊子 ×' + twz + '</button>';
          }
        } else if (ready) {
          html += '<button type="button" class="pet-bag-btn primary" data-hatch="' + esc(e.id) + '">' +
            (e.is_blind ? '打开' : '用孵蛋器打开') + '</button>';
        } else {
          html += '<button type="button" class="pet-bag-btn" data-speed="timebox" data-egg="' + esc(e.id) + '"' +
            (tbox > 0 ? '' : ' disabled') + '>时空孵化箱 ×' + tbox + '</button>' +
            '<button type="button" class="pet-bag-btn" data-speed="tweezers" data-egg="' + esc(e.id) + '"' +
            (twz > 0 ? '' : ' disabled') + '>镊子 ×' + twz + '</button>';
        }
        if (rst > 0 && num(e.recycle_gain) > 0 && !isExclusive(e) && e.egg_key !== 'egg:niangao') {
          html += '<button type="button" class="pet-bag-btn ghost mini danger-soft" data-recycle-egg="' + esc(e.id) +
            '" data-gain="' + num(e.recycle_gain) + '">回收 +' + num(e.recycle_gain) + '</button>';
        }
        html += '</div></div>';
        return html;
      }).join('') +
      '</div>';
  }

  /* 道具卡：顺序按使用流程排 —— 解码 → 孵化 → 克隆 → 回收 → 加速 */
  var BAG_ITEMS = [
    ['decoder', '基因解码仪', '识别物种信息，当然也有些它也无能为力', '永久'],
    ['incubator', '星宠孵化器', '克隆出蛋里的星宠；盲盒蛋要 6 小时', '永久'],
    ['dna_cloner', '基因解码克隆器', '把 1 枚基因码编成一颗指定星宠蛋', '永久'],
    ['reset', '基因重置编码器', '逆转成能量态；2 席位各 8 小时冷却', '永久'],
    ['gene', '星宠基因码', '一段完整的基因，可在图鉴克隆', ''],
    ['timebox', '时空孵化箱', '拨快时间，孵化提前 3 小时', ''],
    ['tweezers', '镊子', '挑开蛋壳，孵化提前 3 小时', '']
  ];

  function bagItemsHTML() {
    var seeds = bagSeeds();
    var qty = {};
    BAG_ITEMS.forEach(function (it) { qty[it[0]] = bagItem(it[0]); });
    return '<div class="pet-bag-hint">解码仪、孵化器、克隆器、重置器各一件，永久不消耗。</div>' +
      '<div class="pet-bag-items">' +
      BAG_ITEMS.map(function (it) {
        var k = it[0];
        var forever = it[3] !== '';
        return '<div class="pet-bag-item' + (k === 'reset' ? ' is-reset' : '') + '"' +
            (k === 'reset' ? ' data-open-reset="1"' : '') + '>' +
          '<span class="pet-bag-itemico is-art">' + itemIcon(k) + '</span>' +
          '<div class="pet-bag-itemmain">' +
            '<div class="pet-bag-itemname">' + it[1] +
              (forever ? ' <em class="pet-tag-perm">永久</em>' : '') + '</div>' +
            '<div class="pet-bag-itemnote">' + it[2] + '</div>' +
          '</div>' +
          '<span class="pet-bag-qty">×' + (forever ? (qty[k] > 0 ? 1 : 0) : qty[k]) + '</span>' +
        '</div>';
      }).join('') +
      (seeds.length
        ? '<div class="pet-bag-sub">植物种子</div>' +
          seeds.map(function (sd) {
            var src = sd.img_small || sd.img || '';
            return '<div class="pet-bag-item">' +
              '<span class="pet-bag-itemico is-img">' +
                (src ? '<img src="' + esc(src) + '" alt="" loading="lazy">' : ico('leaf', 'ico-2x')) +
              '</span>' +
              '<div class="pet-bag-itemmain">' +
                '<div class="pet-bag-itemname">' + esc(sd.name) + '</div>' +
                '<div class="pet-bag-itemnote">' + esc(sd.note || '') + '</div>' +
              '</div>' +
              '<span class="pet-bag-qty">×' + num(sd.held) + '</span>' +
            '</div>';
          }).join('')
        : '') +
      (qty.timebox + qty.tweezers === 0
        ? '<button type="button" class="pet-bag-btn ghost" data-bag-goto="1">去商店买加速道具</button>'
        : '') +
    '</div>';
  }

  /* 孵化倒计时：每秒把剩余秒数减一，只改文字，不整块重画 */
  function startTick() {
    stopTick();
    var eggs = (st.bagOpen && st.bagTab === 'eggs') ? bagEggs() : [];
    var pending = eggs.filter(function (e) { return !e.ready; });
    var seats = document.querySelectorAll('[data-seat-left]');
    if (!pending.length && !seats.length) return;
    st.tickTimer = setInterval(function () {
      /* 重置席位：各自倒计时，到点自己回到「可用」，同时把剩余秒数写回 st.bag.reset_slots */
      var freed = false;
      Array.prototype.forEach.call(document.querySelectorAll('[data-seat-left]'), function (nd) {
        var left = Math.max(0, num(nd.getAttribute('data-seat-left')) - 1);
        nd.textContent = left > 0 ? fmtLeft(left) : '可用';
        var slotNo = num(nd.getAttribute('data-seat-slot'));
        var list = (st.bag && st.bag.reset_slots) || [];
        for (var si = 0; si < list.length; si++) {
          if (num(list[si] && list[si].slot) === slotNo) {
            list[si].busy = left > 0;
            list[si].remain_sec = left;
            break;
          }
        }
        if (left > 0) nd.setAttribute('data-seat-left', String(left));
        else {
          nd.removeAttribute('data-seat-left');
          if (nd.parentNode) nd.parentNode.classList.remove('busy');
          freed = true;
        }
      });
      if (freed) {
        var wrn = el.card && el.card.querySelector('.pet-rst-warn');
        if (wrn && wrn.parentNode) wrn.parentNode.removeChild(wrn);
        updateResetSum();
      }
      if (!st.bagOpen || st.bagTab !== 'eggs') return;
      var becameReady = false;
      eggs.forEach(function (e) {
        if (e.ready) return;
        e.remain_sec = Math.max(0, num(e.remain_sec) - 1);
        if (e.remain_sec <= 0) { e.ready = true; becameReady = true; }
      });
      if (becameReady) { renderBagBody(); return; }
      eggs.forEach(function (e) {
        if (e.ready) return;
        var nd = el.bagCard && el.bagCard.querySelector('[data-egg-left="' + e.id + '"]');
        if (nd) nd.textContent = fmtLeft(e.remain_sec);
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
          if (r && r.reason === 'no_pet') say('背包里没有这只伙伴');
          else if (r && r.reason === 'park_full') say('乐园只有 ' + (num(r.max) || PARK_MAX) + ' 个栏位，先收回一只再摆');
          else say('操作失败，请稍后再试');
          /* 失败时两边都重读一次，避免乐园与背包的摆放状态对不上 */
          return load().then(function () { return loadBag(); });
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
          else if (r && r.reason === 'no_incubator') say('背包里没有星宠孵化器');
          else say('孵化失败，请稍后再试');
          return loadBag();
        }
        sound('success');
        return load().then(function () { return loadBag(); }).then(function () {
          if (D.onShopChanged) D.onShopChanged();
          /* 孵出来就「已拥有」了：商店目录跟着刷新，免得指定蛋卡片还停在「蛋在背包 / 限时兑换」 */
          loadCatalog(true).then(function () { if (st.open && st.tab === 'shop') render(); }).catch(function () {});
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

  /* ---------- 星宠能量：兑换 ---------- */
  function openExchange() {
    var h = st.home;
    if (!h) return;
    var star = num(h.star), energy = homeEnergy(h);
    var def = Math.max(1, Math.min(star, 30));
    openModal({
      kind: 'exchange',
      noImg: true,
      title: '兑换星宠能量',
      sub: '<div class="pet-exwrap">' +
        '<div class="pet-exline">星光值 <b>' + star + '</b> · 星宠能量 <b>' + energy + '</b></div>' +
        '<div class="pet-exhint">按 1:1 兑换，换出去的星光值不会退回</div>' +
        '<div class="pet-exrow"><input id="petExAmt" class="pet-exinput" type="number" min="1" max="' +
          Math.max(1, star) + '" value="' + def + '"><span>星光值</span></div>' +
        '<div class="pet-exchips">' + [10, 30, 50, 100].map(function (n) {
          return '<button type="button" class="pet-exchip" data-ex="' + n + '">' + n + '</button>';
        }).join('') + '</div>' +
      '</div>',
      actions: [
        { label: '兑换', fn: doExchange },
        { label: '取消', cls: 'btn-ghost', fn: closeModal }
      ]
    });
    var input = $('petExAmt');
    Array.prototype.forEach.call(el.card.querySelectorAll('[data-ex]'), function (b) {
      b.addEventListener('click', function () {
        if (!input) return;
        input.value = String(Math.min(num(b.getAttribute('data-ex')), Math.max(1, star)));
      });
    });
  }

  function doExchange() {
    if (st.busy) return;
    var who = D.getWho();
    var input = $('petExAmt');
    var n = num(input && input.value);
    if (n <= 0) { say('先填一个数字'); return; }
    st.busy = true;
    var go = $('petModalActions') && $('petModalActions').querySelector('.btn-primary');
    if (go) go.disabled = true;
    D.rpc('pet_energy_exchange', { p_class: who.cls, p_student: who.name, p_amount: n })
      .then(function (r) {
        st.busy = false;
        if (go) go.disabled = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'not_enough_star') say('星光值不够，现在只有 ' + num(r.balance));
          else say('兑换失败，请稍后再试');
          return null;
        }
        sound('success');
        closeModal();
        if (st.home) { st.home.energy = num(r.energy); st.home.star = num(r.star); }
        if (st.catalog) st.catalog.energy = num(r.energy);
        var badge = $('petEnergyNum');
        if (badge) badge.textContent = num(r.energy);
        say('换到 ' + num(r.amount) + ' 星宠能量');
        if (st.tab === 'shop') render();
        return null;
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('兑换失败，请检查网络后重试');
      });
  }

  /* ---------- 图鉴 ---------- */
  var TIER_META = [
    { key: 'normal', label: '普通', cls: 'pet-codex-normal' },
    { key: 'mythic', label: '神话', cls: 'pet-codex-mythic' },
    { key: 'disaster', label: '天灾', cls: 'pet-codex-disaster' }
  ];

  function codexCount() {
    if (st.codex) return num(st.codex.owned) + '/' + num(st.codex.total);
    var h = st.home;
    if (!h) return '0/0';
    return (h.pets || []).length + '/' + (h.species || []).length;
  }

  function loadCodex(force) {
    if (st.codex && !force) return Promise.resolve(st.codex);
    if (!force && st.codexLoading && st.codexPromise) return st.codexPromise;
    var who = D.getWho();
    if (!who.cls || !who.name || !D.online()) {
      st.codex = null; st.codexErr = false; st.codexLoading = false; st.codexPromise = null;
      return Promise.resolve(null);
    }
    var seq = ++st.codexSeq;
    st.codexLoading = true;
    st.codexErr = false;
    st.codexPromise = D.rpc('pet_get_codex', { p_class: who.cls, p_student: who.name })
      .then(function (d) {
        if (seq !== st.codexSeq) return null;
        st.codexLoading = false;
        st.codexPromise = null;
        st.codex = d && d.ok !== false ? d : null;
        if (!st.codex) st.codexErr = true;
        return st.codex;
      })
      .catch(function () {
        if (seq !== st.codexSeq) return null;
        st.codexLoading = false;
        st.codexPromise = null;
        st.codex = null;
        st.codexErr = true;
        return null;
      });
    return st.codexPromise;
  }

  function codexHTML() {
    var cx = st.codex;
    if (!cx) {
      if (st.codexErr && !st.codexLoading) {
        return '<div class="pet-bag-empty">图鉴加载失败，请检查网络后重试 ' +
          '<button type="button" class="btn btn-ghost btn-sm" id="petCodexRetry">重新加载</button></div>';
      }
      if (!st.codexLoading) {
        loadCodex().then(function () { if (st.bagOpen && st.bagTab === 'codex') renderBagBody(); });
      }
      return '<div class="loading-row"><span class="spinner"></span>正在读图鉴…</div>';
    }
    var list = cx.species || [];
    var gene = num(cx.gene);
    var energy = num(cx.energy);
    var gc = genePrice();
    var html = '';

    html += '<div class="pet-codex-top">' +
      '<span class="pet-codex-count">已激活 <b>' + num(cx.owned) + '</b><i>/' + num(cx.total) + '</i></span>' +
      '<span class="pet-codex-gene">星宠基因码 <b>' + gene + '</b> 枚</span>' +
      '<button type="button" class="pet-codex-genebtn" id="petCodexGene"' +
        (energy < gc ? ' disabled title="还差 ' + (gc - energy) + ' 星宠能量"' : '') +
        '>兑 1 枚 · ' + gc + '</button>' +
    '</div>';

    html += '<div class="pet-codex-miles"><span class="pet-codex-miles-cap">收集奖励</span>' + (cx.claims || []).map(function (m) {
      var cls = m.claimed ? ' done' : (m.can_claim ? ' can' : '');
      return '<button type="button" class="pet-mile' + cls + '"' +
        (m.can_claim ? ' data-claim="' + num(m.milestone) + '"' : ' disabled') + '>' +
        '<b>' + num(m.milestone) + '</b><i>+' + num(m.reward) + '</i>' +
        (m.claimed ? '<u>已领</u>' : '') +
      '</button>';
    }).join('') + '</div>';

    TIER_META.forEach(function (t) {
      var arr = list.filter(function (sp) { return String(sp.tier) === t.key; });
      if (!arr.length) return;
      var got = arr.filter(function (sp) { return sp.owned; }).length;
      html += '<div class="pet-codex-group">' +
        '<div class="pet-codex-title"><span class="' + t.cls + '">' + t.label + '</span>' +
          '<i>' + got + '/' + arr.length + '</i></div>' +
        '<div class="pet-codex-grid">';
      arr.forEach(function (sp) {
        var owned = !!sp.owned;
        var hidden = !!sp.is_hidden && !owned;
        var name = hidden ? '？？？' : esc(sp.name);
        var img = hidden ? '' : esc(sp.baby_img ? smallSrc(sp.baby_img) : '');
        var cplate = plateKindOf(sp);
        var btn;
        if (owned) {
          btn = '<span class="pet-codex-btn on">已激活</span>';
        } else if (sp.is_hidden) {
          btn = '<span class="pet-codex-btn lock">盲盒里见</span>';
        } else if (isExclusive(sp)) {
          /* 限时限定宠不走克隆：只在限时商店按人限量出售 */
          btn = '<span class="pet-codex-btn lock" title="2027 元旦限定 · 限时商店有售，每人限 1 只">限时商店</span>';
        } else {
          var can = gene > 0;
          btn = '<button type="button" class="pet-codex-btn' + (can ? '' : ' poor') + '" data-clone="' +
            esc(sp.pet_key) + '"' + (can ? '' : ' title="还没有星宠基因码"') + '>克隆</button>';
        }
        html += '<div class="pet-codex-card' + (owned ? ' is-owned' : ' is-grey') + '">' +
          '<span class="pet-codex-fig">' + (img ? '<img src="' + img + '" alt="" loading="lazy">' : '') + '</span>' +
          (cplate ? plateHTML(cplate, { small: true, cls: 'pet-plate-codex' }) : '') +
          '<span class="pet-codex-name">' + name + '</span>' +
          /* 图鉴永久解锁：卖掉后仍 owned=true，但没有当前等级（level=0）就不显示 Lv */
          (owned && num(sp.level) > 0 ? '<span class="pet-codex-lv">Lv.' + num(sp.level) + '</span>' : '') +
          btn +
        '</div>';
      });
      html += '</div></div>';
    });

    return html;
  }

  function openClone(key) {
    var sp = null;
    if (st.codex) {
      (st.codex.species || []).forEach(function (x) { if (x.pet_key === key) sp = x; });
    }
    if (!sp) sp = speciesOf(key);
    if (!sp) return;
    var gene = num(st.codex ? st.codex.gene : (st.home && st.home.gene));
    if (gene < 1) {
      say('还没有星宠基因码，先用 ' + genePrice() + ' 星宠能量兑一枚');
      return;
    }
    var img = sp.baby_img ? smallSrc(sp.baby_img) : (sp.adult_img || '');
    openModal({
      kind: 'clone',
      tag: '基因解码克隆器',
      title: '克隆「' + esc(sp.name || key) + '」',
      sub: '消耗 1 枚星宠基因码，解出一颗它的星宠蛋；<br>蛋放进星宠孵化器才会孵出来。',
      img: img,
      actions: [
        { label: '开始克隆', fn: function () { closeModal(); doClone(key); } },
        { label: '再想想', cls: 'btn-ghost', fn: closeModal }
      ]
    });
  }

  function doClone(key) {
    if (st.busy) return;
    var who = D.getWho();
    if (!who.cls || !who.name) return;
    st.busy = true;
    D.rpc('pet_gene_clone', { p_class: who.cls, p_student: who.name, p_pet_key: key })
      .then(function (r) {
        st.busy = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'no_gene') say('还没有星宠基因码，先兑一枚');
          else if (r && r.reason === 'owned') say('这只星宠已经在你身边啦');
          else if (r && r.reason === 'in_bag') say('背包里已经有这颗星宠蛋了');
          else if (r && r.reason === 'hidden') say('它只会在盲盒里出现');
          else say('克隆失败，请稍后再试');
          return null;
        }
        sound('success');
        st.codex = null;
        if (st.home) st.home.gene = num(r.gene);
        return loadBag().then(function () {
          if (st.bagOpen) {
            st.bagTab = 'eggs';
            renderBag();
          }
          say('克隆成功，「' + (r.name || '星宠') + '」的星宠蛋已放进背包');
        });
      })
      .catch(function () {
        st.busy = false;
        sound('oops');
        say('克隆失败，请检查网络后重试');
      });
  }

  function claimMilestone(m, btn) {
    if (st.busy) return;
    var who = D.getWho();
    if (!who.cls || !who.name) return;
    st.busy = true;
    if (btn) btn.disabled = true;
    D.rpc('pet_codex_claim', { p_class: who.cls, p_student: who.name, p_milestone: m })
      .then(function (r) {
        st.busy = false;
        if (btn) btn.disabled = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'claimed') say('这一档已经领过了');
          else if (r && r.reason === 'not_reached') say('还差 ' + (num(r.need) - num(r.owned)) + ' 只才到这一档');
          else say('领取失败，请稍后再试');
          return null;
        }
        sound('success');
        st.codex = null;
        if (st.home) st.home.energy = num(r.energy);
        if (st.catalog) st.catalog.energy = num(r.energy);
        var badge = $('petEnergyNum');
        if (badge) badge.textContent = num(r.energy);
        say('图鉴奖励 +' + num(r.reward) + ' 星宠能量');
        return loadCodex(true).then(function () {
          if (st.bagOpen && st.bagTab === 'codex') renderBagBody();
        });
      })
      .catch(function () {
        st.busy = false;
        if (btn) btn.disabled = false;
        sound('oops');
        say('领取失败，请检查网络后重试');
      });
  }

  /* ---------- 流程：买蛋 → 解析 → 孵化 → 回收 ---------- */
  var FLOW_STEPS = [
    ['买蛋', '星宠商店'],
    ['解析', '解码仪'],
    ['孵化', '孵化器'],
    ['回收', '重置编码器']
  ];
  /* active：当前所在环节（0 起）。节点按 --i 依次亮起，一轮 2.6 秒后停住 */
  function flowHTML(active) {
    var on = typeof active === 'number' ? active : -1;
    return '<div class="pet-flow">' +
      FLOW_STEPS.map(function (it, i) {
        return (i > 0 ? '<i class="pet-flow-line" style="--i:' + i + '"></i>' : '') +
          '<div class="pet-flow-node' + (i === on ? ' on' : '') + '" style="--i:' + i + '">' +
            '<b>' + it[0] + '</b><span>' + it[1] + '</span>' +
          '</div>';
      }).join('') +
    '</div>';
  }

  /* ---------- 基因解码仪：解析一颗盲盒蛋 ---------- */
  function decodeEgg(id, btn) {
    if (st.busy) return;
    var who = D.getWho();
    st.busy = true;
    if (btn) btn.disabled = true;
    D.rpc('pet_egg_decode', { p_class: who.cls, p_student: who.name, p_egg_id: id })
      .then(function (r) {
        st.busy = false;
        if (btn) btn.disabled = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'no_decoder') say('背包里没有基因解码仪');
          else if (r && r.reason === 'not_blind') say('指定蛋本来就知道是什么');
          else if (r && r.reason === 'already_used') say('这颗蛋已经开过了');
          else say('解析失败，请稍后再试');
          return null;
        }
        sound('tap');
        openDecodeResult(r);
        return loadBag().then(function () { if (st.bagOpen) renderBag(); });
      })
      .catch(function () {
        st.busy = false;
        if (btn) btn.disabled = false;
        sound('oops');
        say('解析失败，请检查网络后重试');
      });
  }

  function openDecodeResult(r) {
    var rare = !!r.rare;
    openModal({
      kind: 'decode',
      shiny: rare,
      eggFirst: true,
      title: rare ? '？？？' : '解出来了：' + esc(r.name || ''),
      sub: rare
        ? '基因序列被一层星雾包着，只看得出它不属于普通星宠。'
        : '这颗蛋孵出来就是它，孵化进度不受影响。',
      img: rare ? EGG_SRC : (r.img || EGG_SRC),
      tag: '基因解码仪',
      tagCls: rare ? ' hidden-tag' : '',
      actions: [{ label: '知道了', fn: closeModal }]
    });
  }

  /* ---------- 基因重置编码器：席位 / 选择 / 回收 ---------- */
  /* 归一化读取两个席位；后端没返回 reset_slots 时返回 null，避免把「读不到」当成「可用」 */
  function seatSlots() {
    var raw = st.bag && st.bag.reset_slots;
    if (!raw || !raw.length) return null;
    var list = [];
    [1, 2].forEach(function (n) {
      var hit = null;
      raw.forEach(function (x) {
        if (x && num(x.slot) === n) hit = x;
      });
      list.push({
        slot: n,
        busy: !!(hit && hit.busy),
        remain_sec: (hit && hit.busy) ? Math.max(0, num(hit.remain_sec)) : 0
      });
    });
    return list;
  }

  function seatRowHTML(slots) {
    var list = slots || seatSlots();
    if (!list) {
      return '<div class="pet-seats">' +
        '<span class="pet-seat"><i>席位 1</i><b>读取中</b></span>' +
        '<span class="pet-seat"><i>席位 2</i><b>读取中</b></span>' +
      '</div>';
    }
    return '<div class="pet-seats">' + list.map(function (se) {
      return '<span class="pet-seat' + (se.busy ? ' busy' : '') + '">' +
        '<i>席位 ' + num(se.slot) + '</i>' +
        (se.busy
          ? '<b data-seat-left="' + num(se.remain_sec) + '" data-seat-slot="' + num(se.slot) + '">' + fmtLeft(se.remain_sec) + '</b>'
          : '<b>可用</b>') +
      '</span>';
    }).join('') + '</div>';
  }

  function freeSeats() {
    var slots = seatSlots();
    if (!slots) return 0;
    return slots.filter(function (x) { return !x.busy; }).length;
  }

  function resetSum() {
    var pets = (st.bag && st.bag.pets) || [];
    var sum = 0;
    (st.resetSel || []).forEach(function (k2) {
      var p = pets.filter(function (x) { return x.pet_key === k2; })[0];
      if (p) sum += resetEnergyOf(p);
    });
    return sum;
  }

  function resetFoodSum() {
    var pets = (st.bag && st.bag.pets) || [];
    var sum = 0;
    (st.resetSel || []).forEach(function (k2) {
      var p = pets.filter(function (x) { return x.pet_key === k2; })[0];
      if (p) sum += resetFoodOf(p);
    });
    return sum;
  }

  function updateResetSum() {
    var box = $('petRstSum');
    if (box) {
      box.innerHTML = (st.resetSel && st.resetSel.length)
        ? '已选 <b>' + st.resetSel.length + '</b> 只 · 可得 <b>' + resetSum() + '</b> 星宠能量 + <b>' + resetFoodSum() + '</b> 粮食'
        : '还没选';
    }
    var go = $('petModalActions') && $('petModalActions').querySelector('.pet-btn-danger');
    if (go) go.disabled = !(st.resetSel && st.resetSel.length) || st.resetSel.length > freeSeats();
  }

  /* 后端返回最新席位（如 cooling 失败）时，同步本地状态并就地重画席位与警告 */
  function refreshResetSeats(slots) {
    if (!slots || !slots.length) return;
    if (st.bag) st.bag.reset_slots = slots;
    var box = el.card && el.card.querySelector('.pet-seats');
    if (box && box.parentNode) {
      var tmp = document.createElement('div');
      tmp.innerHTML = seatRowHTML(seatSlots());
      if (tmp.firstChild) box.parentNode.replaceChild(tmp.firstChild, box);
    }
    var free = freeSeats();
    var wrn = el.card && el.card.querySelector('.pet-rst-warn');
    if (free === 0) {
      if (!wrn) {
        var hint = el.card && el.card.querySelector('.pet-rst-hint');
        if (hint && hint.parentNode) {
          var d = document.createElement('div');
          d.className = 'pet-rst-warn';
          d.textContent = '两个席位都在冷却，等一会儿再来。';
          hint.parentNode.insertBefore(d, hint.nextSibling);
        }
      }
    } else if (wrn && wrn.parentNode) {
      wrn.parentNode.removeChild(wrn);
    }
    updateResetSum();
    startTick();
  }

  function openReset() {
    var b = st.bag;
    var pets = (b && b.pets) || [];
    if (!pets.length) { say('还没有可以回收的星宠'); return; }
    var slots = seatSlots();
    var free = slots ? slots.filter(function (x) { return !x.busy; }).length : 0;
    st.resetSel = [];
    sound('tap');
    openModal({
      kind: 'reset',
      noImg: true,
      tag: '基因重置编码器',
      title: '基因重置',
      sub: '<div class="pet-rst">' +
        seatRowHTML(slots) +
        '<div class="pet-rst-hint">两个席位各自计时：一次最多 2 个，每用 1 个占 1 个席位，该席位 8 小时后自动解锁。盲盒孵出的普通每只 10 能量 + 10 粮食，神话与天灾每只 20 能量 + 20 粮食；其他普通每只 15 能量 + 15 粮食，神话与天灾每只 25 能量 + 25 粮食。</div>' +
        (!slots
          ? '<div class="pet-rst-warn">席位状态没读到，请刷新或稍后再试。</div>'
          : (free === 0 ? '<div class="pet-rst-warn">两个席位都在冷却，等一会儿再来。</div>' : '')) +
        '<div class="pet-rst-list">' + pets.map(function (p) {
          var sp = { pet_key: p.pet_key, baby_img: p.baby_img, adult_img: p.adult_img, skin_img: p.skin_img,
                     skin2_img: p.skin2_img, stages: p.stages, tier: p.tier };
          var tier = String(p.tier || 'normal');
          var tierCn = tier === 'disaster' ? '天灾' : (tier === 'mythic' ? '神话' : '普通');
          var ex = isExclusive(p);
          if (ex) {
            /* 限时限定宠（金桂年糕）：不可用基因重置回收，避免误点后永久失去，也避免回收套利 */
            return '<button type="button" class="pet-rst-item is-locked" disabled>' +
              '<span class="pet-rst-fig"><img src="' + esc(imgOf(sp, p.form, false, p.outfit)) + '" alt="" loading="lazy"></span>' +
              '<span class="pet-rst-txt"><b>' + esc(p.name || p.pet_key) + '</b>' +
                '<em class="t-' + tier + '">2027 元旦限定 · 不可回收</em></span>' +
              '<span class="pet-rst-gain pet-rst-lock"><em>限定伙伴</em></span>' +
            '</button>';
          }
          return '<button type="button" class="pet-rst-item" data-rst="' + esc(p.pet_key) + '">' +
            '<span class="pet-rst-fig"><img src="' + esc(imgOf(sp, p.form, false, p.outfit)) + '" alt="" loading="lazy"></span>' +
            '<span class="pet-rst-txt"><b>' + esc(p.name || p.pet_key) + '</b>' +
              '<em class="t-' + tier + '">' + tierCn + ' · Lv.' + num(p.level) + '</em></span>' +
            '<span class="pet-rst-gain"><b>+' + resetEnergyOf(p) + '</b> 能量<em>+' + resetFoodOf(p) + ' 粮食</em></span>' +
          '</button>';
        }).join('') + '</div>' +
        '<div class="pet-rst-sum" id="petRstSum">还没选</div>' +
      '</div>',
      actions: [
        { label: '确认重置', cls: 'btn-primary pet-btn-danger', fn: doReset },
        { label: '再想想', cls: 'btn-ghost', fn: closeModal }
      ]
    });

    Array.prototype.forEach.call(el.card.querySelectorAll('[data-rst]'), function (nd) {
      nd.addEventListener('click', function () {
        var k2 = nd.getAttribute('data-rst');
        var i = st.resetSel.indexOf(k2);
        if (i >= 0) st.resetSel.splice(i, 1);
        else if (st.resetSel.length >= 2) { say('一次最多 2 只'); return; }
        else st.resetSel.push(k2);
        nd.classList.toggle('on');
        updateResetSum();
      });
    });
    updateResetSum();
    startTick();
  }

  function doReset() {
    if (!st.resetSel || !st.resetSel.length) { say('先选一只'); return; }
    runRecycle(st.resetSel.slice(), []);
  }

  function askRecycleEgg(id, gain) {
    var slots = seatSlots();
    if (!slots) { say('席位状态没读到，请稍后再试'); return; }
    if (freeSeats() === 0) { say('两个席位都在冷却'); return; }
    st.pendingEgg = id;
    sound('tap');
    openModal({
      kind: 'recycleEgg',
      noImg: true,
      tag: '基因重置编码器',
      title: '回收这颗蛋？',
      sub: '<div class="pet-rst">' + seatRowHTML(slots) +
        '<div class="pet-rst-hint">蛋会消失，换回 <b>+' + num(gain) + '</b> 星宠能量；占一个席位，8 小时后该席位自动解锁。</div></div>',
      actions: [
        { label: '回收', cls: 'btn-primary pet-btn-danger', fn: function () { runRecycle([], [st.pendingEgg]); } },
        { label: '再想想', cls: 'btn-ghost', fn: closeModal }
      ]
    });
    startTick();
  }

  function runRecycle(pets, eggs) {
    if (st.busy) return;
    var who = D.getWho();
    st.busy = true;
    var go = $('petModalActions') && $('petModalActions').querySelector('.pet-btn-danger');
    if (go) go.disabled = true;
    D.rpc('pet_recycle', {
      p_class: who.cls, p_student: who.name,
      p_pets: pets || [], p_eggs: eggs || []
    })
      .then(function (r) {
        st.busy = false;
        if (go) go.disabled = false;
        if (!r || r.ok === false) {
          sound('oops');
          if (r && r.reason === 'cooling') {
            if (r.slots && r.slots.length) refreshResetSeats(r.slots);
            say(r.free > 0 ? '只剩 ' + r.free + ' 个席位' : '两个席位都在冷却');
          }
          else if (r && r.reason === 'too_many') say('一次最多 2 个');
          else if (r && r.reason === 'no_reset') say('背包里没有基因重置编码器');
          else if (r && r.reason === 'nothing') say('先选一样东西');
          else if (r && r.reason === 'bad_egg') say('这颗蛋不能回收（克隆蛋不退能量）');
          else if (r && r.reason === 'bad_pet') say('这只伙伴不在乐园里，刷新后再试');
          else if (r && r.reason === 'exclusive') say('2027 元旦限定的伙伴和蛋不能回收哦');
          else say('回收失败，请稍后再试');
          return null;
        }
        sound('success');
        closeModal();
        /* 图鉴永久解锁：回收不再让图鉴退回未激活，只刷新这只的当前等级（卖掉后 Lv 隐藏） */
        st.codex = null;
        if (st.bag) st.bag.reset_slots = r.slots || st.bag.reset_slots;
        if (st.home) {
          st.home.energy = num(r.energy);
          /* 回收掉的伙伴先从本地名单拿掉：连最后一只也回收时，乐园立刻切到空态 */
          if (pets && pets.length) {
            st.home.pets = (st.home.pets || []).filter(function (o) { return pets.indexOf(o.pet_key) < 0; });
          }
        }
        if (st.catalog) st.catalog.energy = num(r.energy);
        /* 回收伙伴同时到账粮食：同步顶栏粮食余额 */
        if (r.food_balance != null && st.home && st.home.food) st.home.food.balance = num(r.food_balance);
        var chip = $('petEnergyNum');
        if (chip) chip.textContent = num(r.energy);
        var gotE = num(r.gained), gotF = (r.food_gained != null) ? num(r.food_gained) : 0;
        say(gotF > 0
          ? '换回 ' + gotE + ' 星宠能量 + ' + gotF + ' 粮食'
          : '换回 ' + gotE + ' 星宠能量');
        return loadBag().then(function () {
          if (st.home) render();                 /* 底下乐园一起刷新：伙伴全回收后转空乐园 */
          if (st.bagOpen) renderBag();
        });
      })
      .catch(function () {
        st.busy = false;
        if (go) go.disabled = false;
        sound('oops');
        say('回收失败，请检查网络后重试');
      });
  }

  /* 伙伴页顶部的重置入口 */
  function resetBarHTML() {
    var have = bagItem('reset');
    var free = freeSeats();
    return '<div class="pet-rst-bar" data-open-reset="1" title="打开基因重置编码器">' +
      '<span class="pet-rst-barico">' + itemIcon('reset') + '</span>' +
      '<div class="pet-rst-barmain">' +
        '<b>基因重置编码器</b>' +
        '<em>' + (have > 0
          ? '可用席位 ' + free + ' / 2 · 普通 15 能量 + 15 粮食，神话与天灾 25 能量 + 25 粮食'
          : '背包里没有重置编码器') + '</em>' +
      '</div>' +
      '<span class="pet-rst-arrow">›</span>' +
    '</div>';
  }

  /* ==========================================================================
   * v296：星宠元旦词会（2026-12-31 限时一天）
   *   · 入口：顶栏「公告」右侧的 #petNewYearBtn；状态来自 newyear_event_status（216 SQL）
   *   · 显示规则：未开始时（36 小时内）显示「明天开始 / 即将开始」；开放时显示「元旦词会」；
   *     冷却中显示「休息中 mm:ss」；活动结束后隐藏
   *   · 出题宠物：优先乐园里已摆放的（随机 2 只）；不足从背包（未摆放）随机补；
   *     一只都没有就用元旦嘉宾「金桂年糕 + 月华白泽」补位
   *   · 界面与答题全部在 js/newyear.js（window.NewYearParty）；本文件只负责入口与上下文
   * ========================================================================== */
  function nyWhoKey() { var w = D.getWho() || {}; return (w.cls || '') + '\u0001' + (w.name || ''); }
  function nyFmtCd(sec) {
    var s = Math.max(0, Math.ceil(Number(sec) || 0));
    var mm = Math.floor(s / 60), ss = s % 60;
    return (mm < 10 ? '0' : '') + mm + ':' + (ss < 10 ? '0' : '') + ss;
  }
  function nyCdLeft() {
    if (!st.nyCdUntil) return 0;
    var ms = st.nyCdUntil - Date.now();
    return ms > 0 ? Math.ceil(ms / 1000) : 0;
  }
  function nyStopTick() { if (st.nyTick) { clearInterval(st.nyTick); st.nyTick = 0; } }
  function nyStartTick() {
    if (st.nyTick) return;
    st.nyTick = setInterval(function () {
      if (!st.open || !st.nyStatus) { nyStopTick(); return; }
      if (nyCdLeft() <= 0) {
        st.nyCdUntil = 0;
        st.nyStatus.cooldown_left = 0;
        nyStopTick();
        nyPaintBtn();
        return;
      }
      nyPaintBtn();
    }, 1000);
  }
  function nyAfterRender() {
    nyPaintBtn();
    if (!st.home) return;
    if (st.nyStatus && st.nyFor === nyWhoKey()) return;
    loadNyStatus();
  }
  function nyPaintBtn() {
    var btn = $('petNewYearBtn');
    if (!btn) return;
    var tx = $('petNewYearTxt');
    var s = st.nyStatus;
    if (!s || s.ok === false || s.ended) { btn.hidden = true; nyStopTick(); return; }
    var now = nyNow();
    if (s.before) {
      var startMs = Date.parse(s.start_at) || 0;
      if (startMs - now > 36 * 3600 * 1000) { btn.hidden = true; nyStopTick(); return; }
      btn.hidden = false;
      btn.disabled = false;
      btn.classList.add('is-soon'); btn.classList.remove('is-live', 'is-cool');
      if (tx) tx.textContent = (startMs - now <= 24 * 3600 * 1000) ? '元旦词会 · 明天开始' : '元旦词会 · 即将开始';
      btn.title = '星宠元旦词会 12 月 31 日开放';
      nyStopTick();
      return;
    }
    btn.hidden = false;
    btn.classList.remove('is-soon');
    var left = nyCdLeft();
    if (left > 0) {
      btn.classList.add('is-cool'); btn.classList.remove('is-live');
      if (tx) tx.textContent = '休息中 ' + nyFmtCd(left);
      btn.title = '每局结束休息 3 分钟，之后还能再挑战';
      nyStartTick();
    } else {
      btn.classList.remove('is-cool'); btn.classList.add('is-live');
      if (tx) tx.textContent = '元旦词会';
      btn.title = '星宠元旦词会：答对越多奖励越多';
      nyStopTick();
    }
  }
  function loadNyStatus() {
    var who = D.getWho() || {};
    var k = nyWhoKey();
    var seq = ++st.nySeq;
    if (!who.cls || !who.name || !D.online()) {
      st.nyStatus = null; st.nyFor = ''; st.nyCdUntil = 0;
      nyPaintBtn();
      return Promise.resolve(null);
    }
    return D.rpc('newyear_event_status', { p_class: who.cls, p_student: who.name })
      .then(function (d) {
        if (seq !== st.nySeq) return null;
        if (d && d.ok !== false) {
          st.nyStatus = d;
          st.nyFor = k;
          var lf = Number(d.cooldown_left) || 0;
          st.nyCdUntil = lf > 0 ? Date.now() + lf * 1000 : 0;
        } else {
          st.nyStatus = null; st.nyFor = ''; st.nyCdUntil = 0;
        }
        nyPaintBtn();
        return st.nyStatus;
      })
      .catch(function () {
        if (seq === st.nySeq) nyPaintBtn();
        return null;
      });
  }
  /* 元旦嘉宾（没有宠物的学生兜底）与自家宠物的立绘信息 */
  function nyActOf(o) {
    var sp = speciesOf(o.pet_key) || {};
    return {
      key: o.pet_key,
      name: sp.name || o.name || o.pet_key,
      img: imgOf(sp, o.form || 1, false, o.outfit) || ''
    };
  }
  function nyGuestOf(key, name, fallbackImg) {
    var sp = speciesOf(key);
    var img = '';
    try { if (sp) img = imgOf(sp, 1, false); } catch (e) {}
    return { key: key, name: name, img: img || fallbackImg, guest: true };
  }
  function nyPickPets() {
    var h = st.home || {};
    var shuf = function (arr) {
      for (var i = arr.length - 1; i > 0; i--) {
        var j = Math.floor(Math.random() * (i + 1));
        var t = arr[i]; arr[i] = arr[j]; arr[j] = t;
      }
      return arr;
    };
    // 第一优先：乐园里已摆放的（随机取 2）；不足从背包（未摆放）随机补
    var park = shuf(placedPets(h).map(nyActOf));
    var bag = shuf((h.pets || []).filter(function (o) { return o.placed === false; }).map(nyActOf));
    var out = park.slice(0, 2);
    for (var i = 0; out.length < 2 && i < bag.length; i++) out.push(bag[i]);
    // 一只都没有（或不够）：元旦嘉宾补位
    var guests = shuf([
      nyGuestOf('niangao', '金桂年糕', 'assets/pets/niangao.webp'),
      nyGuestOf('baize', '月华白泽', 'assets/pets/baize-baby.webp')
    ]);
    for (var k = 0; out.length < 2 && k < guests.length; k++) out.push(guests[k]);
    return out.slice(0, 2);
  }
  function onNewYearClick() {
    if (!D.online()) { say('需要联网才能参加元旦词会哦'); return; }
    var s = st.nyStatus;
    if (!s) {
      loadNyStatus().then(function () { if (st.nyStatus) onNewYearClick(); });
      return;
    }
    if (s.ended) { say('元旦词会已经结束啦，明年再来玩哦～'); return; }
    if (s.before) {
      var hrs = ((Date.parse(s.start_at) || 0) - nyNow()) / 3600000;
      say(hrs <= 24 ? '元旦词会明天（12 月 31 日）才开始哦，明天再来吧～' : '元旦词会 12 月 31 日开放，敬请期待～');
      return;
    }
    var left = nyCdLeft();
    if (left > 0) { sound('oops'); say('先休息一下，' + nyFmtCd(left) + ' 后再来挑战吧～'); return; }
    if (!st.home || st.homeWho !== nyWhoKey()) { say('伙伴们还在赶来的路上，稍等一下再试～'); return; }
    if (!window.NewYearParty || typeof window.NewYearParty.open !== 'function') { say('元旦词会还没准备好，刷新页面再试试吧'); return; }
    sound('tap');
    var who = D.getWho() || {};
    window.NewYearParty.open({
      who: { cls: who.cls, name: who.name },
      status: s,
      pets: nyPickPets(),
      rpc: D.rpc,
      sfx: D.sfx,
      esc: esc,
      toast: D.toast,
      refresh: function () { if (st.open) load().then(afterHome); },
      onClosed: function (info) {
        if (!st.open) return;
        if (info && info.quit) {
          var lf = Number(info.cooldown_left) || 0;
          if (st.nyStatus) st.nyStatus.cooldown_left = lf;
          st.nyCdUntil = lf > 0 ? Date.now() + lf * 1000 : 0;
          if (lf > 0) say('已退出，本次成绩不保留，先休息 ' + nyFmtCd(lf) + ' 吧～');
          nyPaintBtn();
        }
        // 关闭后以服务端状态为准刷新（奖励到账、冷却剩余）
        loadNyStatus();
      }
    });
  }

  /* ---------- 公告：顶栏「公告」按钮 → 本期公告弹窗 ---------- */
  var NOTICE_BASE = {
    tag: '本期公告',
    title: '星宠乐园公告',
    body: '修改部分神话和天灾的各阶段图，优化视觉效果。'
  };
  /* v296：北京时间 12-30 00:00 ～ 1-1 00:00 期间，本期公告换成「星宠元旦词会」；活动结束后恢复原文 */
  function noticeNow() {
    var t = nyNow();
    var start = Date.parse('2026-12-30T00:00:00+08:00');
    var end = Date.parse('2027-01-01T00:00:00+08:00');
    if (!(t >= start && t < end)) return NOTICE_BASE;
    var when = t < Date.parse('2026-12-31T00:00:00+08:00') ? '明天（12 月 31 日）' : '今天（12 月 31 日）';
    return {
      tag: '元旦活动',
      title: '星宠元旦词会 · 12 月 31 日限时一天',
      body: when + '全天开放「星宠元旦词会」！\n' +
        '点乐园顶栏的「元旦词会」就能参加：10 道中英选择题，每题 15 秒，由你的两只宠物出题。\n' +
        '答对 3 题得 9 星光，答对 6 题得 18 星光，全部答对可从 30 星光、66 粮食、金桂年糕里任选两样！\n' +
        '每档奖励只发一次；每局结束要休息 3 分钟，可以反复挑战哦～'
    };
  }
  function openNotice() {
    sound('tap');
    var NOTICE = noticeNow();
    openModal({
      kind: 'notice',
      noImg: true,
      tag: NOTICE.tag,
      tagCls: ' notice-tag',
      title: NOTICE.title,
      sub: '<div class="pet-notice">' + esc(NOTICE.body) + '</div>',
      actions: [
        { label: '知道啦', cls: 'btn-primary', fn: closeModal }
      ]
    });
  }

  /* ---------- v186：场景选择面板 ---------- */
  function openScenePicker() {
    sound('tap');
    var pref = scenePref();
    /* v296：高亮按「实际正在显示的场景」走——12-31 未手动选择时高亮元旦灯会而不是「每天换一个」 */
    var curScene = currentScene();
    var curKey = curScene ? curScene.key : '';
    var html = '<div class="pet-scene-grid" id="petSceneGrid">';
    html += '<button type="button" class="pet-scene-opt is-auto' + (pref === SCENE_AUTO && curKey !== SCENE_FESTIVAL && curKey !== '' ? ' on' : '') + '" data-scene="' + SCENE_AUTO + '">' +
      '<span class="pet-scene-auto">' + ico('refresh') + '</span><b>每天换一个</b></button>';
    SCENES.forEach(function (s) {
      html += '<button type="button" class="pet-scene-opt' + (curKey === s.key ? ' on' : '') + (s.festival ? ' is-festival' : '') + '" data-scene="' + s.key + '">' +
        '<img src="' + s.thumb + '" alt="" loading="lazy"><b>' + esc(s.name) + '</b></button>';
    });
    html += '</div>';
    openModal({
      kind: 'scene',
      noImg: true,
      wide: true,
      tag: '乐园场景',
      tagCls: ' notice-tag',
      title: '给乐园换个场景',
      sub: html,
      actions: [{ label: '关闭', cls: 'btn-primary', fn: closeModal }]
    });
    var grid = $('petSceneGrid');
    if (!grid) return;
    grid.addEventListener('click', function (e) {
      var b = e.target.closest ? e.target.closest('[data-scene]') : null;
      if (!b) return;
      var key = b.getAttribute('data-scene');
      sceneSave(key);
      sound('tap');
      closeModal();
      render();
      var s = sceneByKey(key);
      say(s ? '场景已换成「' + s.name + '」' : '场景每天自动换一个');
    });
  }

  /* ---------- 弹窗 ---------- */
  function openModal(o) {
    if (!el.modal || !el.card) return;
    /* 任何弹窗都必须压在已打开的背包之上：先挪到 body 末尾，再按栈序抬 z-index */
    if (el.modal.parentNode && el.modal.parentNode !== document.body) document.body.appendChild(el.modal);
    raiseLayer(el.modal, 400);
    st.modalKind = o.kind || '';
    var html = '';
    if (o.plate && PLATES[o.plate]) html += plateHTML(o.plate, { cls: 'pet-plate-modal', lazy: false });
    if (o.tag) html += '<span class="pet-modal-tag' + (o.tagCls || '') + '">' + o.tag + '</span>';
    html += '<h3>' + o.title + '</h3>';
    if (o.sub) html += '<div class="pet-modal-sub">' + o.sub + '</div>';
    if (!o.noImg) {
      html += '<img id="petModalImg" class="' + (o.eggFirst ? 'pet-modal-egg' : '') + '" src="' +
        (o.eggFirst ? EGG_SRC : esc(o.img || '')) + '" alt="">';
    }
    html += '<div class="pet-modal-actions" id="petModalActions"></div>';
    el.card.className = 'modal pet-modal' + (o.shiny ? ' shiny' : '') + (o.wide ? ' wide' : '');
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
    bindImgFallback();
    if (el.modal) {
      el.modal.addEventListener('click', function (e) { if (e.target === el.modal) closeModal(); });
      /* Esc 也能收起宠物弹窗（公告 / 兑换 / 升级 / 开蛋） */
      document.addEventListener('keydown', function (e) {
        if ((e.key === 'Escape' || e.key === 'Esc') && el.modal.classList.contains('show')) closeModal();
      });
    }
    if (el.bagModal) {
      el.bagModal.addEventListener('click', function (e) { if (e.target === el.bagModal) closeBag(); });
    }
    /* 窗口尺寸变了，宠物格子大小跟着变：三只并排的档位依赖屏宽，要整块重画一次 */
    var timer = 0;
    window.addEventListener('resize', function () {
      if (!st.open) return;
      clearTimeout(timer);
      timer = setTimeout(function () {
        layoutAllSmiles();
        if (st.home && st.home.adopted) render();
      }, 140);
    });
  }

  function open() {
    st.open = true;
    resetFastTap();
    nyStopTick();
    st.nyStatus = null;
    st.nyFor = '';
    st.nyCdUntil = 0;
    st.nySeq++;
    st.pick = '';
    st.busy = false;
    st.tab = 'grow';
    st.whoOpen = false;
    st.smileKey = '';
    st.bag = null;
    st.catalog = null;
    st.catalogErr = false;
    st.catalogLoading = false;
    st.catalogPromise = null;
    st.codex = null;
    st.codexErr = false;
    st.codexLoading = false;
    st.codexPromise = null;
    st.staleHome = false;
    clearTimeout(st.smileTimer);
    if (el.banner) el.banner.hidden = !!D.online();
    if (el.body) el.body.innerHTML = shellHTML() +
      '<div class="loading-row"><span class="spinner"></span>正在找你的伙伴…</div>';
    bindShell();
    return load().then(afterHome);
  }

  /* 领养过就顺带读背包（蛋数角标）；空乐园的提示按钮看背包里有没有蛋，读回来要重画一次 */
  function afterHome(h) {
    if (!h || !h.adopted) return null;
    /* 服务端 pet_get_home 暂未下发 energy 时，用商店目录的余额补显示（不阻塞主流程） */
    if (h.energy == null) {
      loadCatalog(true).then(function (c) {
        if (!c || !st.open || !st.home) return;
        if (st.home.energy == null) st.home.energy = num(c.energy);
        var badge = $('petEnergyNum');
        if (badge) badge.textContent = num(c.energy);
      });
    }
    return loadBag().then(function () {
      if (st.open && st.home && !(st.home.pets || []).length) render();
      return null;
    });
  }

  function close() {
    resetFastTap();
    st.open = false;
    try { if (window.NewYearParty && window.NewYearParty.isOpen && window.NewYearParty.isOpen()) window.NewYearParty.close(); } catch (e) {}
    nyStopTick();
    st.nyStatus = null;
    st.nyFor = '';
    st.nyCdUntil = 0;
    st.nySeq++;
    st.busy = false;
    st.whoOpen = false;
    st.smileKey = '';
    st.bag = null;
    st.catalog = null;
    st.catalogErr = false;
    st.catalogLoading = false;
    st.catalogPromise = null;
    st.codex = null;
    st.codexErr = false;
    st.codexLoading = false;
    st.codexPromise = null;
    clearTimeout(st.bubbleTimer);
    clearTimeout(st.smileTimer);
    stopTick();
    closeModal();
    closeBag();
  }

  /* 浏览器返回键：先收弹窗 / 背包 / 下拉 / 商店页。返回 true 表示已处理 */
  function handleBack() {
    /* v296：元旦词会全屏层优先（答题中会弹退出确认；三选二未选完不可离开；结果页直接关闭） */
    if (window.NewYearParty && window.NewYearParty.isOpen && window.NewYearParty.isOpen()) {
      window.NewYearParty.handleBack();
      return true;
    }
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
      return load().then(afterHome);
    },
    renderShop: renderShop,
    showEgg: showEgg,
    openBag: openBag
  };
})();
