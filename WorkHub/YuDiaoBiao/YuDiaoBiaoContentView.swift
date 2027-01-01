import SwiftUI
import UIKit
import Vision
import WebKit

/// 荣威预调表：内嵌 WKWebView 打开腾讯文档表格，登录在本 App 里完成。
///
/// 打开默认进手机版（手机版编辑顺手），不自动切电脑版。手机版登录页
/// （login-mobile.html）根本没有二维码，点微信登录只会跳到
/// 微信小程序中转页（wxmpurl.cn），再点就进了微信，文档直接在
/// 微信里打开，回不来。所以要扫码登录时，先点右下角“显示”，
/// 再点底栏“电脑版”切过去，腾讯就会给电脑版登录框，里面有
/// 扫码二维码；微信登录只用扫码，不跳微信 App。登录后同样
/// 点“显示”→底栏“手机版”切回手机版编辑（UA 切回默认，
/// 重新加载，登录态存在网页 Cookie 里，不会掉登录）。
///
/// 电脑版登录框里的二维码内嵌在 iframe 里（open.weixin.qq.com），
/// 主页面地址一直是 docs.qq.com，所以轮询查 iframe 是否可见来
/// 判断扫码页在不在：出现就弹提示卡，登录完 iframe 消失提示卡
/// 自动收起。iframe 是跨域的，主页面 JS 够不着里面的二维码图片，
/// 保存二维码改成：给网页截图，用 Vision 找二维码、裁出来再存相册。
/// weixin:// 和 wxmpurl.cn 一律在网页里拦下，微信登录只走扫码。
///
/// 显示区域：顶栏（标题）和底栏平时都藏起来，表格多看几行。
/// 右下角留一个“显示”按钮，点它顶栏底栏就出来，底栏里点“隐藏”
/// 就再藏起来。网页里的腾讯文档顶栏（“APP内打开”那一行）和
/// 底部的浮动按钮（AI 按钮、编辑工具条）也跟着一起藏 / 一起出来，
/// 用注入的 JS 按 id / 类名找到再隐藏；底部的表格切换栏
/// （发运 / 移库…）不动。显示 / 隐藏以 Swift 的 barsVisible 为准：
/// 刷新、切手机版 / 电脑版后新页面 JS 状态会重置成默认隐藏，
/// Swift 在导航提交 / 完成和每秒轮询时把当前状态重新同步进网页，
/// 不会出现底栏显示着、网页横幅却被藏掉的脱节。
/// 网页顶部留出状态栏的位置，顶栏不会被刘海 / 灵动岛盖住。
/// 注意：不用 NavigationStack。导航栏即使隐藏也会占掉一块地方，
/// 让网页顶栏上面多出一大块空白；顶栏和底栏直接用 SwiftUI 写，
/// 显示 / 隐藏自己控制。
/// 文档地址写死在下面（自用一份表，不做选表功能）。
let documentURL = URL(string: "https://docs.qq.com/sheet/DTnZTUGhXdHpzS01x?tab=BB08J2")!

/// 电脑版 Safari UA：让腾讯给电脑版页面，登录框里才有扫码二维码。
let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

/// 藏 / 显示网页里的顶栏和底部浮动按钮。
/// 顶栏：只按 id 收推广横幅 promotion-top-banner（“APP内打开”
/// 那一行就在里面），不按文字找祖先——加载中根容器一时很矮会被
/// 误认成顶栏，藏掉整页变白（1.2.x 的白页就是这么来的）。
/// 底部浮动按钮：只按类名 action-button-group_ 收那排工具条
/// 容器（AI 按钮和编辑图标都在里面），只藏高 100 以内的小东西。
/// 底部的表格切换栏（发运 / 移库…）不动。
/// 状态存在 window.__ydbTopHidden / window.__ydbBottomHidden 里，
/// 默认隐藏；Swift 的 barsVisible 是唯一真相，导航和轮询时用
/// __ydbSyncBars 把状态重新同步进来，网页自己的 3 秒定时器只
/// 按当前状态补藏新出现的控件。
let chromeScript = """
(function () {
  // 默认隐藏；iframe 注入时先跟顶层窗口的当前状态走（同源才读得到，
  // 跨域读不到就用默认隐藏，Swift 同步 / 3 秒定时器会再纠正）。
  window.__ydbTopHidden = true;
  window.__ydbBottomHidden = true;
  try {
    if (window.top !== window) {
      if (typeof window.top.__ydbTopHidden === 'boolean') window.__ydbTopHidden = window.top.__ydbTopHidden;
      if (typeof window.top.__ydbBottomHidden === 'boolean') window.__ydbBottomHidden = window.top.__ydbBottomHidden;
    }
  } catch (e) {}
  window.__ydbApplyTopHidden = function () {
    // 只按 id 收那条推广横幅，不再找“条形”祖先、不再缓存。
    // 加载中根容器一时很矮会被误认成顶栏，藏掉就整页变白。
    window.__ydbCollapseTopHeader();
    // 也做到 iframe 里一份。
    window.__ydbPropagate('__ydbApplyTopHidden');
  };
  // 把同一个操作也做到同源的 iframe 里（编辑器可能装在 iframe 里，
  // 主页面那份代码看不到它）。跨域的 iframe 会抛错，直接跳过。
  // 往下传，不往上传，不会死循环。
  window.__ydbPropagate = function (fnName, arg) {
    try {
      var frs = window.frames;
      for (var i = 0; i < frs.length; i++) {
        try {
          var f = frs[i];
          if (f && typeof f[fnName] === 'function') f[fnName](arg);
        } catch (e) {}
      }
    } catch (e) {}
  };
  // 把一个元素写成一行短字（标签.类名，宽x高@top，再跟两层祖先），
  // 诊断里用，类名太长就截掉，免得弹窗塞不下。
  window.__ydbDescribe = function (el) {
    try {
      var one = function (e) {
        var s = e.tagName.toLowerCase();
        if (e.className && typeof e.className === 'string' && e.className) {
          s += '.' + e.className.split(' ').join('.').substring(0, 40);
        }
        if (e.id) s += '#' + String(e.id).substring(0, 20);
        var b = e.getBoundingClientRect();
        s += ' ' + Math.round(b.width) + 'x' + Math.round(b.height) + '@' + Math.round(b.top);
        return s;
      };
      var s = one(el);
      var p = el.parentElement, chain = [];
      for (var i = 0; i < 2 && p && p !== document.body; i++) {
        chain.push(one(p));
        p = p.parentElement;
      }
      if (chain.length) s += ' < ' + chain.join(' < ');
      return s;
    } catch (e) { return '?'; }
  };
  // 诊断：点底栏版本号时跑一次，回一串文字说明当前页面里有什么。
  // 只做便宜的查询（id / 类名 / 一次 XPath），不做采样认法——
  // 以前那套重型认法（采样底部点、全文档扫描找工具条）只服务于
  // 诊断、藏 / 显示根本不用，1.6.0 已删掉，免得误调用拖垮页面。
  window.__ydbDiagnose = function () {
    try {
      var out = [];
      out.push('iframe 数: ' + window.frames.length);
      var r = document.evaluate("//*[contains(text(), 'APP内打开')]", document, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null);
      out.push('APP内打开: ' + (r && r.snapshotLength > 0 ? '有' : '无'));
      var banner = document.getElementById('promotion-top-banner');
      out.push('推广横幅: ' + (banner ? ('有，display=' + (banner.style.display || '默认')) : '无'));
      var grps = document.querySelectorAll('[class*="action-button-group_"]');
      var hiddenGrps = 0;
      for (var gi = 0; gi < grps.length; gi++) {
        if (grps[gi].style.display === 'none') hiddenGrps++;
      }
      out.push('底部工具条组: ' + grps.length + ' 个（已藏 ' + hiddenGrps + ' 个）');
      out.push('状态: 顶栏' + (window.__ydbTopHidden ? '藏' : '显示') + '，底栏' + (window.__ydbBottomHidden ? '藏' : '显示'));
      var hit = null;
      try { hit = document.elementFromPoint(window.innerWidth * 0.5, window.innerHeight * 0.95); } catch (e) {}
      out.push('底部命中: ' + (hit ? window.__ydbDescribe(hit) : '无'));
      out.push('页面高: ' + Math.round(document.body ? document.body.scrollHeight : 0) + '，视口高: ' + Math.round(window.innerHeight));
      return out.join('\\n');
    } catch (e) { return '诊断失败: ' + e; }
  };
  // Swift 把 barsVisible 同步进网页的统一入口：顶、底一次设好，
  // 再传给同源 iframe。刷新 / 切模式后新页面状态重置，靠它纠正。
  window.__ydbSyncBars = function (hidden) {
    window.__ydbTopHidden = !!hidden;
    window.__ydbBottomHidden = !!hidden;
    window.__ydbApplyTopHidden();
    window.__ydbApplyBottomHidden();
    window.__ydbPropagate('__ydbSyncBars', !!hidden);
  };
  window.__ydbSetTopHidden = function (h) {
    window.__ydbTopHidden = !!h;
    window.__ydbApplyTopHidden();
    window.__ydbPropagate('__ydbSetTopHidden', !!h);
  };
  // 手机版顶栏区：诊断报上来了，那行字是个推广横幅，id 是
  // promotion-top-banner（button.dui-m-button.app-promotion-
  // top-banner-bu…，外面是 div.app-promotion-top-banner-
  // wrapper，再外面是 div.banner-show#promotion-top-banner）。
  // 现在按 id 收整条横幅，最准，就是这一条，不再往上收祖先。
  // 另外加一道保险：页面还没铺开（body 几乎没高度）时先不
  // 动——这时守线看不到结构，收什么都可能收错；等加载完再收。
  window.__ydbCollapseTopHeader = function () {
    try {
      // 先处理“显示”：无条件把横幅恢复出来，哪怕页面现在是
      // 白的（高 0）也要恢复，否则白页后点“显示”救不回来。
      var banner = document.getElementById('promotion-top-banner');
      if (!window.__ydbTopHidden) {
        if (banner) banner.style.display = '';
        return;
      }
      // “藏”才走这道保险：页面还没铺开时先不动，等加载完再收。
      if (!document.body || document.body.scrollHeight < 100) return;
      // 只按 id 收横幅：横幅里本来就包着“APP内打开”那行字，
      // 收横幅就够了，不用按文字找祖先。
      if (banner) banner.style.display = 'none';
    } catch (e) {}
  };

  window.__ydbBottomBars = [];
  window.__ydbApplyBottomHidden = function () {
    var cached = window.__ydbBottomBars || [];
    var grps = [];
    try {
      grps = document.querySelectorAll('[class*="action-button-group_"]');
    } catch (e) {}
    // 先处理“显示”：把缓存和现查到的全部恢复出来、清空缓存，
    // 哪怕页面现在是白的也要恢复，否则白页后点“显示”救不回来。
    if (!window.__ydbBottomHidden) {
      for (var ri = 0; ri < cached.length; ri++) {
        if (document.contains(cached[ri])) cached[ri].style.display = '';
      }
      for (var rj = 0; rj < grps.length; rj++) {
        grps[rj].style.display = '';
      }
      window.__ydbBottomBars = [];
      window.__ydbPropagate('__ydbApplyBottomHidden');
      return;
    }
    // “藏”才走这道保险：页面还没铺开时先不动——加载中容器的
    // 尺寸会变，认法可能把大容器认成底部按钮，藏掉就整页变白。
    if (!document.body || document.body.scrollHeight < 100) return;
    // 轻量收法：直接按类名找底部那排工具条的容器（1.2.3 诊断
    // 量过：div.action-button-group_action-button-group_，
    // 440x68，AI 按钮和 5 个图标都在它里面），一次 querySelector
    // 就够了。采样 / 全文档扫描那套重认法已删除：逼页面反复
    // 排版，可能是当年白页的真凶，藏 / 显示也根本用不上。
    // 每轮只用现查的结果，不再往永久缓存里并——藏掉的元素量
    // 出来是 0 高，永远过“高 ≤100”的筛选，缓存会把一次认错
    // 变成永久。
    var all = [];
    for (var gi = 0; gi < grps.length; gi++) {
      if (all.indexOf(grps[gi]) === -1) all.push(grps[gi]);
    }
    all = all.filter(function (el) { return document.contains(el); });
    // 已经藏起来的就跳过，不量尺寸也不写样式：量尺寸会逼页面
    // 重新排版，每秒量一次是加载变慢的原因之一；它们已经是
    // 想要的状态，不用再动。
    all = all.filter(function (el) { return el.style.display !== 'none'; });
    // 只藏小东西（高 <= 100），大容器一律不碰，免得收错整页。
    all = all.filter(function (el) { return el.getBoundingClientRect().height <= 100; });
    window.__ydbBottomBars = all;
    for (var j = 0; j < all.length; j++) {
      all[j].style.display = 'none';
    }
    // 也做到 iframe 里一份。
    window.__ydbPropagate('__ydbApplyBottomHidden');
  };
  window.__ydbSetBottomHidden = function (h) {
    window.__ydbBottomHidden = !!h;
    window.__ydbApplyBottomHidden();
    window.__ydbPropagate('__ydbSetBottomHidden', !!h);
  };
  // 手动粘贴（1.4.3 起）：点底栏“粘贴”按钮，把常用字粘进当前
  // 聚焦的编辑框。点 SwiftUI 按钮可能让网页失焦、activeElement
  // 变回 body，所以这里记住最后一个聚焦过的编辑框，粘贴时
  // 只认它或当前焦点，绝不扫页面里所有输入框挨个试（会粘错格）。
  window.__ydbLastFocusedEditor = null;
  try {
    document.addEventListener('focusin', function (e) {
      try {
        var el = e.target;
        if (!el || !el.tagName) return;
        var tag = el.tagName.toUpperCase();
        var type = (el.getAttribute && (el.getAttribute('type') || '')).toLowerCase();
        var okInput = tag === 'INPUT' && ['', 'text', 'search', 'tel', 'url', 'email', 'number'].indexOf(type) !== -1;
        if (okInput || tag === 'TEXTAREA' || el.isContentEditable) {
          window.__ydbLastFocusedEditor = el;
        }
      } catch (err) {}
    }, true);
  } catch (e) {}
  // 这一帧自己先按当前状态应用一次，再每 3 秒补一次，免得只靠
  // 主页面定时器（跨域 iframe 收不到主页面那份）。能读到顶层
  // 窗口的状态就跟它走，读不到就用自己的。3 秒够了：新出现的
  // 控件晚 3 秒再藏不影响编辑；跑太勤逼页面反复排版。
  // 切到后台时不跑，回来再说。
  try {
    window.__ydbApplyTopHidden();
    window.__ydbApplyBottomHidden();
    setInterval(function () {
      try {
        if (document.hidden) return;
        try {
          if (typeof window.top.__ydbTopHidden === 'boolean') window.__ydbTopHidden = window.top.__ydbTopHidden;
          if (typeof window.top.__ydbBottomHidden === 'boolean') window.__ydbBottomHidden = window.top.__ydbBottomHidden;
        } catch (e) {}
        window.__ydbApplyTopHidden();
        window.__ydbApplyBottomHidden();
      } catch (e) {}
    }, 3000);
  } catch (e) {}
})();
"""

