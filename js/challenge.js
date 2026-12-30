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

  /* 英语单元词库（前端渲染副本，与 database/149 的 english_unit_word 同源）。
     结构：{ u1: [["English","中文"], ...], ... } —— 由构建脚本自动注入 */
  var EN_WORDS = {"u1":[["then","（指过去）当时，那时"],["learned","（learn 的过去式）学；学习"],["learn from","向（某人）学习"],["were","（be 的复数和第二人称单数的过去式）是"],["did","（do 的过去式）做，办（某事）；（用于实义动词前构成否定句和疑问句）"],["listened","（listen 的过去式）（注意地）听；倾听"],["watched","（watch 的过去式）看；观看"],["helped","（help 的过去式）有帮助；有用"],["easy","容易的；轻易的；不费力的"],["talked","（talk 的过去式）（用某种语言）讲，说"],["play","戏剧；剧本"],["riddle","谜；谜语"],["took","（take 的过去式）携带；拿走"],["take part in","参与某事"],["contest","比赛；竞赛"],["dub","配音"],["follow","跟着"],["video","视频"],["practised","（practise 的过去式）练习；实践"],["again and again","再三；反复"],["best","最好的；最出色的；最优秀的"],["quite","颇；相当；某种程度上"],["experience","经验；经历"],["English corner","英语角"],["improve","改进；改善"],["hard","艰难的；努力地"]],"u2":[["kid","小孩；年轻人"],["study","学习；研究"],["habit","习惯"],["really","事实上，真正地，真实地"],["start","开始，着手，动手（做或使用）"],["asked","（ask 的过去式）问；询问"],["answered","（answer 的过去式）回答"],["actively","认真地；积极地"],["later","后来；以后"],["read","（read 的过去式）读；阅读"],["wrote","（write 的过去式）书写；写字"],["studied","（study 的过去式）学习；攻读"],["study in groups","分组学习"],["keep it up","不松劲；继续下去"],["looked","（look 的过去式）寻找；寻求"],["look up","（在词典、参考书中或通过电脑）查阅，查检"],["carefully","仔细地；小心地；谨慎地"],["made","（make 的过去式）制造；做；制订；使发生"],["make plans","制订计划"],["take notes","记笔记"],["reviewed","（review 的过去式）复习"],["taught","（teach 的过去式）教"],["thought","（think 的过去式）认为；以为"],["key","要诀；关键"],["make use of","使用；利用"],["during","在……期间"],["find out","查明，弄清（情况）"],["answer","答案"],["anything","任何事物；任何事情"],["saw","（see 的过去式）看见；看到"],["insect","昆虫"],["scientist","科学家"],["example","典型；例子"],["problem","问题；困难"],["solved","（solve 的过去式）解开，解决"],["number","数字"],["puzzle","谜；智力游戏"],["yesterday","昨天"],["the day before yesterday","前天"],["worked","（work 的过去式）工作"],["had","（have 的过去式）有；进行"]],"u3":[["competition","比赛；竞赛"],["won","（win 的过去式）赢得；获得"],["win a prize","获奖"],["Congratulations!","祝贺你！"],["felt","（feel 的过去式）觉得；感到"],["ask for","寻求"],["gave","（give 的过去式）（为某人）提供"],["relaxed","放松的；轻松的"],["told","（tell 的过去式）讲述；说；表达"],["Never give up!","永不言弃！"],["kept","（keep 的过去式）保持；继续，重复（做某事）"],["violin","小提琴"],["performance","演出"],["MVP","（=most valuable player）最优秀选手；最有价值球员"],["ago","（与动词的一般过去时连用）以前"],["him","（he 的宾格形式）他"],["catch","接（球等）；抓，捉"],["pass","传（球等）"],["day and night","日日夜夜；夜以继日"],["against","对抗"],["shark","鲨鱼"],["fell","（fall 的过去式）跌倒；落下；进入（某状态）"],["fall onto the ground","摔倒在地上"],["hurt","（hurt 的过去式）感到疼痛"],["teammate","同队队员；队友"],["shouted","（shout 的过去式）喊叫"],["cheer up","（使）变得更高兴，振奋起来"],["stood","（stand 的过去式）站"],["stand up","站起来"],["in the end","最终；最后"],["showed","（show 的过去式）证明；表明；表现；体现"],["lead to","通向；引起"],["dish","菜肴"],["cooking show","烹饪节目"],["practice","练习"],["musical notes","音符"],["at first","最初"],["lots of","许多的"],["started","（start 的过去式）开始，着手，动手（做某事）"],["start with","从……开始"],["solution","解决办法"],["soccer","（英式）足球"]],"u4":[["writer","作家；作者"],["American","美国的"],["be born","出生"],["young","年轻的；岁数不大的"],["age","年龄"],["fall ill","生病，患病"],["hear","听见；听到"],["become","成为"],["as brave as","像（同）……一样勇敢"],["can't wait","迫不及待"],["adventure","冒险；冒险经历；奇遇"],["by","（图书、音乐、绘画等）由……创作"],["title","（书、诗歌、图画、乐曲等的）名称，标题，题目"],["author","著者；作者；作家"],["character","（书籍、戏剧或电影中的）人物，角色"],["summary","总结；概要"],["imagine","想象"],["would","（will 的过去式）将，将会"],["could","（can 的过去式）能，会，可以"],["loved ones","所爱的人"],["explore","探索"],["main","主要的"],["monster","怪兽"],["Snow White","白雪公主"],["fairy tale","童话（故事）"],["Cinderella","灰姑娘"],["dream","梦想"],["hole","洞穴"]],"u5":[["man","成年男子；男人"],["so","如此，这样"],["lived","（live 的过去式）（以某种方式）生活，过日子"],["live a hard life","过着艰难的生活"],["time","时期；时代；年代"],["inspire","激励；鼓舞"],["poor","贫穷的；不幸的；可怜的"],["care","关心；担忧"],["medicine","医学"],["help the sick","帮助病人"],["came","（come 的过去式）来"],["come back","返回"],["believed","（believe 的过去式）相信"],["narrator","叙述者"],["scene","地点，现场"],["yard","院子"],["met","（meet 的过去式）相遇；遇见"],["became","（become 的过去式）成为"],["sparrow","麻雀"],["snowfall","下雪"],["watermelon","西瓜"],["field","田；地；牧场"],["guard","守卫；保卫"],["laugh","笑；发笑"],["shore","（海洋、湖泊等大水域的）岸，滨"],["tide","潮；潮汐"],["frog","蛙；青蛙"],["dreamily","出神地；梦幻般地"],["sadly","悲伤地；伤心地"],["look away","（扭头）看别处"],["hard-working","辛苦工作的"],["cared","（care 的过去式）关心；担忧"],["care about","关心；担忧"]],"u6":[["went","（go 的过去式）去；走"],["memorial hall","纪念馆"],["think of","对……有特定看法（或想法）"],["kind-hearted","仁慈的；善良的；宽容的"],["seat","座位，坐处"],["older people","老人；上了年纪的人"],["loved","（love 的过去式）喜欢；热爱"],["chairman","主席"],["called","（call 的过去式）（公开）要求"],["call on","呼吁，号召"],["truly","真诚地，诚恳地，衷心地"],["role model","楷模；行为榜样"],["cleaned","（clean 的过去式）除去……的灰尘；使……干净；打扫"],["truck","卡车"],["lost","（lose 的过去式）丧失，失去"],["luckily","幸运地"],["deed","行为；行动"],["volunteer","自愿做；义务做"],["die","死，死亡"],["accident","（交通）事故"],["spirit","精神；心灵"],["gold","金子"],["career","职业；事业"],["saved","（save 的过去式）救；救助；挽救"],["founded","（found 的过去式）创建，创办"],["high school","中学；高中"],["physics","物理"]],"u7":[["fresh","新鲜的"],["air","空气"],["health","人的身体（或精神）状况；健康"],["agree","同意；赞成"],["true","真实的"],["smoke","烟雾"],["factory","工厂；制造厂"],["save energy","节省能源"],["reduce air pollution","减少空气污染"],["green","环保的；环境保护的"],["cycle","骑自行车"],["what's more","而且；更重要的是"],["turn off","关闭；关掉"],["in use","使用"],["turn on","打开"],["at a time","一次；每次"],["take action","采取行动"],["journey","（尤指长途）旅行，旅程"],["mobile phone","移动电话；手机"],["heating","供暖；供暖系统"],["by","通过，凭借（做某事）"],["solar","太阳的"],["power","能，能量；功率"],["business","商业机构；企业；公司；商店；工厂"],["eco-friendly","对环境无害的；环保的"],["transport","运输工具；交通车辆"],["waste","浪费；滥用；垃圾"],["make a difference","有影响；起（重要）作用"],["proposal","提议；建议"],["cut down","砍倒"],["burn","燃烧"],["trash","垃圾"],["electric","电的；用电的；电动的；发电的"],["quick","快的；迅速的"],["badly","不好地"],["happily","快乐地；高兴地"]],"u8":[["a few","有些，几个"],["threw","（throw 的过去式）投；掷；抛；扔"],["reuse paper bags","重复利用纸袋"],["as well","也"],["reduce dirty water","减少污水"],["pieces of","几件，几块"],["than","比"],["salt water","海水；咸水"],["fresh water","淡水"],["about","大约；左右"],["around","围绕；环绕"],["while","然而；在……期间"],["only","仅仅，只有"],["frozen","冷冻的；冷藏的"],["glacier","冰川"],["ice cap","（尤指北极和南极的）冰冠"],["deep","深的"],["underground","地下的；地面以下的"],["stream","小河；溪"],["make up","形成；构成"],["take a shower","洗淋浴"],["leftover","剩余的；用剩的"],["bucket","（有提梁的）桶"],["grandma","奶奶；外婆"],["rainwater","雨水"],["tap","水龙头"],["brush","（用刷子）刷"]],"u9":[["cool down","变凉；冷却下来"],["produce","生产；产生"],["prevent","阻止；阻碍；阻挠"],["disaster","灾难；灾害"],["cause","导致"],["global warming","全球（气候）变暖"],["take away","扔；带走"],["sunlight","阳光"],["wood","木头"],["Kenya","肯尼亚"],["garden","做园艺工作；种植花木"],["soil","泥土；土壤"],["used","（use 的过去式）使用；利用"],["grassland","草原；草地；草场"],["coffee","咖啡"],["drinking water","饮用水"],["poorer","（poor 的比较级）更贫穷的；更不幸的；更可怜的"],["wanted","（want 的过去式）想要"],["belt","腰带；皮带；带状区域"],["stronger","（strong 的比较级）更加坚固的；更加结实的"],["stored","（store 的过去式）贮存"],["provided","（provide 的过去式）提供；供给"],["firewood","木柴"],["success","成功"],["called","（call 的过去分词）叫；称呼"],["drank","（drink 的过去式）喝；饮"],["make money","赚钱；获利"],["flood","洪水；洪灾"],["drought","旱灾"],["sandstorm","沙暴；沙尘暴"],["landslide","塌方"],["earthquake","地震"]]};
  /* v216：暴露同一份词库，供「星宠元旦词会」抽题复用（不复制、不改动） */
  window.EN_WORDS = EN_WORDS;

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
    rankSeq: 0,
    en: {            // v225 英语挑战（en_match / en_pk / en_dict）
      unit: null,        // 当前选中单元（三个模式各自记忆，存 localStorage）
      pk: null,          // PK 一局状态 { a, b, level, order, idx, scores:{a,b}, turn, timer, answered }
      match: null,       // 消消乐一局状态
      dict: null,        // 默写一局状态
      lastLevel: ''      // 结算「再挑战一次」用
    }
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

  // 朗读英文单词（浏览器语音合成，正常语速；失败静默）
  function speak(text) {
    try {
      if (!('speechSynthesis' in window)) return;
      speechSynthesis.cancel();
      var u = new SpeechSynthesisUtterance(text);
      u.lang = 'en-US';
      u.rate = 1;
      speechSynthesis.speak(u);
    } catch (e) {}
  }

  function isEn() { return String(st.game || '').indexOf('en_') === 0; }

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

    // v225 英语挑战
    el.enGame = $('enGame');
    el.enStage = $('enStage');
    el.enQuit = $('enQuit');
    el.enTopName = $('enTopName');
    el.enTimer = $('enTimer');
    el.enProgFill = $('enProgFill');
    el.enCount = $('enCount');
    el.modeBox = $('chMode');
    el.tierRule = $('chTierRule');
    el.rankCard = document.querySelector('.ch-rank-card');
    el.twoBox = el.rankCard ? el.rankCard.parentNode : null;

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
        var u = e.target.closest ? e.target.closest('[data-unit]') : null;
        if (u) {                                   // v225：单选单元
          var key = u.getAttribute('data-unit');
          if (key && key !== st.en.unit) {
            st.en.unit = key;
            enSaveUnit(st.game, key);
            sound('tap');
            renderEnHome();
          }
          return;
        }
        var b = e.target.closest ? e.target.closest('[data-start]') : null;
        if (!b) return;
        if (b.disabled) return;
        if (isEn()) { enStartFromCard(b.getAttribute('data-start')); return; }  // v225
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
    if (el.enQuit) el.enQuit.addEventListener('click', enQuitConfirm);       // v225
    if (el.enStage) el.enStage.addEventListener('click', enStageClick);      // v225

    if (el.result) {
      el.result.addEventListener('click', function (e) {
        var b = e.target.closest ? e.target.closest('[data-rbtn]') : null;
        if (!b || b.disabled) return;
        var act = b.getAttribute('data-rbtn');
        if (isEn()) { enResultAction(act, b); return; }   // v225 英语结算按钮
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
    // v233：消消乐铺满视口，窗口变化后要重算卡片字号
    var fitTimer = 0;
    window.addEventListener('resize', function () {
      if (!st.en.match || !el.enStage) return;
      clearTimeout(fitTimer);
      fitTimer = setTimeout(fitMatchTiles, 120);
    });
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
    enClearPlay();                       // v225：英语一局状态一并清空
    if (el.enGame) el.enGame.hidden = true;
    st.play = null;
    clearCdTimer();
  }

  function isOpen() { return st.open; }
  function isPlaying() {
    return !!(st.play && el.game && !el.game.hidden) ||
           !!(st.en.play && el.enGame && !el.enGame.hidden);
  }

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
      if (st.rankLevel && !isEn()) return loadRank();   // v225：英语模式不用π排名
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
    if (isEn()) { renderEnHome(); return; }
    // 圆周率速算：显示模式切换 / 速度评级 / 排名
    if (el.modeBox) el.modeBox.hidden = false;
    if (el.tierRule) el.tierRule.hidden = false;
    if (el.rankCard) el.rankCard.hidden = false;
    if (el.twoBox) el.twoBox.classList.remove('en-single');
    if (el.tip) el.tip.textContent = '每档星光值只算一次 · 每次挑战后要休息 ' + fmtDur(st.cdTotal) + '，让后面的同学也有机会';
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
    // 纯娱乐入口（v232）：英语怪兽是独立单机页，新开标签页进入，不参与任何计分
    html += '<a class="ch-game fun" href="english-monster.html" target="_blank" rel="noopener" ' +
      'title="新开一个页面玩，不发放也不计入星光值">' +
      '<span class="ch-game-ico"><svg class="ico" aria-hidden="true" focusable="false"><use href="#i-rocket"/></svg></span>' +
      '<span class="ch-game-txt"><b>英语怪兽</b><em>拼单词小游戏</em></span>' +
      '<span class="ch-game-n">不计星光值</span>' +
      '</a>';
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
    if (el.tip && !isEn()) {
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
      var got = Number(d.reward) || 0;
      if (ok && got > 0) {
        var sc = Number(d.score) || got;
        var paid = Number(d.paid) || 0;
        var base = Number(d.base_reward) || 0;
        var bns = Number(d.bonus) || 0;
        var tn = d.tier_name || tierName(d.tier);
        var sub = '';
        if (paid > 0) {                       // 刷新纪录：只补差额，写清楚账目
          sub = '<span class="pi-res-sub">本档最好 ' + sc + ' 星（基础 ' + base + ' + 速度 ' + bns +
                '），此前已领 ' + paid + '，本次补 ' + got + '</span>';
        } else if (bns > 0) {
          sub = '<span class="pi-res-sub">基础 ' + base + ' + 速度加成 ' + bns + ' = ' + sc + ' 星</span>';
        }
        el.resReward.hidden = false;
        el.resReward.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-star"/></svg> 本次入账 +' +
          got + ' 星光值' +
          (tn ? '<em>' + D.esc(tn) + '</em>' : '') +
          (d.rank ? '<em>全班第 ' + d.rank + ' 名</em>' : '') +
          sub;
      } else {
        el.resReward.hidden = true;
      }
    }
    if (el.resNote) {
      if (ok && Number(d.reward) === 0 && d.reward_claimed) {
        el.resNote.removeAttribute('data-cd');
        el.resNote.textContent = '本档已经计过星光值（此前共 ' + (Number(d.paid) || 0) +
          ' 星），同一游戏同一档位只计分一次；这次只记成绩和排名';
      } else if (ok && Number(d.reward) < 0) {
        el.resNote.removeAttribute('data-cd');
        el.resNote.textContent = '这一档的星光值已按最好成绩重新核对，多发的 ' + Math.abs(d.reward) + ' 点已收回';
      } else if (ok && Number(d.reward) === 0 && remainSec() <= 0) {
        el.resNote.removeAttribute('data-cd');
        el.resNote.textContent = '成绩已记入排名；每个档位只计一次星光值';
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
    // 157 号脚本新增：服务端认为这次成绩不合理，不给记
    if (reason === 'too_fast') msg = '这次用时太短了，成绩没法记 · 请重新点开挑战，从第一题开始认真答';
    if (reason === 'too_slow') msg = '这次用时超过了本档时限，成绩没法记 · 下次注意时间';
    if (reason === 'invalid_result') msg = '这次上报的题数不对，成绩没法记 · 请重新点开挑战';
    if (reason === 'incomplete') msg = '没有全部答对，不算完成 · 从头再来一次吧';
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

  /* ================================================================
   * v225 英语挑战（单词消消乐 / 双人PK / 单词默写）
   * ----------------------------------------------------------------
   * · 词库 EN_WORDS 由仓库脚本按教材词表生成（服务端 english_unit_word
   *   是出题与计分的唯一权威词源，这里的前端副本只用于渲染棋盘/选项）。
   * · 计分口径全部以服务端 RPC 为准：
   *     submit_english_match  消消乐（每单元每级别首过发 2/3/5 星光，5 分钟冷却）
   *     english_dict_fetch    默写取词（服务端管顺序与进度）
   *     english_dict_finish   默写收尾（完成一轮得 2 星光，每天一次，5 分钟冷却）
   *   双人PK 不发任何请求：纯娱乐，不计星光、无冷却。
   * ================================================================ */

  var EN_UNIT_KEY = 'sp_en_unit_v1';        // 各模式记住的单元选择
  // 棋盘配置（与服务端 challenge_level 对应）；v216 温和放宽：12 / 18 / 26 对，限时 90 / 120 / 150 秒
  var EN_MATCH = {
    basic:     { cols: 7, pairs: 12 },
    advanced:  { cols: 8, pairs: 18 },
    challenge: { cols: 9, pairs: 26 }
  };
  var EN_MATCH_NAME = { basic: '基础级', advanced: '进阶级', challenge: '挑战级' };
  var EN_PK = {                             // PK 难度（精简版：题量 / 每题秒数）
    normal:   { name: '普通', count: 10, sec: 10 },
    advanced: { name: '进阶', count: 15, sec: 7 },
    hell:     { name: '地狱', count: 20, sec: 5 }
  };
  var EN_PK_KEYS = ['normal', 'advanced', 'hell'];
  var EN_DECOR = ['✦', '✧', '★', '☆', '●', '◆'];

  function enWordsOf(unit) {
    return (typeof EN_WORDS === 'object' && EN_WORDS && EN_WORDS[unit]) || [];
  }

  function enUnits() {
    return (st.home && st.home.extra && st.home.extra.units) || [];
  }

  function enUnitLabel(unit) {
    var us = enUnits();
    for (var i = 0; i < us.length; i++) if (us[i].key === unit) return us[i].label;
    return unit || '';
  }

  function enLoadUnits() {
    try { return JSON.parse(localStorage.getItem(EN_UNIT_KEY) || '{}') || {}; }
    catch (e) { return {}; }
  }

  function enSaveUnit(game, unit) {
    try {
      var m = enLoadUnits();
      m[game] = unit;
      localStorage.setItem(EN_UNIT_KEY, JSON.stringify(m));
    } catch (e) {}
  }

  /* ---------- 卡片文字自适应：短文本放大、长文本收缩，绝不溢出 ---------- */
  function fitText(root) {
    if (!root) return;
    var nodes = root.querySelectorAll('[data-fit]');
    Array.prototype.forEach.call(nodes, function (n) {
      var base = parseFloat(n.getAttribute('data-fit')) || 16;
      var min = parseFloat(n.getAttribute('data-fit-min')) || 10;
      var zh = n.getAttribute('data-fit-lang') === 'zh';
      var len = (n.textContent || '').length;
      var size;
      if (zh) {       // 中文：2 字以内放大用满卡片，长释义压缩
        size = len <= 2 ? base + 6 : len <= 4 ? base + 2 : len <= 6 ? base - 1 : len <= 9 ? base - 3 : base - 5;
      } else {        // 英文：单词大、长短语小
        size = len <= 4 ? base + 4 : len <= 7 ? base + 1 : len <= 10 ? base - 1 : len <= 13 ? base - 3 : base - 5;
      }
      size = Math.max(min, Math.min(base + 6, size));
      n.style.fontSize = size + 'px';
      var guard = 14;
      while (guard-- > 0 && size > min &&
             (n.scrollWidth > n.clientWidth + 1 || n.scrollHeight > n.clientHeight + 1)) {
        size -= 1;
        n.style.fontSize = size + 'px';
      }
    });
  }

  /* ---------- 挑战页：英语首页（单元选择 + 各模式入口） ---------- */
  function renderEnHome() {
    if (el.modeBox) el.modeBox.hidden = true;
    if (el.tierRule) el.tierRule.hidden = false;
    if (el.tierRule) el.tierRule.style.display = 'none';
    if (el.rankCard) el.rankCard.hidden = true;
    if (el.twoBox) el.twoBox.classList.add('en-single');

    var extra = (st.home && st.home.extra) || {};
    var units = extra.units || [];
    if (!st.en.unit || !units.some(function (u) { return u.key === st.en.unit; })) {
      var saved = enLoadUnits()[st.game];
      st.en.unit = (saved && units.some(function (u) { return u.key === saved; })) ? saved
                 : (units.length ? units[0].key : '');
    }

    var html = '<div class="en-units">' + units.map(function (u) {
      return '<button type="button" class="en-unit' + (u.key === st.en.unit ? ' on' : '') +
        '" data-unit="' + D.esc(u.key) + '">' + D.esc(u.label) +
        '<em>' + Number(u.cnt) + ' 词</em></button>';
    }).join('') + '</div>';

    if (st.game === 'en_match') {
      var claimed = (extra.claimed && extra.claimed[st.en.unit]) || {};
      var remain = remainSec();
      html += st.levels.map(function (l) {
        var cfg = EN_MATCH[l.level_key] || { cols: 7, pairs: 12 };
        var has = claimed[l.level_key];
        var btn;
        if (!l.enabled) btn = '<button type="button" class="ch-lv-btn" disabled>未开放</button>';
        else if (remain > 0) btn = '<button type="button" class="ch-lv-btn rest" disabled>休息 ' + fmtClock(remain) + '</button>';
        else btn = '<button type="button" class="ch-lv-btn" data-start="' + D.esc(l.level_key) + '">开始</button>';
        return '<div class="ch-lv" data-c="' + D.esc(l.level_key) + '">' +
          '<div class="ch-lv-dot">' + D.esc(l.name.slice(0, 3)) + '</div>' +
          '<div class="ch-lv-main">' +
            '<div class="ch-lv-name">' + D.esc(l.name) + '<span class="ch-lv-num">配对 ' + cfg.pairs + '</span></div>' +
            '<div class="ch-lv-meta">' + D.esc(l.note || '') + '</div>' +
            '<div class="ch-lv-best">' + (Number(l.ok_count) ? '通关 ' + l.ok_count + ' 次 · 最快 ' + fmtMs(l.best_ms) : '这个单元这个级别还没通关') + '</div>' +
          '</div>' +
          '<div class="ch-lv-right">' +
            '<span class="ch-lv-reward' + (has ? ' claimed' : '') + '">' + (has ? '已领过' : '+' + (Number(l.reward) || 0) + ' 星光') + '</span>' +
            btn +
          '</div>' +
        '</div>';
      }).join('');
      if (el.tip) el.tip.textContent = '每个单元每个级别只发一次星光 · 通关后休息 ' + fmtDur(st.cdTotal) + '，让后面的同学也有机会';
    } else if (st.game === 'en_pk') {
      html +=
        '<div class="ch-lv" data-c="pk">' +
          '<div class="ch-lv-dot">PK</div>' +
          '<div class="ch-lv-main">' +
            '<div class="ch-lv-name">双人PK · 不计星光</div>' +
            '<div class="ch-lv-meta">选好左右两位同学，轮流答题比高低</div>' +
            '<div class="ch-lv-best">普通 10 题/10 秒 · 进阶 15 题/7 秒 · 地狱 20 题/5 秒</div>' +
          '</div>' +
          '<div class="ch-lv-right">' +
            '<span class="ch-lv-reward">纯娱乐</span>' +
            '<button type="button" class="ch-lv-btn" data-start="pk">开始</button>' +
          '</div>' +
        '</div>';
      if (el.tip) el.tip.textContent = '双人PK只比高低，不计星光值、没有冷却，随时都能玩';
    } else if (st.game === 'en_dict') {
      var prog = (extra.dict && extra.dict[st.en.unit]) || null;
      var today = !!extra.scored_today;
      var info = prog
        ? '第 ' + prog.round + ' 轮 · 已答 ' + Math.min(prog.pos, prog.total) + ' / ' + prog.total + ' 词' + (prog.pos >= prog.total ? '（本轮完成，待结算）' : '（中途退出过，接着答）')
        : '第一次默写这个单元，从第 1 个词开始';
      html +=
        '<div class="ch-lv" data-c="dict">' +
          '<div class="ch-lv-dot">默写</div>' +
          '<div class="ch-lv-main">' +
            '<div class="ch-lv-name">单词默写 · 整轮全对 +2 星光</div>' +
            '<div class="ch-lv-meta">' + D.esc(info) + '</div>' +
            '<div class="ch-lv-best">' + (today ? '今天已经得过默写星光值，明天再来' : '今天还没得过 · 按单元词表顺序出题，不重复 · 跳过这个词不计分') + '</div>' +
          '</div>' +
          '<div class="ch-lv-right">' +
            '<span class="ch-lv-reward' + (today ? ' claimed' : '') + '">' + (today ? '今日已得' : '+2 星光') + '</span>' +
            '<button type="button" class="ch-lv-btn" data-start="dict">开始</button>' +
          '</div>' +
        '</div>';
      if (el.tip) el.tip.textContent = '整轮全部拼对得 2 星光（每天一次）· 跳过或没拼对不计分 · 中途退出进度保留 · 打完一轮休息 5 分钟';
    }

    if (el.levels) el.levels.innerHTML = html || '<div class="ch-empty">老师还没有开放内容</div>';
    renderMine();
  }

  function enStartFromCard(key) {
    if (!D.online()) { D.toast('需要联网才能挑战'); return; }
    if (!st.en.unit) { D.toast('先选一个单元'); return; }
    if (key === 'pk') { startEnPk(); return; }
    if (key === 'dict') { startEnDict(); return; }
    if (EN_MATCH[key]) startEnMatch(key);
  }

  /* ---------- 全屏层开关 ---------- */
  function enOpenGame(topName) {
    st.en.play = st.en.play || { kind: 'setup' };   // 标记英语层在使用中（换人/返回键共用）
    if (el.result) el.result.hidden = true;
    if (el.enTopName) el.enTopName.textContent = topName || '英语挑战';
    if (el.enTimer) el.enTimer.hidden = true;
    if (el.enProgFill) el.enProgFill.style.width = '0%';
    if (el.enCount) el.enCount.textContent = '';
    if (el.enStage) el.enStage.innerHTML = '<div class="ch-empty">正在准备…</div>';
    // v233：只有消消乐用「大屏铺满 + 莫兰迪」布局，PK / 默写保持原样
    if (el.enGame) el.enGame.classList.toggle('en-big', !!st.en.match);
    if (el.enGame) el.enGame.hidden = false;
    document.body.classList.add('pi-lock');
    sound('tap');
  }

  function enClearPlay() {
    clearTimeout(st.readyTimer);
    st.readyTimer = 0;
    var p = st.en.match;
    if (p && p.timer) { clearInterval(p.timer); p.timer = 0; }
    var k = st.en.pk;
    if (k && k.timer) { clearInterval(k.timer); k.timer = 0; }
    st.en.match = null;
    st.en.pk = null;
    st.en.dict = null;
    st.en.play = null;
    st.en.pkPick = '';
    st.pending = null;
  }

  function enCloseGame(silent) {
    enClearPlay();
    if (el.enGame) el.enGame.hidden = true;
    if (el.result) el.result.hidden = true;
    if (el.ready) el.ready.hidden = true;
    if (!st.play) document.body.classList.remove('pi-lock');
    if (!silent && st.dirty) {
      st.dirty = false;
      load();
    }
  }

  function enQuitConfirm() {
    var m = st.en.match, k = st.en.pk, d = st.en.dict;
    if (m && m.running) {
      if (!window.confirm('现在退出？这一局消消乐会记为未完成，并休息 ' + fmtDur(st.cdTotal) + '。')) return;
      enMatchFinish(false);
      return;
    }
    if (k && k.playing) {
      if (!window.confirm('PK 还在进行，确定退出？')) return;
      enCloseGame();
      return;
    }
    if (d) {
      if (!window.confirm('默写进度已保存，下次进来接着答。现在退出吗？')) return;
      enCloseGame();
      return;
    }
    enCloseGame();
  }

  /* ---------- 结算弹窗（共用 piResult） ---------- */
  function enShowResult(o) {
    if (el.result) el.result.hidden = false;
    if (el.resIcon) el.resIcon.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-' + (o.icon || 'trophy') + '"/></svg>';
    if (el.resTitle) el.resTitle.textContent = o.title || '';
    if (el.resStats) el.resStats.innerHTML = o.stats || '';
    if (el.resReward) {
      if (o.reward > 0) {
        el.resReward.hidden = false;
        el.resReward.innerHTML = '<svg class="ico" aria-hidden="true" focusable="false"><use href="#i-star"/></svg> 获得 ' + o.reward + ' 星光值';
      } else el.resReward.hidden = true;
    }
    if (el.resNote) el.resNote.textContent = o.note || '';
    if (el.resBtns) el.resBtns.innerHTML = o.btns || '';
  }

  // 157 号脚本的「成绩不合理」原因，统一翻译成学生看得懂的话
  function enReasonMsg(reason) {
    if (reason === 'no_student') return '名单里没有找到你，请先点名字';
    if (reason === 'too_fast') return '这次用时太短了，成绩没法记 · 请从头再来一次';
    if (reason === 'too_slow') return '这次超过了本档时限，成绩没法记 · 下次注意时间';
    if (reason === 'invalid_result') return '这次上报的题数不对，成绩没法记 · 请重新点开挑战';
    if (reason === 'incomplete') return '没有全部完成，不算通过 · 从头再来一次吧';
    return '成绩没记上，请叫老师看看';
  }

  function enResultBtns(kind) {
    var cd = remainSec();
    var againTxt = cd > 0 ? '休息 ' + fmtClock(cd) : '再来一次';
    return '<button type="button" class="btn btn-primary" data-rbtn="next">换下一位同学</button>' +
      '<button type="button" class="btn btn-warn" data-rbtn="close">返回挑战页</button>' +
      (kind ? '<button type="button" class="btn btn-ghost" data-rbtn="again" data-enagain="' + kind + '"' +
        (cd > 0 ? ' disabled' : '') + '>' + againTxt + '</button>' : '');
  }

  function enResultAction(act, b) {
    if (act === 'close') { enCloseGame(); return; }
    if (act === 'next') { enCloseGame(true); openSwitch(); return; }
    if (act === 'again') {
      var kind = b.getAttribute('data-enagain');
      if (remainSec() > 0) { sound('oops'); D.toast('还在休息，' + fmtClock(remainSec()) + ' 后可以再来'); return; }
      // A14：默写整轮答完但收尾请求没成功时，「再试一次」必须重发收尾（带上最后一个词
      // 的对/跳），不能直接开新一轮 —— 否则新轮次的 fetch 会用服务端累计兜底结算，
      // 少算最后一个词，整轮全对也变成 0 星光。
      if (kind === 'dict' && st.en.dict && !st.en.dict.finishing &&
          st.en.dict.idx >= st.en.dict.total) {
        enDictFinish(st.en.dict.lastFlag || 'ok');
        return;
      }
      enCloseGame(true);
      if (kind === 'match' && st.en.lastLevel) startEnMatch(st.en.lastLevel);
      else if (kind === 'dict') startEnDict();
      else if (kind === 'pk') startEnPk();
    }
  }

  /* ---------- 倒数 3·2·1（英语层用，与速算共用倒计时浮层） ---------- */
  function enCountdown(p, n, cb) {
    if (!st.en.match && !st.en.pk) return;
    if (el.ready) el.ready.hidden = false;
    if (el.readyNum) el.readyNum.textContent = n;
    sound('tap');
    st.readyTimer = setTimeout(function () {
      if (!st.en.match && !st.en.pk) return;
      if (n > 1) { enCountdown(p, n - 1, cb); return; }
      if (el.ready) el.ready.hidden = true;
      cb();
    }, 780);
  }

  /* ================================================================
   * 单词消消乐
   * ================================================================ */
  function startEnMatch(levelKey) {
    if (remainSec() > 0) { sound('oops'); D.toast('还在休息，' + fmtClock(remainSec()) + ' 后可以再挑战'); return; }
    var cfg = EN_MATCH[levelKey];
    if (!cfg) return;
    var words = enWordsOf(st.en.unit);
    if (words.length < 4) { D.toast('这个单元还没有词库'); return; }
    var pairs = Math.min(cfg.pairs, words.length);
    var picked = shuffle(words.slice()).slice(0, pairs);
    var tiles = [];
    picked.forEach(function (w, i) {
      tiles.push({ i: i, kind: 'en', text: w[0] });
      tiles.push({ i: i, kind: 'zh', text: w[1] });
    });
    shuffle(tiles);
    /* v233：窄屏（手机 / 小平板）列数太多会把卡片挤成一条，
       这里按视口宽度收窄列数，只是排布变化，配对数量与计分完全不变 */
    var cols = cfg.cols;
    var vw = window.innerWidth || 0;
    if (vw > 0 && vw < 620) cols = Math.min(cols, 6);
    else if (vw > 0 && vw < 900) cols = Math.min(cols, 7);
    var rows = Math.ceil(tiles.length / cols);
    var decor = rows * cols - tiles.length;
    for (var i = 0; i < decor; i++) tiles.push({ decor: true, text: EN_DECOR[i % EN_DECOR.length] });

    st.en.lastLevel = levelKey;
    st.en.match = {
      level: levelKey, pairs: pairs, cols: cols, rows: rows,
      tiles: tiles, sel: -1, cleared: 0, wrong: 0,
      startAt: 0, deadline: 0, running: false,
      seconds: (st.levels.filter(function (l) { return l.level_key === levelKey; })[0] || {}).seconds || 90,
      timer: 0, lock: 0
    };
    enOpenGame(enUnitLabel(st.en.unit) + '·' + EN_MATCH_NAME[levelKey]);
    renderEnMatchBoard();
    enCountdown(st.en.match, 3, enMatchBegin);
  }

  function renderEnMatchBoard() {
    var p = st.en.match;
    if (!p || !el.enStage) return;
    var html = '<div class="en-board" style="grid-template-columns:repeat(' + p.cols + ',1fr)">' +
      p.tiles.map(function (t, idx) {
        if (t.decor) return '<div class="en-tile decor" aria-hidden="true">' + t.text + '</div>';
        return '<button type="button" class="en-tile ' + (t.kind === 'en' ? 'en' : 'zh') + '" data-mt="' + idx + '">' +
          '<span class="en-t" data-fit="' + (t.kind === 'en' ? 15 : 14) + '" data-fit-min="9" data-fit-lang="' + (t.kind === 'en' ? 'en' : 'zh') + '">' +
          D.esc(t.text) + '</span></button>';
      }).join('') + '</div>';
    el.enStage.innerHTML = html;
    fitMatchTiles();
  }

  /* v233：按真实卡片尺寸定字号。
     4K 屏上一张卡可能 300×240，原来固定 15px 会小得看不清；
     这里用「卡片尺寸」推一个基准，再按每个词的字符数微调，
     最后仍按实际溢出往下收，保证任何屏都不会撑破卡片。 */
  function fitMatchTiles() {
    if (!el.enStage) return;
    var tiles = el.enStage.querySelectorAll('.en-tile');
    if (!tiles.length) return;
    var first = tiles[0].getBoundingClientRect();
    var tw = first.width || 0, th = first.height || 0;
    if (!tw || !th) { fitText(el.enStage); return; }
    var baseEn = Math.max(12, Math.min(64, Math.min(tw * 0.32, th * 0.44)));
    var baseZh = Math.max(12, Math.min(58, Math.min(tw * 0.28, th * 0.38)));
    Array.prototype.forEach.call(tiles, function (tile) {
      var n = tile.querySelector('.en-t');
      if (!n) return;
      var cs = window.getComputedStyle(tile);
      var maxH = tile.clientHeight - (parseFloat(cs.paddingTop) || 0) - (parseFloat(cs.paddingBottom) || 0);
      var maxW = tile.clientWidth - (parseFloat(cs.paddingLeft) || 0) - (parseFloat(cs.paddingRight) || 0);
      if (maxH <= 4 || maxW <= 4) return;
      var isEn = n.getAttribute('data-fit-lang') === 'en';
      var len = (n.textContent || '').length;
      var base = isEn ? baseEn : baseZh;
      var size = base * (isEn
        ? (len <= 4 ? 1.14 : len <= 7 ? 1 : len <= 10 ? 0.92 : 0.84)
        : (len <= 2 ? 1.16 : len <= 5 ? 1 : len <= 9 ? 0.9 : 0.8));
      size = Math.max(9, size);
      for (var i = 0; i < 40; i++) {
        n.style.fontSize = size.toFixed(1) + 'px';
        if (n.scrollHeight <= maxH + 1 && n.scrollWidth <= maxW + 1) break;
        size -= Math.max(0.6, size * 0.07);
        if (size <= 9) { n.style.fontSize = '9px'; break; }
      }
    });
  }

  function enMatchBegin() {
    var p = st.en.match;
    if (!p) return;
    p.running = true;
    p.startAt = Date.now();
    p.deadline = p.startAt + p.seconds * 1000;
    if (el.enTimer) el.enTimer.hidden = false;
    p.timer = setInterval(enMatchTick, 250);
    enMatchTick();
  }

  function enMatchTick() {
    var p = st.en.match;
    if (!p || !p.running) return;
    var left = p.deadline - Date.now();
    if (el.enTimer) {
      el.enTimer.textContent = fmtClock(Math.ceil(left / 1000));
      el.enTimer.classList.toggle('urgent', left <= 15000);
    }
    if (el.enProgFill) el.enProgFill.style.width = (p.cleared / p.pairs * 100).toFixed(1) + '%';
    if (el.enCount) el.enCount.textContent = '已配对 ' + p.cleared + ' / ' + p.pairs + ' 对' + (p.wrong ? ' · 失配 ' + p.wrong + ' 次' : '');
    if (left <= 0) {
      if (el.enTimer) el.enTimer.textContent = '0:00';
      enMatchFinish(false);
    }
  }

  function enMatchTap(idx) {
    var p = st.en.match;
    if (!p || !p.running) return;
    var t = p.tiles[idx];
    if (!t || t.decor) return;
    var btn = el.enStage.querySelector('[data-mt="' + idx + '"]');
    if (!btn || btn.classList.contains('out')) return;

    if (p.sel === idx) {                       // 再点一次取消选择
      btn.classList.remove('sel');
      p.sel = -1;
      sound('tap');
      return;
    }
    if (p.sel < 0) {                           // 选中第一张
      p.sel = idx;
      btn.classList.add('sel');
      sound('tap');
      return;
    }
    var a = p.tiles[p.sel];
    var btnA = el.enStage.querySelector('[data-mt="' + p.sel + '"]');
    if (a.i === t.i && a.kind !== t.kind) {    // 配对成功
      p.sel = -1;
      p.cleared++;
      if (btnA) btnA.classList.add('out');
      btn.classList.add('out');
      sound('star', Math.min(5, 1 + (p.cleared % 5)));
      if (p.cleared >= p.pairs) enMatchFinish(true);
      else enMatchTick();
      return;
    }
    // 配对失败：两张一起抖一下
    p.wrong++;
    p.sel = -1;
    sound('oops');
    if (btnA) { btnA.classList.add('bad'); setTimeout(function () { btnA.classList.remove('bad', 'sel'); }, 420); }
    btn.classList.add('bad');
    setTimeout(function () { btn.classList.remove('bad', 'sel'); }, 420);
    enMatchTick();
  }

  function enMatchFinish(win) {
    var p = st.en.match;
    if (!p || p.submitting) return;
    p.running = false;
    p.submitting = true;
    if (p.timer) { clearInterval(p.timer); p.timer = 0; }
    var used = Math.max(0, Math.round(win ? Date.now() - p.startAt : p.seconds * 1000));
    sound(win ? 'success' : 'oops');
    var who = D.getWho() || {};
    st.pending = { kind: 'match' };
    D.rpc('submit_english_match', {
      p_class: who.cls, p_student: who.name,
      p_unit: st.en.unit, p_level: p.level,
      p_done: !!win, p_used_ms: used,
      p_correct: p.cleared, p_wrong: p.wrong, p_total: p.pairs
    }).then(function (d) {
      if (!d || d.ok === false) {
        if (d && d.reason === 'cooldown') {
          setCooldown(d.remain_sec || 0);
          enShowResult({
            icon: 'clock', title: '先休息一下',
            stats: '刚才已经挑战过了，' + fmtClock(d.remain_sec || 0) + ' 后可以再来',
            note: '让后面的同学也玩一局吧', btns: enResultBtns('')
          });
          st.pending = null;
          return;
        }
        enShowResult({
          icon: 'x-circle', title: '出了点小问题',
          stats: enReasonMsg(d && d.reason),
          note: '这一次的成绩还在，网络好了可以再试一次',
          btns: '<button type="button" class="btn btn-warn" data-rbtn="again" data-enagain="match">再试一次</button>' +
                '<button type="button" class="btn btn-ghost" data-rbtn="close">返回挑战页</button>'
        });
        return;
      }
      st.dirty = true;
      st.pending = null;
      setCooldown(d.remain_sec || 0);
      if (Number(d.reward) > 0 && typeof D.onReward === 'function') {
        try { D.onReward(d); } catch (e) {}
      }
      enShowResult({
        icon: d.done ? 'trophy' : 'heart',
        title: d.done ? '挑战完成！' : '时间到！',
        stats: '配对 ' + d.correct + ' / ' + d.total + ' · 用时 ' + fmtMs(d.used_ms != null ? d.used_ms : used),
        reward: Number(d.reward) || 0,
        note: d.done
          ? (d.reward > 0
              ? '这个单元·' + EN_MATCH_NAME[p.level] + '的星光值已登记，之后通关不再重复发'
              : '这个单元·' + EN_MATCH_NAME[p.level] + '已经领过星光值了，再通关只巩固记忆')
          : '没在时限内消完不打紧，休息一下再来',
        btns: enResultBtns('match')
      });
    }).catch(function () {
      p.submitting = false;
      enShowResult({
        icon: 'x-circle', title: '网络不太顺',
        stats: '成绩没记上，请检查网络后再试',
        btns: '<button type="button" class="btn btn-warn" data-rbtn="again" data-enagain="match">再试一次</button>' +
              '<button type="button" class="btn btn-ghost" data-rbtn="close">返回挑战页</button>'
      });
    });
  }

  /* ================================================================
   * 双人PK（纯娱乐：不发请求、不计星光、无冷却）
   * ================================================================ */
  function startEnPk() {
    var words = enWordsOf(st.en.unit);
    if (words.length < 8) { D.toast('这个单元还没有词库'); return; }
    st.en.pk = { a: '', b: '', level: 'normal', playing: false };
    enOpenGame('单词双人PK · ' + enUnitLabel(st.en.unit));
    renderPkSetup();
  }

  function renderPkSetup() {
    var k = st.en.pk;
    if (!k || !el.enStage) return;
    if (el.enTimer) el.enTimer.hidden = true;
    if (el.enCount) el.enCount.textContent = '';
    if (el.enProgFill) el.enProgFill.style.width = '0%';
    var cfg = EN_PK[k.level];
    el.enStage.innerHTML =
      '<div class="en-pk-setup">' +
        '<div class="en-pk-slots">' +
          '<button type="button" class="en-pk-slot' + (k.a ? ' filled' : '') + '" data-pkslot="a">' +
            '<em>左</em><b>' + (k.a ? D.esc(k.a) : '点选同学') + '</b></button>' +
          '<span class="en-pk-vs">VS</span>' +
          '<button type="button" class="en-pk-slot' + (k.b ? ' filled' : '') + '" data-pkslot="b">' +
            '<em>右</em><b>' + (k.b ? D.esc(k.b) : '点选同学') + '</b></button>' +
        '</div>' +
        '<div class="en-pk-diffs">' + EN_PK_KEYS.map(function (key) {
          return '<button type="button" class="en-pk-diff' + (k.level === key ? ' on' : '') + '" data-pklvl="' + key + '">' +
            EN_PK[key].name + ' ' + EN_PK[key].count + '题/' + EN_PK[key].sec + '秒</button>';
        }).join('') + '</div>' +
        '<button type="button" class="btn btn-primary en-pk-go" data-pkgo' + ((k.a && k.b) ? '' : ' disabled') + '>开始 PK</button>' +
        '<div class="en-pk-tip">' + cfg.name + '难度 · 每题 ' + cfg.sec + ' 秒，答对越多分越高，超时算错</div>' +
      '</div>';
  }

  function openPkPicker(which) {
    var k = st.en.pk;
    if (!k) return;
    k.a = k.a || ''; k.b = k.b || '';
    st.en.pkPick = which;                    // 'pkA' / 'pkB'
    openSwitch();
  }

  function pkBegin() {
    var k = st.en.pk;
    if (!k || !k.a || !k.b) return;
    var cfg = EN_PK[k.level];
    var words = shuffle(enWordsOf(st.en.unit).slice()).slice(0, Math.max(cfg.count, 8));
    k.playing = true;
    k.cfg = cfg;
    k.qs = words.map(function (w) {
      // 每题 4 个中文选项：正确答案 + 同单元（不足则全词库）3 个干扰项
      var pool = enWordsOf(st.en.unit).filter(function (x) { return x[1] !== w[1]; });
      if (pool.length < 3) pool = Object.keys(EN_WORDS).reduce(function (acc, key) {
        return acc.concat(EN_WORDS[key]);
      }, []).filter(function (x) { return x[1] !== w[1]; });
      var opts = shuffle(pool.slice()).slice(0, 3).map(function (x) { return x[1]; });
      opts.push(w[1]);
      return { word: w[0], answer: w[1], opts: shuffle(opts) };
    });
    k.idx = 0;
    k.scores = { a: 0, b: 0 };
    k.timer = 0;
    if (el.enTopName) el.enTopName.textContent = '双人PK · ' + enUnitLabel(st.en.unit) + ' · ' + cfg.name;
    enCountdown(k, 3, renderPkQuestion);
  }

  function renderPkQuestion() {
    var k = st.en.pk;
    if (!k || !k.playing) return;
    if (k.idx >= k.qs.length) { pkEnd(); return; }
    var q = k.qs[k.idx];
    var left = (k.cfg.count - k.idx);
    var turn = (k.idx % 2 === 0) ? 'a' : 'b';
    k.turn = turn;
    k.answered = false;
    k.deadline = Date.now() + k.cfg.sec * 1000;
    if (el.enTimer) { el.enTimer.hidden = false; el.enTimer.classList.remove('urgent'); }
    if (el.enProgFill) el.enProgFill.style.width = (k.idx / k.qs.length * 100).toFixed(1) + '%';
    if (el.enCount) el.enCount.textContent = '第 ' + (k.idx + 1) + ' / ' + k.qs.length + ' 题 · ' +
      (turn === 'a' ? '左' : '右') + '·' + (turn === 'a' ? k.a : k.b) + ' 作答' +
      ' · ' + k.a + ' ' + k.scores.a + ' 分 | ' + k.b + ' ' + k.scores.b + ' 分';
    if (el.enStage) {
      el.enStage.innerHTML =
        '<div class="en-pk-q">' +
          '<div class="en-pk-turn ' + turn + '">' + (turn === 'a' ? '左 · ' + D.esc(k.a) : '右 · ' + D.esc(k.b)) + ' 作答</div>' +
          '<div class="en-pk-word" data-fit="34" data-fit-min="20" data-fit-lang="en">' + D.esc(q.word) + '</div>' +
          '<div class="en-pk-opts">' + q.opts.map(function (o, i) {
            return '<button type="button" class="en-pk-opt" data-enopt="' + i + '" data-fit="15" data-fit-min="11" data-fit-lang="zh">' + D.esc(o) + '</button>';
          }).join('') + '</div>' +
        '</div>';
      fitText(el.enStage);
    }
    if (k.timer) clearInterval(k.timer);
    k.timer = setInterval(pkTick, 200);
    pkTick();
  }

  function pkTick() {
    var k = st.en.pk;
    if (!k || !k.playing || k.answered) return;
    var left = k.deadline - Date.now();
    if (el.enTimer) {
      el.enTimer.textContent = fmtClock(Math.ceil(Math.max(0, left) / 1000));
      el.enTimer.classList.toggle('urgent', left <= 3000);
    }
    if (left <= 0) pkAnswer(-1);            // 超时算错
  }

  function pkAnswer(opt) {
    var k = st.en.pk;
    if (!k || !k.playing || k.answered) return;
    k.answered = true;
    if (k.timer) { clearInterval(k.timer); k.timer = 0; }
    var q = k.qs[k.idx];
    var ok = opt >= 0 && q.opts[opt] === q.answer;
    if (ok) {
      var gain = 100 + Math.max(0, Math.round((k.deadline - Date.now()) / 1000)) * 5;
      k.scores[k.turn] += gain;
      sound('star', 3);
    } else sound('oops');
    var btns = el.enStage ? el.enStage.querySelectorAll('.en-pk-opt') : [];
    Array.prototype.forEach.call(btns, function (b, i) {
      if (q.opts[i] === q.answer) b.classList.add('good');
      else if (i === opt) b.classList.add('bad');
      b.disabled = true;
    });
    if (el.enCount) {
      var base = '第 ' + (k.idx + 1) + ' / ' + k.qs.length + ' 题';
      el.enCount.textContent = base + (ok ? ' · 答对了 +' + k.scores[k.turn === 'a' ? 'a' : 'b'] : opt < 0 ? ' · 超时了' : ' · 答错了');
    }
    setTimeout(function () {
      if (!st.en.pk || !st.en.pk.playing) return;
      k.idx++;
      renderPkQuestion();
    }, ok ? 800 : 1100);
  }

  function pkEnd() {
    var k = st.en.pk;
    if (!k) return;
    k.playing = false;
    if (k.timer) { clearInterval(k.timer); k.timer = 0; }
    if (el.enTimer) el.enTimer.hidden = true;
    if (el.enProgFill) el.enProgFill.style.width = '100%';
    sound(k.scores.a === k.scores.b ? 'tap' : 'success');
    var title = k.scores.a === k.scores.b ? '平局！' :
      (k.scores.a > k.scores.b ? '左 · ' + k.a + ' 获胜！' : '右 · ' + k.b + ' 获胜！');
    enShowResult({
      icon: k.scores.a === k.scores.b ? 'hand-heart' : 'trophy',
      title: title,
      stats: D.esc(k.a) + ' <b>' + k.scores.a + '</b> 分 · ' + D.esc(k.b) + ' <b>' + k.scores.b + '</b> 分',
      reward: 0,
      note: '双人PK只比高低，不计星光值、没有冷却，随时再来一局',
      btns: '<button type="button" class="btn btn-primary" data-rbtn="again" data-enagain="pk">再来一局</button>' +
            '<button type="button" class="btn btn-warn" data-rbtn="close">返回挑战页</button>'
    });
  }

  /* ================================================================
   * 单词默写（服务端管顺序与进度；完成一轮得 2 星光，每天一次）
   * ================================================================ */
  function startEnDict() {
    enOpenGame('单词默写 · ' + enUnitLabel(st.en.unit));
    enDictNext();
  }

  // flag: 'ok' = 上一个词拼对了，'skip' = 上一个词跳过（服务端按此累计本轮成绩）
  // 152 号脚本上线前的过渡：服务端还没有 p_ok / p_skip 参数时自动退回旧调用，别让学生玩不了
  var enDictLegacy = false;
  function enDictRpc(fn, base, flag) {
    if (enDictLegacy) return D.rpc(fn, base);
    var a = {}, k;
    for (k in base) a[k] = base[k];
    a.p_ok = flag === 'ok';
    a.p_skip = flag === 'skip';
    return D.rpc(fn, a).catch(function (e) {
      var msg = String((e && (e.message || e.hint || e)) || '');
      if (/p_ok|p_skip/.test(msg)) {
        enDictLegacy = true;
        try { D.toast('服务端规则还没更新，本局先按旧方式记录'); } catch (e2) {}
        return D.rpc(fn, base);
      }
      throw e;
    });
  }

  function enDictNext(flag) {
    var who = D.getWho() || {};
    enDictRpc('english_dict_fetch', {
      p_class: who.cls, p_student: who.name, p_unit: st.en.unit
    }, flag).then(function (d) {
      if (!d || d.ok === false) {
        if (d && d.reason === 'cooldown') {
          setCooldown(d.remain_sec || 0);
          D.toast('刚完成一轮，休息 ' + fmtClock(d.remain_sec || 0) + ' 后再来');
          enCloseGame(true);
          load();
          return;
        }
        if (d && d.reason === 'no_words') { D.toast('这个单元还没有词库'); enCloseGame(true); return; }
        D.toast(d && d.reason === 'no_student' ? '名单里没有找到你，请先点名字' : '取词失败，请检查网络');
        enCloseGame(true);
        return;
      }
      if (d.round_done && Number(d.settle_reward) > 0) {
        // 上一轮在别处打完但没结算成功，这里补记
        D.toast('上一轮已完成，+' + d.settle_reward + ' 星光值');
        st.dirty = true;
        if (typeof D.onReward === 'function') {
          try { D.onReward({ reward: d.settle_reward, balance: null }); } catch (e) {}
        }
      }
      st.en.dict = {
        round: d.round, idx: d.idx, total: d.total,
        word: d.word, typed: [], wrong: 0, correct: 0, skipped: 0,
        missed: false, startAt: Date.now(), busy: false
      };
      renderDictWord();
    }).catch(function () {
      D.toast('取词失败，请检查网络');
      enCloseGame(true);
    });
  }

  function renderDictWord() {
    var d = st.en.dict;
    if (!d || !el.enStage) return;
    var w = d.word.english || '';
    var len = w.length;
    var nDis = Math.min(4, Math.max(0, 16 - len));
    var pool = w.toLowerCase().split('');
    var alphabet = 'abcdefghijklmnopqrstuvwxyz';
    var guard = 40;
    while (nDis > 0 && guard-- > 0) {
      var c = alphabet[Math.floor(Math.random() * 26)];
      if (pool.indexOf(c) < 0) { pool.push(c); nDis--; }
    }
    shuffle(pool);
    if (el.enTimer) el.enTimer.hidden = true;
    if (el.enProgFill) el.enProgFill.style.width = ((d.idx - 1) / d.total * 100).toFixed(1) + '%';
    if (el.enCount) el.enCount.textContent = '第 ' + d.idx + ' / ' + d.total + ' 词 · 第 ' + d.round + ' 轮 · 对 ' + d.correct + ' 跳 ' + d.skipped;
    el.enStage.innerHTML =
      '<div class="en-dict">' +
        '<div class="en-dict-meaning" data-fit="26" data-fit-min="14" data-fit-lang="zh">' + D.esc(d.word.chinese) + '</div>' +
        '<div class="en-dict-slots">' + w.split('').map(function () {
          return '<span class="en-slot"></span>';
        }).join('') + '</div>' +
        '<div class="en-dict-letters">' + pool.map(function (c, i) {
          return '<button type="button" class="en-letter" data-dl="' + i + '">' + c + '</button>';
        }).join('') + '</div>' +
        '<div class="en-dict-actions">' +
          '<button type="button" class="btn btn-ghost" data-dict-del>⌫ 删除</button>' +
          '<button type="button" class="btn btn-ghost" data-dict-skip>跳过这个词</button>' +
        '</div>' +
        '<div class="pi-hint" id="enDictHint">看中文意思，点字母拼出单词 · 全部拼对才得星光，跳过不计分</div>' +
      '</div>';
    fitText(el.enStage);
  }

  function dictFlashHint(text) {
    var h = el.enStage && el.enStage.querySelector('#enDictHint');
    if (!h) return;
    h.textContent = text;
    h.classList.add('on');
    setTimeout(function () {
      if (h.parentNode) { h.classList.remove('on'); h.textContent = '看中文意思，点字母拼出单词 · 全部拼对才得星光，跳过不计分'; }
    }, 1500);
  }

  function dictLetterTap(i) {
    var d = st.en.dict;
    if (!d || d.busy) return;
    var btn = el.enStage.querySelector('[data-dl="' + i + '"]');
    if (!btn || btn.disabled) return;
    if (d.typed.length >= d.word.english.length) return;
    // 记录学生实际点到的字母块（序号+字母）：判题只认他拼出的字母序列
    d.typed.push({ i: i, c: btn.textContent.charAt(0).toLowerCase() });
    btn.disabled = true;
    btn.classList.add('used');
    var slots = el.enStage.querySelectorAll('.en-slot');
    var slot = slots[d.typed.length - 1];
    if (slot) slot.textContent = d.typed[d.typed.length - 1].c;
    if (d.typed.length === d.word.english.length) dictJudge();
  }

  function dictDel() {
    var d = st.en.dict;
    if (!d || d.busy || !d.typed.length) return;
    var last = d.typed.pop();
    var btn = el.enStage.querySelector('[data-dl="' + last.i + '"]');
    if (btn) { btn.disabled = false; btn.classList.remove('used'); }
    var slots = el.enStage.querySelectorAll('.en-slot');
    if (slots[d.typed.length]) slots[d.typed.length].textContent = '';
  }

  function dictJudge() {
    var d = st.en.dict;
    if (!d) return;
    var guess = d.typed.map(function (t) { return t.c; }).join('');
    if (guess.toLowerCase() === d.word.english.toLowerCase()) {
      d.busy = true;
      d.correct++;
      sound('star', 3);
      speak(d.word.english);
      var slots = el.enStage.querySelectorAll('.en-slot');
      Array.prototype.forEach.call(slots, function (s) { s.classList.add('good'); });
      if (el.enCount) el.enCount.textContent = '第 ' + d.idx + ' / ' + d.total + ' 词 · 对 ' + d.correct + ' 跳 ' + d.skipped;
      setTimeout(function () {
        if (!st.en.dict) return;
        if (d.idx >= d.total) enDictFinish('ok');
        else enDictNext('ok');
      }, 900);
    } else {
      if (!d.missed) { d.wrong++; d.missed = true; }
      sound('oops');
      var slots2 = el.enStage.querySelectorAll('.en-slot');
      Array.prototype.forEach.call(slots2, function (s) { s.classList.add('bad'); });
      setTimeout(function () {
        if (!st.en.dict) return;
        Array.prototype.forEach.call(slots2, function (s) { s.classList.remove('bad'); s.textContent = ''; });
        d.typed = [];
        Array.prototype.forEach.call(el.enStage.querySelectorAll('.en-letter'), function (b) {
          b.disabled = false; b.classList.remove('used');
        });
      }, 550);
      dictFlashHint('再拼一次（不区分大小写）');
    }
  }

  function dictSkip() {
    var d = st.en.dict;
    if (!d || d.busy) return;
    d.busy = true;
    d.skipped++;
    sound('tap');
    speak(d.word.english);
    dictFlashHint('这个词跳过了，本轮不计星光值');
    if (d.idx >= d.total) enDictFinish('skip');
    else setTimeout(function () { if (st.en.dict) enDictNext('skip'); }, 350);
  }

  function enDictFinish(flag) {
    var d = st.en.dict;
    if (!d || d.finishing) return;
    d.finishing = true;
    d.lastFlag = flag;                 // A14：「再试一次」要用它重发最后一个词的对/跳
    var who = D.getWho() || {};
    enDictRpc('english_dict_finish', {
      p_class: who.cls, p_student: who.name, p_unit: st.en.unit,
      p_correct: d.correct, p_used_ms: Math.max(0, Date.now() - d.startAt)
    }, flag).then(function (r) {
      st.dirty = true;
      if (!r || r.ok === false) {
        d.finishing = false;           // 允许点「再试一次」重发收尾
        enShowResult({
          icon: 'x-circle', title: '出了点小问题',
          stats: enReasonMsg(r && r.reason),
          btns: '<button type="button" class="btn btn-warn" data-rbtn="again" data-enagain="dict">再试一次</button>' +
                '<button type="button" class="btn btn-ghost" data-rbtn="close">返回挑战页</button>'
        });
        return;
      }
      if (!r.round_done) {
        // 进度没到轮末（多设备同时作答等），继续取词
        d.finishing = false;
        enDictNext();
        return;
      }
      setCooldown(300);
      if (Number(r.reward) > 0 && typeof D.onReward === 'function') {
        try { D.onReward(r); } catch (e) {}
      }
      enShowResult({
        icon: Number(r.reward) > 0 ? 'trophy' : 'book-open',
        title: Number(r.reward) > 0 ? '这一轮默写完成！' : '这一轮没算数',
        stats: '拼对 ' + (Number(r.correct) || 0) + ' 词 · 跳过 ' + (Number(r.skipped) || 0) + ' 词' +
               '（共 ' + (Number(r.total) || d.total || 0) + ' 词）',
        reward: Number(r.reward) || 0,
        note: Number(r.reward) > 0
          ? '每天首次完成一轮得 2 星光 · 下一轮已把本单元词汇随机重排，休息 ' + fmtClock(remainSec()) + ' 后继续'
          : (r.reason === 'incomplete'
              ? '这一轮有跳过或没拼完的词，不计星光值 · 整轮全部拼对才能得 2 星光，下一轮已随机重排，休息后可重来'
              : '今天已经得过默写星光值了，明天再来 · 下一轮已随机重排，休息后可继续巩固'),
        btns: enResultBtns('dict')
      });
    }).catch(function () {
      d.finishing = false;
      enShowResult({
        icon: 'x-circle', title: '网络不太顺',
        stats: '完成记录没记上，检查网络后再试',
        btns: '<button type="button" class="btn btn-warn" data-rbtn="again" data-enagain="dict">再试一次</button>' +
              '<button type="button" class="btn btn-ghost" data-rbtn="close">返回挑战页</button>'
      });
    });
  }

  /* ---------- 英语全屏层事件委托 ---------- */
  function enStageClick(e) {
    var b = e.target.closest ? e.target.closest('[data-mt],[data-pkslot],[data-pklvl],[data-pkgo],[data-enopt],[data-dl],[data-dict-del],[data-dict-skip]') : null;
    if (!b || b.disabled) return;
    if (b.hasAttribute('data-mt')) { enMatchTap(Number(b.getAttribute('data-mt'))); return; }
    if (b.hasAttribute('data-pkslot')) { sound('tap'); openPkPicker(b.getAttribute('data-pkslot') === 'a' ? 'pkA' : 'pkB'); return; }
    if (b.hasAttribute('data-pklvl')) {
      var k = st.en.pk;
      if (k && !k.playing) { k.level = b.getAttribute('data-pklvl'); sound('tap'); renderPkSetup(); }
      return;
    }
    if (b.hasAttribute('data-pkgo')) { if (st.en.pk && st.en.pk.a && st.en.pk.b) pkBegin(); return; }
    if (b.hasAttribute('data-enopt')) { pkAnswer(Number(b.getAttribute('data-enopt'))); return; }
    if (b.hasAttribute('data-dl')) { dictLetterTap(Number(b.getAttribute('data-dl'))); return; }
    if (b.hasAttribute('data-dict-del')) { dictDel(); return; }
    if (b.hasAttribute('data-dict-skip')) { dictSkip(); return; }
  }

  /* ---------------- 换人：座位图 ----------------
   * 两种用途：
   *   switch —— 换当前同学（默认）
   *   pkA / pkB —— 双人PK 选左右两位同学（不切换当前同学）
   */
  function openSwitch() {
    if (!el.swMask) return;
    renderSwitchBoard();
    el.swMask.hidden = false;
    document.body.classList.add('pi-lock');
    sound('tap');
  }

  function closeSwitch() {
    if (el.swMask) el.swMask.hidden = true;
    if (st.en.pkPick) { st.en.pkPick = ''; return; }   // PK 选人结束不解除锁屏（PK 局还没开始）
    if (!isPlaying()) document.body.classList.remove('pi-lock');
  }

  function renderSwitchBoard() {
    if (!el.swBoard) return;
    var d = (typeof D.getSeats === 'function' && D.getSeats()) || {};
    var names = (d.roster || []).filter(Boolean);
    var picking = st.en.pkPick === 'pkA' || st.en.pkPick === 'pkB';
    var me = picking
      ? (st.en.pkPick === 'pkA' ? (st.en.pk && st.en.pk.b) : (st.en.pk && st.en.pk.a)) || ''  // 高亮对方，提示不能重复
      : String(d.me || who0().name || '').trim();
    if (el.swWho) el.swWho.textContent = picking
      ? '为' + (st.en.pkPick === 'pkA' ? '左边' : '右边') + '选同学'
      : (me || '—');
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
        var seatCls = mine ? (picking ? ' other' : ' me') : '';
        html += '<button type="button" class="ch-sw-seat' + seatCls + '" data-sw="' + D.esc(nm) + '">' +
          (mine && !picking ? '<em>我</em>' : '') + D.esc(nm) + '</button>';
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

    // v225：双人PK 选左右同学 —— 不切当前同学，只填槽位
    if (st.en.pkPick === 'pkA' || st.en.pkPick === 'pkB') {
      var other = st.en.pkPick === 'pkA' ? st.en.pk.b : st.en.pk.a;
      if (nm === other) { sound('oops'); D.toast('两位同学不能是同一个人'); return; }
      if (st.en.pkPick === 'pkA') st.en.pk.a = nm; else st.en.pk.b = nm;
      st.en.pkPick = '';
      closeSwitch();
      sound('star', 2);
      renderPkSetup();
      return;
    }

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
    enClearPlay();                       // v225：英语一局状态也整体清空
    if (el.result) el.result.hidden = true;
    if (el.game) el.game.hidden = true;
    if (el.enGame) el.enGame.hidden = true;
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
    if (st.en.play && el.enGame && !el.enGame.hidden) {   // v225 英语层
      enQuitConfirm();
      return true;
    }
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
    _en: function () { return st.en; },          // 测试/排查用：只读当前英语局内状态
    refresh: function () { if (st.open) load(); }
  };
})();