final class YuDiaoBiaoWebViewModel: NSObject, ObservableObject {
    let webView: WKWebView
    @Published var isLoading = true
    @Published var errorMessage: String?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var showWeChatTip = false
    @Published var showMobileLoginTip = false
    @Published var qrSaveMessage: String?
    @Published var useDesktopUA = false
    @Published var barsVisible = false
    /// 键盘是不是弹出来了（正在编辑格子）。键盘弹起时网页顶栏
    /// 往下放回 0，不再往上贴，不然顶上的确定/撤回点不着。
    @Published var isKeyboardVisible = false
    // 手机版和电脑版顶部的上移量各记各的，互不影响，存在手机里。
    // 两个模式的页面顶上结构不一样，一个数调不好两个，只能分开调。
    @Published var mobileTopOffset: CGFloat = {
        UserDefaults.standard.object(forKey: "ydb_mobile_top_offset") != nil
            ? CGFloat(UserDefaults.standard.double(forKey: "ydb_mobile_top_offset")) : -55
    }() {
        didSet { UserDefaults.standard.set(mobileTopOffset, forKey: "ydb_mobile_top_offset") }
    }
    @Published var desktopTopOffset: CGFloat = {
        UserDefaults.standard.object(forKey: "ydb_desktop_top_offset") != nil
            ? CGFloat(UserDefaults.standard.double(forKey: "ydb_desktop_top_offset")) : -15
    }() {
        didSet { UserDefaults.standard.set(desktopTopOffset, forKey: "ydb_desktop_top_offset") }
    }
    /// 当前模式的顶部上移量（负数是往上贴）。
    var currentTopOffset: CGFloat { useDesktopUA ? desktopTopOffset : mobileTopOffset }
    // 常用字：反复要填的字（比如人名），存在手机里；点一个
    // 设成当前要粘的，编辑格子时点底栏“粘贴”粘进编辑框。
    @Published var commonPhrases: [String] = UserDefaults.standard.stringArray(forKey: "ydb_common_phrases") ?? [] {
        didSet { UserDefaults.standard.set(commonPhrases, forKey: "ydb_common_phrases") }
    }
    @Published var currentPhrase: String? = UserDefaults.standard.string(forKey: "ydb_current_phrase") {
        didSet {
            if let p = currentPhrase { UserDefaults.standard.set(p, forKey: "ydb_current_phrase") }
            else { UserDefaults.standard.removeObject(forKey: "ydb_current_phrase") }
        }
    }
    @Published var showSettings = false
    /// 要离开腾讯文档的外链（主框架跳到非腾讯域名时先拦下问一句，
    /// 确认了才在本 App 里打开，取消就留在表格里）。
    @Published var pendingExternalURL: URL?
    /// 被拦下的外部跳转提示（未知 scheme 等）。
    @Published var blockedMessage: String?
    private var mobileTipDismissed = false
    /// 用户已确认打开的外链，放行一次（确认后加载时不再重复问）。
    private var approvedExternalURL: URL?
    /// 白屏自愈：上次自动重载时间 + 检查代次，防重载循环 / 过期检查。
    private var lastAutoReload = Date.distantPast
    private var blankCheckToken = 0
    /// 新建一个常用字：去重、去空白，建好就设成当前要粘的那个。
    func addCommonPhrase(_ phrase: String) {
        let p = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { return }
        if !commonPhrases.contains(p) { commonPhrases.append(p) }
        currentPhrase = p
    }
    func deleteCommonPhrase(at offsets: IndexSet) {
        let removed = offsets.map { commonPhrases[$0] }
        commonPhrases.remove(atOffsets: offsets)
        if let cur = currentPhrase, removed.contains(cur) {
            currentPhrase = commonPhrases.first
        }
    }
    /// 点一个常用字：设成当前要粘的。
    func selectCommonPhrase(_ phrase: String) {
        currentPhrase = phrase
    }
    /// 手动粘贴：点底栏“粘贴”按钮，把当前常用字插进编辑框。
    /// 还没建常用字就打开设置页去建一个。
    /// 按钮连点也不怕：1 秒内只粘一次，上一次还没粘完
    /// （3 次重试还没跑完）也不再开一次。
    private var lastPasteRequest = Date.distantPast
    private var pasteInProgress = false
    func pasteCurrentPhrase() {
        if pasteInProgress { return }
        guard let phrase = currentPhrase, !phrase.isEmpty else {
            showSettings = true
            return
        }
        let now = Date()
        if now.timeIntervalSince(lastPasteRequest) < 1.0 { return }
        lastPasteRequest = now
        pasteInProgress = true
        attemptInsert(phrase, attempt: 1)
    }
    /// 第 1 次只等 0.15 秒（手动粘贴时编辑框已经开着，等久了
    /// 焦点可能已经换到别的格子）；没找到聚焦编辑框才重试，
    /// 每次再等 0.5 秒让编辑框出来，最多试 3 次。
    private func attemptInsert(_ text: String, attempt: Int) {
        let delay = attempt == 1 ? 0.15 : 0.5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.insertTextIntoEditor(text, attempt: attempt)
        }
    }
    /// 粘贴失败的诊断（弹出来给用户截图发我）。
    @Published var pasteDiagnose: String?
    /// 把常用字插进当前聚焦的编辑框，再确认保存（回车 + 失焦），
    /// 让格子真正存下这个值。
    /// 只粘当前聚焦格：认 document.activeElement，失焦时认注入
    /// 脚本记住的最后一个聚焦编辑框（还在页面上、还看得见才算）；
    /// 绝不扫页面里所有输入框挨个试——那会粘进别的格 / 隐藏框。
    /// 校验按“插入前后出现次数 / 长度有没有增加”算，不按
    /// “值里包含这个字”算（格子里本来就有这个字时会误判成功）。
    /// 只要真的动过编辑框就不重试：校验没确认也只算一次，
    /// 重试可能把字粘两遍；只有没找到聚焦编辑框（什么都没动）
    /// 才重试等编辑框出现。
    private func insertTextIntoEditor(_ text: String, attempt: Int) {
        // JSONEncoder 能编码顶层字符串；以前用 JSONSerialization
        // 编顶层字符串会失败，而且失败直接 return 把
        // pasteInProgress 留在 true，粘贴从此永久失效。
        guard let data = try? JSONEncoder().encode(text),
              let jsText = String(data: data, encoding: .utf8) else {
            pasteInProgress = false
            pasteDiagnose = "粘贴没粘上。\n要粘的字：" + text + "\n（编码失败，已恢复，再点一次粘贴试试）"
            return
        }
        let js = """
        (function(){
          try {
          var text = \(jsText);
          function isEditable(el) {
            if (!el || !el.tagName || el.disabled || el.readOnly) return false;
            var tag = el.tagName.toUpperCase();
            if (tag === 'TEXTAREA') return true;
            if (tag === 'INPUT') {
              var type = (el.getAttribute('type') || '').toLowerCase();
              return ['', 'text', 'search', 'tel', 'url', 'email', 'number'].indexOf(type) !== -1;
            }
            return !!el.isContentEditable;
          }
          function isVisible(el) {
            try {
              if (!document.contains(el)) return false;
              var r = el.getBoundingClientRect();
              if (r.width <= 0 || r.height <= 0) return false;
              var st = getComputedStyle(el);
              return st.display !== 'none' && st.visibility !== 'hidden';
            } catch (err) { return false; }
          }
          function getValue(el) {
            var tag = (el.tagName || '').toUpperCase();
            if (tag === 'INPUT' || tag === 'TEXTAREA') return el.value || '';
            if (el.isContentEditable) return el.textContent || '';
            return '';
          }
          function countOf(hay, needle) {
            if (!needle) return 0;
            return hay.split(needle).length - 1;
          }
          function desc(el) {
            if (!el) return 'none';
            var c = '';
            try { c = (el.className || '').toString(); } catch (err) {}
            var id = el.id || '';
            return (el.tagName || '?') + (id ? '#' + id : '') + (c ? '.' + c.slice(0,40) : '');
          }
          // 只认当前聚焦格：先 activeElement；点底栏按钮可能让网页
          // 失焦，这时认最后一个聚焦过、还看得见的编辑框。
          var ae = document.activeElement;
          var el = null;
          if (isEditable(ae)) {
            el = ae;
          } else if (isEditable(window.__ydbLastFocusedEditor) && isVisible(window.__ydbLastFocusedEditor)) {
            el = window.__ydbLastFocusedEditor;
          }
          if (!el) {
            return 'nofocus ae=' + desc(ae) + ' last=' + desc(window.__ydbLastFocusedEditor);
          }
          var before = getValue(el);
          var beforeCount = countOf(before, text);
          var tag = (el.tagName || '').toUpperCase();
          if (tag === 'INPUT' || tag === 'TEXTAREA') {
            try { if (document.activeElement !== el) el.focus({preventScroll: true}); } catch (err) {}
            var cur = el.value || '';
            var selStart = cur.length, selEnd = cur.length;
            try {
              if (el.selectionStart != null) selStart = el.selectionStart;
              if (el.selectionEnd != null) selEnd = el.selectionEnd;
            } catch (err) {}
            var nv = cur.slice(0, selStart) + text + cur.slice(selEnd);
            try {
              var proto = tag === 'TEXTAREA' ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
              var setter = Object.getOwnPropertyDescriptor(proto, 'value').set;
              setter.call(el, nv);
            } catch (err) {
              el.value = nv;
            }
            try {
              el.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'insertText', data: text}));
            } catch (err) {
              el.dispatchEvent(new Event('input', {bubbles: true}));
            }
            el.dispatchEvent(new Event('change', {bubbles: true}));
            try { el.setSelectionRange(selStart + text.length, selStart + text.length); } catch (err) {}
          } else if (el.isContentEditable) {
            try { if (document.activeElement !== el) el.focus({preventScroll: true}); } catch (err) {}
            // 选区不在这个编辑框里就把光标放到末尾，免得字插到别处。
            try {
              var sel = window.getSelection();
              var inside = sel && sel.rangeCount > 0 && el.contains(sel.anchorNode);
              if (!inside) {
                var range = document.createRange();
                range.selectNodeContents(el);
                range.collapse(false);
                sel.removeAllRanges();
                sel.addRange(range);
              }
            } catch (err) {}
            var inserted = false;
            try { inserted = document.execCommand('insertText', false, text); } catch (err) { inserted = false; }
            if (!inserted) return 'fail execCommand ae=' + desc(el);
          } else {
            return 'nofocus ae=' + desc(ae);
          }
          var after = getValue(el);
          var verified = countOf(after, text) > beforeCount || after.length >= before.length + text.length;
          (function(target){
            setTimeout(function(){
              try {
                target.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', bubbles: true, cancelable: true}));
                target.dispatchEvent(new KeyboardEvent('keyup', {key: 'Enter', bubbles: true, cancelable: true}));
              } catch (err) {}
              try { target.blur(); } catch (err) {}
            }, 300);
          })(el);
          // 动过编辑框就不重试（防粘两遍）：校验确认了是 ok，
          // 没确认是 inserted，都算这次结束，用户看格子就知道。
          return (verified ? 'ok:' : 'inserted:') + desc(el);
          } catch (err) {
            return 'fail js-error ' + (err && err.message ? err.message : err);
          }
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, error in
            // evaluateJavaScript 的回调不保证在主线程，包一层 main
            // 再去改 @Published 状态，不然可能闪退。
            DispatchQueue.main.async {
                guard let self = self else { return }
                let s = result as? String ?? ""
                if s.hasPrefix("ok:") || s.hasPrefix("inserted:") {
                    self.pasteInProgress = false
                    return
                }
                if s.hasPrefix("nofocus") {
                    // 什么都没动，可以等编辑框出现再试。
                    if attempt < 3 {
                        self.attemptInsert(text, attempt: attempt + 1)
                    } else {
                        self.pasteInProgress = false
                        self.pasteDiagnose = "粘贴没粘上：没找到正在编辑的格子。\n先点一下格子进入编辑（键盘弹出来），再点底栏“粘贴”。\n要粘的字：" + text + "\n" + s
                    }
                    return
                }
                if s.isEmpty, error != nil, attempt < 3 {
                    // 脚本没跑起来（页面还在加载），什么都没动，可以重试。
                    self.attemptInsert(text, attempt: attempt + 1)
                    return
                }
                // 已经动过编辑框或脚本报错：不重试，免得粘两遍。
                self.pasteInProgress = false
                self.pasteDiagnose = "粘贴没粘上。\n要粘的字：" + text + "\n" + (s.isEmpty ? "（脚本没返回）" : s)
            }
        }
    }

    // MARK: - 扫码搜索（1.7.55 手机版内查找）
    /// 1.7.54 扫码后自动切电脑版只搜 A 列；1.7.55 按要求改回
    /// 手机版内搜索，顺序：点扫码搜索→先自动打开 A 列筛选排序
    /// 面板→再出扫描界面扫 VIN→回面板搜索框自动填 VIN 搜索
    /// 筛选。扫码不打开电脑版（不切桌面 UA、不因查找重载）；
    /// 若当前手动停在电脑版，先切回手机版再开面板。手机版
    /// 是 canvas 渲染、没有查找框/名称框，所以在页面内本地搜：
    /// 只搜 A 列（车架号列），不全表乱搜：完整 VIN 优先，没有
    /// 再按后 6 位在 A 列找；命中在手机版内定位 A 列对应行
    /// （内部模型选中/滚动 + canvas 滚动），并弹整行信息兜底
    /// （库位等），定位没确认到也不影响看整行。
    /// ①页面内部表格模型 SpreadsheetApp.workbook 直接读
    ///   A 列单元格（手机版同源模型），命中内部选中定位；
    /// ②兜底：走腾讯官方导出接口拿 xlsx，在页面内解压解析、
    ///   本地只搜 A 列，命中同样尝试手机版内定位 + 弹整行。
    /// 不用腾讯查找框/DOM 全文查找：那是全表搜、不限列，
    /// 且手机版真机已证查找框打不开。
    /// 只查找定位，不改表格内容：填的只认名称框（手机版一般
    /// 没有），认不准就不填，绝不往单元格编辑框里填。
    @Published var scanSearchToast: String?
    @Published var scanSearchDiagnose: String?
    /// 命中时弹的整行信息（工作表名 + 第几行 + 各列值）。
    @Published var scanSearchResult: String?
    @Published var isScanSearching = false
    @Published var scanSearchProgress = "正在表中查找…"
    private var scanSearchToken = 0
    /// 当前在电脑版时切回手机版后，等页面加载完再继续查找的回调。
    private var pendingScanReady: (() -> Void)?


    /// 点「扫码搜索」第一步：先在手机版内自动打开 A 列筛选排序
    /// 面板（已开着就不重复点，免得点关），开好/试完再回调出
    /// 扫描界面。面板没打开也不挡扫码：扫完还会再试打开，
    /// 再不行走本地搜 A 列 + 整行兜底。
    func prepareScanSearch(_ completion: @escaping () -> Void) {
        scanSearchToken += 1
        let token = scanSearchToken
        isScanSearching = true
        scanSearchToast = nil
        scanSearchProgress = "正在打开A列筛选排序…"
        func done() {
            guard token == scanSearchToken else { return }
            isScanSearching = false
            completion()
        }
        func after(_ delay: Double, _ work: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard token == self.scanSearchToken else { return }
                work()
            }
        }
        func openAttempts(_ attempt: Int) {
            runScanSearchStage("panelcheck", vin: "") { r in
                if r["panel"] as? Bool == true || attempt > 4 {
                    done()
                    return
                }
                self.runScanSearchStage("openfilter", vin: String(attempt)) { _ in
                    after(0.7) { openAttempts(attempt + 1) }
                }
            }
        }
        if !useDesktopUA {
            openAttempts(1)
        } else {
            // 不打开电脑版：在电脑版时先切回手机版再开面板。
            scanSearchProgress = "切回手机版，打开筛选排序…"
            useDesktopUA = false
            webView.customUserAgent = nil
            pendingScanReady = { [weak self] in
                guard let self, token == self.scanSearchToken else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard token == self.scanSearchToken else { return }
                    openAttempts(1)
                }
            }
            reload()
            after(25) {
                if self.pendingScanReady != nil {
                    self.pendingScanReady = nil
                    openAttempts(1)
                }
            }
        }
    }

    func searchScannedVin(_ vin: String) {
        scanSearchToken += 1
        let token = scanSearchToken
        isScanSearching = true
        scanSearchToast = nil
        scanSearchResult = nil
        scanSearchProgress = "正在表中查找…"
        var lines: [String] = []
        var canvasCount = 0
        var modelNote = "未试"
        var exportNote = "未试"
        var switchedToMobile = false

        func finish(toast: String) {
            guard token == scanSearchToken else { return }
            isScanSearching = false
            scanSearchToast = toast
            UINotificationFeedbackGenerator().notificationOccurred(
                toast.hasPrefix("找到") ? .success : .warning)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, token == self.scanSearchToken else { return }
                self.scanSearchToast = nil
            }
        }
        func showResult(_ body: String) {
            guard token == scanSearchToken else { return }
            isScanSearching = false
            scanSearchResult = body
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        func failAll() {
            guard token == scanSearchToken else { return }
            isScanSearching = false
            // 兜底：把扫到的车架号复制好，用户可手动打开查找框粘贴。
            UIPasteboard.general.string = vin
            var out: [String] = []
            out.append(switchedToMobile
                ? "已切回手机版查找（未打开电脑版）"
                : "手机版内查找（未打开电脑版）")
            out.append("A列查找：表格模型\(modelNote)")
            out.append("导出核对：\(exportNote)")
            out.append("canvas \(canvasCount) 个，只搜A列车架号列")
            out.append(contentsOf: lines.suffix(2))
            out.append("车架号已复制，可手动粘贴查找。请截图发我。")
            scanSearchDiagnose = out.joined(separator: "\n")
        }
        func num(_ d: [String: Any], _ k: String) -> Int {
            (d[k] as? NSNumber)?.intValue ?? 0
        }
        func after(_ delay: Double, _ work: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard token == self.scanSearchToken else { return }
                work()
            }
        }
        func hitsText(_ r: [String: Any], source: String) -> String {
            let hits = r["hits"] as? [[String: Any]] ?? []
            var parts: [String] = []
            for (i, h) in hits.prefix(3).enumerated() {
                let sheet = h["sheet"] as? String ?? ""
                let row = num(h, "row") + 1
                let ref = h["ref"] as? String ?? ""
                let kind = (h["match"] as? String) == "last6" ? "（后6位匹配）" : ""
                var head = "工作表「\(sheet)」第 \(row) 行"
                if !ref.isEmpty { head += "（\(ref)）" }
                head += kind
                if hits.count > 1 { head = "第 \(i + 1) 处：" + head }
                parts.append(head + "\n" + (h["rowText"] as? String ?? ""))
            }
            if hits.count > 3 { parts.append("共 \(hits.count) 处，只显示前 3 处。") }
            parts.append("（\(source)，只查找不改表）")
            return parts.joined(separator: "\n\n")
        }

        // 兜底：官方导出 xlsx 后在页面内解析、只搜A列。
        func pollExport(_ attempt: Int) {
            self.runScanSearchStage("exportpoll", vin: vin) { r in
                if r["done"] as? Bool != true {
                    if attempt < 45 {
                        after(2.0) { pollExport(attempt + 1) }
                    } else {
                        exportNote = "超时没完成"
                        failAll()
                    }
                    return
                }
                if let err = r["error"] as? String, !err.isEmpty {
                    exportNote = "失败（\(err)）"
                    failAll()
                    return
                }
                let hits = r["hits"] as? [[String: Any]] ?? []
                if !hits.isEmpty {
                    let first = hits[0]
                    let ref = first["ref"] as? String ?? ""
                    let sheet = first["sheet"] as? String ?? ""
                    let body = hitsText(r, source: "导出表格核对A列")
                    if ref.isEmpty {
                        showResult(body)
                    } else {
                        self.runScanSearchStage("gotocell", vin: ref + "|" + sheet) { g in
                            let located = g["filled"] as? Bool == true
                            after(0.6) {
                                showResult(body + (located
                                    ? "\n已尝试在手机版定位到 \(ref)，关掉弹窗可看。"
                                    : "\n表中定位没确认到，以上整行信息为准。"))
                            }
                        }
                    }
                } else {
                    finish(toast: "未找到：A列里没有这辆车（导出整表已核对）")
                }
            }
        }
        func tryExport() {
            self.scanSearchProgress = "手机版内导出核对A列中…"
            self.runScanSearchStage("exportstart", vin: vin) { _ in
                after(1.5) { pollExport(0) }
            }
        }
        // 第①路：页面内部表格模型直接读单元格。
        func tryModel() {
            self.scanSearchProgress = "手机版内读A列查找中…"
            self.runScanSearchStage("model", vin: vin) { r in
                canvasCount = num(r, "canvas")
                let hits = r["hits"] as? [[String: Any]] ?? []
                if r["available"] as? Bool == true {
                    modelNote = hits.isEmpty
                        ? "有（\(num(r, "sheets")) 个工作表）但没命中"
                        : "命中 \(hits.count) 处"
                } else {
                    modelNote = "页面里没有（\(r["probe"] as? String ?? "无 SpreadsheetApp")）"
                }
                if hits.isEmpty {
                    // 模型没命中/没有模型：导出整表只查A列再核对。
                    tryExport()
                    return
                }
                // 命中先尝试定位：切到该工作表 + 名称框填单元格号，
                // 再弹整行信息；定位成没成都不影响看整行。
                let first = hits[0]
                let ref = first["ref"] as? String ?? ""
                let sheet = first["sheet"] as? String ?? ""
                let body = hitsText(r, source: "表格数据查找")
                if ref.isEmpty {
                    showResult(body)
                } else {
                    self.runScanSearchStage("gotocell", vin: ref + "|" + sheet) { g in
                        let located = g["filled"] as? Bool == true
                            || first["located"] as? Bool == true
                        after(0.6) {
                            showResult(body + (located
                                ? "\n已尝试在手机版定位到 \(ref)，关掉弹窗可看。"
                                : "\n表中定位没确认到，以上整行信息为准。"))
                        }
                    }
                }
            }
        }
        // 等手机版页面就绪（有 canvas 或表格模型）再开始找；
        // 最多等约 15 秒，超时也照常试各路。
        func waitReady(_ attempt: Int) {
            self.runScanSearchStage("ready", vin: vin) { r in
                let ready = r["ready"] as? Bool == true
                if ready || attempt >= 15 {
                    if r["login"] as? Bool == true {
                        lines.append("页面像在登录页，可能还没登录")
                    }
                    tryModel()
                } else {
                    after(1.0) { waitReady(attempt + 1) }
                }
            }
        }
        // 兜底入口（筛选面板走不通时）：不打开电脑版。已在手机版
        // 直接在当前页本地搜 A 列；手动停在电脑版时切回手机版。
        func startLocalSearch() {
            if !useDesktopUA {
                scanSearchProgress = "手机版内查找A列中…"
                waitReady(0)
            } else {
                switchedToMobile = true
                scanSearchProgress = "切回手机版，加载后查找…"
                useDesktopUA = false
                webView.customUserAgent = nil
                pendingScanReady = { [weak self] in
                    guard let self, token == self.scanSearchToken else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        guard token == self.scanSearchToken else { return }
                        waitReady(0)
                    }
                }
                reload()
                after(25) {
                    if self.pendingScanReady != nil {
                        self.pendingScanReady = nil
                        lines.append("手机版加载等待超时，直接查找")
                        waitReady(0)
                    }
                }
            }
        }
        // 第一步：回 A 列筛选排序面板，搜索框自动填 VIN 触发搜索，
        // 选中匹配值并点确定筛选。面板不在（扫码时被关等）就再
        // 试打开；面板路走不通才走本地搜 A 列 + 整行兜底。
        func tryFilterSearch(_ reopenAttempt: Int) {
            scanSearchProgress = "正在填入筛选搜索框…"
            self.runScanSearchStage("filtersearch", vin: vin) { r in
                if r["filled"] as? Bool == true {
                    after(0.9) {
                        self.runScanSearchStage("filterpick", vin: vin) { p in
                            if p["picked"] as? Bool == true {
                                after(0.5) {
                                    self.runScanSearchStage("filterconfirm", vin: vin) { c in
                                        finish(toast: c["confirmed"] as? Bool == true
                                            ? "找到：已在A列筛选出这辆车"
                                            : "找到：已选中这辆车，点确定筛选")
                                    }
                                }
                            } else {
                                finish(toast: "找到：已填入筛选搜索框，请看面板结果")
                            }
                        }
                    }
                } else if reopenAttempt <= 4 {
                    self.scanSearchProgress = "正在打开A列筛选排序…"
                    self.runScanSearchStage("openfilter", vin: String(reopenAttempt)) { _ in
                        after(0.7) { tryFilterSearch(reopenAttempt + 1) }
                    }
                } else {
                    lines.append("筛选面板没打开或没找到搜索框，改本地搜A列")
                    startLocalSearch()
                }
            }
        }
        tryFilterSearch(1)
    }

    /// 跑一个查找阶段的 JS，返回解析好的字典（失败返回空字典）。
    private func runScanSearchStage(_ stage: String, vin: String,
                                    completion: @escaping ([String: Any]) -> Void) {
        guard let data = try? JSONEncoder().encode(vin),
              let vinJSON = String(data: data, encoding: .utf8) else {
            completion([:])
            return
        }
        let js = Self.scanSearchScript
            .replacingOccurrences(of: "__VIN_JSON__", with: vinJSON)
            .replacingOccurrences(of: "__STAGE__", with: stage)
        webView.evaluateJavaScript(js) { result, _ in
            DispatchQueue.main.async {
                guard let s = result as? String,
                      let d = s.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: d),
                      let dict = obj as? [String: Any] else {
                    completion([:])
                    return
                }
                completion(dict)
            }
        }
    }

    /// 扫码搜索注入脚本：一个脚本按 stage 分路跑，统一回 JSON 字符串。
    /// 主文档 + 同源 iframe 都查；跨域 iframe 跳过。
    /// stage: panelcheck / openfilter / filtersearch / filterpick /
    /// filterconfirm / ready / model / gotocell / exportstart / exportpoll。
    /// model 与 export 都只搜 A 列。
    private static let scanSearchScript = """
    (function () {
      var VIN = __VIN_JSON__;
      var STAGE = '__STAGE__';
      var LAST6 = VIN.slice(-6);
      function docs() {
        var out = [];
        (function walk(win, depth) {
          try {
            if (!win || !win.document || depth > 3) return;
            out.push(win);
            var frs = win.frames;
            for (var i = 0; i < frs.length; i++) walk(frs[i], depth + 1);
          } catch (e) {}
        })(window, 0);
        return out;
      }
      function visible(el) {
        try {
          var r = el.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return false;
          var st = getComputedStyle(el);
          return st.display !== 'none' && st.visibility !== 'hidden'
            && parseFloat(st.opacity || '1') > 0;
        } catch (e) { return false; }
      }
      function meta(el) {
        try {
          return ((el.getAttribute && (el.getAttribute('placeholder') || '')) + ' '
            + (el.getAttribute && (el.getAttribute('aria-label') || '')) + ' '
            + (el.getAttribute && (el.getAttribute('title') || '')) + ' '
            + (el.className || '') + ' ' + (el.id || '')).toLowerCase();
        } catch (e) { return ''; }
      }
      function desc(el) {
        try {
          var s = (el.tagName || '?').toLowerCase();
          if (el.id) s += '#' + String(el.id).slice(0, 24);
          var c = (el.className || '').toString().split(' ').join('.').slice(0, 36);
          if (c) s += '.' + c;
          var ph = el.getAttribute && el.getAttribute('placeholder');
          if (ph) s += ' placeholder=' + String(ph).slice(0, 20);
          return s;
        } catch (e) { return '?'; }
      }
      function inputsOf(win) {
        try {
          return Array.prototype.slice.call(
            win.document.querySelectorAll('input, textarea, [contenteditable="true"]'));
        } catch (e) { return []; }
      }
      function isFindLike(el) {
        var m = meta(el);
        return /查找|搜索|find|search/.test(m)
          || ((el.getAttribute && el.getAttribute('type')) === 'search');
      }
      function isNameBoxLike(el) {
        return /名称框|name.?box|定位|转到|goto|cell.?ref/.test(meta(el));
      }
      function isBadInput(el) {
        var type = ((el.getAttribute && el.getAttribute('type')) || '').toLowerCase();
        if (['password', 'hidden', 'checkbox', 'radio', 'file', 'submit', 'button'].indexOf(type) !== -1) return true;
        if (el.disabled || el.readOnly) return true;
        var m = meta(el);
        return /账号|密码|验证码|account|password|captcha|公式|formula|替换为|replace with/.test(m);
      }
      function fillInput(win, el, text, skipEnter) {
        try { el.focus({preventScroll: false}); } catch (e) { try { el.focus(); } catch (e2) {} }
        var tag = (el.tagName || '').toUpperCase();
        if (tag === 'INPUT' || tag === 'TEXTAREA') {
          try { el.select(); } catch (e) {}
          try {
            var proto = tag === 'TEXTAREA' ? win.HTMLTextAreaElement.prototype
                                           : win.HTMLInputElement.prototype;
            Object.getOwnPropertyDescriptor(proto, 'value').set.call(el, text);
          } catch (e) { el.value = text; }
          try {
            el.dispatchEvent(new win.InputEvent('input',
              {bubbles: true, inputType: 'insertText', data: text}));
          } catch (e) { el.dispatchEvent(new win.Event('input', {bubbles: true})); }
          el.dispatchEvent(new win.Event('change', {bubbles: true}));
        } else if (el.isContentEditable) {
          try {
            var sel = win.getSelection();
            var range = win.document.createRange();
            range.selectNodeContents(el);
            sel.removeAllRanges(); sel.addRange(range);
          } catch (e) {}
          try { win.document.execCommand('insertText', false, text); } catch (e) {}
        }
        if (skipEnter) return;
        ['keydown', 'keypress', 'keyup'].forEach(function (t) {
          try {
            var ev = new win.KeyboardEvent(t,
              {key: 'Enter', code: 'Enter', bubbles: true, cancelable: true});
            try {
              Object.defineProperty(ev, 'keyCode', {get: function () { return 13; }});
              Object.defineProperty(ev, 'which', {get: function () { return 13; }});
            } catch (e) {}
            el.dispatchEvent(ev);
          } catch (e) {}
        });
      }
      function counts() {
        var canvas = 0, inputs = 0, frames = 0;
        docs().forEach(function (win) {
          try {
            canvas += win.document.querySelectorAll('canvas').length;
            inputs += inputsOf(win).filter(visible).length;
            frames += win.frames.length;
          } catch (e) {}
        });
        return {canvas: canvas, inputs: inputs, iframes: frames};
      }
      function norm(s) {
        return String(s == null ? '' : s).toUpperCase().replace(/[\\s\\-]/g, '');
      }
      function colLetter(idx) {
        var s = '', n = idx + 1;
        while (n > 0) {
          var rem = (n - 1) % 26;
          s = String.fromCharCode(65 + rem) + s;
          n = Math.floor((n - 1) / 26);
        }
        return s;
      }
      // 整行拼成「列名：值」多行；header 是表头行各列名（可空）。
      function rowText(cells, header) {
        var out = [];
        for (var c = 0; c < cells.length && out.length < 24; c++) {
          var v = cells[c];
          if (v == null || String(v).trim() === '') continue;
          var label = (header && header[c] && String(header[c]).trim())
            ? String(header[c]).trim().slice(0, 20) : colLetter(c) + '列';
          out.push(label + '：' + String(v).trim().slice(0, 80));
        }
        return out.join('\\n');
      }
      function findHeader(rows, hitRow) {
        for (var r = 0; r < Math.min(rows.length, 6); r++) {
          if (r === hitRow) continue;
          var cells = rows[r] || [], n = 0;
          for (var c = 0; c < cells.length; c++) {
            if (cells[c] != null && String(cells[c]).trim() !== '') n++;
          }
          if (n >= 2) return cells;
        }
        return null;
      }

      // 手机版内部模型：与电脑版同源 SpreadsheetApp，手机版可能
      // 没有 worksheetManager，只有 workbook.activeSheet，都认。
      function spreadsheetApp() {
        var found = null;
        docs().forEach(function (win) {
          try {
            if (!found && win.SpreadsheetApp && win.SpreadsheetApp.workbook) {
              found = win.SpreadsheetApp;
            }
          } catch (e) {}
        });
        return found;
      }
      function sheetListOf(app) {
        try {
          var wm = app.workbook.worksheetManager;
          if (wm && wm.getSheetList) {
            var list = wm.getSheetList() || [];
            if (list.length) return list;
          }
        } catch (e) {}
        try {
          if (app.workbook.activeSheet) return [app.workbook.activeSheet];
        } catch (e) {}
        try {
          if (app.workbook.getActiveSheet) {
            var one = app.workbook.getActiveSheet();
            if (one) return [one];
          }
        } catch (e) {}
        return [];
      }
      function sheetNameOf(ws) {
        try { if (ws.getSheetName) return String(ws.getSheetName()); } catch (e) {}
        try { return String(ws.sheetName || ws.name || ws.title || ''); } catch (e) { return ''; }
      }
      function sheetIdOf(ws) {
        try { if (ws.getSheetId) return String(ws.getSheetId()); } catch (e) {}
        try { return String(ws.sheetId || ws.id || ''); } catch (e) { return ''; }
      }
      function selectionMatches(app, row, col) {
        try {
          var view = app.view;
          if (!view || !view.getSelectionRanges) return false;
          var ranges = view.getSelectionRanges() || [];
          for (var i = 0; i < ranges.length; i++) {
            var g = ranges[i] || {};
            var sr = (g.startRowIndex != null ? g.startRowIndex : g.startRow);
            var sc = (g.startColIndex != null ? g.startColIndex : g.startCol);
            if (sr === row && (sc == null || sc === col)) return true;
          }
        } catch (e) {}
        return false;
      }
      // 手机版内定位 A 列行：先内部模型选中/滚动（只调选中类
      // 方法，不改数据），选区核对到目标行即算定位到；内部方法
      // 不可用时按 areaData 行位置在 canvas 上模拟触摸滚动，
      // 把目标行滚到屏幕上部。整行弹窗在 Swift 侧兜底显示。
      function locateCell(app, sheetName, row, col) {
        var ws = null;
        if (app) {
          sheetListOf(app).forEach(function (w) {
            if (sheetNameOf(w) === sheetName) ws = w;
          });
          try {
            var wm = app.workbook.worksheetManager;
            if (wm && ws) {
              if (wm.setActiveSheet) { try { wm.setActiveSheet(sheetIdOf(ws)); } catch (e) {} }
              if (wm.activateSheet) { try { wm.activateSheet(sheetIdOf(ws)); } catch (e) {} }
            }
          } catch (e) {}
          var sid = ws ? sheetIdOf(ws) : '';
          var range = {sheetId: sid, startRowIndex: row, startColIndex: col,
            endRowIndex: row, endColIndex: col,
            startRow: row, startCol: col, endRow: row, endCol: col};
          var view = null, canvasObj = null, area = null;
          try { view = app.view || null; } catch (e) {}
          try { canvasObj = (view && view.canvas) || null; } catch (e) {}
          try { area = (canvasObj && canvasObj.areaData) || null; } catch (e) {}
          var hosts = [view, canvasObj, app.workbook, ws, area];
          var calls = [
            ['setSelectionRanges', function (h) { h.setSelectionRanges([range]); }],
            ['setSelection', function (h) { h.setSelection(range); }],
            ['setSelection', function (h) { h.setSelection(row, col, row, col); }],
            ['setActiveRange', function (h) { h.setActiveRange(range); }],
            ['selectCell', function (h) { h.selectCell(row, col); }],
            ['setActiveCell', function (h) { h.setActiveCell(row, col); }],
            ['scrollToCell', function (h) { h.scrollToCell(row, col); }],
            ['gotoCell', function (h) { h.gotoCell(row, col); }],
            ['focusCell', function (h) { h.focusCell(row, col); }]
          ];
          var attempted = false;
          for (var hi = 0; hi < hosts.length; hi++) {
            var host = hosts[hi];
            if (!host) continue;
            for (var ci = 0; ci < calls.length; ci++) {
              if (typeof host[calls[ci][0]] !== 'function') continue;
              try {
                calls[ci][1](host);
                attempted = true;
                if (selectionMatches(app, row, col)) {
                  return {located: true, via: 'model', verified: true};
                }
              } catch (e) {}
            }
          }
          if (selectionMatches(app, row, col)) {
            return {located: true, via: 'model', verified: true};
          }
          // canvas 触摸滚动：目标行顶边 - 当前滚动量。
          try {
            var best = null, bestAreaPx = 0;
            docs().forEach(function (win) {
              try {
                var cvs = win.document.querySelectorAll('canvas');
                for (var i = 0; i < cvs.length; i++) {
                  var rc = cvs[i].getBoundingClientRect();
                  var a = rc.width * rc.height;
                  if (a > bestAreaPx && rc.width > 80 && rc.height > 80) {
                    bestAreaPx = a; best = {el: cvs[i], win: win, rect: rc};
                  }
                }
              } catch (e) {}
            });
            if (best && area && area.getAreaTopByRow) {
              var targetTop = area.getAreaTopByRow(row);
              var curTop = null;
              var props = ['scrollTop', 'offsetY', 'viewTop', 'scrollY', 'top'];
              for (var pi = 0; pi < props.length; pi++) {
                if (typeof area[props[pi]] === 'number') { curTop = area[props[pi]]; break; }
              }
              if (curTop == null && view && view.getSelectionRanges) {
                var rs = view.getSelectionRanges() || [];
                if (rs.length && rs[0].startRowIndex != null) {
                  curTop = area.getAreaTopByRow(rs[0].startRowIndex);
                }
              }
              if (curTop != null && typeof targetTop === 'number') {
                var delta = targetTop - curTop - best.rect.height * 0.3;
                if (Math.abs(delta) > 8) {
                  var win2 = best.win, el = best.el;
                  try {
                    el.dispatchEvent(new win2.WheelEvent('wheel',
                      {deltaY: delta, deltaMode: 0, bubbles: true, cancelable: true}));
                  } catch (e) {}
                  try {
                    if (typeof win2.Touch === 'function') {
                      var cx = best.rect.left + best.rect.width / 2;
                      var cy = best.rect.top + best.rect.height / 2;
                      function touchAt(y) {
                        return new win2.Touch({identifier: 7, target: el,
                          clientX: cx, clientY: y, pageX: cx, pageY: y});
                      }
                      function fire(type, y) {
                        var t = touchAt(y);
                        el.dispatchEvent(new win2.TouchEvent(type,
                          {touches: type === 'touchend' ? [] : [t],
                           targetTouches: type === 'touchend' ? [] : [t],
                           changedTouches: [t], bubbles: true, cancelable: true}));
                      }
                      fire('touchstart', cy);
                      var steps = Math.min(60, Math.max(1, Math.ceil(Math.abs(delta) / 220)));
                      for (var st = 1; st <= steps; st++) {
                        fire('touchmove', cy - delta * st / steps);
                      }
                      fire('touchend', cy - delta);
                    }
                  } catch (e) {}
                  return {located: true, via: 'canvas', verified: false};
                }
                return {located: true, via: 'canvas', verified: false};
              }
            }
          } catch (e) {}
          if (attempted) return {located: true, via: 'model', verified: false};
        }
        return {located: false, via: '', verified: false};
      }

      // A 列筛选排序面板（手机版）：面板是 DOM（canvas 之上），
      // 含「筛选排序/筛选」字样 + 搜索输入框。先认面板、再找
      // 搜索框；打开面板依次试 DOM 筛选按钮、canvas 点 A 列
      // 表头筛选图标、点 A1 后点工具栏「筛选」。
      function panelInfo() {
        var hasPanelText = false, searchBox = null, searchWin = null;
        docs().forEach(function (win) {
          try {
            var els = win.document.querySelectorAll('div, span, p, h1, h2, h3, button');
            for (var i = 0; i < els.length && i < 6000; i++) {
              if (!visible(els[i])) continue;
              var t = (els[i].innerText || els[i].textContent || '').trim();
              if (t.length <= 12 && (t.indexOf('筛选排序') !== -1 || t === '筛选'
                  || t.indexOf('按值筛选') !== -1)) hasPanelText = true;
            }
            inputsOf(win).forEach(function (el) {
              if (!visible(el) || isBadInput(el)) return;
              var m = meta(el);
              var ph = (el.getAttribute && el.getAttribute('placeholder')) || '';
              if (/搜索|search/.test(m) || /搜索|search/i.test(ph)) {
                if (!searchBox) { searchBox = el; searchWin = win; }
              }
            });
          } catch (e) {}
        });
        return {panel: hasPanelText && !!searchBox, hasPanelText: hasPanelText,
                searchBox: searchBox, searchWin: searchWin};
      }
      function tapAt(win, el, x, y) {
        try {
          if (typeof win.Touch === 'function') {
            var mk = function () {
              return new win.Touch({identifier: 9, target: el,
                clientX: x, clientY: y, pageX: x, pageY: y});
            };
            var t1 = mk();
            el.dispatchEvent(new win.TouchEvent('touchstart',
              {touches: [t1], targetTouches: [t1], changedTouches: [t1],
               bubbles: true, cancelable: true}));
            var t2 = mk();
            el.dispatchEvent(new win.TouchEvent('touchend',
              {touches: [], targetTouches: [], changedTouches: [t2],
               bubbles: true, cancelable: true}));
          }
        } catch (e) {}
        ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'].forEach(function (type) {
          try {
            el.dispatchEvent(new win.MouseEvent(type,
              {clientX: x, clientY: y, bubbles: true, cancelable: true}));
          } catch (e) {}
        });
      }
      function largestCanvas() {
        var best = null, bestPx = 0;
        docs().forEach(function (win) {
          try {
            var cvs = win.document.querySelectorAll('canvas');
            for (var i = 0; i < cvs.length; i++) {
              var rc = cvs[i].getBoundingClientRect();
              if (rc.width * rc.height > bestPx && rc.width > 80 && rc.height > 80) {
                bestPx = rc.width * rc.height;
                best = {el: cvs[i], win: win, rect: rc};
              }
            }
          } catch (e) {}
        });
        return best;
      }
      function clickDomFilterButton() {
        var best = null, bestScore = -1;
        docs().forEach(function (win) {
          try {
            var els = win.document.querySelectorAll('button, div, span, i, a');
            for (var i = 0; i < els.length && i < 8000; i++) {
              var el = els[i];
              if (!visible(el)) continue;
              var t = (el.innerText || el.textContent || '').trim();
              var m = meta(el);
              var score = -1;
              if (t === '筛选' || t === '筛选排序') score = 8;
              else if (/filter/.test(m) && t.length <= 8) score = 6;
              else if (t.length <= 6 && t.indexOf('筛选') !== -1) score = 5;
              if (score < 0) continue;
              var rc = el.getBoundingClientRect();
              if (rc.width > 220 || rc.height > 90) continue;
              score += Math.max(0, 3 - (rc.width * rc.height) / 8000);
              if (score > bestScore) { bestScore = score; best = el; }
            }
          } catch (e) {}
        });
        if (best) { try { best.click(); return true; } catch (e) { return false; } }
        return false;
      }
      function tapACell(rightEdge) {
        var best = largestCanvas();
        if (!best) return false;
        var x = null, y = null;
        try {
          var app = spreadsheetApp();
          var area = app && app.view && app.view.canvas && app.view.canvas.areaData;
          if (area && area.getAreaLeftByCol && area.getAreaTopByRow) {
            var sl = 0, st = 0;
            if (typeof area.scrollLeft === 'number') sl = area.scrollLeft;
            if (typeof area.scrollTop === 'number') st = area.scrollTop;
            var left = area.getAreaLeftByCol(0) - sl;
            var right = area.getAreaLeftByCol(1) - sl;
            var top = area.getAreaTopByRow(0) - st;
            var bottom = area.getAreaTopByRow(1) - st;
            if (right > left && bottom > top && right > 0 && bottom > 0
                && left < best.rect.width && top < best.rect.height) {
              x = best.rect.left + (rightEdge ? right - 14 : (left + right) / 2);
              y = best.rect.top + (top + bottom) / 2;
            }
          }
        } catch (e) {}
        if (x == null) {
          // 兜底估位：A 列在左、表头行在上部。
          x = best.rect.left + Math.min(rightEdge ? 118 : 82, best.rect.width * 0.3);
          y = best.rect.top + 58;
        }
        tapAt(best.win, best.el, x, y);
        return true;
      }
      function rowChecked(el) {
        try {
          var boxes = el.querySelectorAll
            ? el.querySelectorAll('input[type="checkbox"], [role="checkbox"]') : [];
          for (var i = 0; i < boxes.length; i++) {
            if (boxes[i].checked) return true;
            if (boxes[i].getAttribute
                && boxes[i].getAttribute('aria-checked') === 'true') return true;
          }
          var cls = (el.className || '').toString();
          if (/checked|selected|active/.test(cls)) return true;
          var inner = el.querySelectorAll ? el.querySelectorAll('*') : [];
          for (var j = 0; j < inner.length && j < 12; j++) {
            var c2 = (inner[j].className || '').toString();
            if (/checkbox.*(checked|selected)|checked.*checkbox/.test(c2)) return true;
          }
        } catch (e) {}
        return false;
      }
      try {

        if (STAGE === 'panelcheck') {
          var pc = panelInfo();
          return JSON.stringify({panel: pc.panel, hasPanelText: pc.hasPanelText,
            canvas: counts().canvas});
        }
        if (STAGE === 'openfilter') {
          // VIN 参数是尝试序号：1 DOM筛选按钮 2 点A表头右缘
          // （筛选图标）3 点A1 4 再点DOM筛选（工具栏）。
          var before = panelInfo();
          if (before.panel) return JSON.stringify({panel: true, already: true});
          var attempt = parseInt(VIN, 10) || 1;
          var tried = false;
          if (attempt === 1 || attempt === 4) tried = clickDomFilterButton();
          else if (attempt === 2) tried = tapACell(true);
          else if (attempt === 3) tried = tapACell(false);
          return JSON.stringify({panel: false, tried: tried, attempt: attempt});
        }
        if (STAGE === 'filtersearch') {
          var pi = panelInfo();
          if (!pi.panel || !pi.searchBox) {
            return JSON.stringify({filled: false, panel: pi.panel,
              hasPanelText: pi.hasPanelText});
          }
          fillInput(pi.searchWin, pi.searchBox, VIN, true);
          return JSON.stringify({filled: true, panel: pi.panel});
        }
        if (STAGE === 'filterpick') {
          // 搜索后在值列表里选中扫到的 VIN：全选已勾时先取消
          // 全选再勾目标行；没勾选标记时直接点目标行。
          var needleFull = norm(VIN), needle6 = LAST6;
          var matchRow = null, matchArea = 1e18, allRow = null, allArea = 1e18;
          docs().forEach(function (win) {
            try {
              var els = win.document.querySelectorAll('div, li, span, label');
              for (var i = 0; i < els.length && i < 8000; i++) {
                var el = els[i];
                if (!visible(el)) continue;
                var t = (el.innerText || el.textContent || '').trim();
                if (!t || t.length > 90) continue;
                var rc = el.getBoundingClientRect();
                var areaPx = rc.width * rc.height;
                if (areaPx <= 0 || rc.height > 90) continue;
                var nt = norm(t);
                if ((nt.indexOf(needleFull) !== -1 || nt.indexOf(needle6) !== -1)
                    && areaPx < matchArea) {
                  matchArea = areaPx; matchRow = el;
                }
                if ((t === '全选' || t.indexOf('全选') === 0) && t.length <= 8
                    && areaPx < allArea) {
                  allArea = areaPx; allRow = el;
                }
              }
            } catch (e) {}
          });
          if (!matchRow) return JSON.stringify({picked: false});
          var wasChecked = rowChecked(matchRow);
          if (allRow && rowChecked(allRow)) {
            try { allRow.click(); } catch (e) {}
            try { matchRow.click(); } catch (e) {}
          } else if (!wasChecked) {
            try { matchRow.click(); } catch (e) {}
          }
          return JSON.stringify({picked: true, wasChecked: wasChecked,
            hadAll: !!allRow});
        }
        if (STAGE === 'filterconfirm') {
          var btn = null, btnArea = 1e18;
          docs().forEach(function (win) {
            try {
              var els = win.document.querySelectorAll('button, div, span, a');
              for (var i = 0; i < els.length && i < 8000; i++) {
                var el = els[i];
                if (!visible(el)) continue;
                var t = (el.innerText || el.textContent || '').trim();
                if (['确定', '完成', '应用', '筛选'].indexOf(t) === -1) continue;
                var rc = el.getBoundingClientRect();
                var areaPx = rc.width * rc.height;
                if (areaPx > 0 && rc.width < 260 && rc.height < 80
                    && areaPx < btnArea) {
                  btnArea = areaPx; btn = el;
                }
              }
            } catch (e) {}
          });
          if (!btn) return JSON.stringify({confirmed: false});
          try { btn.click(); } catch (e) {}
          return JSON.stringify({confirmed: true});
        }
        if (STAGE === 'ready') {
          var c1 = counts();
          var hasModel = !!spreadsheetApp();
          return JSON.stringify({
            ready: document.readyState === 'complete' && (c1.canvas > 0 || hasModel),
            canvas: c1.canvas, model: hasModel,
            login: /login/.test(location.href)});
        }
        if (STAGE === 'model') {
          // 腾讯表格页面内部模型：SpreadsheetApp.workbook
          // .worksheetManager.getSheetList()，每张表
          // getCellDataAtPosition(r,c) 给 {value, formattedValue}。
          var c2 = counts();
          var app = spreadsheetApp();
          if (!app) {
            var probe = [];
            try {
              Object.keys(window).forEach(function (k) {
                if (/sheet|workbook|spread|clientVars/i.test(k)) probe.push(k);
              });
            } catch (e) {}
            return JSON.stringify({available: false, canvas: c2.canvas,
              probe: probe.length ? ('只有 ' + probe.slice(0, 6).join('/')) : '无 SpreadsheetApp'});
          }
          var wb = app.workbook;
          var list = sheetListOf(app);
          // 当前 tab 参数对应的工作表先查。
          var tabId = '';
          try { tabId = new URLSearchParams(location.search).get('tab') || ''; } catch (e) {}
          var ordered = list.slice().sort(function (a, b) {
            var ai = sheetIdOf(a), bi = sheetIdOf(b);
            return (bi === tabId ? 1 : 0) - (ai === tabId ? 1 : 0);
          });
          function cellText(ws, r, c) {
            try {
              var cell = null;
              if (ws.getCellDataAtPosition) cell = ws.getCellDataAtPosition(r, c);
              if (!cell && ws.cellDataGrid) {
                var grid = ws.cellDataGrid;
                if (typeof grid.getCellDataAtPosition === 'function') {
                  cell = grid.getCellDataAtPosition(r, c);
                } else if (typeof grid.get === 'function') {
                  cell = grid.get(r, c);
                } else if (grid[r] && grid[r][c]) {
                  cell = grid[r][c];
                }
              }
              if (typeof cell === 'string' || typeof cell === 'number') return String(cell);
              if (!cell) return '';
              var fmt = null;
              try {
                if (cell.formattedValue && typeof cell.formattedValue.value === 'string') {
                  fmt = cell.formattedValue.value;
                }
              } catch (e) {}
              var v = (fmt != null && fmt !== '') ? fmt : cell.value;
              if (v == null || typeof v === 'object') return fmt || '';
              return String(v);
            } catch (e) { return ''; }
          }
          var hits = [], scanned = 0, truncated = false;
          var MAX_CELLS = 600000;
          for (var pass = 0; pass < 2 && hits.length === 0; pass++) {
            var needle = pass === 0 ? norm(VIN) : LAST6;
            for (var si = 0; si < ordered.length && hits.length < 5; si++) {
              var ws = ordered[si];
              var sheetName = '', rows = 0, cols = 0;
              try {
                sheetName = sheetNameOf(ws);
                rows = Math.min((ws.getRowCount ? ws.getRowCount() : (ws.rowCount || 20000)) || 0, 30000);
                cols = Math.min((ws.getColCount ? ws.getColCount() : (ws.colCount || ws.columnCount || 40)) || 0, 80);
              } catch (e) { continue; }
              for (var r = 0; r < rows && hits.length < 5; r++) {
                // 只搜 A 列（车架号列），其它列不搜。
                {
                  var c = 0;
                  if (scanned >= MAX_CELLS) { truncated = true; break; }
                  scanned++;
                  var txt = cellText(ws, r, c);
                  if (!txt || norm(txt).indexOf(needle) === -1) continue;
                  var rowCells = [];
                  for (var cc = 0; cc < cols; cc++) rowCells.push(cellText(ws, r, cc));
                  var headRows = [];
                  for (var hr = 0; hr < Math.min(rows, 6); hr++) {
                    var hc = [];
                    for (var hcc = 0; hcc < cols; hcc++) hc.push(cellText(ws, hr, hcc));
                    headRows.push(hc);
                  }
                  hits.push({sheet: sheetName, row: r, col: c,
                    ref: colLetter(c) + (r + 1),
                    match: pass === 0 ? 'full' : 'last6',
                    rowText: rowText(rowCells, findHeader(headRows, r))});
                }
                if (truncated) break;
              }
              if (truncated) break;
            }
          }
          // 命中后在手机版内定位 A 列行（内部选中/canvas 滚动）。
          if (hits.length) {
            var loc = locateCell(app, hits[0].sheet, hits[0].row, hits[0].col);
            hits[0].located = loc.located;
            hits[0].locateVia = loc.via;
          }
          return JSON.stringify({available: true, sheets: list.length,
            scanned: scanned, truncated: truncated, canvas: c2.canvas, hits: hits});
        }
        if (STAGE === 'gotocell') {
          // VIN 参数此时是「单元格号|工作表名」：先点工作表标签，
          // 再手机版内定位（内部模型选中/canvas 滚动），名称框
          // 只作最后兜底（手机版一般没有）。
          var parts = VIN.split('|');
          var ref = parts[0], sheetName2 = parts.slice(1).join('|');
          var refM = ref.match(/^([A-Za-z]+)([0-9]+)$/);
          var refRow = refM ? parseInt(refM[2], 10) - 1 : -1;
          var refCol = 0;
          if (refM) {
            var letters = refM[1].toUpperCase();
            for (var li = 0; li < letters.length; li++) {
              refCol = refCol * 26 + (letters.charCodeAt(li) - 64);
            }
            refCol -= 1;
          }
          if (sheetName2) {
            var bestTab = null, bestTabArea = 1e18;
            docs().forEach(function (win) {
              try {
                var els = win.document.querySelectorAll('div, span, li, a, button');
                for (var i = 0; i < els.length && i < 8000; i++) {
                  var t = (els[i].innerText || els[i].textContent || '').trim();
                  if (t !== sheetName2 || !visible(els[i])) continue;
                  var rc = els[i].getBoundingClientRect();
                  var area = rc.width * rc.height;
                  if (area > 0 && area < bestTabArea) { bestTabArea = area; bestTab = els[i]; }
                }
              } catch (e) {}
            });
            if (bestTab) { try { bestTab.click(); } catch (e) {} }
          }
          // 手机版没有名称框：先内部模型/canvas 定位 A 列行，
          // 定位到就不再找名称框；没定位到才试名称框兜底。
          if (refRow >= 0) {
            var loc2 = locateCell(spreadsheetApp(), sheetName2, refRow, refCol);
            if (loc2.located) {
              return JSON.stringify({filled: true, via: loc2.via, verified: loc2.verified});
            }
          }
          var bestBox2 = null, bestScore2 = -1, bestWin2 = null;
          docs().forEach(function (win) {
            inputsOf(win).forEach(function (el) {
              if (!visible(el) || isBadInput(el) || isFindLike(el)) return;
              var score = 0;
              if (isNameBoxLike(el)) score += 6;
              var v = (el.value || '').trim();
              try {
                var r2 = el.getBoundingClientRect();
                if (/^[A-Za-z]{1,3}[0-9]+$/.test(v) && r2.top < 300
                    && r2.left < 500 && r2.width < 300) score += 5;
              } catch (e) {}
              if (score > bestScore2) { bestScore2 = score; bestBox2 = el; bestWin2 = win; }
            });
          });
          if (!bestBox2 || bestScore2 < 5) return JSON.stringify({filled: false});
          fillInput(bestWin2, bestBox2, ref);
          return JSON.stringify({filled: true, desc: desc(bestBox2)});
        }
        if (STAGE === 'exportstart') {
          // 兜底：腾讯官方导出接口拿 xlsx，页面内解压解析搜 VIN。
          // 异步跑，结果存 window.__ydbExportSearch，Swift 轮询。
          // 只读导出，不改表；下载地址不回传 Swift、不进诊断。
          window.__ydbExportSearch = {done: false};
          var vinNeedle = norm(VIN), last6Needle = LAST6;
          (async function () {
            function fail(msg) {
              window.__ydbExportSearch = {done: true, error: String(msg).slice(0, 80)};
            }
            try {
              var cv = window.clientVars || {};
              var docId = cv.localPadId || cv.padId
                || location.pathname.split('/').filter(Boolean).pop();
              if (!docId) return fail('拿不到文档 id');
              var sid = '';
              try {
                var entries = performance.getEntriesByType('resource');
                for (var i = 0; i < entries.length; i++) {
                  var mm = entries[i].name.match(/[?&]sid=([^&#]+)/);
                  if (mm) { sid = decodeURIComponent(mm[1]); break; }
                }
              } catch (e) {}
              if (!sid) {
                try { sid = new URLSearchParams(location.search).get('sid') || ''; } catch (e) {}
              }
              if (!sid) {
                try {
                  var ccl = cv.collab_client_vars || {};
                  if (ccl.client && ccl.client.sid) sid = String(ccl.client.sid);
                } catch (e) {}
              }
              var q = 'wedoc_xsrf=1' + (sid ? '&sid=' + encodeURIComponent(sid) : '');
              var body = new URLSearchParams();
              body.set('docId', docId);
              body.set('version', '2');
              body.set('captchaTicket', '');
              body.set('captchaRandstr', '');
              var resp = await fetch('/v1/export/export_office?' + q, {
                method: 'POST', credentials: 'include',
                headers: {'Content-Type': 'application/x-www-form-urlencoded'},
                body: body.toString()});
              var j = null;
              try { j = await resp.json(); } catch (e) {}
              if (!resp.ok || !j || j.ret !== 0 || !j.operationId) {
                return fail('导出接口 ret=' + (j && j.ret) + ' ' + ((j && j.msg) || resp.status));
              }
              var fileUrl = '';
              for (var p = 0; p < 60; p++) {
                await new Promise(function (res) { setTimeout(res, p === 0 ? 600 : 1200); });
                var pr = await fetch('/v1/export/query_progress?operationId='
                  + encodeURIComponent(j.operationId) + '&timestamp=' + Date.now(),
                  {credentials: 'include'});
                var pj = null;
                try { pj = await pr.json(); } catch (e) {}
                if (!pr.ok || (pj && pj.ret !== undefined && pj.ret !== 0)) {
                  return fail('导出进度 ret=' + (pj && pj.ret) + ' ' + ((pj && pj.msg) || pr.status));
                }
                if (pj && pj.status === 'Done') { fileUrl = pj.file_url || ''; break; }
                if (pj && pj.status && ['Processing', 'Pending', 'Waiting'].indexOf(pj.status) === -1) {
                  return fail('导出状态 ' + pj.status);
                }
              }
              if (!fileUrl) return fail('导出超时或没给文件');
              var fr = await fetch(fileUrl, {credentials: 'include'});
              if (!fr.ok) return fail('下载导出文件 HTTP ' + fr.status);
              var buf = await fr.arrayBuffer();
              if (buf.byteLength > 40 * 1024 * 1024) return fail('导出文件太大');
              // 解析 xlsx（zip）：中央目录找各 xml，deflate 用
              // DecompressionStream 解，stored 直接读。
              var dv = new DataView(buf);
              var u8 = new Uint8Array(buf);
              var eocd = -1;
              for (var s = buf.byteLength - 22; s >= Math.max(0, buf.byteLength - 65558); s--) {
                if (dv.getUint32(s, true) === 0x06054b50) { eocd = s; break; }
              }
              if (eocd < 0) return fail('导出文件不是 xlsx');
              var count = dv.getUint16(eocd + 10, true);
              var cdOff = dv.getUint32(eocd + 16, true);
              var files = {};
              var pos = cdOff;
              for (var ci = 0; ci < count; ci++) {
                if (dv.getUint32(pos, true) !== 0x02014b50) break;
                var method = dv.getUint16(pos + 10, true);
                var compSize = dv.getUint32(pos + 20, true);
                var nameLen = dv.getUint16(pos + 28, true);
                var extraLen = dv.getUint16(pos + 30, true);
                var commentLen = dv.getUint16(pos + 32, true);
                var localOff = dv.getUint32(pos + 42, true);
                var name = new TextDecoder().decode(u8.subarray(pos + 46, pos + 46 + nameLen));
                files[name] = {method: method, compSize: compSize, localOff: localOff};
                pos += 46 + nameLen + extraLen + commentLen;
              }
              async function readText(name) {
                var f = files[name];
                if (!f) return '';
                var lnLen = dv.getUint16(f.localOff + 26, true);
                var leLen = dv.getUint16(f.localOff + 28, true);
                var start = f.localOff + 30 + lnLen + leLen;
                var comp = u8.subarray(start, start + f.compSize);
                if (f.method === 0) return new TextDecoder().decode(comp);
                if (typeof DecompressionStream === 'undefined') {
                  throw new Error('系统不支持解压导出文件');
                }
                var stream = new Blob([comp]).stream()
                  .pipeThrough(new DecompressionStream('deflate-raw'));
                return await new Response(stream).text();
              }
              function parseXml(text) {
                return new DOMParser().parseFromString(text, 'text/xml');
              }
              var shared = [];
              var ssText = await readText('xl/sharedStrings.xml');
              if (ssText) {
                var ssDoc = parseXml(ssText);
                var sis = ssDoc.getElementsByTagName('si');
                for (var a = 0; a < sis.length; a++) {
                  var ts = sis[a].getElementsByTagName('t'), joined = '';
                  for (var b = 0; b < ts.length; b++) joined += ts[b].textContent || '';
                  shared.push(joined);
                }
              }
              var wbText = await readText('xl/workbook.xml');
              var relsText = await readText('xl/_rels/workbook.xml.rels');
              var relMap = {};
              if (relsText) {
                var relDoc = parseXml(relsText);
                var rels = relDoc.getElementsByTagName('Relationship');
                for (var rI = 0; rI < rels.length; rI++) {
                  var target = rels[rI].getAttribute('Target') || '';
                  if (target.charAt(0) === '/') target = target.slice(1);
                  else if (target.indexOf('xl/') !== 0) target = 'xl/' + target;
                  relMap[rels[rI].getAttribute('Id')] = target;
                }
              }
              var sheetDefs = [];
              if (wbText) {
                var wbDoc = parseXml(wbText);
                var shEls = wbDoc.getElementsByTagName('sheet');
                for (var sI = 0; sI < shEls.length; sI++) {
                  var rid = '';
                  var attrs = shEls[sI].attributes;
                  for (var aI = 0; aI < attrs.length; aI++) {
                    if (attrs[aI].localName === 'id') rid = attrs[aI].value;
                  }
                  sheetDefs.push({name: shEls[sI].getAttribute('name') || ('工作表' + (sI + 1)),
                    path: relMap[rid] || ('xl/worksheets/sheet' + (sI + 1) + '.xml')});
                }
              }
              if (!sheetDefs.length) {
                Object.keys(files).forEach(function (nm) {
                  if (/^xl\\/worksheets\\/sheet\\d+\\.xml$/.test(nm)) {
                    sheetDefs.push({name: nm, path: nm});
                  }
                });
              }
              var allSheets = [];
              for (var dI = 0; dI < sheetDefs.length; dI++) {
                var xml = await readText(sheetDefs[dI].path);
                if (!xml) continue;
                var doc = parseXml(xml);
                var rowEls = doc.getElementsByTagName('row');
                var rowsMap = {}, maxRow = -1;
                for (var rJ = 0; rJ < rowEls.length; rJ++) {
                  var rNum = parseInt(rowEls[rJ].getAttribute('r') || '0', 10) - 1;
                  if (rNum < 0) rNum = rJ;
                  var cells = [];
                  var cEls = rowEls[rJ].getElementsByTagName('c');
                  for (var cJ = 0; cJ < cEls.length; cJ++) {
                    var refAttr = cEls[cJ].getAttribute('r') || '';
                    var colM = refAttr.match(/^([A-Z]+)/);
                    var col = cJ;
                    if (colM) {
                      col = 0;
                      for (var k = 0; k < colM[1].length; k++) {
                        col = col * 26 + (colM[1].charCodeAt(k) - 64);
                      }
                      col -= 1;
                    }
                    var tAttr = cEls[cJ].getAttribute('t') || '';
                    var val = '';
                    if (tAttr === 'inlineStr') {
                      var its = cEls[cJ].getElementsByTagName('t');
                      for (var tJ = 0; tJ < its.length; tJ++) val += its[tJ].textContent || '';
                    } else {
                      var vEls = cEls[cJ].getElementsByTagName('v');
                      var raw = vEls.length ? (vEls[0].textContent || '') : '';
                      val = tAttr === 's' ? (shared[parseInt(raw, 10)] || '') : raw;
                    }
                    cells[col] = val;
                  }
                  rowsMap[rNum] = cells;
                  if (rNum > maxRow) maxRow = rNum;
                }
                var rowsArr = [];
                for (var rr = 0; rr <= maxRow; rr++) rowsArr.push(rowsMap[rr] || []);
                allSheets.push({name: sheetDefs[dI].name, rows: rowsArr});
              }
              var expHits = [];
              for (var pass2 = 0; pass2 < 2 && expHits.length === 0; pass2++) {
                var needle3 = pass2 === 0 ? vinNeedle : last6Needle;
                allSheets.forEach(function (sh) {
                  sh.rows.forEach(function (cells, rIdx) {
                    if (expHits.length >= 5) return;
                    // 只搜 A 列（车架号列），其它列不搜。
                    for (var cIdx = 0; cIdx < 1; cIdx++) {
                      if (cells[cIdx] && norm(cells[cIdx]).indexOf(needle3) !== -1) {
                        expHits.push({sheet: sh.name, row: rIdx, col: cIdx,
                          ref: colLetter(cIdx) + (rIdx + 1),
                          match: pass2 === 0 ? 'full' : 'last6',
                          rowText: rowText(cells, findHeader(sh.rows, rIdx))});
                        break;
                      }
                    }
                  });
                });
              }
              window.__ydbExportSearch = {done: true, hits: expHits,
                sheets: allSheets.length};
            } catch (e) {
              fail(e && e.message ? e.message : e);
            }
          })();
          return JSON.stringify({started: true});
        }
        if (STAGE === 'exportpoll') {
          return JSON.stringify(window.__ydbExportSearch || {done: true, error: '导出没启动'});
        }
        return JSON.stringify({});
      } catch (e) {
        return JSON.stringify({error: String(e && e.message ? e.message : e)});
      }
    })()
    """

    private var tipDismissed = false
    private var qrPollTimer: Timer?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController.addUserScript(
            WKUserScript(source: chromeScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false))
        webView = WKWebView(frame: .zero, configuration: config)
        // 强制浅色：合并版里扫码模块是深色界面，trait 传过来会让
        // 腾讯文档网页切深色模式（表格黑底白字）。预调表永远浅色。
        webView.overrideUserInterfaceStyle = .light
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // 网页顶部不要再加一次安全区内边距：网页框已经在状态栏下面了，
        // 再加一次会让顶栏下面多出一大块空白。
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.delaysContentTouches = false
        webView.scrollView.canCancelContentTouches = true
        // 默认手机版 UA（不设置 customUserAgent），打开就直接进手机版。
        // 以前没登录会自动切电脑版扫码，现在不自动切了：要登录就
        // 点底栏“电脑版”过去扫，登录完再点“手机版”回来。
        // 1.7.40 分帧打开：挂载时不 load，等根视图激活本模块
        // 发 tabChanged 后再 load（见 hubTabChanged），避免点击
        // 同帧建 WKWebView + 首次 load 内存峰值闪退。
        // 键盘弹起/收起：编辑格子时网页顶栏放回 0，不然顶上的
        // 确定/撤回点不着；键盘收了再贴回调好的上移量。
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillShow),
            name: UIResponder.keyboardWillShowNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillHide),
            name: UIResponder.keyboardWillHideNotification, object: nil)
        // 从主页再进入预调表时重绘一次（不整页 reload、不丢登录）：
        // 常驻 WebView 被透明隐藏再显示后，腾讯文档画布可能停在
        // 黑底状态，强制浅色 + 布局 + resize 事件让它重画。
        NotificationCenter.default.addObserver(
            self, selector: #selector(hubTabChanged(_:)),
            name: Notification.Name("WorkHub.tabChanged"), object: nil)
        // 登录框是点出来的，不会触发页面加载完成，所以轮询查登录状态。
        qrPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkLoginState()
        }
    }

    private var isModuleActive = false
    private var didStartInitialLoad = false
    /// 本次切入时刻：切入后 0.7 秒内轮询先跳过，让切换
    /// 动画独占主线程（登录检测晚一轮无影响）。
    private var moduleActivatedAt = Date.distantPast
    @objc private func hubTabChanged(_ note: Notification) {
        let active = (note.userInfo?["index"] as? Int) == 2
        // 同状态重复通知不重复重绘（旧版每次通知都同步
        // layout + resize，叠在切换首帧上卡一下）
        guard active != isModuleActive else { return }
        isModuleActive = active
        guard isModuleActive else { return }
        moduleActivatedAt = Date()
        if !didStartInitialLoad {
            // 首次激活才 load，且错开一帧；此时页面还没内容，
            // 不做 refreshAppearance 的同步布局/JS 重绘。
            didStartInitialLoad = true
            DispatchQueue.main.async { [weak self] in
                self?.loadDocument()
            }
            return
        }
        // 再进入重绘错开一帧，不与激活帧的其它监听同帧同步跑
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isModuleActive else { return }
            self.refreshAppearance()
        }
    }

    /// 再进入时强制浅色并触发重绘，不 reload 页面。
    func refreshAppearance() {
        // 同值不重复赋值、不主动标脏布局：旧版 setNeedsLayout
        // 后立刻 layoutIfNeeded 是在切换首帧同步跑一遍
        // WebView 布局；尺寸没变时只需处理已有待布局，
        // 真正的重绘靠下面的 resize 事件。
        if webView.overrideUserInterfaceStyle != .light {
            webView.overrideUserInterfaceStyle = .light
        }
        webView.layoutIfNeeded()
        webView.scrollView.layoutIfNeeded()
        webView.evaluateJavaScript(
            "try{document.documentElement.style.colorScheme='light';" +
            "window.dispatchEvent(new Event('resize'));}catch(e){}",
            completionHandler: nil)
    }

    @objc private func keyboardWillShow() {
        if !isKeyboardVisible { isKeyboardVisible = true }
    }

    @objc private func keyboardWillHide() {
        if isKeyboardVisible { isKeyboardVisible = false }
    }

    deinit {
        qrPollTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    func loadDocument() {
        didStartInitialLoad = true
        errorMessage = nil
        isLoading = true
        webView.load(URLRequest(url: documentURL))
    }

    func reload() {
        errorMessage = nil
        webView.reload()
    }

    /// 电脑版 / 手机版切换：改 UA 后重新加载，登录态存在 Cookie 里不会掉。
    func toggleUserAgent() {
        useDesktopUA.toggle()
        webView.customUserAgent = useDesktopUA ? desktopUserAgent : nil
        reload()
    }

    /// 顶栏和底栏一起显示 / 隐藏；网页里的腾讯文档顶栏和底部
    /// 浮动按钮也跟着一起。barsVisible 是唯一真相。
    func setBarsVisible(_ visible: Bool) {
        barsVisible = visible
        applyBarsState()
    }

    /// 把当前显示 / 隐藏状态同步进网页。刷新、切手机版 / 电脑版
    /// 后新页面注入的 JS 状态重置成默认隐藏，只调 apply 会按
    /// 错误的默认状态藏横幅，和底栏脱节；必须用 sync 重设状态。
    /// 导航提交 / 完成和每秒轮询都会调，状态对了就什么都不做。
    func applyBarsState() {
        webView.evaluateJavaScript(
            "window.__ydbSyncBars && window.__ydbSyncBars(\(!barsVisible))")
    }

    func dismissWeChatTip() {
        tipDismissed = true
        showWeChatTip = false
    }

    func dismissMobileLoginTip() {
        mobileTipDismissed = true
        showMobileLoginTip = false
    }

    /// 主框架只放行腾讯系域名（文档、QQ / 微信登录、验证码都在
    /// 这些域名下）；跳到别的网站先拦下问一句，免得点错链接
    /// 离开表格回不来。子框架（iframe）不拦，登录框就在里面。
    func isAllowedHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let allowed = ["qq.com", "tencent.com", "qcloud.com", "gtimg.com"]
        return allowed.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// 用户确认打开外链：在本 App 里打开，放行这一次。
    func confirmOpenExternal() {
        guard let url = pendingExternalURL else { return }
        pendingExternalURL = nil
        approvedExternalURL = url
        errorMessage = nil
        isLoading = true
        webView.load(URLRequest(url: url))
    }

    func cancelOpenExternal() {
        pendingExternalURL = nil
    }

    /// 白屏自愈检查：加载完成后等几秒，页面还是全白（没文字、
    /// 没画布 / iframe / 控件）就自动重载一次；冷却期内再白
    /// 就弹错误层让用户手动重载，不无限循环重载。
    func scheduleBlankCheck() {
        blankCheckToken += 1
        let token = blankCheckToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, self.blankCheckToken == token, !self.isLoading else { return }
            let js = """
            (function () {
              try {
                if (document.readyState !== 'complete') return false;
                if (!document.body) return true;
                var text = (document.body.innerText || '').trim();
                var media = document.querySelectorAll('canvas, iframe, img, input, textarea, button').length;
                return text.length === 0 && media === 0;
              } catch (e) { return false; }
            })()
            """
            self.webView.evaluateJavaScript(js) { [weak self] result, _ in
                DispatchQueue.main.async {
                    guard let self = self, self.blankCheckToken == token else { return }
                    guard result as? Bool == true else { return }
                    if Date().timeIntervalSince(self.lastAutoReload) > 60 {
                        self.lastAutoReload = Date()
                        self.reload()
                    } else if self.errorMessage == nil {
                        self.errorMessage = "页面空白，自动恢复没成功，点重新加载试试。"
                    }
                }
            }
        }
    }

    /// 轮询（每秒一次，只做一次便宜的 JS 查询）：
    /// 1. 显示 / 隐藏状态和网页对不上就重新同步（刷新 / 切模式
    ///    后 JS 状态重置，靠这里和导航回调纠正，不脱节）。
    /// 2. 微信扫码 iframe 还看得见就弹提示卡，登录完 iframe
    ///    消失（或被藏起来）提示卡自动收起，下次登录还能再弹；
    ///    用户手动关掉的，这次登录期间不再弹。
    /// 3. 手机版登录页提示卡同理，离开该页自动收起并重置关闭状态。
    private func checkLoginState() {
        guard isModuleActive else { return }
        // 切入动画期间轮询让路（见 moduleActivatedAt）
        guard Date().timeIntervalSince(moduleActivatedAt) > 0.7 else { return }
        // @Published 同值赋值照样失效重算 body：每秒轮询
        // 只写真正变化的值，不再每秒白重算一次界面
        if canGoBack != webView.canGoBack { canGoBack = webView.canGoBack }
        if canGoForward != webView.canGoForward { canGoForward = webView.canGoForward }
        let urlString = webView.url?.absoluteString ?? ""
        let mobileLogin = urlString.contains("login-mobile.html")
        if mobileLogin {
            if showMobileLoginTip != !mobileTipDismissed {
                showMobileLoginTip = !mobileTipDismissed
            }
        } else {
            if showMobileLoginTip { showMobileLoginTip = false }
            mobileTipDismissed = false
        }
        let hidden = !barsVisible
        let js = """
        (function () {
          try {
            if (typeof window.__ydbSyncBars === 'function'
                && (window.__ydbTopHidden !== \(hidden) || window.__ydbBottomHidden !== \(hidden))) {
              window.__ydbSyncBars(\(hidden));
            }
          } catch (e) {}
          try {
            var f = document.querySelector('iframe[src*="open.weixin.qq.com"]');
            if (!f) return false;
            var r = f.getBoundingClientRect();
            if (r.width <= 50 || r.height <= 50) return false;
            var st = getComputedStyle(f);
            return st.display !== 'none' && st.visibility !== 'hidden';
          } catch (e) { return false; }
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if result as? Bool == true {
                    if !self.tipDismissed, !self.showWeChatTip {
                        self.showWeChatTip = true
                    }
                } else {
                    // 扫码框不在了（登录完成 / 关掉登录框）：提示卡
                    // 自动消失，关闭标记重置，下次登录还能再提示。
                    if self.showWeChatTip { self.showWeChatTip = false }
                    self.tipDismissed = false
                    // 同值不重复写 @Published（每秒轮询都会走到这）
                    if self.qrSaveMessage != nil { self.qrSaveMessage = nil }
                }
            }
        }
    }

    /// 把屏幕上的微信登录二维码保存到相册。
    /// 网页截图 → Vision 找二维码 → 按位置裁出来 → 存相册。
    func saveWeChatQRCode() {
        qrSaveMessage = nil
        webView.takeSnapshot(with: nil) { [weak self] image, _ in
            guard let self else { return }
            guard let image, let cgImage = image.cgImage else {
                DispatchQueue.main.async { self.qrSaveMessage = "截图失败，再试一次" }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNDetectBarcodesRequest()
                request.symbologies = [.qr]
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    DispatchQueue.main.async { self.qrSaveMessage = "没取到二维码，等页面加载完再试一次" }
                    return
                }
                // 截图里可能不止一个码（比如“APP内打开”推广码），
                // 登录码是页面里最大的那个：按面积挑，别拿第一个。
                let codes = (request.results ?? []).compactMap { $0 as? VNBarcodeObservation }
                guard let code = codes.max(by: {
                    $0.boundingBox.width * $0.boundingBox.height
                        < $1.boundingBox.width * $1.boundingBox.height
                }) else {
                    DispatchQueue.main.async { self.qrSaveMessage = "没取到二维码，等页面加载完再试一次" }
                    return
                }
                let width = CGFloat(cgImage.width)
                let height = CGFloat(cgImage.height)
                let box = code.boundingBox
                var rect = CGRect(
                    x: box.minX * width,
                    y: (1 - box.maxY) * height,
                    width: box.width * width,
                    height: box.height * height)
                // 静区：二维码四周要留足白边微信才认。先多裁一圈
                // （16%），裁完再垫一圈纯白，贴边 / 深色背景也不会
                // 把静区吃掉。
                let margin = max(rect.width, rect.height) * 0.16
                rect = rect.insetBy(dx: -margin, dy: -margin)
                    .intersection(CGRect(x: 0, y: 0, width: width, height: height))
                    .integral
                guard rect.width > 0, rect.height > 0,
                      let cropped = cgImage.cropping(to: rect) else {
                    DispatchQueue.main.async { self.qrSaveMessage = "没取到二维码，等页面加载完再试一次" }
                    return
                }
                let pad = max(rect.width, rect.height) * 0.14
                let canvasSize = CGSize(width: rect.width + pad * 2,
                                        height: rect.height + pad * 2)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                format.opaque = true
                let qrImage = UIGraphicsImageRenderer(size: canvasSize, format: format).image { ctx in
                    UIColor.white.setFill()
                    ctx.fill(CGRect(origin: .zero, size: canvasSize))
                    UIImage(cgImage: cropped).draw(
                        in: CGRect(x: pad, y: pad, width: rect.width, height: rect.height))
                }
                DispatchQueue.main.async {
                    UIImageWriteToSavedPhotosAlbum(
                        qrImage, self,
                        #selector(self.image(_:didFinishSavingWithError:contextInfo:)), nil)
                }
            }
        }
    }

    /// 重新生成登录二维码（只刷新登录框里的 iframe，页面和登录框不动）。
    func refreshWeChatQRCode() {
        qrSaveMessage = nil
        webView.evaluateJavaScript("""
            (function () {
              var f = document.querySelector('#account-auth-provider-iframe')
                || document.querySelector('iframe[src*="open.weixin.qq.com"]');
              if (!f) return false;
              f.src = f.src;
              return true;
            })()
            """) { [weak self] result, _ in
            if result as? Bool != true {
                DispatchQueue.main.async { self?.qrSaveMessage = "没找到二维码，点底栏刷新重新登录" }
            }
        }
    }

    @objc func image(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer) {
        DispatchQueue.main.async {
            if error == nil {
                self.qrSaveMessage = "已保存到相册，去微信「扫一扫」→ 相册选它登录"
            } else {
                self.qrSaveMessage = "保存失败，请检查相册权限后重试"
            }
        }
    }
}

extension YuDiaoBiaoWebViewModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        // 新页面已经进来，旧的错误层清掉，别盖在正常页面上；
        // 显示 / 隐藏状态同步进新页面（JS 状态刚重置成默认隐藏）。
        errorMessage = nil
        applyBarsState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        errorMessage = nil
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        applyBarsState()
        checkLoginState()
        scheduleBlankCheck()
        // 扫码搜索切回手机版后等这次加载完再继续查找。
        if let pending = pendingScanReady {
            pendingScanReady = nil
            pending()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        isLoading = false
        errorMessage = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        isLoading = false
        errorMessage = error.localizedDescription
    }

    /// 网页进程被系统杀掉（内存紧张等）时页面会变白：自动重载
    /// 一次恢复，冷却期内再发生就弹错误层，不循环重载。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if Date().timeIntervalSince(lastAutoReload) > 30 {
            lastAutoReload = Date()
            reload()
        } else {
            isLoading = false
            errorMessage = "页面进程已结束，点重新加载恢复。"
        }
    }

    /// 导航策略：微信跳转 / 小程序中转一律拦；QQ 跳转照旧调起
    /// QQ；主框架跳到非腾讯域名先问用户。页面内部协议
    /// （jsbridge 等桥接、javascript）和非用户点击触发的未知
    /// scheme 静默拦下不弹窗——腾讯文档页面自己会发 jsbridge://
    /// 跟宿主通信，弹窗只会打扰看表；只有用户点出来的真外部
    /// 跳转才提示。返回 true 表示已处理，调用方 cancel。
    private func handleSpecialNavigation(_ url: URL, isMainFrame: Bool,
                                         navigationType: WKNavigationType) -> Bool {
        if url.scheme == "weixin" {
            // 微信登录不要跳出 App：跳出去授权完会在微信里打开文档，回不来。
            // 拦下后扫码页还留在网页里，扫码或保存二维码都能继续登录。
            return true
        }
        if url.host == "wxmpurl.cn" || url.host?.hasSuffix(".wxmpurl.cn") == true {
            // 微信小程序中转短链页，点进去就进了微信，回不来；拦下留在 App 里。
            return true
        }
        if let scheme = url.scheme, ["about", "blob", "data"].contains(scheme) {
            return false
        }
        if let scheme = url.scheme?.lowercased(),
           scheme == "javascript" || scheme.hasSuffix("bridge") {
            // jsbridge 等页面内部桥接协议：静默拦下，绝不弹窗。
            return true
        }
        if let scheme = url.scheme, ["mqq", "mqqapi", "tel", "mailto", "sms"].contains(scheme) {
            // 只认用户点击，页面自动触发的静默拦下。
            if navigationType == .linkActivated {
                UIApplication.shared.open(url)
            }
            return true
        }
        guard url.scheme == "http" || url.scheme == "https" else {
            if navigationType == .linkActivated {
                blockedMessage = "已拦下外部跳转（\(url.scheme ?? "未知")://），留在预调表里。"
            }
            return true
        }
        // 子框架（登录 iframe 等）不拦；主框架只放行腾讯系域名。
        // 后退 / 前进、重载当前页、用户刚确认的外链直接放行。
        if isMainFrame, !isAllowedHost(url),
           navigationType != .backForward,
           url != webView.url, url != approvedExternalURL {
            pendingExternalURL = url
            return true
        }
        if url == approvedExternalURL { approvedExternalURL = nil }
        return false
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.allow); return }
        // targetFrame 为 nil 是新窗口链接，按主框架处理（在本页打开）。
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if handleSpecialNavigation(url, isMainFrame: isMainFrame,
                                   navigationType: navigationAction.navigationType) {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame == nil {
            webView.load(URLRequest(url: url))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        if handleSpecialNavigation(url, isMainFrame: true,
                                   navigationType: navigationAction.navigationType) {
            return nil
        }
        if url.scheme == "http" || url.scheme == "https" {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}

struct DocWebView: UIViewRepresentable {
    @ObservedObject var model: YuDiaoBiaoWebViewModel

    func makeUIView(context: Context) -> WKWebView {
        model.webView.overrideUserInterfaceStyle = .light
        return model.webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.overrideUserInterfaceStyle != .light {
            uiView.overrideUserInterfaceStyle = .light
        }
    }
}

/// 常用字：反复要填的字（比如人名）。上面输入框里打字点“新建”
/// 加一个；点列表里一个就设成当前要粘的（打勾那个），编辑格子
/// 时点底栏“粘贴”把这个粘进编辑框；左滑可以删。
struct YuDiaoBiaoSettingsView: View {
    @ObservedObject var model: YuDiaoBiaoWebViewModel
    @State private var newPhrase = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("顶部微调") {
                    Stepper(value: $model.mobileTopOffset, in: -80...0, step: 5) {
                        Text("手机版顶部：\(Int(model.mobileTopOffset))")
                    }
                    Stepper(value: $model.desktopTopOffset, in: -80...0, step: 5) {
                        Text("电脑版顶部：\(Int(model.desktopTopOffset))")
                    }
                    Text("负数是往上贴，每次调 5pt，调完马上生效，存在手机里。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                Section("常用字") {
                    HStack {
                        TextField("输入常用字，比如名字", text: $newPhrase)
                            .textFieldStyle(.roundedBorder)
                        Button("新建") {
                            model.addCommonPhrase(newPhrase)
                            newPhrase = ""
                        }
                        .disabled(newPhrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    ForEach(model.commonPhrases, id: \.self) { phrase in
                        HStack {
                            Text(phrase)
                            Spacer()
                            if phrase == model.currentPhrase {
                                Image(systemName: "checkmark")
                                    .foregroundColor(.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            model.selectCommonPhrase(phrase)
                        }
                    }
                    .onDelete { model.deleteCommonPhrase(at: $0) }
                    Text("点一个设成要粘的，左滑可以删。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// Equatable 恒等：无外部参数，根视图状态变化不连带重算
/// 本模块 body（内部 @StateObject/@State 变化仍照常更新）；
/// 常驻结构与登录态不变。
struct YuDiaoBiaoContentView: View, Equatable {
    static func == (lhs: YuDiaoBiaoContentView, rhs: YuDiaoBiaoContentView) -> Bool { true }
    @StateObject private var model = YuDiaoBiaoWebViewModel()
    @State private var showDiagnose = false
    @State private var diagnoseText = ""
    /// 扫码搜索（1.7.55）：先自动打开 A 列筛选排序面板，再出
    /// 扫描界面，扫完回面板搜索框自动填 VIN 搜索；不打开电脑版。
    @State private var showingScanSearchScanner = false

    private func startScanSearch() {
        model.prepareScanSearch { showingScanSearchScanner = true }
    }
    @State private var showInvalidVinAlert = false

    /// 点底栏版本号，跑一次页面诊断（iframe 几个、“APP内打开”
    /// 在不在、顶栏行找没找到、底部按钮找到几个），弹出来看。
    private func runDiagnose() {
        model.webView.evaluateJavaScript("window.__ydbDiagnose && window.__ydbDiagnose()") { result, _ in
            if let s = result as? String, !s.isEmpty {
                diagnoseText = s
            } else {
                diagnoseText = "诊断没跑出来（页面还没加载完，或脚本没注入）"
            }
            showDiagnose = true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.barsVisible {
                titleBar
            }
            ZStack {
                DocWebView(model: model)
                    .ignoresSafeArea(edges: .bottom)
                    // 隐藏模式下网页顶栏往上贴：手机版和电脑版各用各的上移量。
                    // 键盘弹起正在编辑格子时放回 0，让顶上的确定/撤回能点着。
                    .padding(.top, model.barsVisible ? 0 : (model.isKeyboardVisible ? 0 : model.currentTopOffset))
                if model.showWeChatTip {
                    VStack {
                        weChatTipCard
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                        Spacer()
                    }
                } else if model.showMobileLoginTip {
                    VStack {
                        mobileLoginTipCard
                            .padding(.horizontal, 12)
                            .padding(.top, 8)
                        Spacer()
                    }
                }
                if !model.barsVisible {
                    VStack {
                        Spacer()
                        HStack(spacing: 10) {
                            Spacer()
                            Button("扫码搜索") { startScanSearch() }
                                .font(.subheadline)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                                .shadow(radius: 3)
                                .disabled(model.isScanSearching)
                            Button("显示") { model.setBarsVisible(true) }
                                .font(.subheadline)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                                .shadow(radius: 3)
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 28)
                    }
                }
                if model.isScanSearching {
                    ProgressView(model.scanSearchProgress)
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if let toast = model.scanSearchToast {
                    VStack {
                        Spacer()
                        Text(toast)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(
                                (toast.hasPrefix("找到") ? Color.green : Color.black)
                                    .opacity(0.88),
                                in: Capsule())
                            .padding(.horizontal, 24)
                            .padding(.bottom, 76)
                    }
                    .allowsHitTesting(false)
                }
                if model.isLoading {
                    ProgressView("正在打开文档…")
                        .padding()
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
                if let error = model.errorMessage {
                    VStack(spacing: 12) {
                        Text("文档没能打开")
                            .font(.headline)
                        Text(error)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重新加载") { model.reload() }
                            .buttonStyle(.borderedProminent)
                    }
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 24)
                }
            }
            // 裁掉隐藏模式下网页负上移溢出到主页窄条的部分，
            // 保证主页按钮常显可点，隐藏逻辑本身不变。
            .clipped()
            if model.barsVisible {
                bottomToolbar
            }
        }
        .alert("页面诊断", isPresented: $showDiagnose) {
            Button("好", role: .cancel) {}
        } message: {
            Text(diagnoseText)
        }
        .alert("粘贴没粘上", isPresented: Binding(
            get: { model.pasteDiagnose != nil },
            set: { if !$0 { model.pasteDiagnose = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.pasteDiagnose ?? "")
        }
        .alert("扫码搜索没定位到", isPresented: Binding(
            get: { model.scanSearchDiagnose != nil },
            set: { if !$0 { model.scanSearchDiagnose = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.scanSearchDiagnose ?? "")
        }
        .sheet(isPresented: Binding(
            get: { model.scanSearchResult != nil },
            set: { if !$0 { model.scanSearchResult = nil } }
        )) {
            VStack(alignment: .leading, spacing: 12) {
                Text("找到这辆车")
                    .font(.headline)
                ScrollView {
                    Text(model.scanSearchResult ?? "")
                        .font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                HStack(spacing: 12) {
                    Button("复制整行") {
                        UIPasteboard.general.string = model.scanSearchResult
                    }
                    .buttonStyle(.bordered)
                    Button("再扫一辆") {
                        model.scanSearchResult = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            startScanSearch()
                        }
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button("好") { model.scanSearchResult = nil }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .presentationDetents([.medium, .large])
        }
        .alert("不是完整车架号", isPresented: $showInvalidVinAlert) {
            Button("再扫一次") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    startScanSearch()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("扫到的内容校验位不对，不是完整车架号，请对准车架号二维码/条形码重扫。")
        }
        .fullScreenCover(isPresented: $showingScanSearchScanner) {
            // 复用上汽扫码页：只认 17 位 VIN；这里再把一道校验位，
            // 校验位不对不查找、提示重扫。
            ScannerView(
                onScan: { value, _ in
                    showingScanSearchScanner = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        if ScanRecord.isValidCheckDigit(value) {
                            model.searchScannedVin(value)
                        } else {
                            showInvalidVinAlert = true
                        }
                    }
                },
                onCancel: { showingScanSearchScanner = false }
            )
            .ignoresSafeArea()
        }
        .alert("要离开预调表吗？", isPresented: Binding(
            get: { model.pendingExternalURL != nil },
            set: { if !$0 { model.cancelOpenExternal() } }
        )) {
            Button("取消", role: .cancel) { model.cancelOpenExternal() }
            Button("打开") { model.confirmOpenExternal() }
        } message: {
            Text("这个链接不在腾讯文档里：\(model.pendingExternalURL?.host ?? "")。打开后点底栏后退可以回来。")
        }
        .alert("已拦下跳转", isPresented: Binding(
            get: { model.blockedMessage != nil },
            set: { if !$0 { model.blockedMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(model.blockedMessage ?? "")
        }
        .sheet(isPresented: $model.showSettings) {
            YuDiaoBiaoSettingsView(model: model)
        }
        // 预调表永远浅色，避免合并版深色 trait 让腾讯文档切深色模式。
        .preferredColorScheme(.light)
    }

    private var titleBar: some View {
        HStack {
            Spacer()
            Text("荣威预调表")
                .font(.headline)
            Spacer()
        }
        .frame(height: 36)
        .background(.ultraThinMaterial)
        .overlay(Divider(), alignment: .bottom)
    }

    private var bottomToolbar: some View {
        HStack(spacing: 10) {
            Button { model.webView.goBack() } label: {
                Image(systemName: "chevron.left")
            }
            .disabled(!model.canGoBack)
            Button { model.webView.goForward() } label: {
                Image(systemName: "chevron.right")
            }
            .disabled(!model.canGoForward)
            Spacer()
            Button { model.toggleUserAgent() } label: {
                Text(model.useDesktopUA ? "手机版" : "电脑版")
            }
            Button { model.reload() } label: {
                Image(systemName: "arrow.clockwise")
            }
            ShareLink(item: documentURL) {
                Image(systemName: "square.and.arrow.up")
            }
            Button("扫码搜索") { startScanSearch() }
                .disabled(model.isScanSearching)
            Button("粘贴") { model.pasteCurrentPhrase() }
            Button("设置") { model.showSettings = true }
            Button("隐藏") { model.setBarsVisible(false) }
            Text(appVersion)
                .font(.caption2)
                .foregroundColor(.secondary)
                .onTapGesture { runDiagnose() }
        }
        .font(.subheadline)
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(.ultraThinMaterial)
        .overlay(Divider(), alignment: .top)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    private var weChatTipCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("微信登录请扫码")
                    .font(.headline)
                Spacer()
                Button { model.dismissWeChatTip() } label: {
                    Image(systemName: "xmark")
                }
            }
            Text(model.barsVisible
                ? "微信登录只用扫码，不会跳到微信 App。用另一台手机的微信扫这个码，扫完直接在 App 里进文档。也可以保存二维码到相册，再到微信「扫一扫」→ 相册里选它；或点登录框里的“手机号”登录。登录后点底栏“手机版”切换回手机版编辑。"
                : "微信登录只用扫码，不会跳到微信 App。用另一台手机的微信扫这个码，扫完直接在 App 里进文档。也可以保存二维码到相册，再到微信「扫一扫」→ 相册里选它；或点登录框里的“手机号”登录。登录后点右下角“显示”，再点底栏“手机版”切换回手机版编辑。")
                .font(.subheadline)
                .foregroundColor(.secondary)
            HStack(spacing: 12) {
                Button("保存二维码到相册") { model.saveWeChatQRCode() }
                    .buttonStyle(.borderedProminent)
                Button("刷新二维码") { model.refreshWeChatQRCode() }
                    .buttonStyle(.bordered)
            }
            if let message = model.qrSaveMessage {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 4)
    }

    private var mobileLoginTipCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("手机版登录页没有二维码")
                    .font(.headline)
                Spacer()
                Button { model.dismissMobileLoginTip() } label: {
                    Image(systemName: "xmark")
                }
            }
            Text(model.barsVisible
                ? "这个页面是手机版登录，微信登录会跳到微信去。建议点“手机号”登录，或点底栏“电脑版”切换到电脑版扫码登录。"
                : "这个页面是手机版登录，微信登录会跳到微信去。建议点“手机号”登录，或先点右下角“显示”，再点底栏“电脑版”切换到电脑版扫码登录。")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(radius: 4)
    }
}
