import SwiftUI
import WebKit
import AVFoundation
import Vision
import UIKit
import Security


// MARK: - 账号密码本机存储（Keychain）

struct HongXunSavedCredential: Codable {
    var username: String
    var password: String
}

enum HongXunCredentialStore {
    private static let service = "com.shidongliang.hongxun.credentials"
    private static let account = "hongxun-login"

    static func load() -> HongXunSavedCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(HongXunSavedCredential.self, from: data)
    }

    @discardableResult
    static func save(_ credential: HongXunSavedCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var add = query
            attributes.forEach { add[$0.key] = $0.value }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// WKScriptMessageHandler 强引用代理，避免 webView 配置与 model 循环引用。
final class HongXunWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - 网页模型

final class HongXunWebViewModel: NSObject, ObservableObject {
    static let homeURL = URL(string: "https://www.hongxunyun.cn/wms-app/pages/login/index?redirect=%252Fpages%252Fhome%252Findex")!

    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var loadError: String?
    @Published var toast: String?
    @Published var toastIsSuccess = false
    @Published var pendingExternalURL: URL?
    /// 扫码页由 model 直接驱动：旧版靠 View 的 @State 闭包回调，
    /// 视图重建后闭包可能指向已失效的 State 存储，点了没反应。
    @Published var showingScanner = false
    /// 鸿讯点框检测显示（底部小条，不挡操作）：最近一次点按判定。
    @Published var vinTapDiag = "鸿讯检测：等待点 VIN 框（右半框扫码）"
    @Published var savedUsername: String?
    /// 扫码记录（只存本机 UserDefaults，不上传）：完整车架号、
    /// 后 6 位、时间、当时页面/功能、识别方式。最多保留 1000 条。
    struct ScanRecord: Codable, Identifiable {
        var id: UUID
        var vin: String
        var last6: String
        var date: Date
        var page: String
        var method: String
    }
    @Published var scanRecords: [ScanRecord] = {
        guard let data = UserDefaults.standard.data(forKey: "hongxun.scan.records"),
              let records = try? JSONDecoder().decode([ScanRecord].self, from: data)
        else { return [] }
        return records
    }()
    func saveScanRecords() {
        if scanRecords.count > 1000 { scanRecords = Array(scanRecords.prefix(1000)) }
        if let data = try? JSONEncoder().encode(scanRecords) {
            UserDefaults.standard.set(data, forKey: "hongxun.scan.records")
        }
    }
    func clearScanRecords() {
        scanRecords = []
        UserDefaults.standard.removeObject(forKey: "hongxun.scan.records")
        showToast("扫码记录已清空")
    }
    var scanRecordsExportText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return scanRecords.map {
            "\(fmt.string(from: $0.date))\t\($0.vin)\t后6位:\($0.last6)\t\($0.page)\t\($0.method)"
        }.joined(separator: "\n")
    }
    /// 正常扫码查库显示（1.7.52）：识别后查本地记录，有相同
    /// VIN 显示之前数据小卡片（非阻塞、8 秒自动消失、可关），
    /// 没有不显示。显示不拦截/不延迟填入确认流程。
    /// 只有手动打开扫描（工具条/右侧扫码按钮）才查库比对；
    /// 正常业务点框扫描不比对（Ws 修正）。
    var scanLookupOnNextScan = false
    @Published var scanLookupBanner: ScanVinLookupResult?
    private var scanLookupBannerTask: Task<Void, Never>?
    func showScanLookupBannerIfFound(_ result: ScanVinLookupResult) {
        scanLookupBannerTask?.cancel()
        guard result.totalCount > 0 else {
            scanLookupBanner = nil
            return
        }
        scanLookupBanner = result
        scanLookupBannerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            if !Task.isCancelled {
                await MainActor.run { self?.scanLookupBanner = nil }
            }
        }
    }
    func dismissScanLookupBanner() {
        scanLookupBannerTask?.cancel()
        scanLookupBannerTask = nil
        scanLookupBanner = nil
    }
    @Published var autoFillEnabled: Bool {
        didSet { UserDefaults.standard.set(autoFillEnabled, forKey: "hongxun.autofill.enabled") }
    }
    @Published var autoLoginEnabled: Bool {
        didSet { UserDefaults.standard.set(autoLoginEnabled, forKey: "hongxun.autologin.enabled") }
    }
    /// 点 VIN 输入框自动打开原生扫码（拦截键盘）；账号页可关。
    @Published var vinTapScanEnabled: Bool {
        didSet {
            UserDefaults.standard.set(vinTapScanEnabled, forKey: "hongxun.vintapscan.enabled")
            pushVinTapScanSetting()
        }
    }
    /// 鸿讯检测提示（底部小条）：默认关闭，账号页开关独立持久化。
    @Published var diagEnabled: Bool {
        didSet { UserDefaults.standard.set(diagEnabled, forKey: "hongxun.diag.enabled") }
    }
    /// VIN 框点击请求打开扫码的回调（HongXunContentView 设置）。
    var onRequestScan: (() -> Void)?
    /// 本次扫码是否由点 VIN 框触发（取消后下一次点框放行手输）。
    private var vinTapScanActive = false
    private var lastVinTapScanAt: Date?
    /// 原生侧硬抑制截止：只挡扫码页关闭动画的杂散点按（约 0.45 秒），
    /// 到期后真实点按立即放行（红框扫下一辆/左点填入），不再叠加数秒。
    private var vinTapSuppressUntil: Date?
    /// 软抑制截止：只挡合成/程序事件（页面自动聚焦、合成点击重开
    /// 网页慢扫码），不挡真实点按；页面跳转丢 JS 状态时靠它补回。
    private var vinTapSoftSuppressUntil: Date?
    /// 手动登录时捕获、等确认登录成功后再存 Keychain 的账号密码。
    /// 不弹保存确认（弹窗容易在页面跳转时被错过，导致每次重开都要手输）；
    /// 也不在点登录瞬间就存，避免把输错的密码存下来覆盖正确的。
    private var pendingCapturedCredential: HongXunSavedCredential?
    private var credentialSaveWatchTask: Task<Void, Never>?
    /// 自动登录防循环：上次自动点击登录的时间、在途标记与本次启动点击次数。
    /// 检测可以多次重试（SPA 渲染延迟），但真正点击登录最多 3 次，
    /// 避免保存的密码已失效时反复提交触发账号锁定。
    private var lastAutoLoginAttemptAt: Date?
    private var autoLoginAttemptInFlight = false
    private var autoLoginClickCount = 0
    private var autoFillRetryTask: Task<Void, Never>?
    private var lastCaptchaToastAt: Date?

    let webView: WKWebView
    private var toastTask: Task<Void, Never>?

    override init() {
        UserDefaults.standard.register(defaults: ["hongxun.autofill.enabled": true,
                                                  "hongxun.autologin.enabled": true,
                                                  "hongxun.vintapscan.enabled": true,
                                                  "hongxun.diag.enabled": false])
        autoFillEnabled = UserDefaults.standard.bool(forKey: "hongxun.autofill.enabled")
        autoLoginEnabled = UserDefaults.standard.bool(forKey: "hongxun.autologin.enabled")
        vinTapScanEnabled = UserDefaults.standard.bool(forKey: "hongxun.vintapscan.enabled")
        diagEnabled = UserDefaults.standard.bool(forKey: "hongxun.diag.enabled")
        savedUsername = HongXunCredentialStore.load()?.username
        let config = WKWebViewConfiguration()
        // 持久化数据存储（切勿改 nonPersistent）：Cookie / localStorage
        // 跨 App 退出保留，站点 session 还在时打开直接进首页；
        // App 退后台/终止前不清理任何网站数据。
        config.websiteDataStore = WKWebsiteDataStore.default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.addUserScript(
            WKUserScript(source: Self.hideSuccessToastScript,
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false))
        config.userContentController.addUserScript(
            WKUserScript(source: Self.credentialScript,
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false))
        config.userContentController.addUserScript(
            WKUserScript(source: Self.vinTapScript(
                            enabled: UserDefaults.standard.bool(forKey: "hongxun.vintapscan.enabled")),
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false))
        webView = WKWebView(frame: .zero, configuration: config)
        // 强制浅色白底：刚打开顶部不要黑底，立即生效。
        webView.overrideUserInterfaceStyle = .light
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        // 鸿讯网页字体偏大，整体缩小到 85% 显示（字体图标一起小一号）。
        webView.pageZoom = 1.0
        super.init()
        config.userContentController.add(HongXunWeakScriptMessageHandler(self), name: "hongxunCred")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // 1.7.40 分帧打开：挂载时不 load（建 WKWebView 与首次
        // load/WebContent 进程启动错开帧），等根视图激活本模块
        // 发 tabChanged 后再 load，避免点击同帧内存峰值闪退。
        NotificationCenter.default.addObserver(
            self, selector: #selector(hubTabChanged(_:)),
            name: Notification.Name("WorkHub.tabChanged"), object: nil)
        // 从后台回来时 session 可能已过期落回登录页，重新检测自动登录。
        NotificationCenter.default.addObserver(
            self, selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(keyboardWillShow),
            name: UIResponder.keyboardWillShowNotification, object: nil)
    }

    @objc private func keyboardWillShow() {
        // 键盘弹出时 WKWebView 会把页面上滚露出输入框，顶栏被状态栏挡住；
        // 动画后把滚动复位，顶栏保持原位。
        for delay in [0.05, 0.3, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.webView.scrollView.contentInset = .zero
                self.webView.scrollView.setContentOffset(.zero, animated: false)
            }
        }
    }

    @objc private func appDidBecomeActive() {
        scheduleAutoFillRetries()
        checkPendingCredentialSave()
    }

    private var didStartInitialLoad = false
    @objc private func hubTabChanged(_ note: Notification) {
        guard (note.userInfo?["index"] as? Int) == 3 else { return }
        startInitialLoadIfNeeded()
    }

    /// 首次激活才 load，且再错开一帧（激活帧先让 tabChanged
    /// 其它监听/起始帧提交）；只 load 一次，之后常驻不重载，
    /// 登录态与页面状态不变。
    private func startInitialLoadIfNeeded() {
        guard !didStartInitialLoad else { return }
        didStartInitialLoad = true
        DispatchQueue.main.async { [weak self] in
            self?.loadHome()
        }
    }

    func loadHome() {
        didStartInitialLoad = true
        loadError = nil
        webView.load(URLRequest(url: Self.homeURL))
    }

    func reload() {
        loadError = nil
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
    }

    func goBack() {
        if webView.canGoBack { webView.goBack() }
    }

    func showToast(_ text: String, success: Bool = false) {
        // 1.7.46：全部操作界面成功/填入/信息提示关闭；
        // 只保留必须核对的安全停住/失败警告。
        let keep = ["不一致","未自动确认","未成功","失败","请核对","请手动","没找到","没反应","请输入验证码","不自动填入","长按粘贴","长按输入框粘贴","正在打开页面","请稍候"]
        if success || !keep.contains(where: { text.contains($0) }) { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.toast = text
            self.toastIsSuccess = success
            self.toastTask?.cancel()
            self.toastTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled {
                    await MainActor.run { self?.toast = nil; self?.toastIsSuccess = false }
                }
            }
        }
    }

    /// 打开扫码前，先给当前聚焦的输入框打标记，扫完优先填回它。
    func markFocusedInput() {
        let js = """
        (function(){
          document.querySelectorAll('[data-vwms-target]').forEach(function(e){e.removeAttribute('data-vwms-target');});
          var a = document.activeElement;
          if (a && (a.tagName === 'INPUT' || a.tagName === 'TEXTAREA' || a.isContentEditable)) {
            a.setAttribute('data-vwms-target', '1');
            return 'marked';
          }
          return 'none';
        })()
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 保存一条扫码记录到本机：先取当前页面标题（功能名），
    /// 取不到记「未知页面」。与填入并行，不拖慢填入。
    private func recordScan(vin: String, last6: String, method: String) {
        let js = """
        (function(){
          var known = ['移车待检','入库任务','出库任务','入库','出库','库存查询','车辆查询'];
          function norm(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
          var dt = norm(document.title || '');
          if (known.indexOf(dt) >= 0) return dt;
          var topLimit = (window.innerHeight || 0) * 0.18;
          var els = document.querySelectorAll('div, span, p, h1, h2, h3, header, nav');
          for (var i = 0; i < els.length; i++) {
            var t = norm(els[i].innerText || els[i].textContent || '');
            if (known.indexOf(t) < 0) continue;
            var r = els[i].getBoundingClientRect();
            if (r.width > 0 && r.height > 0 && r.top >= 0 && r.top <= topLimit) return t;
          }
          var text = (document.body && document.body.innerText) || '';
          var names = ['移车待检','派车单号','电检库位','入库任务','出库任务','已组板','南京整车基地','尚界','库存查询','我的任务'];
          var n = 0;
          for (var j = 0; j < names.length; j++) if (text.indexOf(names[j]) >= 0) n++;
          if (n >= 3) return '主界面';
          return '';
        })()
        """
        // 先同步记下（页面名随后补）：紧接着扫码查库也能
        // 立刻查到本次，不等网页标题回读。
        let recordId = UUID()
        scanRecords.insert(
            ScanRecord(id: recordId, vin: vin, last6: last6,
                       date: Date(), page: "未知页面", method: method), at: 0)
        saveScanRecords()
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            DispatchQueue.main.async {
                guard let self,
                      let page = (result as? String).flatMap({ $0.isEmpty ? nil : $0 }),
                      let idx = self.scanRecords.firstIndex(where: { $0.id == recordId })
                else { return }
                self.scanRecords[idx].page = page
                self.saveScanRecords()
            }
        }
    }

    /// 把扫码结果填入网页输入框：优先 placeholder 含 VIN 的输入框
    /// （操作页形态：VIN 标签 +「请输入VIN」输入框 + 扫码图标），
    /// 其次扫码前聚焦的、当前聚焦的，再找第一个可见文本输入框。
    /// 填入后触发 input/change、Enter 按键、blur，促使页面自动查询加载；
    /// 之后轮询约 3 秒，页面出现文字恰为「确认」的按钮时自动点一次
    /// （Ws 要求扫完自动点确认）；只点「确认」，不点提交/保存/入库等。
    /// 鸿讯物流要全部车架号：完整填入，剪贴板也是完整的。
    func fillScannedValue(_ rawValue: String, method: String = "条码") {
        // 1.7.52：撤销 1.7.51 扫码查重弹框拦截。正常扫码
        // 识别后先查本地记录（必须在记本次记录之前查，免得
        // 把本次算进去）：有相同 VIN 显示之前数据小卡片，
        // 没有不显示；显示非阻塞，紧接着照常填完整 VIN/
        // 搜索/确认，不拦截、不延迟。查库本身不新增记录，
        // 正常流程该记的记录照常记（下面 recordScan）。
        var trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // 17 位 VIN 字符集（无 I/O/Q）统一大写再填/复制/记录，
        // 小写条码内容不原样进表单；非 VIN 码不改动。
        if trimmed.count == 17,
           trimmed.uppercased().allSatisfy({ "ABCDEFGHJKLMNPRSTUVWXYZ0123456789".contains($0) }) {
            trimmed = trimmed.uppercased()
        }
        // 1.7.55：查库只算结果（记本次记录之前算，免得算进
        // 之前数据），先派发填入+自动搜索/Enter/确认，再显示
        // 查库卡片/记记录/复制——查库分支永不延迟或吞掉确认。
        var lookupResult: ScanVinLookupResult?
        if scanLookupOnNextScan {
            lookupResult = ScanVinLookup.lookup(
                scannedValue: rawValue, currentSource: "鸿讯物流",
                currentRecords: scanRecords.map {
                    (id: $0.id, vin: $0.vin, page: $0.page,
                     method: $0.method, date: $0.date)
                })
        }
        scanLookupOnNextScan = false
        performFillScannedValue(trimmed)
        if let lookupResult { showScanLookupBannerIfFound(lookupResult) }
        recordScan(vin: trimmed, last6: String(trimmed.suffix(6)), method: method)
        UIPasteboard.general.string = trimmed
    }

    /// 扫码回填：真实编辑 insertText + uni 组件 detail 事件（与点框
    /// 自动填 fillInto 同逻辑），成功才登记 window 级去重供 tap 脚本共享；
    /// 「确认」只点填入后新出现的可见确认（填入前已有集合排除），
    /// 连扫以 window.__vwmsFillToken 递增作废旧轮询。填入后自动
    /// 点同行「搜索」一次（无按钮的搜索/查询框发 Enter），再等
    /// 新确认；不点提交/保存。鸿讯填全部车架号。
    private func performFillScannedValue(_ value: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8) else {
            showToast("已复制 \(value)，长按输入框粘贴")
            return
        }
        let js = """
          var v = \(json)[0];
          window.__vwmsFillToken = (window.__vwmsFillToken || 0) + 1;
          var myFillToken = window.__vwmsFillToken;
          // 只续软抑制不重叠硬抑制：硬抑制已在扫码成功时起算，
          // 真实点按约 450ms 后放行，不被回填开始再推迟。
          if (window.__vwmsVinTapSuppress) window.__vwmsVinTapSuppress(8000, 0);
          function docs(root, out){
            out.push(root);
            try {
              var frames = root.querySelectorAll('iframe');
              for (var i = 0; i < frames.length; i++) {
                try { if (frames[i].contentDocument) docs(frames[i].contentDocument, out); } catch(e) {}
              }
            } catch(e) {}
            return out;
          }
          function usable(el){
            if (!el) return false;
            if (el.disabled || el.readOnly) return false;
            var tag = el.tagName;
            if (tag === 'INPUT') {
              var t = (el.type || 'text').toLowerCase();
              if (['hidden','checkbox','radio','file','submit','button','reset','image','password'].indexOf(t) >= 0) return false;
            } else if (tag !== 'TEXTAREA' && !el.isContentEditable) {
              return false;
            }
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) return false;
            var s = el.ownerDocument.defaultView.getComputedStyle(el);
            if (s.display === 'none' || s.visibility === 'hidden') return false;
            return true;
          }
          var allDocs = docs(document, []);
          // 入库确认弹窗守卫（1.7.44，只改鸿讯）：弹窗可见时
          // （入库确认+实际库位+确认入库同屏）禁止再填 VIN、
          // 禁止自动搜索/点确认，只让选库位+手动确认入库；
          // 弹窗外入库任务页原自动填+搜索不变。
          // 1.7.55 真可见判定：祖先 opacity/display/visibility
          // 与视口相交都查。uni-popup 预渲染在 DOM 里时子元素
          // 自身尺寸/opacity 正常、父级透明或移出视口，旧判定
          // 误报弹窗已开，填入后在发 Enter 前 return 'popup'
          // 把自动确认吞掉；真弹窗三项都在视口内照常拦截。
          function trulyVisible(el){
            var r=el.getBoundingClientRect();
            if (r.width<=0||r.height<=0) return false;
            var view=el.ownerDocument.defaultView||window;
            if (r.bottom<=0||r.right<=0||r.top>=(view.innerHeight||0)
                ||r.left>=(view.innerWidth||0)) return false;
            var cur=el;
            for (var up=0; up<12 && cur; up++) {
              var st=view.getComputedStyle(cur);
              if (st.display==='none'||st.visibility==='hidden'
                  ||st.opacity==='0') return false;
              cur=cur.parentElement;
            }
            return true;
          }
          function isInboundConfirmPopupOpen(){
            var hasTitle=false, hasLoc=false, hasBtn=false;
            for (var d=0; d<allDocs.length; d++) {
              var els=allDocs[d].querySelectorAll('div, span, p, button, a, uni-button, label');
              for (var i=0;i<els.length;i++) {
                var t=((els[i].innerText||els[i].textContent||'')+'').replace(/\\s+/g,'');
                if (t!=='入库确认' && t!=='实际库位' && t!=='确认入库') continue;
                if (!trulyVisible(els[i])) continue;
                if (t==='入库确认') hasTitle=true;
                if (t==='实际库位') hasLoc=true;
                if (t==='确认入库') hasBtn=true;
              }
            }
            return hasTitle && hasLoc && hasBtn;
          }
          if (isInboundConfirmPopupOpen()) return 'popupblocked';
          function hintText(node){
            if (!node || !node.getAttribute) return '';
            var t = '';
            ['placeholder','aria-label','name','id','title','data-placeholder'].forEach(function(a){
              t += ' ' + (node.getAttribute(a) || '');
            });
            return t;
          }
          function hasNonVinHint(t){
            return /实际库区|实际库道|实际库位|目的库区|目的库道|目的库位|电检库位|库区|库道|库位/.test(t || '');
          }
          // 下拉/选择器（1.7.42，只改鸿讯）：uni-picker/uni-data-select/
          // select/role=combobox/「请选择」占位等是点按展开选项的控件，
          // 不是可扫可填的文本框——入库确认弹窗「实际库位」即此类，
          // 旧逻辑只认 input/textarea 且精确标签表漏「实际库位」，
          // 多框弹窗容器里判定中断，导致误开扫描/误填。永不作回填目标。
          function isPickerField(el){
            var cur = el;
            for (var depth = 0; depth < 5 && cur; depth++) {
              var tag = (cur.tagName || '').toUpperCase();
              if (tag === 'SELECT' || tag === 'UNI-PICKER'
                  || tag === 'UNI-DATA-SELECT' || tag === 'UNI-COMBOX') return true;
              var role = ((cur.getAttribute && cur.getAttribute('role')) || '').toLowerCase();
              if (role === 'combobox' || role === 'listbox') return true;
              if (((cur.getAttribute && cur.getAttribute('aria-haspopup')) || '') === 'listbox') return true;
              var cls = (((cur.className || '') + '') + ' ' + (cur.id || '')).toLowerCase();
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              if (r && r.height > 0 && r.height <= 120
                  && /(picker|dropdown|cascader|data-select|uni-select|combobox)/.test(cls)) return true;
              if (hintText(cur).indexOf('请选择') >= 0) return true;
              var txt = (r && r.height > 0 && r.height <= 90)
                ? ((cur.innerText || cur.textContent || '') + '').replace(/\\s+/g, '') : '';
              if (txt.length > 0 && txt.length <= 30 && txt.indexOf('请选择') >= 0) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          // 祖先容器里可见输入框个数（hidden 不算）：标签只在同容器
          // 只有一个输入框时才归属该框，多框表单容器的文字不串行。
          function containerInputCount(cur){
            if (!cur.querySelectorAll) return 99;
            var list = cur.querySelectorAll('input, textarea'), n = 0;
            for (var i = 0; i < list.length; i++) {
              if ((list[i].type || '').toLowerCase() !== 'hidden') n++;
            }
            return n;
          }
          // 多框容器里按距输入框中心最近的精确标签归属：
          // 1=库位类 2=扫VIN码 3=VIN码/车架号，0=无近标签。
          function nearestLabelKind(el, root){
            var er = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
            if (!er || er.height <= 0 || !root.querySelectorAll) return 0;
            var cy = (er.top + er.bottom) / 2;
            var nonVinWords = ['实际库区','实际库道','实际库位','目的库区','目的库道','目的库位','电检库位','推荐库位','当前库位','库区','库道','库位'];
            var vinWords = ['VIN码','车架号','VIN'];
            var els = root.querySelectorAll('div, span, label, p');
            var best = 1e9, kind = 0;
            for (var i = 0; i < els.length; i++) {
              var lt = ((els[i].textContent || '') + '')
                .replace(/\\s+/g, '').replace(/^\\*/, '').replace(/[:：]$/, '');
              var k = 0;
              if (lt === '扫VIN码') k = 2;
              else if (nonVinWords.indexOf(lt) >= 0 || (lt.length <= 8 && /(库区|库道|库位)$/.test(lt))) k = 1;
              else if (vinWords.indexOf(lt.toUpperCase()) >= 0) k = 3;
              if (!k) continue;
              var lr = els[i].getBoundingClientRect();
              if (lr.height <= 0) continue;
              var dist = Math.abs((lr.top + lr.bottom) / 2 - cy);
              if (dist < best) { best = dist; kind = k; }
            }
            return best < 40 ? kind : 0;
          }
          // 库位类框排除（优先级最高）：自身提示含库区/库道/库位，
          // 或单输入框容器（同行标签/占位文字）含目的库位/电检库位等，
          // 即使同表单别处有 VIN 字样也不填车架号进去。
          function isNonVinField(el){
            if (!el) return true;
            if (isPickerField(el)) return true;
            if (hasNonVinHint(hintText(el))) return true;
            var cur = el.parentElement;
            for (var depth = 0; depth < 6 && cur; depth++) {
              // 单行容器（弹窗实际库位行等）：行高/文长受限且含库位
              // 类文字、无 VIN/车架号时归属本行，不因弹窗多框中断。
              var rr = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              var rtxt = (rr && rr.height > 0 && rr.height <= 72)
                ? ((cur.innerText || cur.textContent || '') + '').trim() : '';
              if (rtxt.length > 0 && rtxt.length <= 60 && hasNonVinHint(rtxt)
                  && rtxt.toUpperCase().indexOf('VIN') < 0
                  && rtxt.indexOf('车架号') < 0) return true;
              if (containerInputCount(cur) !== 1) { if (nearestLabelKind(el, cur) === 1) return true; break; }
              if (hasNonVinHint(hintText(cur))) return true;
              var phEl = cur.querySelector ? cur.querySelector(
                '.uni-input-placeholder, [class*="placeholder"]') : null;
              var phText = phEl ? ((phEl.innerText || phEl.textContent || '') + '') : '';
              if (phText && hasNonVinHint(phText)) return true;
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              var txt = (r && r.height > 0 && r.height <= 160)
                ? ((cur.innerText || cur.textContent || '') + '').trim() : '';
              if (txt.length <= 80 && hasNonVinHint(txt)) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          function isVinField(el){
            if (!el || isNonVinField(el)) return false;
            if (hintText(el).toUpperCase().indexOf('VIN') >= 0) return true;
            var cur = el.parentElement;
            for (var depth = 0; depth < 6 && cur; depth++) {
              if (containerInputCount(cur) !== 1) { var lk = nearestLabelKind(el, cur); if (lk === 2 || lk === 3) return true; break; }
              if (hintText(cur).toUpperCase().indexOf('VIN') >= 0) return true;
              var phEl = cur.querySelector ? cur.querySelector(
                '.uni-input-placeholder, [class*="placeholder"]') : null;
              var phText = phEl ? ((phEl.innerText || phEl.textContent || '') + '') : '';
              if (phText.toUpperCase().indexOf('VIN') >= 0) return true;
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              var txt = (r && r.height > 0 && r.height <= 160)
                ? ((cur.innerText || cur.textContent || '') + '').trim() : '';
              if (txt.length <= 80 && (txt.toUpperCase().indexOf('VIN') >= 0
                  || txt.indexOf('车架号') >= 0)) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          function isLoginField(el){
            if (!el) return false;
            if ((el.type || '').toLowerCase() === 'password') return true;
            var ac = ((el.getAttribute && el.getAttribute('autocomplete')) || '').toLowerCase();
            if (['username','current-password','new-password','one-time-code'].indexOf(ac) >= 0) return true;
            var loginRe = /账号|账户|用户名|手机号|手机号码|密码|验证码|校验码|登录|登陆|USERNAME|PASSWORD|CAPTCHA|ACCOUNT|MOBILE/i;
            if (loginRe.test(hintText(el))) return true;
            var pw = document.querySelectorAll('input[type="password"]');
            for (var pi = 0; pi < pw.length; pi++) {
              var pr = pw[pi].getBoundingClientRect();
              if (pr.width > 0 && pr.height > 0) return true;
            }
            return false;
          }
          var target = null;
          // 扫码前明确聚焦并标记的框优先（用户指哪填哪），库位框除外。
          for (var d = 0; d < allDocs.length && !target; d++) {
            var marked = allDocs[d].querySelector('[data-vwms-target]');
            if (marked && usable(marked) && !isNonVinField(marked) && !isLoginField(marked)) target = marked;
            else if (marked) marked.removeAttribute('data-vwms-target');
          }
          // 其次 placeholder/同行标签含 VIN 的输入框（操作页 VIN 框）。
          for (var d0 = 0; d0 < allDocs.length && !target; d0++) {
            var vinList = allDocs[d0].querySelectorAll('input, textarea');
            for (var vi = 0; vi < vinList.length; vi++) {
              if (usable(vinList[vi]) && isVinField(vinList[vi]) && !isLoginField(vinList[vi])) { target = vinList[vi]; break; }
            }
          }
          if (!target) {
            for (var d2 = 0; d2 < allDocs.length && !target; d2++) {
              var a = allDocs[d2].activeElement;
              if (usable(a) && !isNonVinField(a) && !isLoginField(a)) target = a;
            }
          }
          if (!target) {
            // 兜底只认全页唯一可用非库位框；多框时不猜第一个，
            // 宁可报 nofield 让用户长按粘贴，也不填错框。
            var generic = [];
            for (var d3 = 0; d3 < allDocs.length; d3++) {
              var list = allDocs[d3].querySelectorAll('input, textarea, [contenteditable="true"]');
              for (var i = 0; i < list.length; i++) {
                if (usable(list[i]) && !isNonVinField(list[i]) && !isLoginField(list[i])) generic.push(list[i]);
              }
            }
            if (generic.length === 1) target = generic[0];
          }
          if (!target) return 'nofield';
          function sleep(ms){ return new Promise(function(r){ setTimeout(r, ms); }); }
          function normText(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
          // 当前可见的「确认」元素集合；填入前先记下，轮询只点新出现的，
          // 页面原有确认按钮（常驻/旧弹窗）不误点。只认文字恰为确认。
          function visibleConfirms(){
            var out = [];
            for (var d = 0; d < allDocs.length; d++) {
              var els = allDocs[d].querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span');
              for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el.disabled) continue;
                var text = normText(el.innerText || el.textContent || el.value || '');
                if (text !== '确认') continue;
                var r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0) continue;
                var st = el.ownerDocument.defaultView.getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') continue;
                out.push(el);
              }
            }
            return out;
          }
          // 位置/文本签名（同步上汽做法）：填入前已有确认即使被
          // SPA 重渲染换掉元素，只要位置尺寸文本签名未变就不点；
          // 只点填入后新出现且签名变化的确认。
          function confirmSig(el){
            var r = el.getBoundingClientRect();
            return normText(el.innerText || el.textContent || el.value || '')
              + '|' + Math.round(r.left / 4) + ',' + Math.round(r.top / 4) + ','
              + Math.round(r.width / 4) + ',' + Math.round(r.height / 4);
          }
          var preExistingConfirms = visibleConfirms();
          var preConfirmSigs = preExistingConfirms.map(confirmSig);
          var startHref = location.href;
          function confirmRelated(el){
            var node = el;
            for (var up = 0; up < 6 && node; up++) {
              var t = normText(node.innerText || node.textContent || '');
              if (t.length <= 300 && /失败|错误|异常|过期|删除|不存在|无权限/.test(t)) return false;
              if (t.indexOf(v) >= 0) return true;
              if (t.length <= 300 && (t.indexOf('VIN') >= 0 || t.indexOf('车架号') >= 0)) return true;
              node = node.parentElement;
            }
            return false;
          }
          function newConfirmButton(){
            var best = null, bestArea = 0;
            var now = visibleConfirms();
            for (var i = 0; i < now.length; i++) {
              if (preExistingConfirms.indexOf(now[i]) >= 0) continue;
              if (preConfirmSigs.indexOf(confirmSig(now[i])) >= 0) continue;
              if (!confirmRelated(now[i])) continue;
              var r = now[i].getBoundingClientRect();
              var area = r.width * r.height;
              if (!best || area < bestArea) { best = now[i]; bestArea = area; }
            }
            return best;
          }
          function tapEl(el){
            var r = el.getBoundingClientRect();
            var x = r.left + r.width / 2, y = r.top + r.height / 2;
            var win = el.ownerDocument.defaultView || window;
            ['click'].forEach(function(type){
              var ev = null;
              try {
                if (type.indexOf('pointer') === 0 && win.PointerEvent) {
                  ev = new win.PointerEvent(type, {bubbles:true, cancelable:true, composed:true,
                    clientX:x, clientY:y, pointerId:1, pointerType:'touch', isPrimary:true});
                } else if (win.MouseEvent) {
                  ev = new win.MouseEvent(type, {bubbles:true, cancelable:true, composed:true,
                    clientX:x, clientY:y, button:0, buttons:1, view:win});
                }
              } catch(e) { ev = null; }
              if (!ev) {
                ev = el.ownerDocument.createEvent('Event');
                ev.initEvent(type, true, true);
              }
              try { el.dispatchEvent(ev); } catch(e) {}
            });
          }
          // 同行「搜索」按钮（截图形态：搜索框右侧红字搜索）：
          // 只认文字恰为搜索、与输入框同行（中心线接近）、在框
          // 右侧不远处的最小可见元素；不点提交/保存等其它按钮。
          function findSearchButton(){
            var tr = target.getBoundingClientRect();
            if (!tr || tr.width <= 0 || tr.height <= 0) return null;
            var tcy = (tr.top + tr.bottom) / 2;
            var els = target.ownerDocument.querySelectorAll(
              'button, a, [role="button"], input[type="button"], input[type="submit"], div, span, uni-button');
            var best = null, bestScore = 99, bestArea = 0;
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              if (el === target || el.disabled) continue;
              var txt = normText(el.innerText || el.textContent || el.value || '');
              if (txt !== '搜索' && txt !== '查询') continue;
              var r = el.getBoundingClientRect();
              if (r.width <= 0 || r.height <= 0 || r.width > 200 || r.height > 90) continue;
              var st = el.ownerDocument.defaultView.getComputedStyle(el);
              if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') continue;
              var score = 99;
              // 同行右侧优先（搜索框形态），搜索优先于查询。
              if (Math.abs((r.top + r.bottom) / 2 - tcy) <= Math.max(26, tr.height * 0.7)
                  && r.left >= tr.right - 8 && r.left - tr.right <= 200) {
                score = txt === '搜索' ? 0 : 1;
              } else {
                // 其它页面：同单输入框容器内的搜索/查询按钮兜底
                // （按钮在框下方等），多框容器不猜，防点错查询。
                var cur = target.parentElement;
                for (var depth = 0; depth < 5 && cur; depth++) {
                  var cr = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
                  if (cr && cr.height > 0 && cr.height <= 260
                      && containerInputCount(cur) === 1 && cur.contains(el)) {
                    score = txt === '搜索' ? 2 : 3;
                    break;
                  }
                  cur = cur.parentElement;
                }
              }
              if (score >= 99) continue;
              var area = r.width * r.height;
              if (!best || score < bestScore || (score === bestScore && area < bestArea)) {
                best = el; bestScore = score; bestArea = area;
              }
            }
            return best;
          }
          // 无搜索按钮时发 Enter/confirm 的条件（1.7.41 扩大，
          // 只改鸿讯）：①搜索/查询形态框；②页面标题/正文顶部
          // 为入库任务/出库任务（截图页只有一个全宽框、框内
          // 右侧扫码图标、无搜索按钮、提示不含搜索/查询，
          // 旧条件两样都不中，填完停住不自动确认/搜索）；
          // ③结构判定：全页只有一个可见可用输入框、填入完整
          // 17 位 VIN、且无可见提交/保存/确认动作按钮。
          // 操作页如移车待检多框/有保存，三条都不中，不发
          // Enter，不重复提交。
          function isSearchLikeBox(){
            if ((target.type || '').toLowerCase() === 'search') return true;
            var t = hintText(target);
            if (/搜索|查询/.test(t)) return true;
            var cur = target.parentElement;
            for (var depth = 0; depth < 4 && cur; depth++) {
              if (/搜索|查询/.test(hintText(cur))) return true;
              var phEl = cur.querySelector ? cur.querySelector(
                '.uni-input-placeholder, [class*="placeholder"]') : null;
              var phText = phEl ? ((phEl.innerText || phEl.textContent || '') + '') : '';
              if (/搜索|查询/.test(phText)) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          function isTaskTitlePage(){
            var doc = target.ownerDocument || document;
            var dt = normText(doc.title || '');
            if (dt.indexOf('入库任务') >= 0 || dt.indexOf('出库任务') >= 0) return true;
            var view = doc.defaultView || window;
            // 1.7.55：标题带数量/后缀（如「入库任务(3)」）旧
            // 精确相等认不出、Enter 不发；顶部短文本含任务名
            // 即认，范围放宽到顶部 30%。
            var topLimit = (view.innerHeight || 0) * 0.30;
            var els = doc.querySelectorAll('div, span, p, h1, h2, h3, header, nav');
            for (var i = 0; i < els.length; i++) {
              var t = normText(els[i].innerText || els[i].textContent || '');
              if (t.length > 16 || (t.indexOf('入库任务') < 0
                  && t.indexOf('出库任务') < 0)) continue;
              var r = els[i].getBoundingClientRect();
              if (r.width > 0 && r.height > 0 && r.top >= 0 && r.top <= topLimit) return true;
            }
            return false;
          }
          function hasVisibleActionButton(){
            for (var d = 0; d < allDocs.length; d++) {
              var els = allDocs[d].querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span, uni-button');
              for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el.disabled) continue;
                var txt = normText(el.innerText || el.textContent || el.value || '');
                if (txt !== '提交' && txt !== '保存' && txt !== '确认') continue;
                var r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0) continue;
                var st = el.ownerDocument.defaultView.getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') continue;
                return true;
              }
            }
            return false;
          }
          function isOnlyUsableInput(){
            var n = 0;
            for (var d = 0; d < allDocs.length; d++) {
              var list = allDocs[d].querySelectorAll(
                'input, textarea, [contenteditable="true"]');
              for (var i = 0; i < list.length; i++) {
                if (usable(list[i])) { n++; if (n > 1) return false; }
              }
            }
            return n === 1;
          }
          function hasVisibleSubmitSave(){
            for (var d = 0; d < allDocs.length; d++) {
              var els = allDocs[d].querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span, uni-button');
              for (var i = 0; i < els.length; i++) {
                if (els[i].disabled) continue;
                var txt = normText(els[i].innerText || els[i].textContent || els[i].value || '');
                if (txt !== '提交' && txt !== '保存') continue;
                if (trulyVisible(els[i])) return true;
              }
            }
            return false;
          }
          function shouldDispatchEnter(){
            if (isSearchLikeBox()) return true;
            if (isTaskTitlePage()) return true;
            if (!/^[A-HJ-NPR-Z0-9]{17}$/.test((v || '').toUpperCase())) return false;
            if (isOnlyUsableInput() && !hasVisibleActionButton()) return true;
            // 1.7.55：完整 VIN 填进 VIN 框、无搜索按钮（调用处
            // 已确认）且页上无提交/保存时发 Enter 一次——入库
            // 任务页标题认不出/另有筛选框/列表确认按钮时旧三条
            // 全不中、填完停住。移车待检有保存、操作页有提交，
            // 仍不发；入库确认弹窗守卫在调用前已拦截。
            return isVinField(target) && !hasVisibleSubmitSave();
          }
          function dispatchEnterOnce(){
            // 填入后框已 blur：先以 inputmode=none 重新 focus
            // （不弹键盘；程序聚焦标记防软抑制 focusin 立即
            // 失焦），再发 keydown/keypress/keyup。KeyboardEvent
            // 构造器传 keyCode 在 WebKit 可能仍为 0，用
            // defineProperty 强制 keyCode/which=13，uni @confirm
            // 判 keyCode 时也收得到。confirm 对输入框本身及其
            // 父级各派发一次冒泡事件，最后 blur 恢复 inputmode。
            // 只发一轮，去重与新确认轮询沿用外层逻辑。
            var oldIM = target.getAttribute('inputmode');
            try { target.setAttribute('inputmode','none'); } catch(e) {}
            window.__vwmsProgramFocus = true;
            if (win !== window) win.__vwmsProgramFocus = true;
            try { target.focus(); } catch(e) {}
            window.__vwmsProgramFocus = false;
            if (win !== window) win.__vwmsProgramFocus = false;
            ['keydown','keypress','keyup'].forEach(function(type){
              var ev = null;
              try {
                ev = new win.KeyboardEvent(type, {bubbles:true, cancelable:true,
                  key:'Enter', code:'Enter', keyCode:13, which:13});
              } catch(e) { ev = null; }
              if (!ev) { ev = target.ownerDocument.createEvent('Event'); ev.initEvent(type, true, true); }
              try { Object.defineProperty(ev, 'keyCode', {get:function(){ return 13; }}); } catch(e) {}
              try { Object.defineProperty(ev, 'which', {get:function(){ return 13; }}); } catch(e) {}
              try { target.dispatchEvent(ev); } catch(e) {}
            });
            try { target.dispatchEvent(
              new win.CustomEvent('confirm', {bubbles:true, detail:{value:v}})); } catch(e) {}
            if (target.parentElement) {
              try { target.parentElement.dispatchEvent(
                new win.CustomEvent('confirm', {bubbles:true, detail:{value:v}})); } catch(e) {}
            }
            try { target.blur(); } catch(e) {}
            try { if (oldIM === null) target.removeAttribute('inputmode'); else target.setAttribute('inputmode', oldIM); } catch(e) {}
          }
          // 真实编辑插入（同 fillInto）：uni-app/Vue 表单模型靠浏览器
          // 编辑事件更新，直接改 value 只改显示、模型为空，保存转圈。
          var win = target.ownerDocument.defaultView || window;
          var filled = false;
          function normVal(s){ return ((s || '') + '').replace(/\\s+/g, '').toUpperCase(); }
          // 程序聚焦标记：软抑制的 focusin 拦截只挡页面自动聚焦，
          // 不挡本次回填自己的 focus（否则 insertText 落在失焦框上）。
          window.__vwmsProgramFocus = true;
          if (win !== window) win.__vwmsProgramFocus = true;
          var __oldIM = target.getAttribute('inputmode'); try { target.setAttribute('inputmode','none'); } catch(e) {}
          try { target.focus(); } catch(e) {}
          window.__vwmsProgramFocus = false;
          if (win !== window) win.__vwmsProgramFocus = false;
          if (target.isContentEditable) {
            var okEdit = false;
            try {
              target.ownerDocument.execCommand('selectAll', false, null);
              okEdit = target.ownerDocument.execCommand('insertText', false, v);
            } catch(e) {}
            if (!okEdit || normVal(target.textContent) !== normVal(v)) target.textContent = v;
            filled = (normVal(target.textContent) === normVal(v));
          } else if (normVal(target.value) === normVal(v)) {
            filled = true;
          } else {
            var ok = false;
            try { target.select(); } catch(e) {}
            try { ok = target.ownerDocument.execCommand('insertText', false, v); } catch(e) {}
            if (!ok || normVal(target.value) !== normVal(v)) {
              var proto = target.tagName === 'TEXTAREA' ? win.HTMLTextAreaElement.prototype : win.HTMLInputElement.prototype;
              var setter = Object.getOwnPropertyDescriptor(proto, 'value');
              if (target._valueTracker) { try { target._valueTracker.setValue(''); } catch(e) {} }
              if (setter && setter.set) setter.set.call(target, v); else target.value = v;
              try { target.dispatchEvent(new win.InputEvent('input', {bubbles:true, inputType:'insertText', data:v})); }
              catch(e) { target.dispatchEvent(new win.Event('input', {bubbles:true})); }
            }
            filled = (normVal(target.value) === normVal(v));
          }
          if (filled && /^[A-HJ-NPR-Z0-9]{17}$/.test(v)) {
            window.__vwmsLastVin = v;
            window.__vwmsLastVinAt = Date.now();
            if (win !== window) { win.__vwmsLastVin = v; win.__vwmsLastVinAt = window.__vwmsLastVinAt; }
          }
          // 登记本次尝试（成败都记）：失败后同一次点按的后续事件
          // 不反复 insertText，tap 脚本据此放行手动输入；成功才
          // 另登记去重，与 tap 脚本 window 级共享。
          window.__vwmsLastFillAttemptAt = Date.now();
          window.__vwmsLastFillAttemptVin = v;
          window.__vwmsLastFillAttemptEl = target;
          window.__vwmsLastFillAttemptOk = filled;
          if (win !== window) {
            win.__vwmsLastFillAttemptAt = window.__vwmsLastFillAttemptAt;
            win.__vwmsLastFillAttemptVin = v;
            win.__vwmsLastFillAttemptEl = target;
            win.__vwmsLastFillAttemptOk = filled;
          }
          if (filled) {
            window.__vwmsLastAutoFillAt = Date.now();
            window.__vwmsLastAutoFillVin = v;
            window.__vwmsLastAutoFillEl = target;
            if (win !== window) {
              win.__vwmsLastAutoFillAt = window.__vwmsLastAutoFillAt;
              win.__vwmsLastAutoFillVin = v;
              win.__vwmsLastAutoFillEl = target;
            }
          }
          // uni-input 组件层事件（detail.value）：填入失败不发，
          // 免得显示没值、模型却被写成 VIN。
          // uni 组件事件只发一层 input（detail.value）；change/Enter/
          // 自定义 blur 多处提交会重复，全部去掉。
          var cur = filled ? target.parentElement : null;
          if (cur) {
            try { cur.dispatchEvent(new win.CustomEvent('input', {bubbles:true, detail:{value:v}})); } catch(e) {}
          }
          try { target.blur(); } catch(e) {}
          try { if (__oldIM === null) target.removeAttribute('inputmode'); else target.setAttribute('inputmode', __oldIM); } catch(e) {}
          target.removeAttribute('data-vwms-target');
          if (!filled) return 'fillfailed';
          // 填入后自动搜索一次（鸿讯搜索框右侧「搜索」）：等模型
          // 更新一拍再点同行搜索按钮；无按钮时按 shouldDispatchEnter
          // 扩大条件（搜索/查询形态、入库/出库任务页、单框完整
          // VIN 无动作按钮）发一轮 Enter/confirm。去重：同框同
          // VIN 2.5 秒内只搜一次，连扫新 token
          // 作废旧轮询。点搜索后继续等新确认（搜索结果弹窗）。
          var searched = false;
          if (!(window.__vwmsLastSearchEl === target
                && window.__vwmsLastSearchVin === v
                && Date.now() - (window.__vwmsLastSearchAt || 0) < 2500)) {
            await sleep(150);
            if (window.__vwmsFillToken !== myFillToken) return 'superseded';
            if (isInboundConfirmPopupOpen()) return 'popup';
            if (location.href === startHref && normVal(target.value || target.textContent) === normVal(v)) {
              var sBtn = findSearchButton();
              if (sBtn) {
                window.__vwmsLastSearchAt = Date.now();
                window.__vwmsLastSearchVin = v;
                window.__vwmsLastSearchEl = target;
                tapEl(sBtn);
                searched = true;
              } else if (shouldDispatchEnter()) {
                window.__vwmsLastSearchAt = Date.now();
                window.__vwmsLastSearchVin = v;
                window.__vwmsLastSearchEl = target;
                dispatchEnterOnce();
                searched = true;
              }
            }
          }
          // 轮询约 3 秒等填入后新出现的「确认」，出现点一次；
          // 连扫新一轮 token 递增后旧轮询立即作废，不点新页的确认。
          var waited = 0;
          while (waited <= 3000) {
            if (window.__vwmsFillToken !== myFillToken) return 'superseded';
            if (isInboundConfirmPopupOpen()) return 'popup';
            if (location.href !== startHref) return searched ? 'searched' : 'filled';
            var btn = newConfirmButton();
            if (btn) {
              if (window.__vwmsFillToken !== myFillToken) return 'superseded';
              if (window.__vwmsLastConfirmVin === v
                  && Date.now() - (window.__vwmsLastConfirmAt || 0) < 2500) {
                return searched ? 'searched' : 'filled';
              }
              window.__vwmsLastConfirmAt = Date.now();
              window.__vwmsLastConfirmVin = v;
              tapEl(btn); return searched ? 'searched+confirmed' : 'confirmed';
            }
            await sleep(60);
            waited += 60;
          }
          return searched ? 'searched' : 'filled';
        """
        webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                var code = ""
                if case .success(let resultValue) = result,
                   let text = resultValue as? String {
                    code = text
                }
                // 填入完成只续软抑制（挡页面自动聚焦/合成点击重开
                // 网页慢扫码），不续硬抑制：真实点按立即放行，
                // 不再出现扫码后约 7 秒点框无反应。
                if code == "confirmed" || code == "searched+confirmed" || code == "filled" || code == "searched" {
                    self.vinTapSoftSuppressUntil = Date().addingTimeInterval(5)
                    self.webView.evaluateJavaScript(
                        "window.__vwmsVinTapSuppress && window.__vwmsVinTapSuppress(5000, 0);",
                        completionHandler: nil)
                }
                switch code {
                case "popup":
                    break // 入库确认弹窗已开：不再提示已填入并搜索，选库位手动确认。
                case "popupblocked":
                    self.showToast("入库确认弹窗内不自动填入，请选实际库位")
                case "confirmed":
                    self.showToast("操作成功：已填入 \(value) 并点确认", success: true)
                case "searched+confirmed":
                    self.showToast("操作成功：已填入 \(value)，已搜索并点确认", success: true)
                case "searched":
                    self.showToast("操作成功：已填入 \(value) 并搜索", success: true)
                case "filled":
                    self.showToast("操作成功：已填入 \(value)", success: true)
                case "superseded":
                    break // 已被下一辆扫码接管，提示由新一轮负责。
                default:
                    self.showToast("已复制 \(value)，点输入框长按粘贴")
                }
            }
        }
    }

    // MARK: 点 VIN 框自动扫码

    /// 注入网页：VIN 框右侧红框区（框 rect 右半框，无框时屏幕
    /// 0.50 兜底）点按拦截网页慢扫码、开原生扫码；点进 VIN 框左侧
    /// 自动填车架号（当前页 VIN 优先于上次扫描），不开扫码不弹键盘；
    /// 其它框左半框手动输入；库位框与登录框不扫不填、直接放行。
    /// 扫码取消后下一次点框放行手动输入（10 秒内有效、消费一次）。
    /// 状态存 window 级，与扫码回填脚本共享去重登记。
    static func vinTapScript(enabled: Bool) -> String {
        return """
        (function(){
          if (window.__vwmsVinTapInstalled) return;
          window.__vwmsVinTapInstalled = true;
          window.__vwmsVinTapScanEnabled = \(enabled ? "true" : "false");
          window.__vwmsSkipNextUntil = window.__vwmsSkipNextUntil || 0;
          window.__vwmsAllowUntil = window.__vwmsAllowUntil || 0;
          window.__vwmsVinTapAwaiting = !!window.__vwmsVinTapAwaiting;
          window.__vwmsVinTapSuppressUntil = window.__vwmsVinTapSuppressUntil || 0;
          window.__vwmsVinTapHardSuppressUntil = window.__vwmsVinTapHardSuppressUntil || 0;
          window.__vwmsLastAutoFillAt = window.__vwmsLastAutoFillAt || 0;
          window.__vwmsLastAutoFillVin = window.__vwmsLastAutoFillVin || '';
          window.__vwmsLastAutoFillEl = window.__vwmsLastAutoFillEl || null;
          window.__vwmsLastFillAttemptAt = window.__vwmsLastFillAttemptAt || 0;
          window.__vwmsLastFillAttemptVin = window.__vwmsLastFillAttemptVin || '';
          window.__vwmsLastFillAttemptEl = window.__vwmsLastFillAttemptEl || null;
          window.__vwmsLastFillAttemptOk = !!window.__vwmsLastFillAttemptOk;
          // 键盘弹出时网页把页面上滚露出输入框，顶栏被状态栏挡住；
          // 聚焦后持续把窗口滚动复位（只复位滚动，不触发自动填）。
          document.addEventListener('focusin', function(){
            var n = 0;
            var t = setInterval(function(){
              try { window.scrollTo(0, 0); } catch(e) {}
              try { document.documentElement.scrollTop = 0; document.body.scrollTop = 0; } catch(e) {}
              if (++n > 20) clearInterval(t);
            }, 50);
          }, true);
          var awaitingTimer = null;
          function setAwaiting(){
            window.__vwmsVinTapAwaiting = true;
            if (awaitingTimer) clearTimeout(awaitingTimer);
            // 等待标记 3 秒自动重置：原生没打开扫码页时，
            // 下一次点框仍能重新触发，不会一直卡住不跳。
            awaitingTimer = setTimeout(function(){
              window.__vwmsVinTapAwaiting = false;
            }, 3000);
          }
          function clearAwaiting(){
            window.__vwmsVinTapAwaiting = false;
            if (awaitingTimer) { clearTimeout(awaitingTimer); awaitingTimer = null; }
          }
          // 扫码取消：下一次点进 VIN 框放行手动输入，10 秒过期作废。
          window.__vwmsVinTapSkipNext = function(){
            window.__vwmsSkipNextUntil = Date.now() + 10000;
            clearAwaiting();
          };
          window.__vwmsVinTapReset = function(){ clearAwaiting(); };
          // 抑制分两层：软抑制（ms）只挡合成/程序事件——页面自动
          // 聚焦、合成点击不得重开网页慢扫码；硬抑制只挡扫码页关闭
          // 动画的杂散真实点按，默认至多 450ms，真实点按尽快放行。
          // 第二参 hardMs 可传 0（填入完成/页面跳转补软抑制时不
          // 重新叠加硬抑制，避免扫码后数秒点框无反应）。
          window.__vwmsVinTapSuppress = function(ms, hardMs){
            var soft = ms || 5000;
            window.__vwmsVinTapSuppressUntil = Math.max(
              window.__vwmsVinTapSuppressUntil || 0, Date.now() + soft);
            var hard = (typeof hardMs === 'number') ? hardMs : Math.min(450, soft);
            window.__vwmsVinTapHardSuppressUntil = Math.max(
              window.__vwmsVinTapHardSuppressUntil || 0,
              Date.now() + Math.max(0, hard));
            clearAwaiting();
          };
          // 入库确认弹窗守卫（1.7.44，只改鸿讯）：弹窗可见时
          // 点按全部透传（选实际库位/手动确认入库/关闭），
          // 不开扫码、不左填 VIN、不自动搜索/确认。
          // 1.7.55 同扫码回填 trulyVisible：预渲染/透明/移出
          // 视口的入库确认弹窗不算已开，不误吞填入与 Enter；
          // 真弹窗（视口内+祖先全可见）照常全透传。
          function trulyVisibleTap(el){
            var r=el.getBoundingClientRect();
            if (r.width<=0||r.height<=0) return false;
            if (r.bottom<=0||r.right<=0||r.top>=(window.innerHeight||0)
                ||r.left>=(window.innerWidth||0)) return false;
            var cur=el;
            for (var up=0; up<12 && cur; up++) {
              var st=window.getComputedStyle(cur);
              if (st.display==='none'||st.visibility==='hidden'
                  ||st.opacity==='0') return false;
              cur=cur.parentElement;
            }
            return true;
          }
          function isInboundConfirmPopupOpenTap(){
            var hasTitle=false, hasLoc=false, hasBtn=false;
            var els=document.querySelectorAll('div, span, p, button, a, uni-button, label');
            for (var i=0;i<els.length;i++) {
              var t=((els[i].innerText||els[i].textContent||'')+'').replace(/\\s+/g,'');
              if (t!=='入库确认' && t!=='实际库位' && t!=='确认入库') continue;
              if (!trulyVisibleTap(els[i])) continue;
              if (t==='入库确认') hasTitle=true;
              if (t==='实际库位') hasLoc=true;
              if (t==='确认入库') hasBtn=true;
            }
            return hasTitle && hasLoc && hasBtn;
          }
          function vinHintText(node){
            if (!node || !node.getAttribute) return '';
            var t = '';
            ['placeholder','aria-label','name','id','title','data-placeholder'].forEach(function(a){
              t += ' ' + (node.getAttribute(a) || '');
            });
            return t.toUpperCase();
          }
          function hasNonVinHint(t){
            return /实际库区|实际库道|实际库位|目的库区|目的库道|目的库位|电检库位|库区|库道|库位/.test(t || '');
          }
          // 下拉/选择器（1.7.42，只改鸿讯）：入库确认弹窗「实际库位」
          // 是点按展开选项的下拉控件（uni-picker/uni-data-select/
          // select/div 形态，未必有 input），旧逻辑只对 input/textarea
          // 做库位排除、精确标签表又漏「实际库位」，点其右半部会落到
          // 同带兜底误开扫描/误填。此类控件点按一律透传网页原生下拉，
          // 不开扫描、不自动填、不标记回填目标。
          function isPickerLike(node){
            var cur = node;
            for (var depth = 0; depth < 5 && cur; depth++) {
              var tag = (cur.tagName || '').toUpperCase();
              if (tag === 'SELECT' || tag === 'UNI-PICKER'
                  || tag === 'UNI-DATA-SELECT' || tag === 'UNI-COMBOX') return true;
              var role = ((cur.getAttribute && cur.getAttribute('role')) || '').toLowerCase();
              if (role === 'combobox' || role === 'listbox') return true;
              if (((cur.getAttribute && cur.getAttribute('aria-haspopup')) || '') === 'listbox') return true;
              var cls = (((cur.className || '') + '') + ' ' + (cur.id || '')).toLowerCase();
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              if (r && r.height > 0 && r.height <= 120
                  && /(picker|dropdown|cascader|data-select|uni-select|combobox)/.test(cls)) return true;
              if (vinHintText(cur).indexOf('请选择') >= 0) return true;
              var txt = (r && r.height > 0 && r.height <= 90)
                ? ((cur.innerText || cur.textContent || '') + '').replace(/\\s+/g, '') : '';
              if (txt.length > 0 && txt.length <= 30 && txt.indexOf('请选择') >= 0) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          // 祖先容器可见输入框个数：标签/占位只在同容器只有一个
          // 输入框时归属该框，多框表单容器的 VIN/库位文字不串行。
          function containerInputCount(cur){
            if (!cur.querySelectorAll) return 99;
            var list = cur.querySelectorAll('input, textarea'), n = 0;
            for (var i = 0; i < list.length; i++) {
              if ((list[i].type || '').toLowerCase() !== 'hidden') n++;
            }
            return n;
          }
          // 多框容器里按距输入框中心最近的精确标签归属：
          // 1=库位类 2=扫VIN码 3=VIN码/车架号，0=无近标签。
          function nearestLabelKind(el, root){
            var er = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
            if (!er || er.height <= 0 || !root.querySelectorAll) return 0;
            var cy = (er.top + er.bottom) / 2;
            var nonVinWords = ['实际库区','实际库道','实际库位','目的库区','目的库道','目的库位','电检库位','推荐库位','当前库位','库区','库道','库位'];
            var vinWords = ['VIN码','车架号','VIN'];
            var els = root.querySelectorAll('div, span, label, p');
            var best = 1e9, kind = 0;
            for (var i = 0; i < els.length; i++) {
              var lt = ((els[i].textContent || '') + '')
                .replace(/\\s+/g, '').replace(/^\\*/, '').replace(/[:：]$/, '');
              var k = 0;
              if (lt === '扫VIN码') k = 2;
              else if (nonVinWords.indexOf(lt) >= 0 || (lt.length <= 8 && /(库区|库道|库位)$/.test(lt))) k = 1;
              else if (vinWords.indexOf(lt.toUpperCase()) >= 0) k = 3;
              if (!k) continue;
              var lr = els[i].getBoundingClientRect();
              if (lr.height <= 0) continue;
              var dist = Math.abs((lr.top + lr.bottom) / 2 - cy);
              if (dist < best) { best = dist; kind = k; }
            }
            return best < 40 ? kind : 0;
          }
          // 库位类框：自身提示或单框同容器标签/占位含目的库位、
          // 电检库位、库区、库道——优先级高于同表单别处的 VIN。
          function isNonVinInput(el){
            if (!el || (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA')) return false;
            if (isPickerLike(el)) return true;
            if (hasNonVinHint(vinHintText(el))) return true;
            var cur = el.parentElement;
            for (var depth = 0; depth < 6 && cur; depth++) {
              // 单行容器（弹窗实际库位行等）：行高/文长受限且含库位
              // 类文字、无 VIN/车架号时归属本行，不因弹窗多框中断。
              var rr = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              var rtxt = (rr && rr.height > 0 && rr.height <= 72)
                ? ((cur.innerText || cur.textContent || '') + '').trim() : '';
              if (rtxt.length > 0 && rtxt.length <= 60 && hasNonVinHint(rtxt)
                  && rtxt.toUpperCase().indexOf('VIN') < 0
                  && rtxt.indexOf('车架号') < 0) return true;
              if (containerInputCount(cur) !== 1) { if (nearestLabelKind(el, cur) === 1) return true; break; }
              if (hasNonVinHint(vinHintText(cur))) return true;
              var phEl = cur.querySelector ? cur.querySelector(
                '.uni-input-placeholder, [class*="placeholder"]') : null;
              var phText = phEl ? ((phEl.innerText || phEl.textContent || '') + '') : '';
              if (phText && hasNonVinHint(phText)) return true;
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              var txt = (r && r.height > 0 && r.height <= 160)
                ? ((cur.innerText || cur.textContent || '') + '').trim() : '';
              if (txt.length <= 80 && hasNonVinHint(txt)) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          function isVinInput(el){
            if (!el || (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA')) return false;
            if (el.disabled || el.readOnly) return false;
            var itype = (el.type || 'text').toLowerCase();
            if (el.tagName === 'INPUT'
                && ['text','search','tel',''].indexOf(itype) < 0) return false;
            if (isNonVinInput(el)) return false;
            if (vinHintText(el).indexOf('VIN') >= 0) return true;
            // 维护页「请输入VIN查询」：占位在祖先容器子元素上，
            // 容器输入框数/高度不合旧条件时仍认 VIN 框。
            var anc = el.parentElement;
            for (var ad = 0; ad < 6 && anc; ad++) {
              var atxt = ((anc.textContent || '') + '').replace(/\\s+/g, '');
              if (atxt.indexOf('请输入VIN') >= 0 && atxt.length <= 40
                  && !hasNonVinHint(atxt)) return true;
              anc = anc.parentElement;
            }
            // uni-app: placeholder 在 uni-input 组件属性或
            // .uni-input-placeholder 占位 div 上，内层 input 无 placeholder。
            // 只认单框容器，多框表单里别行的 VIN 标签不算本框。
            var cur = el.parentElement;
            for (var depth = 0; depth < 6 && cur; depth++) {
              if (containerInputCount(cur) !== 1) { var lk = nearestLabelKind(el, cur); if (lk === 2 || lk === 3) return true; break; }
              if (vinHintText(cur).indexOf('VIN') >= 0) return true;
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              if (r && r.height > 0 && r.height <= 160) {
                var phEl = cur.querySelector ? cur.querySelector(
                  '.uni-input-placeholder, [class*="placeholder"]') : null;
                var phText = phEl ? ((phEl.innerText || phEl.textContent || '') + '') : '';
                if (phText.toUpperCase().indexOf('VIN') >= 0) return true;
                var txt = ((cur.innerText || cur.textContent || '') + '').trim();
                if (txt.length <= 80 && (txt.toUpperCase().indexOf('VIN') >= 0
                    || txt.indexOf('车架号') >= 0)) return true;
              }
              cur = cur.parentElement;
            }
            return false;
          }
          // 登录框（账号/密码/验证码等）：不扫不填，放行手动输入。
          // 页面有可见密码框时整页按登录页处理，其余框一并放行。
          function hasLoginHint(t){
            return /账号|账户|用户名|手机号|手机号码|密码|验证码|校验码|登录|登陆|USERNAME|PASSWORD|CAPTCHA|ACCOUNT|MOBILE/.test(t || '');
          }
          function isLoginInput(el){
            if (!el || (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA')) return false;
            var itype = (el.type || 'text').toLowerCase();
            if (itype === 'password') return true;
            var ac = ((el.getAttribute && el.getAttribute('autocomplete')) || '').toLowerCase();
            if (['username','current-password','new-password','one-time-code'].indexOf(ac) >= 0) return true;
            if (hasLoginHint(vinHintText(el))) return true;
            var pw = document.querySelectorAll('input[type="password"]');
            for (var pi = 0; pi < pw.length; pi++) {
              var pr = pw[pi].getBoundingClientRect();
              if (pr.width > 0 && pr.height > 0) return true;
            }
            var cur = el.parentElement;
            for (var depth = 0; depth < 6 && cur; depth++) {
              if (containerInputCount(cur) !== 1) break;
              if (hasLoginHint(vinHintText(cur))) return true;
              var phEl = cur.querySelector ? cur.querySelector(
                '.uni-input-placeholder, [class*="placeholder"]') : null;
              var phText = phEl ? ((phEl.innerText || phEl.textContent || '') + '') : '';
              if (phText && hasLoginHint(phText.toUpperCase())) return true;
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              var txt = (r && r.height > 0 && r.height <= 160)
                ? ((cur.innerText || cur.textContent || '') + '').trim() : '';
              if (txt.length <= 80 && hasLoginHint(txt.toUpperCase())) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          // 左半框自动填只认 VIN 框：框本身认出 VIN，或点到的
          // 占位/容器文字含 VIN/车架号，或同带扫VIN码标签。
          function isVinBox(el, inp, bands){
            if (inp && isVinInput(inp)) return true;
            if (bands && bands.scanVin) return true;
            if (!el || isNonVinInput(inp)) return false;
            var t = (vinHintText(el) + ' '
              + (((el.textContent || '') + '').replace(/\\s+/g, ''))).toUpperCase();
            return t.length <= 120 && !hasNonVinHint(t)
              && (t.indexOf('VIN') >= 0 || t.indexOf('车架号') >= 0);
          }
          function isInputEl(el){
            return !!el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA'
              || el.isContentEditable);
          }
          // 点到的真实输入框：本身是框，或占位 div 所在小容器内唯一输入框。
          function tappedInput(target){
            if (isInputEl(target)) return target;
            var cur = target;
            for (var depth = 0; depth < 4 && cur; depth++) {
              if (cur.querySelectorAll) {
                var inputs = cur.querySelectorAll('input, textarea');
                var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
                if (inputs.length === 1 && r && r.height > 0 && r.height <= 80) {
                  return inputs[0];
                }
              }
              cur = cur.parentElement;
            }
            return null;
          }
          // 标签同水平带判定：只认距点按中心最近的标签（<24），
          // VIN码/车架号/扫VIN码标签比库位标签更近时，库位标签
          // 不误伤 VIN 行（含红框区）；大容器中心不可靠，不判。
          function labelBandMatch(target){
            var out = {nonVin: false, scanVin: false};
            var tr = target && target.getBoundingClientRect
              ? target.getBoundingClientRect() : null;
            if (!tr || tr.height <= 0 || tr.height > 80) return out;
            var centerY = (tr.top + tr.bottom) / 2;
            var nonVinWords = ['实际库区','实际库道','实际库位','目的库区',
                               '目的库道','目的库位','电检库位','推荐库位',
                               '当前库位','库区','库道','库位'];
            var vinWords = ['VIN码','车架号','VIN'];
            var bestNon = 1e9, bestScan = 1e9, bestVin = 1e9;
            var els = document.querySelectorAll('div, span, label, p');
            for (var i = 0; i < els.length; i++) {
              var lt = ((els[i].textContent || '') + '')
                .replace(/\\s+/g, '').replace(/^\\*/, '').replace(/[:：]$/, '');
              var kind = 0;
              if (lt === '扫VIN码') kind = 2;
              else if (nonVinWords.indexOf(lt) >= 0 || (lt.length <= 8 && /(库区|库道|库位)$/.test(lt))) kind = 1;
              else if (vinWords.indexOf(lt.toUpperCase()) >= 0) kind = 3;
              if (!kind) continue;
              var lr = els[i].getBoundingClientRect();
              if (lr.height <= 0) continue;
              var dist = Math.abs((lr.top + lr.bottom) / 2 - centerY);
              if (kind === 1 && dist < bestNon) bestNon = dist;
              if (kind === 2 && dist < bestScan) bestScan = dist;
              if (kind === 3 && dist < bestVin) bestVin = dist;
            }
            out.nonVin = bestNon < 24 && bestNon <= bestVin && bestNon <= bestScan;
            out.scanVin = bestScan < 24 && bestScan <= bestNon;
            return out;
          }
          // 事件委托挂 document（capture）：不绑单个元素，
          // SPA 重渲染换掉输入框也不失效。同水平带收紧 ±10，
          // 右侧图标区须落在 VIN 框右半框（或框外 64px 内图标）。
          function findVinInput(target, x, y){
            if (isVinInput(target)) return target;
            function inBand(r){
              return typeof y !== 'number' || (y >= r.top - 10 && y <= r.bottom + 10);
            }
            function inRange(r){
              return typeof x !== 'number'
                || (x >= r.left - 160 && x <= r.right + 64);
            }
            var tc = target;
            for (var fd = 0; fd < 4 && tc; fd++) {
              var txt = ((tc.textContent || '') + '').replace(/\\s+/g, '');
              var fr = tc.getBoundingClientRect ? tc.getBoundingClientRect() : null;
              if (txt.indexOf('请输入VIN') >= 0 && txt.length <= 20 && fr
                  && fr.height > 0 && fr.height <= 100
                  && inBand(fr) && inRange(fr)) return tc;
              tc = tc.parentElement;
            }
            var cur = target;
            for (var depth = 0; depth < 8 && cur && cur.querySelectorAll; depth++) {
              var r = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
              if (r && r.height > 0 && r.height <= 160) {
                var inputs = cur.querySelectorAll('input, textarea');
                for (var i = 0; i < inputs.length; i++) {
                  if (isNonVinInput(inputs[i])) continue;
                  var ir = inputs[i].getBoundingClientRect();
                  if (inBand(ir) && inRange(ir)) return inputs[i];
                }
              }
              cur = cur.parentElement;
            }
            // 网页原扫码图标（VIN 框右侧）：图标可能不在同一行容器内，
            // 按「图标特征 + 与 VIN 输入框同一水平带 ±10 + 图标区」判定。
            var iconish = false;
            cur = target;
            for (var d2 = 0; d2 < 4 && cur; d2++) {
              var hint = (((cur.className || '') + '') + ' ' + (cur.id || '') + ' '
                + (cur.getAttribute && (cur.getAttribute('aria-label') || '')) + ' '
                + (cur.getAttribute && (cur.getAttribute('title') || ''))).toLowerCase();
              if (hint.indexOf('scan') >= 0 || hint.indexOf('qrcode') >= 0
                  || hint.indexOf('qr-code') >= 0 || hint.indexOf('camera') >= 0
                  || hint.indexOf('扫码') >= 0 || hint.indexOf('扫描') >= 0) {
                iconish = true;
                break;
              }
              cur = cur.parentElement;
            }
            var allInputs = document.querySelectorAll('input, textarea');
            for (var j = 0; j < allInputs.length; j++) {
              if (isNonVinInput(allInputs[j])) continue;
              var ir2 = allInputs[j].getBoundingClientRect();
              var sameBand = (typeof y === 'number')
                && y >= ir2.top - 10 && y <= ir2.bottom + 10;
              var rightSide = (typeof x === 'number')
                && x >= ir2.left + ir2.width * 0.50 && x <= ir2.right + 64;
              if (sameBand && rightSide) return allInputs[j];
              if (iconish && sameBand && typeof x === 'number'
                  && x > ir2.right && x <= ir2.right + 64) return allInputs[j];
            }
            return null;
          }
          // 占位 div/容器时找同行真实 input 填（中心距 <24，VIN 框优先）。
          function realInputFor(el, y){
            if (!el) return null;
            if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') {
              return isNonVinInput(el) ? null : el;
            }
            function pick(inputs){
              var best = null, bestScore = null;
              for (var i = 0; i < inputs.length; i++) {
                var inp = inputs[i];
                if (inp.disabled) continue;
                // 库位类框永不作回填目标，容器里只有库位框时返回空。
                if (isNonVinInput(inp)) continue;
                var r = inp.getBoundingClientRect();
                if (r.height <= 0) continue;
                var diff = (typeof y === 'number')
                  ? Math.abs((r.top + r.bottom) / 2 - y) : 0;
                if (typeof y === 'number' && diff >= 24) continue;
                var score = (isVinInput(inp) ? 0 : 1000) + diff;
                if (bestScore === null || score < bestScore) {
                  best = inp; bestScore = score;
                }
              }
              return best;
            }
            var cur = el;
            for (var depth = 0; depth < 5 && cur; depth++) {
              if (cur.querySelectorAll) {
                var found = pick(cur.querySelectorAll('input, textarea'));
                if (found) return found;
              }
              cur = cur.parentElement;
            }
            if (typeof y === 'number') {
              return pick(document.querySelectorAll('input, textarea'));
            }
            return null;
          }
          // VIN 第 9 位校验位（权重法，与原生 OCR 同规则）。
          function vinCheckOk(v){
            var map = {A:1,B:2,C:3,D:4,E:5,F:6,G:7,H:8,J:1,K:2,L:3,M:4,
                       N:5,P:7,R:9,S:2,T:3,U:4,V:5,W:6,X:7,Y:8,Z:9};
            var weights = [8,7,6,5,4,3,2,10,0,9,8,7,6,5,4,3,2];
            if (!v || v.length !== 17) return false;
            var sum = 0;
            for (var i = 0; i < 17; i++) {
              var ch = v.charAt(i);
              var val = (ch >= '0' && ch <= '9') ? (ch.charCodeAt(0) - 48) : map[ch];
              if (val === undefined) return false;
              sum += val * weights[i];
            }
            var rem = sum % 11;
            return v.charAt(8) === (rem === 10 ? 'X' : String(rem));
          }
          // 文本里的 17 位候选：按字母数字串整段切分，串长恰 17
          // 才算（前后必为非字母数字边界，长串里截一段不算），
          // 字符集无 I/O/Q。
          function vinTokens(text){
            var toks = ((text || '') + '').toUpperCase().match(/[A-Z0-9]+/g) || [];
            var out = [];
            for (var i = 0; i < toks.length; i++) {
              if (toks[i].length === 17 && /^[A-HJ-NPR-Z0-9]{17}$/.test(toks[i])) {
                out.push(toks[i]);
              }
            }
            return out;
          }
          // 当前页车辆 VIN，点按时现算、与当前页面绑定：
          // 返回有效 VIN / ''（页上无候选，可用上次扫描）/
          // null（多车或候选校验不过：不乱填，也不拿上次扫描顶替）。
          // 全页只有一个校验通过的 VIN 才直接认；多个不同 VIN
          // （列表页多车）只认明确标注 VIN码/车架号 附近的，
          // 标注的也有多个不同 VIN 时返回 null。
          function pageVin(){
            var toks = vinTokens((document.body && document.body.innerText) || '');
            if (!toks.length) return '';
            var valid = {}, validList = [];
            for (var i = 0; i < toks.length; i++) {
              if (vinCheckOk(toks[i]) && !valid[toks[i]]) {
                valid[toks[i]] = true; validList.push(toks[i]);
              }
            }
            if (validList.length === 1) return validList[0];
            if (!validList.length) return null;
            var labeled = {}, labeledList = [];
            var els = document.querySelectorAll('div, span, p, td, th, li, label');
            for (var j = 0; j < els.length; j++) {
              var txt = ((els[j].innerText || '') + '').trim();
              if (!txt || txt.length > 100) continue;
              var ltoks = vinTokens(txt);
              if (!ltoks.length) continue;
              // 去掉 VIN 本身后看标注：请输入VIN/扫VIN码 是输入行
              // 提示，不算车辆标注；VIN码/车架号/VIN：才算。
              var rest = txt.toUpperCase().replace(/[A-Z0-9]{17}/g, ' ')
                .replace(/扫\\s*VIN\\s*码/g, ' ').replace(/请输入\\s*VIN/g, ' ');
              var hasLabel = rest.indexOf('车架号') >= 0
                || /VIN\\s*码/.test(rest) || /VIN\\s*[:：]/.test(rest)
                || /(^|[\\s:：])VIN([\\s:：]|$)/.test(rest);
              var onlyHint = /请输入\\s*VIN/.test(rest) || /扫\\s*VIN\\s*码/.test(rest);
              if (!hasLabel || (onlyHint && rest.indexOf('车架号') < 0
                  && !/VIN\\s*码/.test(rest) && !/VIN\\s*[:：]/.test(rest))) continue;
              for (var k = 0; k < ltoks.length; k++) {
                if (vinCheckOk(ltoks[k]) && !labeled[ltoks[k]]) {
                  labeled[ltoks[k]] = true; labeledList.push(ltoks[k]);
                }
              }
            }
            if (labeledList.length === 1) return labeledList[0];
            return null;
          }
          function normVal(s){
            return ((s || '') + '').replace(/\\s+/g, '').toUpperCase();
          }
          // 去重只在框里仍是该 VIN 时成立：页面/用户已清空或改掉，
          // 再点应重新填，不被去重挡住。
          function isDuplicateAutoFill(inp, v){
            return window.__vwmsLastAutoFillEl === inp
              && window.__vwmsLastAutoFillVin === v
              && normVal(inp.value) === normVal(v)
              && Date.now() - window.__vwmsLastAutoFillAt < 3000;
          }
          // 左点填入后同扫码回填：自动点同行「搜索」一次（无按钮
          // 时按与扫码回填一致的扩大条件发一轮 Enter/confirm：
          // 搜索/查询形态、入库/出库任务页、单框完整 VIN 无
          // 提交/保存/确认按钮），同框同 VIN 2.5 秒内只搜一次，
          // 与扫码回填共用 window 去重登记，防两路重复搜索。
          function scheduleSearchAfterFill(inp, v){
            if (isInboundConfirmPopupOpenTap()) return;
            if (window.__vwmsLastSearchEl === inp
                && window.__vwmsLastSearchVin === v
                && Date.now() - (window.__vwmsLastSearchAt || 0) < 2500) return;
            var href0 = location.href;
            // 填入前已有确认快照：只点填后新出现且关联本次 VIN 的
            // 确认，旧弹窗/常驻确认不点，防重复提交。
            function visibleConfirmsTap(){
              var out = [];
              var els = document.querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span');
              for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el.disabled) continue;
                if (((el.innerText || el.textContent || el.value || '') + '')
                    .replace(/\\s+/g, '') !== '确认') continue;
                var r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0) continue;
                var st = window.getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') continue;
                out.push(el);
              }
              return out;
            }
            function confirmSigTap(el){
              var r = el.getBoundingClientRect();
              return '确认|' + Math.round(r.left / 4) + ',' + Math.round(r.top / 4) + ','
                + Math.round(r.width / 4) + ',' + Math.round(r.height / 4);
            }
            var preConfirms = visibleConfirmsTap();
            var preSigs = preConfirms.map(confirmSigTap);
            function pollNewConfirm(){
              var waited = 0;
              var timer = setInterval(function(){
                if (isInboundConfirmPopupOpenTap()) { clearInterval(timer); return; }
                waited += 60;
                if (waited > 3000 || location.href !== href0) { clearInterval(timer); return; }
                var now = visibleConfirmsTap();
                var best = null, bestArea = 0;
                for (var i = 0; i < now.length; i++) {
                  if (preConfirms.indexOf(now[i]) >= 0) continue;
                  if (preSigs.indexOf(confirmSigTap(now[i])) >= 0) continue;
                  var node = now[i], related = false, bad = false;
                  for (var up = 0; up < 6 && node; up++) {
                    var t = ((node.innerText || node.textContent || '') + '').replace(/\\s+/g, '');
                    if (t.length <= 300 && /失败|错误|异常|过期|删除|不存在|无权限/.test(t)) { bad = true; break; }
                    if (t.indexOf(v) >= 0) { related = true; break; }
                    if (t.length <= 300 && (t.indexOf('VIN') >= 0 || t.indexOf('车架号') >= 0)) { related = true; break; }
                    node = node.parentElement;
                  }
                  if (bad || !related) continue;
                  var r = now[i].getBoundingClientRect();
                  var area = r.width * r.height;
                  if (!best || area < bestArea) { best = now[i]; bestArea = area; }
                }
                if (best) {
                  clearInterval(timer);
                  if (window.__vwmsLastConfirmVin === v
                      && Date.now() - (window.__vwmsLastConfirmAt || 0) < 2500) return;
                  window.__vwmsLastConfirmAt = Date.now();
                  window.__vwmsLastConfirmVin = v;
                  var br2 = best.getBoundingClientRect();
                  try {
                    best.dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true,
                      clientX: br2.left + br2.width / 2, clientY: br2.top + br2.height / 2,
                      button:0, buttons:1, view:window}));
                  } catch(err) {}
                }
              }, 60);
            }
            // 与扫码回填 shouldDispatchEnter/dispatchEnterOnce
            // 一致的判定与派发（1.7.41，只改鸿讯）：入库任务页
            // 单全宽框、无搜索按钮、提示不含搜索/查询时也发
            // Enter/confirm；移车待检等多框/有保存操作页不发。
            function normTextTap(t){
              return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, '');
            }
            function isSearchLikeBoxTap(){
              if ((inp.type || '').toLowerCase() === 'search') return true;
              if (/搜索|查询/.test(vinHintText(inp))) return true;
              var cur = inp.parentElement;
              for (var depth = 0; depth < 4 && cur; depth++) {
                if (/搜索|查询/.test(vinHintText(cur))) return true;
                var phEl = cur.querySelector ? cur.querySelector(
                  '.uni-input-placeholder, [class*="placeholder"]') : null;
                var phText = phEl ? ((phEl.innerText || phEl.textContent || '') + '') : '';
                if (/搜索|查询/.test(phText)) return true;
                cur = cur.parentElement;
              }
              return false;
            }
            function isTaskTitlePageTap(){
              var dt = normTextTap(document.title || '');
              if (dt.indexOf('入库任务') >= 0 || dt.indexOf('出库任务') >= 0) return true;
              var topLimit = (window.innerHeight || 0) * 0.30;
              var els = document.querySelectorAll('div, span, p, h1, h2, h3, header, nav');
              for (var i = 0; i < els.length; i++) {
                var t = normTextTap(els[i].innerText || els[i].textContent || '');
                if (t.length > 16 || (t.indexOf('入库任务') < 0
                    && t.indexOf('出库任务') < 0)) continue;
                var r = els[i].getBoundingClientRect();
                if (r.width > 0 && r.height > 0 && r.top >= 0 && r.top <= topLimit) return true;
              }
              return false;
            }
            function hasVisibleActionButtonTap(){
              var els = document.querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span, uni-button');
              for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el.disabled) continue;
                var txt = normTextTap(el.innerText || el.textContent || el.value || '');
                if (txt !== '提交' && txt !== '保存' && txt !== '确认') continue;
                var r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0) continue;
                var st = window.getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') continue;
                return true;
              }
              return false;
            }
            function isOnlyUsableInputTap(){
              var list = document.querySelectorAll(
                'input, textarea, [contenteditable="true"]');
              var n = 0;
              for (var i = 0; i < list.length; i++) {
                var el = list[i];
                if (el.disabled || el.readOnly) continue;
                if (el.tagName === 'INPUT') {
                  var ty = (el.type || 'text').toLowerCase();
                  if (['hidden','checkbox','radio','file','submit','button','reset','image','password'].indexOf(ty) >= 0) continue;
                } else if (el.tagName !== 'TEXTAREA' && !el.isContentEditable) {
                  continue;
                }
                var r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0) continue;
                var st = window.getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden') continue;
                n++; if (n > 1) return false;
              }
              return n === 1;
            }
            function hasVisibleSubmitSaveTap(){
              var els = document.querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span, uni-button');
              for (var i = 0; i < els.length; i++) {
                if (els[i].disabled) continue;
                var txt = normTextTap(els[i].innerText || els[i].textContent || els[i].value || '');
                if (txt !== '提交' && txt !== '保存') continue;
                if (trulyVisibleTap(els[i])) return true;
              }
              return false;
            }
            function shouldDispatchEnterTap(){
              if (isSearchLikeBoxTap()) return true;
              if (isTaskTitlePageTap()) return true;
              if (!/^[A-HJ-NPR-Z0-9]{17}$/.test((v || '').toUpperCase())) return false;
              if (isOnlyUsableInputTap() && !hasVisibleActionButtonTap()) return true;
              // 1.7.55 同扫码回填：完整 VIN 进 VIN 框、无提交/
              // 保存才发 Enter；移车待检（保存）/操作页（提交）不发。
              return isVinInput(inp) && !hasVisibleSubmitSaveTap();
            }
            function dispatchEnterOnceTap(){
              // 先 inputmode=none 重新 focus（不弹键盘，程序聚焦
              // 标记防软抑制 focusin 失焦），发 keydown/keypress/
              // keyup 并 defineProperty 强制 keyCode/which=13，
              // confirm 对框本身及父级各派发一次，最后 blur
              // 恢复 inputmode。只发一轮。
              var oldIM = inp.getAttribute('inputmode');
              try { inp.setAttribute('inputmode','none'); } catch(err) {}
              window.__vwmsProgramFocus = true;
              try { inp.focus(); } catch(err) {}
              window.__vwmsProgramFocus = false;
              ['keydown','keypress','keyup'].forEach(function(type){
                var ev = null;
                try {
                  ev = new KeyboardEvent(type, {bubbles:true, cancelable:true,
                    key:'Enter', code:'Enter', keyCode:13, which:13});
                } catch(err) { ev = null; }
                if (!ev) { ev = document.createEvent('Event'); ev.initEvent(type, true, true); }
                try { Object.defineProperty(ev, 'keyCode', {get:function(){ return 13; }}); } catch(err) {}
                try { Object.defineProperty(ev, 'which', {get:function(){ return 13; }}); } catch(err) {}
                try { inp.dispatchEvent(ev); } catch(err) {}
              });
              try { inp.dispatchEvent(
                new CustomEvent('confirm', {bubbles:true, detail:{value:v}})); } catch(err) {}
              if (inp.parentElement) {
                try { inp.parentElement.dispatchEvent(
                  new CustomEvent('confirm', {bubbles:true, detail:{value:v}})); } catch(err) {}
              }
              try { inp.blur(); } catch(err) {}
              try { if (oldIM === null) inp.removeAttribute('inputmode'); else inp.setAttribute('inputmode', oldIM); } catch(err) {}
            }
            setTimeout(function(){
              if (isInboundConfirmPopupOpenTap()) return;
              if (location.href !== href0) return;
              if (normVal(inp.value) !== normVal(v)) return;
              if (window.__vwmsLastSearchEl === inp
                  && window.__vwmsLastSearchVin === v
                  && Date.now() - (window.__vwmsLastSearchAt || 0) < 2500) return;
              var tr = inp.getBoundingClientRect();
              if (!tr || tr.width <= 0 || tr.height <= 0) return;
              var tcy = (tr.top + tr.bottom) / 2;
              var els = document.querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span, uni-button');
              var best = null, bestScore = 99, bestArea = 0;
              for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el === inp || el.disabled) continue;
                var txt = ((el.innerText || el.textContent || el.value || '') + '')
                  .replace(/\\s+/g, '');
                if (txt !== '搜索' && txt !== '查询') continue;
                var r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0 || r.width > 200 || r.height > 90) continue;
                var st = window.getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') continue;
                var score = 99;
                if (Math.abs((r.top + r.bottom) / 2 - tcy) <= Math.max(26, tr.height * 0.7)
                    && r.left >= tr.right - 8 && r.left - tr.right <= 200) {
                  score = txt === '搜索' ? 0 : 1;
                } else {
                  var cur = inp.parentElement;
                  for (var depth = 0; depth < 5 && cur; depth++) {
                    var cr = cur.getBoundingClientRect ? cur.getBoundingClientRect() : null;
                    if (cr && cr.height > 0 && cr.height <= 260
                        && containerInputCount(cur) === 1 && cur.contains(el)) {
                      score = txt === '搜索' ? 2 : 3;
                      break;
                    }
                    cur = cur.parentElement;
                  }
                }
                if (score >= 99) continue;
                var area = r.width * r.height;
                if (!best || score < bestScore || (score === bestScore && area < bestArea)) {
                  best = el; bestScore = score; bestArea = area;
                }
              }
              // 1.7.55：去重只在真点了搜索/真发了 Enter 时登记。
              // 旧逻辑无条件登记：左点填入没发 Enter 时也占住
              // 同框同 VIN 2.5 秒去重，紧接着扫码填同一辆的
              // 自动 Enter 被去重吞掉。
              if (best) {
                window.__vwmsLastSearchAt = Date.now();
                window.__vwmsLastSearchVin = v;
                window.__vwmsLastSearchEl = inp;
                var br = best.getBoundingClientRect();
                try {
                  best.dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true,
                    clientX: br.left + br.width / 2, clientY: br.top + br.height / 2,
                    button:0, buttons:1, view:window}));
                } catch(err) {}
                pollNewConfirm();
                return;
              }
              if (shouldDispatchEnterTap()) {
                window.__vwmsLastSearchAt = Date.now();
                window.__vwmsLastSearchVin = v;
                window.__vwmsLastSearchEl = inp;
                dispatchEnterOnceTap();
              }
              pollNewConfirm();
            }, 150);
          }
          // 真实编辑插入；尝试成败都登记（失败同一次点按不反复
          // insertText），成功另登记去重。程序聚焦打标记，软抑制
          // focusin 拦截不误伤本次填入自己的 focus。
          function fillInto(inp, v){
            if (isInboundConfirmPopupOpenTap()) return false;
            window.__vwmsLastFillAttemptAt = Date.now();
            window.__vwmsLastFillAttemptVin = v;
            window.__vwmsLastFillAttemptEl = inp;
            window.__vwmsLastFillAttemptOk = false;
            window.__vwmsProgramFocus = true;
            var __oldIM2 = inp.getAttribute('inputmode'); try { inp.setAttribute('inputmode','none'); } catch(err) {}
            try { inp.focus(); } catch(err) {}
            window.__vwmsProgramFocus = false;
            var ok = false;
            try { inp.select(); } catch(err) {}
            try { ok = document.execCommand('insertText', false, v); } catch(err) {}
            if (!ok || normVal(inp.value) !== normVal(v)) {
              var proto = inp.tagName === 'TEXTAREA' ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
              var setter = Object.getOwnPropertyDescriptor(proto, 'value');
              if (inp._valueTracker) { try { inp._valueTracker.setValue(''); } catch(err) {} }
              if (setter && setter.set) setter.set.call(inp, v); else inp.value = v;
              try { inp.dispatchEvent(new InputEvent('input', {bubbles:true, inputType:'insertText', data:v})); }
              catch(err) { inp.dispatchEvent(new Event('input', {bubbles:true})); }
            }
            var filled = (normVal(inp.value) === normVal(v));
            window.__vwmsLastFillAttemptOk = filled;
            var cur = filled ? inp.parentElement : null;
            if (cur) {
              try { cur.dispatchEvent(new CustomEvent('input', {bubbles:true, detail:{value:v}})); } catch(err) {}
            }
            try { inp.blur(); } catch(err) {}
            try { if (__oldIM2 === null) inp.removeAttribute('inputmode'); else inp.setAttribute('inputmode', __oldIM2); } catch(err) {}
            if (filled) {
              window.__vwmsLastAutoFillAt = Date.now();
              window.__vwmsLastAutoFillVin = v;
              window.__vwmsLastAutoFillEl = inp;
              window.__vwmsLastVin = v;
              window.__vwmsLastVinAt = Date.now();
              scheduleSearchAfterFill(inp, v);
            }
            return filled;
          }
          function diag(msg){
            try { window.webkit.messageHandlers.hongxunCred.postMessage({type:'vinTapDiag', msg:msg}); } catch(err) {}
          }
          function openScan(e, el){
            if (e) { e.preventDefault(); e.stopPropagation(); }
            // 标记被点框，扫码回填对齐到这个框（派车单号等不填进 VIN 框）。
            try {
              document.querySelectorAll('[data-vwms-target]').forEach(function(x){ x.removeAttribute('data-vwms-target'); });
              var real = (el && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) ? el : realInputFor(el, null);
              if (real && !isNonVinInput(real) && !isLoginInput(real)) real.setAttribute('data-vwms-target', '1');
            } catch(err) {}
            try { if (el) el.blur(); } catch(err) {}
            try { if (document.activeElement) document.activeElement.blur(); } catch(err) {}
            if (window.__vwmsVinTapAwaiting) return true;
            setAwaiting();
            try {
              window.webkit.messageHandlers.hongxunCred.postMessage({type: 'vinTapScan'});
            } catch(err) { clearAwaiting(); }
            return true;
          }
          // 确认/提交/保存等动作按钮：合成点击（自动点确认）与
          // 硬抑制窗口内的真实点按都放行，不被 VIN 行拦截误伤。
          function isActionButton(target){
            var cur = target;
            for (var depth = 0; depth < 4 && cur; depth++) {
              var txt = ((cur.innerText || cur.textContent || cur.value || '') + '')
                .replace(/\\s+/g, '');
              if (['确认','提交','保存','登录','登陆','查询','搜索','取消','完成','确定'].indexOf(txt) >= 0) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          function handle(target, e){
            if (isInboundConfirmPopupOpenTap()) return false;
            if (!window.__vwmsVinTapScanEnabled) { diag('点框判定：扫码开关关'); return false; }
            // touchstart/touchend 没有 clientX，坐标在 touches 里，
            // 不取出来左边点按会被误判成红框区激活扫码。
            var cx = null, cy = null;
            if (e) {
              if (typeof e.clientX === 'number') { cx = e.clientX; cy = e.clientY; }
              else {
                var tch = (e.touches && e.touches[0]) || (e.changedTouches && e.changedTouches[0]);
                if (tch) { cx = tch.clientX; cy = tch.clientY; }
              }
            }
            // 下拉/选择器点按透传网页原生下拉（实际库位等）：合成与
            // 真实点按都不拦截、不开扫描、不误填 VIN。
            if (isPickerLike(target)) {
              if (e && e.isTrusted) diag('点框判定：下拉框放行');
              return false;
            }
            // 合成/程序事件（isTrusted=false）永不触发扫码/填入；
            // 软抑制窗口内落在 VIN 行的合成点击还要拦下传播，
            // 防回填后网页靠合成点击/自动聚焦重开它自己的慢扫码。
            // 窗口外合成事件放行（自动点「确认」等不受影响）。
            if (e && !e.isTrusted) {
              if (Date.now() < window.__vwmsVinTapSuppressUntil
                  && !isActionButton(target)) {
                // 只拦落在 VIN 框本身/占位/扫VIN码行/红框图标区
                // 的合成点击；同表单其它元素（确认按钮等）放行。
                var tappedSyn = tappedInput(target);
                if (tappedSyn && isLoginInput(tappedSyn)) return false;
                var sel = (tappedSyn && isVinInput(tappedSyn)) ? tappedSyn : null;
                if (!sel && typeof cx === 'number') {
                  var fel = findVinInput(target, cx, cy);
                  var fr = fel && fel.getBoundingClientRect
                    ? fel.getBoundingClientRect() : null;
                  if (fr && fr.width > 0
                      && cx >= fr.left + fr.width * 0.50 && cx <= fr.right + 64) sel = fel;
                }
                if (sel || labelBandMatch(target).scanVin) {
                  e.preventDefault(); e.stopPropagation();
                  try { if (sel && sel.blur) sel.blur(); } catch(err) {}
                  return true;
                }
              }
              return false;
            }
            // 硬抑制只剩约 450ms 挡关闭动画杂散点按；真实点按
            // 过后立即走正常红框扫码/左点填入，不再数秒无反应。
            if (Date.now() < window.__vwmsVinTapHardSuppressUntil
                && !isActionButton(target)) {
              var htapped = tappedInput(target);
              if (htapped && (isNonVinInput(htapped) || isLoginInput(htapped))) return false;
              var hel = findVinInput(target, cx, cy);
              if (hel || labelBandMatch(target).scanVin) {
                if (e) { e.preventDefault(); e.stopPropagation(); }
                try { if (hel && hel.blur) hel.blur(); } catch(err) {}
                return true;
              }
              return false;
            }
            // 点到非 VIN 输入框（目的库区/库道/库位/电检库位等）直接
            // 放行手动输入，不自动填、不开扫码、不消费 skipNext。
            if (isActionButton(target)) return false;
            var tapped = tappedInput(target);
            // 只对明确库位类框早退；VIN 识别不到时继续走占位/同带兜底，
            // 否则多框表单里点红框直接被吞、扫码打不开。
            if (tapped && isNonVinInput(tapped)) { diag('点框判定：库位框放行'); return false; }
            if (tapped && isLoginInput(tapped)) { diag('点框判定：登录框放行'); return false; }
            var bands = labelBandMatch(target);
            var el = tapped || findVinInput(target, cx, cy);
            // 占位文字兜底：右侧图标/占位 div 与输入框不在同一容器时，
            // 按同水平带 ±10 内有 VIN 查询框文字认定 VIN 行。
            if (!el && !bands.scanVin
                && typeof cx === 'number' && typeof cy === 'number') {
              var cand = document.querySelectorAll('div, span, uni-input, input');
              for (var ci = 0; ci < cand.length; ci++) {
                var ctxt = ((cand[ci].textContent || '') + '').replace(/\\s+/g, '');
                var cph = ((cand[ci].getAttribute && cand[ci].getAttribute('placeholder')) || '');
                if (ctxt.indexOf('请输入VIN') < 0 && cph.indexOf('VIN') < 0) continue;
                if (hasNonVinHint(ctxt) || hasNonVinHint(cph)) continue;
                var cr = cand[ci].getBoundingClientRect();
                if (cr.height > 0 && cr.height <= 160
                    && cy >= cr.top - 10 && cy <= cr.bottom + 10
                    && cx >= cr.left - 160) {
                  el = cand[ci]; break;
                }
              }
            }
            if (!el && !bands.scanVin) { diag('点框判定：没认出 VIN 框'); return false; }
            // 库位标签为同带最近标签时放行（1.7.42）：旧逻辑以兜底
            // 找到的 el 范围判 tapInVinBox，弹窗实际库位行与背景/
            // 同带 VIN 框重叠时兜底 el 命中范围、库位放行被抵消，
            // 右半部误开扫描。仅点到的真实框本身是 VIN 框、或同带
            // 扫VIN码标签更近时才不放行，防相邻库位行误伤 VIN 行。
            if (bands.nonVin && !bands.scanVin
                && !(tapped && isVinInput(tapped))) {
              diag('点框判定：库位标签行放行');
              return false;
            }
            var inp = el ? realInputFor(el, cy) : realInputFor(target, cy);
            if (bands.scanVin && tapped && !isNonVinInput(tapped)
                && (tapped.tagName === 'INPUT' || tapped.tagName === 'TEXTAREA')) {
              inp = tapped;
            }
            if (inp && isLoginInput(inp)) { diag('点框判定：登录框放行'); return false; }
            // 红框区按 VIN 框 rect 右半框 判定（扫VIN码行同理）；
            // 无框可依时才用屏幕 0.50 兜底。框外右侧远处不拦截。
            var boxEl = el || inp;
            var rect = boxEl && boxEl.getBoundingClientRect
              ? boxEl.getBoundingClientRect() : null;
            var red = false;
            if (typeof cx === 'number') {
              if (rect && rect.width > 0) {
                if (cx > rect.right + 64) return false;
                red = cx >= rect.left + rect.width * 0.50;
              } else {
                red = cx >= window.innerWidth * 0.50;
              }
            }
            if (red) {
              diag('点框判定：右半框，开扫码');
              // 点红框区是明确要扫码，取消后的手动放行不再保留。
              window.__vwmsSkipNextUntil = 0;
              return openScan(e, inp || el);
            }
            // 点进输入框左侧：自动输入车架号（当前页 VIN 优先于
            // 上次扫描），不开扫码、不弹键盘。无真实输入框或无 VIN
            // 可填时放行不吞点击（手动输入/网页原流程）。
            if (!inp || isNonVinInput(inp)) { diag('点框判定：左半框无真实输入框'); return false; }
            // 左半框只 VIN 框自动填；派车单号/波次单号等其它框
            // 放行手动输入，不误填车架号、不吞点击。
            if (!isVinBox(el, inp, bands)) { diag('点框判定：左半框非VIN框，手动输入'); return false; }
            // 当前页优先：pageVin 返回 null 表示多车/校验不过，
            // 不填、也不拿上次扫描的车顶替，放行手动/红框扫码；
            // 返回 ''（页上无车）才用上次扫描 VIN。
            var pv = pageVin();
            var hintAll = vinHintText(inp);
            var isQueryBox = hintAll.indexOf('查询') >= 0
              || hintAll.indexOf('搜索') >= 0;
            if (pv === null) return false;
            var lastFresh = (window.__vwmsLastVin && Date.now() - (window.__vwmsLastVinAt || 0) < 600000)
              ? window.__vwmsLastVin : '';
            var fillVin = pv || lastFresh;
            if (!fillVin) return false;
            var now = Date.now();
            // skipNext 消费后同一次点按的后续事件（click 等）一并放行。
            if (now < window.__vwmsAllowUntil) return false;
            if (window.__vwmsSkipNextUntil) {
              if (now < window.__vwmsSkipNextUntil) {
                window.__vwmsSkipNextUntil = 0;
                window.__vwmsAllowUntil = now + 800;
                return false;
              }
              window.__vwmsSkipNextUntil = 0; // 10 秒过期作废
            }
            // 去重命中不吞点：同一次点按的后续事件（填入后约
            // 900ms 内）才拦下防键盘弹出；之后用户再点是想手动
            // 编辑/查看，放行不拦截。
            if (isDuplicateAutoFill(inp, fillVin)) {
              if (now - window.__vwmsLastAutoFillAt < 900) {
                if (e) { e.preventDefault(); e.stopPropagation(); }
                return true;
              }
              return false;
            }
            // 刚失败过的同框同 VIN（同一次点按的后续事件）不反复
            // insertText，放行手动输入；约 1.2 秒后新点按可重试。
            if (window.__vwmsLastFillAttemptEl === inp
                && window.__vwmsLastFillAttemptVin === fillVin
                && !window.__vwmsLastFillAttemptOk
                && now - window.__vwmsLastFillAttemptAt < 1200) {
              return false;
            }
            if (e) { e.preventDefault(); e.stopPropagation(); }
            fillInto(inp, fillVin);
            return true;
          }
          var gestureStart = null;
          document.addEventListener('touchstart', function(e){
            var t = e.touches && e.touches[0];
            gestureStart = t ? {x: t.clientX, y: t.clientY, at: Date.now()} : null;
          }, true);
          ['click', 'touchend'].forEach(function(type){
            document.addEventListener(type, function(e){
              if (gestureStart) {
                if (Date.now() - gestureStart.at > 1000) return;
                var tch = (e.changedTouches && e.changedTouches[0]) || null;
                var ex = tch ? tch.clientX : e.clientX;
                var ey = tch ? tch.clientY : e.clientY;
                if (typeof ex === 'number' && typeof ey === 'number') {
                  var dx = ex - gestureStart.x, dy = ey - gestureStart.y;
                  if (dx * dx + dy * dy > 144) return;
                }
              }
              handle(e.target, e);
            }, true);
          });
          // 软抑制窗口内的程序自动聚焦（isTrusted=false 且非本次
          // 回填自己的 focus）：拦下传播并失焦，防页面 focus 处理
          // 重开网页慢扫码/弹键盘。真实点按聚焦放行。
          document.addEventListener('focusin', function(e){
            if (!window.__vwmsVinTapScanEnabled) return;
            if (e.isTrusted || window.__vwmsProgramFocus) return;
            if (Date.now() >= window.__vwmsVinTapSuppressUntil) return;
            var fel = isVinInput(e.target) ? e.target : null;
            if (fel) {
              e.preventDefault(); e.stopPropagation();
              try { if (fel.blur) fel.blur(); } catch(err) {}
            }
          }, true);
        })();
        """
    }

    func pushVinTapScanSetting() {
        // 不只推开关：脚本若没装上（注入时机/跳转丢状态），
        // 这里补装一次（installed 守卫防重复），再同步开关。
        webView.evaluateJavaScript(
            Self.vinTapScript(enabled: vinTapScanEnabled),
            completionHandler: nil)
    }

    /// 网页点 VIN 框请求扫码：开关开且不重复时通知界面打开扫码页。
    func handleVinTapScanRequest() {
        guard vinTapScanEnabled else {
            vinTapDiag = "鸿讯检测：收到扫码请求但开关关"
            return
        }
        let now = Date()
        // 原生硬抑制门只挡关闭动画杂散点按（约 0.45 秒）；软抑制
        // 不挡真实红框点按。悬浮扫码按钮不走这里。
        if let until = vinTapSuppressUntil, now < until { return }
        if let last = lastVinTapScanAt, now.timeIntervalSince(last) < 0.6 { return }
        lastVinTapScanAt = now
        vinTapScanActive = true
        scanLookupOnNextScan = false
        vinTapDiag = "鸿讯检测：已收到扫码请求，打开扫码页"
        showingScanner = true
        onRequestScan?()
    }

    /// 扫码成功：硬抑制约 0.45 秒挡关闭动画杂散点按，软抑制
    /// 8 秒挡程序 focus/合成点击重开网页慢扫码；真实点 VIN 框
    /// 硬抑制过后立即放行扫下一辆。
    func scanCompleted() {
        vinTapScanActive = false
        lastVinTapScanAt = nil
        vinTapSuppressUntil = Date().addingTimeInterval(0.45)
        vinTapSoftSuppressUntil = Date().addingTimeInterval(8)
        webView.evaluateJavaScript(
            "window.__vwmsSkipNextUntil=0; window.__vwmsAllowUntil=0; window.__vwmsVinTapSuppress ? window.__vwmsVinTapSuppress(8000) : (window.__vwmsVinTapReset && window.__vwmsVinTapReset());",
            completionHandler: nil)
    }

    /// 扫码取消：若是点 VIN 框触发的，下一次点框放行手动输入；
    /// 同时清扫码前聚焦标记，免得下次扫码填回旧框。
    func scanCancelled() {
        lastVinTapScanAt = nil
        vinTapSuppressUntil = Date().addingTimeInterval(0.45)
        let clearMark = "document.querySelectorAll('[data-vwms-target]').forEach(function(e){e.removeAttribute('data-vwms-target');});"
        if vinTapScanActive {
            vinTapScanActive = false
            webView.evaluateJavaScript(
                clearMark + "window.__vwmsVinTapSkipNext && window.__vwmsVinTapSkipNext();",
                completionHandler: nil)
            showToast("已取消，再点 VIN 框可手动输入")
        } else {
            webView.evaluateJavaScript(
                clearMark + "window.__vwmsVinTapReset && window.__vwmsVinTapReset();",
                completionHandler: nil)
        }
    }

    /// 页面跳转/重载后 JS 抑制丢失：软抑制未到期时给新文档补上
    /// （硬抑制只补剩余时间，不重新叠加，真实点按不受影响）。
    func reapplyVinTapSuppress() {
        guard let softUntil = vinTapSoftSuppressUntil else { return }
        let softRemain = softUntil.timeIntervalSinceNow
        guard softRemain > 0 else { return }
        let hardRemain = max(0, vinTapSuppressUntil?.timeIntervalSinceNow ?? 0)
        webView.evaluateJavaScript(
            "window.__vwmsVinTapSuppress && window.__vwmsVinTapSuppress(\(Int(softRemain * 1000)), \(Int(hardRemain * 1000)));",
            completionHandler: nil)
    }

    // MARK: 账号密码自动记录与填充

    /// 注入网页：检测密码框；点登录/提交/回车时把账号密码发给原生；
    /// 密码框出现时通知原生自动填充。只在上汽域名页面由原生侧校验接收。

    /// 1.7.46：隐藏网页自带成功 toast（操作成功等），只透明化
    /// 不删 DOM、不 display:none，结束驳运成功检测仍能读到文字；
    /// 失败/警告 toast 不动。
    static let hideSuccessToastScript = """
    (function(){
      if (window.__whHideSuccessToast) return; window.__whHideSuccessToast = true;
      var st = document.createElement('style');
      st.textContent = '.van-toast,.uni-toast,.uni-simple-toast,.el-message,.ant-message,.toast,.Toast,[class*="-toast"],[class*="Toast"]{color:transparent!important;background:transparent!important;box-shadow:none!important;pointer-events:none!important}.van-toast *,.uni-toast *,.uni-simple-toast *{color:transparent!important;background:transparent!important}';
      (document.head || document.documentElement).appendChild(st);
      function hide(){
        var els = document.querySelectorAll('div,span,p');
        for (var i=0;i<els.length;i++){
          var e=els[i], t=(e.textContent||'').replace(/\\s+/g,'');
          if (t==='操作成功'||t==='提交成功'||t==='保存成功'||t==='成功'||t.indexOf('已自动填入')===0||t.indexOf('已填入')===0){
            var r=e.getBoundingClientRect();
            if (r.width>0 && r.width<420 && r.height>0 && r.height<160){
              var box=e;
              for(var k=0;k<3 && box.parentElement;k++){ var pr=box.parentElement.getBoundingClientRect(); if(pr.width<460&&pr.height<200) box=box.parentElement; else break; }
              box.style.setProperty('color','transparent','important');
              box.style.setProperty('background','transparent','important');
              box.style.setProperty('box-shadow','none','important');
              box.style.setProperty('pointer-events','none','important');
            }
          }
        }
      }
      hide();
      try{ new MutationObserver(hide).observe(document.documentElement,{childList:true,subtree:true}); }catch(e){}
    })();
    """

    static let credentialScript = """
    (function(){
      if (window.__hongxunCredInstalled) return;
      window.__hongxunCredInstalled = true;
      function visible(el){
        if (!el || el.disabled) return false;
        var r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return false;
        var s = getComputedStyle(el);
        return s.display !== 'none' && s.visibility !== 'hidden';
      }
      function fields(){
        var pw = null;
        var inputs = document.querySelectorAll('input');
        for (var i = 0; i < inputs.length; i++) {
          if ((inputs[i].type || '').toLowerCase() === 'password' && visible(inputs[i])) { pw = inputs[i]; break; }
        }
        if (!pw) return null;
        // 账号框：密码框之前、非验证码框；提示含账号/用户名优先，
        // 否则取最后一个候选（验证码框不误认成账号）。
        var user = null, userHinted = null;
        for (var j = 0; j < inputs.length; j++) {
          if (inputs[j] === pw) break;
          var t = (inputs[j].type || 'text').toLowerCase();
          if (['text','email','tel','number',''].indexOf(t) < 0) continue;
          if (!visible(inputs[j]) || inputs[j].readOnly) continue;
          var hint0 = ((inputs[j].placeholder || '') + ' ' + (inputs[j].name || '')
            + ' ' + (inputs[j].id || '')).toLowerCase();
          if (hint0.indexOf('验证码') >= 0 || hint0.indexOf('校验码') >= 0
              || hint0.indexOf('captcha') >= 0) continue;
          user = inputs[j];
          if (/user|account|账号|帐号|用户名|工号/.test(hint0)) userHinted = inputs[j];
        }
        if (userHinted) user = userHinted;
        if (!user) {
          for (var k = 0; k < inputs.length; k++) {
            if (inputs[k] === pw) continue;
            var t2 = (inputs[k].type || 'text').toLowerCase();
            if (['text','email','tel','number',''].indexOf(t2) < 0) continue;
            if (!visible(inputs[k]) || inputs[k].readOnly) continue;
            var hint = ((inputs[k].placeholder || '') + (inputs[k].name || '') + (inputs[k].id || '')).toLowerCase();
            if (/user|account|账号|帐号|用户名|工号/.test(hint)) { user = inputs[k]; break; }
            if (!user) user = inputs[k];
          }
        }
        return user ? {user: user, pw: pw} : null;
      }
      function send(){
        var f = fields();
        if (!f) return;
        var u = (f.user.value || '').trim();
        var p = f.pw.value || '';
        if (!u || !p) return;
        try { window.webkit.messageHandlers.hongxunCred.postMessage({type:'credential', username:u, password:p}); } catch(e) {}
      }
      function ready(){
        if (fields()) {
          try { window.webkit.messageHandlers.hongxunCred.postMessage({type:'loginReady'}); } catch(e) {}
        }
      }
      document.addEventListener('submit', function(){ send(); }, true);
      document.addEventListener('click', function(e){
        var el = e.target;
        for (var depth = 0; el && depth < 6; depth++, el = el.parentElement) {
          var text = ((el.innerText || el.value || '') + '').replace(/\\s+/g, '');
          if ((el.type || '').toLowerCase() === 'submit'
              || text === '登录' || text === '登陆' || text === '立即登录') { send(); return; }
        }
      }, true);
      document.addEventListener('keydown', function(e){
        if (e.key === 'Enter' && e.target && (e.target.type || '').toLowerCase() === 'password') send();
      }, true);
      // 用户手动改账号/密码（真实输入事件）：打标记，自动填充/
      // 自动登录不得再填已存密码或自动点登录劫持手动换号；
      // 程序 setVal 派发的是合成事件，不打标记。进站内后清标记，
      // 下次回登录页仍可自动登录。
      document.addEventListener('input', function(e){
        if (!e.isTrusted) return;
        if (!document.querySelector('input[type="password"]')) return;
        var f = fields();
        if (f && (e.target === f.user || e.target === f.pw)) {
          window.__hongxunManualLoginEdit = Date.now();
        }
      }, true);
      var lastReady = 0;
      var lastSentCred = '';
      // 去重键含密码哈希（不只长度）：同长度改了密码也会重新上报，
      // 输错后改对不会被去重挡住。简单 djb2，不回传明文以外信息。
      function hashPw(str){
        var h = 5381;
        for (var i = 0; i < str.length; i++) {
          h = ((h << 5) + h + str.charCodeAt(i)) | 0;
        }
        return (h >>> 0).toString(36);
      }
      var lastInside = 0;
      function checkReady(){
        var now = Date.now();
        var f = fields();
        if (f) {
          if (now - lastReady >= 1000) { lastReady = now; ready(); }
          // 账号密码都填了就先报给原生暂存（原生等确认进站内才存），
          // 登录按钮是 div 等非标准元素时也不会漏存导致每次手输。
          var key = (f.user.value || '').trim() + '|' + hashPw(f.pw.value || '');
          if (f.user.value && f.pw.value && key !== lastSentCred) {
            lastSentCred = key; send();
          }
          return;
        }
        // 已在站内（模块卡片出现且无密码框）：通知原生重置自动登录计数。
        if (now - lastInside >= 3000) {
          var text = (document.body && document.body.innerText) || '';
          var names = ['移车待检','入库任务','出库任务','派车单号','已组板'];
          var n = 0;
          for (var i = 0; i < names.length; i++) if (text.indexOf(names[i]) >= 0) n++;
          if (n >= 2) {
            lastInside = now;
            window.__hongxunManualLoginEdit = 0;
            try { window.webkit.messageHandlers.hongxunCred.postMessage({type:'inside'}); } catch(e) {}
          }
        }
      }
      setInterval(checkReady, 1000);
      try {
        new MutationObserver(function(){ var n=Date.now(); if(n-(window.__hongxunLastCheck||0)<500) return; window.__hongxunLastCheck=n; checkReady(); }).observe(document.documentElement, {childList:true, subtree:true});
      } catch(e) {}
      setTimeout(checkReady, 300);
      setTimeout(checkReady, 1200);
    })();
    """


    /// 手动点登录时捕获账号密码：不弹确认，等检测到登录成功
    /// （密码框消失且已进入站内页面）后直接存 Keychain 并提示。
    func handleCapturedCredential(_ credential: HongXunSavedCredential) {
        if let existing = HongXunCredentialStore.load(),
           existing.username == credential.username,
           existing.password == credential.password {
            savedUsername = existing.username
            pendingCapturedCredential = nil
            return
        }
        pendingCapturedCredential = credential
        startCredentialSaveWatch()
    }

    private func startCredentialSaveWatch() {
        credentialSaveWatchTask?.cancel()
        let watched = pendingCapturedCredential
        credentialSaveWatchTask = Task { [weak self] in
            // 登录跳转/SPA 渲染需要时间：约 28 秒内反复检测站内标记。
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 700_000_000)
                if Task.isCancelled { return }
                guard let self else { return }
                if await self.checkPendingCredentialSaveOnce() { return }
            }
            // 超时仍无明确站内标记（多为密码输错停在登录页）：清掉
            // 待保存，避免之后以其它方式进站内时把错密码存下来。
            guard let self, let watched,
                  self.pendingCapturedCredential?.username == watched.username,
                  self.pendingCapturedCredential?.password == watched.password
            else { return }
            self.pendingCapturedCredential = nil
            self.credentialSaveWatchTask = nil
        }
    }

    /// 页面加载完成/回到前台时也补检一次待保存账号。
    func checkPendingCredentialSave() {
        guard pendingCapturedCredential != nil else { return }
        Task { [weak self] in
            _ = await self?.checkPendingCredentialSaveOnce()
        }
    }

    /// 返回 true 表示待保存账号已处理完（已保存或已无需保存）。
    @discardableResult
    private func checkPendingCredentialSaveOnce() async -> Bool {
        guard let credential = pendingCapturedCredential else { return true }
        let js = """
        (function(){
          function visible(el){
            if (!el || el.disabled) return false;
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) return false;
            var s = getComputedStyle(el);
            return s.display !== 'none' && s.visibility !== 'hidden';
          }
          var inputs = document.querySelectorAll('input');
          for (var i = 0; i < inputs.length; i++) {
            if ((inputs[i].type || '').toLowerCase() === 'password' && visible(inputs[i])) {
              return 'login';
            }
          }
          var text = (document.body && document.body.innerText) || '';
          // 明确站内标记才算登录成功：首页模块卡片 ≥3 个，或菜单/
          // 页签文字 ≥2 个。无标记一律不存——密码输错停在错误页、
          // 跳转中间页、URL 不带 login 都不能误存错密码。
          var homeNames = ['移车待检','派车单号','电检库位','入库任务',
                           '出库任务','已组板','南京整车基地','尚界'];
          var homeCount = 0;
          for (var j = 0; j < homeNames.length; j++) {
            if (text.indexOf(homeNames[j]) >= 0) homeCount++;
          }
          if (homeCount >= 2) return 'inside';
          var menuNames = ['移车待检','扫VIN码','电检库位','入库','出库',
                           '库存','首页','我的','退出登录','个人中心'];
          var menuCount = 0;
          for (var k = 0; k < menuNames.length; k++) {
            if (text.indexOf(menuNames[k]) >= 0) menuCount++;
          }
          if (menuCount >= 2) return 'inside';
          return 'login';
        })()
        """
        let result = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { value, _ in
                continuation.resume(returning: value as? String)
            }
        }
        guard result == "inside",
              pendingCapturedCredential?.username == credential.username,
              pendingCapturedCredential?.password == credential.password
        else { return false }
        pendingCapturedCredential = nil
        credentialSaveWatchTask?.cancel()
        credentialSaveWatchTask = nil
        let isFirstSave = HongXunCredentialStore.load() == nil
        if HongXunCredentialStore.save(credential) {
            savedUsername = credential.username
            autoLoginClickCount = 0
            showToast(isFirstSave ? "操作成功：账号已保存，下次自动登录" : "操作成功：已更新保存的账号密码", success: true)
        } else {
            showToast("账号保存失败，请在账号页检查")
        }
        return true
    }

    func clearHongXunSavedCredential() {
        HongXunCredentialStore.delete()
        savedUsername = nil
        pendingCapturedCredential = nil
        credentialSaveWatchTask?.cancel()
        credentialSaveWatchTask = nil
        lastAutoLoginAttemptAt = nil
        autoLoginClickCount = 0
        showToast("已清除保存的账号密码")
    }

    /// 登录页出现后多次重试检测：页面加载完成、SPA 延迟渲染、
    /// 从后台回来都走这里，避免只检测一次错过登录框。
    func scheduleAutoFillRetries() {
        autoFillRetryTask?.cancel()
        autoFillRetryTask = Task { [weak self] in
            for delay in [0.0, 0.8, 1.2, 2.0, 3.0, 4.0] {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                if Task.isCancelled { return }
                guard let self else { return }
                self.autoFillCredential()
            }
        }
    }

    /// 自动填入账号密码；自动登录开时填入后自动点登录按钮。
    /// 护栏：有未填验证码只填不点并提示；检测可多次重试，但真正
    /// 点击登录间隔至少 8 秒、本次启动最多 3 次（防密码失效反复
    /// 提交锁账号）；手动改过账号/密码或账号与已存不一致时
    /// 不填已存密码、不自动点（不劫持手动换号）。
    func autoFillCredential() {
        guard autoFillEnabled, let credential = HongXunCredentialStore.load() else { return }
        let now = Date()
        let mayAutoLogin = autoLoginEnabled && !autoLoginAttemptInFlight
            && autoLoginClickCount < 3
            && (lastAutoLoginAttemptAt.map { now.timeIntervalSince($0) >= 8 } ?? true)
        if mayAutoLogin { autoLoginAttemptInFlight = true }
        guard let data = try? JSONSerialization.data(
                withJSONObject: [credential.username, credential.password, mayAutoLogin]),
              let json = String(data: data, encoding: .utf8) else {
            autoLoginAttemptInFlight = false
            return
        }
        let js = """
        (function(){
          var vals = \(json);
          function docs(root, out){
            out.push(root);
            try {
              var frames = root.querySelectorAll('iframe');
              for (var i = 0; i < frames.length; i++) {
                try { if (frames[i].contentDocument) docs(frames[i].contentDocument, out); } catch(e) {}
              }
            } catch(e) {}
            return out;
          }
          function visible(el){
            if (!el || el.disabled) return false;
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) return false;
            var s = el.ownerDocument.defaultView.getComputedStyle(el);
            return s.display !== 'none' && s.visibility !== 'hidden';
          }
          function setVal(el, v){
            var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value');
            if (setter && setter.set) { setter.set.call(el, v); } else { el.value = v; }
            el.dispatchEvent(new Event('input', {bubbles:true}));
            el.dispatchEvent(new Event('change', {bubbles:true}));
          }
          function captchaField(inputs, user, pw){
            for (var i = 0; i < inputs.length; i++) {
              var el = inputs[i];
              if (el === user || el === pw || !visible(el) || el.readOnly) continue;
              var t = (el.type || 'text').toLowerCase();
              if (['text','tel','number',''].indexOf(t) < 0) continue;
              var hint = ((el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')
                + ' ' + (el.name || '') + ' ' + (el.id || '') + ' ' + (el.title || '')).toLowerCase();
              try {
                if (el.labels && el.labels.length) hint += ' ' + (el.labels[0].textContent || '');
              } catch(e) {}
              if (hint.indexOf('验证码') >= 0 || hint.indexOf('校验码') >= 0
                  || hint.indexOf('captcha') >= 0) return el;
            }
            return null;
          }
          function loginButton(doc){
            var els = doc.querySelectorAll('button, input[type=submit], input[type=button], a, [role=button], div, span');
            var exact = null, contains = null;
            function area(el){
              var r = el.getBoundingClientRect();
              return r.width * r.height;
            }
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              if (!visible(el)) continue;
              if ((el.getAttribute('aria-disabled') || '') === 'true') continue;
              if (((el.className || '') + '').indexOf('disabled') >= 0) continue;
              var text = ((el.innerText || el.value || el.getAttribute('aria-label') || '') + '')
                .split(' ').join('').split('\\t').join('').split('\\n').join('').toLowerCase();
              if (['登录','登陆','立即登录','signin','login'].indexOf(text) >= 0) {
                if (!exact || area(el) < area(exact)) exact = el;
                continue;
              }
              if ((text.indexOf('登录') >= 0 || text.indexOf('登陆') >= 0
                  || text.indexOf('signin') >= 0)
                  && (!contains || area(el) < area(contains))) contains = el;
            }
            return exact || contains;
          }
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            var inputs = all[d].querySelectorAll('input');
            var pw = null, pwIndex = -1;
            for (var i = 0; i < inputs.length; i++) {
              if ((inputs[i].type || '').toLowerCase() === 'password' && visible(inputs[i]) && !inputs[i].readOnly) { pw = inputs[i]; pwIndex = i; break; }
            }
            if (!pw) continue;
            var user = null, userHinted = null;
            for (var j = 0; j < pwIndex; j++) {
              var t = (inputs[j].type || 'text').toLowerCase();
              if (['text','email','tel','number',''].indexOf(t) < 0) continue;
              if (!visible(inputs[j]) || inputs[j].readOnly) continue;
              var hint0 = ((inputs[j].placeholder || '') + ' ' + (inputs[j].name || '')
                + ' ' + (inputs[j].id || '')).toLowerCase();
              if (hint0.indexOf('验证码') >= 0 || hint0.indexOf('校验码') >= 0
                  || hint0.indexOf('captcha') >= 0) continue;
              user = inputs[j];
              if (/user|account|账号|帐号|用户名|工号/.test(hint0)) userHinted = inputs[j];
            }
            if (userHinted) user = userHinted;
            if (!user) continue;
            // 手动换号不劫持：用户已手动改过账号/密码（真实输入
            // 标记），或框里账号与已存不一致（哪怕密码框还空着），
            // 或密码与已存不一致——一律不填已存密码、不自动登录。
            var docWin = all[d].defaultView || window;
            var manualAt = Math.max(window.__hongxunManualLoginEdit || 0,
              docWin.__hongxunManualLoginEdit || 0);
            if (manualAt && Date.now() - manualAt < 600000) return 'manual';
            window.__hongxunManualLoginEdit = 0;
            docWin.__hongxunManualLoginEdit = 0;
            if (user.value && user.value.trim() !== vals[0]) return 'manual';
            if (pw.value && pw.value !== vals[1]) return 'manual';
            if (!user.value) setVal(user, vals[0]);
            if (!pw.value) setVal(pw, vals[1]);
            if (!vals[2]) return 'filled';
            var captcha = captchaField(inputs, user, pw);
            if (captcha && !captcha.value) return 'captcha';
            var nowMs = Date.now();
            if (window.__vwmsAutoLoginAt && nowMs - window.__vwmsAutoLoginAt < 8000) return 'throttled';
            // 延迟点击前复核：这 350ms 内用户改了账号/密码，
            // 立即放弃自动登录，不拿已存凭据顶替手动输入。
            function stillSaved(){
              return !window.__hongxunManualLoginEdit
                && !docWin.__hongxunManualLoginEdit
                && user.value.trim() === vals[0] && pw.value === vals[1];
            }
            var btn = loginButton(all[d]);
            if (btn) {
              window.__vwmsAutoLoginAt = nowMs;
              setTimeout(function(){
                if (!stillSaved()) return;
                try {
                  var r = btn.getBoundingClientRect();
                  var x = r.left + r.width / 2, y = r.top + r.height / 2;
                  ['pointerdown','pointerup','click']
                    .forEach(function(type){
                      var ev = null;
                      try {
                        if (type.indexOf('touch') === 0 && window.TouchEvent) {
                          var touch = null;
                          try { touch = new window.Touch({identifier:1, target:btn, clientX:x, clientY:y}); } catch(e) {}
                          var touches = touch ? [touch] : [];
                          ev = new window.TouchEvent(type, {bubbles:true, cancelable:true,
                            touches:(type === 'touchend' ? [] : touches),
                            targetTouches:(type === 'touchend' ? [] : touches),
                            changedTouches:touches});
                        } else if (window.MouseEvent) {
                          ev = new window.MouseEvent(type, {bubbles:true, cancelable:true,
                            clientX:x, clientY:y, button:0, buttons:1, view:window});
                        }
                      } catch(e) { ev = null; }
                      if (!ev) { ev = document.createEvent('Event'); ev.initEvent(type, true, true); }
                      try { btn.dispatchEvent(ev); } catch(e) {}
                    });
                } catch(e) { try { btn.click(); } catch(e2) {} }
              }, 350);
              return 'clicked';
            }
            if (pw.form) {
              window.__vwmsAutoLoginAt = nowMs;
              setTimeout(function(){
                if (!stillSaved()) return;
                try {
                  if (pw.form.requestSubmit) { pw.form.requestSubmit(); } else { pw.form.submit(); }
                } catch(e) {}
              }, 350);
              return 'submitted';
            }
            return 'nobutton';
          }
          return 'nofield';
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self else { return }
            if mayAutoLogin { self.autoLoginAttemptInFlight = false }
            switch result as? String {
            case "clicked", "submitted":
                self.lastAutoLoginAttemptAt = Date()
                self.autoLoginClickCount += 1
                // 本次是已存账号自动登录：清掉此前捕获的待保存
                // 凭据，免得进站内后把手动输错的账号密码存下来。
                self.pendingCapturedCredential = nil
                self.credentialSaveWatchTask?.cancel()
                self.credentialSaveWatchTask = nil
            case "captcha":
                let now = Date()
                if self.lastCaptchaToastAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
                    self.lastCaptchaToastAt = now
                    self.showToast("请输入验证码后点登录")
                }
            default:
                break
            }
        }
    }

    private func syncState() {
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
    }
}

// MARK: - 导航策略

extension HongXunWebViewModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadError = nil
        syncState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        loadError = nil
        syncState()
        pushVinTapScanSetting()
        reapplyVinTapSuppress()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        webView.pageZoom = 1.0
        syncState()
        pushVinTapScanSetting()
        reapplyVinTapSuppress()
        scheduleAutoFillRetries()
        checkPendingCredentialSave()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleFail(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFail(error)
    }

    private func handleFail(_ error: Error) {
        syncState()
        let ns = error as NSError
        // -999 是被新导航取消的正常情况，不报错。
        if ns.code == NSURLErrorCancelled { return }
        if webView.url == nil || !webView.isLoading {
            loadError = "页面加载失败（\(ns.localizedDescription)），检查网络后点刷新重试。"
        }
    }

    /// 返回 true 表示已处理，调用方 cancel。
    /// 桥接 scheme（jsbridge 等）和 javascript 静默拦截不弹窗；
    /// tel/mailto/sms 只认用户点击；用户点出的站外链接先确认；
    /// 自动跳转/表单提交的 https 放行（登录统一认证跳转不能拦）。
    private func handleSpecialNavigation(_ url: URL, isMainFrame: Bool,
                                         navigationType: WKNavigationType) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "about" || scheme == "blob" || scheme == "data" {
            return false
        }
        if scheme == "javascript" || scheme.hasSuffix("bridge") {
            return true
        }
        if ["tel", "mailto", "sms"].contains(scheme) {
            if navigationType == .linkActivated {
                UIApplication.shared.open(url)
            }
            return true
        }
        if scheme == "http" || scheme == "https" {
            let host = (url.host ?? "").lowercased()
            let ownSite = host == "hongxunyun.cn" || host.hasSuffix(".hongxunyun.cn")
            if !ownSite && isMainFrame && navigationType == .linkActivated {
                pendingExternalURL = url
                return true
            }
            return false
        }
        // 未知 scheme（跳其它 App）：用户点出来的先确认，自动触发的静默拦下。
        if navigationType == .linkActivated {
            pendingExternalURL = url
        }
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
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

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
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

    // 网页自己调相机（系统内扫描）时，只给上汽域名授权。
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let host = origin.host.lowercased()
        if host == "hongxunyun.cn" || host.hasSuffix(".hongxunyun.cn") {
            decisionHandler(.grant)
        } else {
            decisionHandler(.deny)
        }
    }

    // 网页 JS 弹窗：用系统弹窗呈现，不然网页确认框点了没反应。
    // completion 必须恰好调用一次：呈现失败（无可用窗口/已有弹窗）
    // 也走兜底回调，网页 JS 不会挂死等不到结果。
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        var done = false
        func finish() {
            if done { return }
            done = true
            completionHandler()
        }
        presentAlert(title: nil, message: message, actions: [
            UIAlertAction(title: "好", style: .default) { _ in finish() }
        ], onFailure: finish)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        var done = false
        func finish(_ value: Bool) {
            if done { return }
            done = true
            completionHandler(value)
        }
        presentAlert(title: nil, message: message, actions: [
            UIAlertAction(title: "取消", style: .cancel) { _ in finish(false) },
            UIAlertAction(title: "确定", style: .default) { _ in finish(true) }
        ], onFailure: { finish(false) })
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        var done = false
        func finish(_ value: String?) {
            if done { return }
            done = true
            completionHandler(value)
        }
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in finish(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            finish(alert.textFields?.first?.text)
        })
        if !present(alert) { finish(nil) }
    }

    private func presentAlert(title: String?, message: String,
                              actions: [UIAlertAction],
                              onFailure: @escaping () -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        actions.forEach { alert.addAction($0) }
        if !present(alert) { onFailure() }
    }

    /// 返回是否已开始呈现；无前台窗口/根控制器未上屏/已有系统弹窗
    /// 时返回 false，调用方必须走 completion 兜底。
    private func present(_ alert: UIAlertController) -> Bool {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive })
                ?? scenes.first,
              let window = scene.windows.first(where: { $0.isKeyWindow })
                ?? scene.windows.first(where: { !$0.isHidden }),
              var top = window.rootViewController else {
            return false
        }
        while let presented = top.presentedViewController { top = presented }
        if top is UIAlertController { return false }
        guard top.view.window != nil else { return false }
        top.present(alert, animated: true)
        return true
    }
}


extension HongXunWebViewModel: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        // 只接收上汽域名页面发来的消息，防止其它页面套取/写入凭据。
        let host = message.frameInfo.securityOrigin.host.lowercased()
        guard host == "hongxunyun.cn" || host.hasSuffix(".hongxunyun.cn") else { return }
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if type == "vinTapDiag", let msg = body["msg"] as? String {
                self.vinTapDiag = "鸿讯检测：" + msg
            } else if type == "vinTapScan" {
                self.handleVinTapScanRequest()
            } else if type == "inside" {
                self.autoLoginClickCount = 0
                self.lastAutoLoginAttemptAt = nil
                self.checkPendingCredentialSave()
            } else if type == "loginReady" {
                self.autoFillCredential()
            } else if type == "credential",
                      let username = body["username"] as? String,
                      let password = body["password"] as? String,
                      !username.isEmpty, !password.isEmpty {
                self.handleCapturedCredential(HongXunSavedCredential(username: username, password: password))
            }
        }
    }
}

struct HongXunWebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView {
        webView.overrideUserInterfaceStyle = .light
        webView.backgroundColor = .white
        webView.pageZoom = 1.0
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.overrideUserInterfaceStyle != .light {
            uiView.overrideUserInterfaceStyle = .light
        }
        if uiView.pageZoom != 1.0 {
            uiView.pageZoom = 1.0
        }
    }
}

// MARK: - 原生扫码

final class HongXunHongXunScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate,
    AVCaptureVideoDataOutputSampleBufferDelegate {
    var onScan: ((String, String) -> Void)?
    var onCancel: (() -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "hongxun.scanner.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var device: AVCaptureDevice?
    private var delivered = false
    /// OCR 兜底：玻璃后标签反光/倾斜时条码读不出，识别画面中
    /// 17 位 VIN 文本。节流约 0.5 秒一帧。准确性把关（Ws 强调
    /// 不能有错）：必须校验位通过且连续两帧识别一致才接受，
    /// 单帧/校验不过一律不填入、继续扫，宁可多扫不能填错车。
    /// 条码/二维码识别优先（硬件解码先到先返回）。
    private let ocrQueue = DispatchQueue(label: "hongxun.scanner.ocr")
    private var lastOCRAt = Date.distantPast
    private var lastOCRCandidate: String?
    /// 识别优先级：二维码 > 条形码 > OCR 文字（Ws 原话）。
    /// 条形码先到时暂存并等约 0.8 秒窗口，窗口内二维码出现
    /// 以二维码为准，超时才接受条形码，避免卡住。
    private var pendingBarcode: String?
    private var barcodeWaitTask: Task<Void, Never>?
    private var scannerOpenedAt = Date.distantPast
    private let focusBox = UIView()
    /// 扫描框外磨砂玻璃：框内清晰、框外模糊（Ws 要求），不挡点按对焦。
    private let glassView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let scanFrameView = UIView()
    private let cancelButton = UIButton(type: .system)
    private let torchButton = UIButton(type: .system)
    private let hintLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupControls()
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapToFocus(_:)))
        view.addGestureRecognizer(tap)
        // 内存警告（根视图转发）：停相机释放帧缓冲，扫码页还
        // 在屏上则稍后自动恢复，不动网页登录态
        NotificationCenter.default.addObserver(
            self, selector: #selector(workHubMemoryWarning),
            name: Notification.Name("WorkHub.memoryWarning"), object: nil)
        checkPermission()
    }

    @objc private func workHubMemoryWarning() {
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
        setTorch(on: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.view.window != nil, !self.delivered else { return }
            self.sessionQueue.async { [session = self.session] in
                if !session.inputs.isEmpty && !session.isRunning {
                    session.startRunning()
                }
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 每次打开扫码页重置防重复标记，避免 VC 被复用时第二次扫码不返回。
        delivered = false
        lastOCRCandidate = nil
        lastOCRAt = .distantPast
        pendingBarcode = nil
        barcodeWaitTask?.cancel()
        barcodeWaitTask = nil
        scannerOpenedAt = Date()
        sessionQueue.async { [session] in
            if !session.inputs.isEmpty && !session.isRunning {
                session.startRunning()
            }
        }
        view.bringSubviewToFront(glassView)
        view.bringSubviewToFront(scanFrameView)
        view.bringSubviewToFront(cancelButton)
        view.bringSubviewToFront(torchButton)
        view.bringSubviewToFront(hintLabel)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        glassView.frame = view.bounds
        // 磨砂玻璃挖掉扫描框：偶奇填充，框内通透清晰。
        let hole = scanFrameView.frame
        if hole.width > 2, hole.height > 2 {
            let path = UIBezierPath(rect: view.bounds)
            path.append(UIBezierPath(roundedRect: hole, cornerRadius: 16))
            path.usesEvenOddFillRule = true
            let mask = CAShapeLayer()
            mask.path = path.cgPath
            mask.fillRule = .evenOdd
            glassView.layer.mask = mask
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
        setTorch(on: false)
    }

    private func setupControls() {
        glassView.isUserInteractionEnabled = false
        view.addSubview(glassView)
        let cancel = cancelButton
        cancel.setTitle("✕ 关闭", for: .normal)
        cancel.titleLabel?.font = .systemFont(ofSize: 18, weight: .bold)
        cancel.setTitleColor(.white, for: .normal)
        cancel.backgroundColor = UIColor.systemRed.withAlphaComponent(0.85)
        cancel.layer.cornerRadius = 24
        cancel.accessibilityLabel = "关闭扫码"
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        view.addSubview(cancel)

        torchButton.setTitle("手电筒", for: .normal)
        torchButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        torchButton.setTitleColor(.white, for: .normal)
        torchButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        torchButton.layer.cornerRadius = 20
        torchButton.translatesAutoresizingMaskIntoConstraints = false
        torchButton.addTarget(self, action: #selector(torchTapped), for: .touchUpInside)
        view.addSubview(torchButton)

        hintLabel.isHidden = true
        hintLabel.textColor = .white
        hintLabel.font = .systemFont(ofSize: 15, weight: .medium)
        hintLabel.textAlignment = .center
        hintLabel.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        hintLabel.layer.cornerRadius = 14
        hintLabel.clipsToBounds = true
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hintLabel)

        let frameView = scanFrameView
        frameView.layer.borderColor = UIColor.systemGreen.cgColor
        frameView.layer.borderWidth = 2.5
        frameView.layer.cornerRadius = 16
        frameView.isUserInteractionEnabled = false
        frameView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(frameView)

        NSLayoutConstraint.activate([
            cancel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            cancel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            cancel.widthAnchor.constraint(equalToConstant: 104),
            cancel.heightAnchor.constraint(equalToConstant: 48),
            torchButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            torchButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            torchButton.widthAnchor.constraint(equalToConstant: 96),
            torchButton.heightAnchor.constraint(equalToConstant: 40),
            frameView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            frameView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -30),
            frameView.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.86),
            frameView.heightAnchor.constraint(equalToConstant: 210),
            hintLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hintLabel.topAnchor.constraint(equalTo: frameView.bottomAnchor, constant: 18),
            hintLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.92),
            hintLabel.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func checkPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.showDenied()
                    }
                }
            }
        default:
            showDenied()
        }
    }

    private func showDenied() {
        hintLabel.text = "相机权限未打开：设置 → 鸿讯物流 → 相机"
        hintLabel.isHidden = false
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self, !self.delivered, self.session.inputs.isEmpty else { return }
            let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video)
            guard let device,
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                DispatchQueue.main.async { self.hintLabel.text = "相机打开失败，返回重试"; self.hintLabel.isHidden = false }
                return
            }
            self.device = device
            self.session.beginConfiguration()
            self.session.sessionPreset = .high
            self.session.addInput(input)
            let output = AVCaptureMetadataOutput()
            if self.session.canAddOutput(output) {
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                // AVFoundation 支持的全部码制（与设备可用类型取交集）：
                // 车架号标签可能是 Code39Mod43 等少见码制，漏一种就
                // 扫不到。码制全开，但内容只认 17 位车架号（1.7.49
                // Ws 要求）：其它二维码/条形码一律忽略、继续扫，
                // 不返回、不填入。
                let wanted: [AVMetadataObject.ObjectType] = [
                    .qr, .ean13, .ean8, .code128, .code39, .code39Mod43,
                    .code93, .upce, .pdf417, .aztec, .dataMatrix,
                    .itf14, .interleaved2of5
                ]
                output.metadataObjectTypes = wanted.filter { output.availableMetadataObjectTypes.contains($0) }
            }
            // 视频帧输出给 OCR 兜底（与条码识别并行，谁先认出谁返回）。
            let videoOutput = AVCaptureVideoDataOutput()
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            if self.session.canAddOutput(videoOutput) {
                self.session.addOutput(videoOutput)
                videoOutput.setSampleBufferDelegate(self, queue: self.ocrQueue)
            }
            self.session.commitConfiguration()

            // 连续自动对焦/曝光，贴近标签也能快速对上。
            if (try? device.lockForConfiguration()) != nil {
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                device.unlockForConfiguration()
            }

            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: self.session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.bounds
                if let connection = layer.connection, connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
                self.view.layer.insertSublayer(layer, at: 0)
                self.previewLayer = layer
                // 关闭/手电筒/提示始终在预览层之上，卡住也能手动退出。
                for sub in self.view.subviews { self.view.bringSubviewToFront(sub) }
            }
            self.session.startRunning()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        var barcode: String?
        for object in metadataObjects {
            guard let readable = object as? AVMetadataMachineReadableCodeObject,
                  let value = readable.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            // 只认车架号：非 VIN 码忽略，继续看同帧其它码。
            guard let vin = Self.vinOnly(value) else { continue }
            // 同帧多码先取二维码，立即返回（二维码 > 条形码 > OCR）。
            if readable.type == .qr {
                handleCode(vin, isQR: true)
                return
            }
            if barcode == nil { barcode = vin }
        }
        if let barcode { handleCode(barcode, isQR: false) }
    }

    /// 只认车架号（1.7.49）：内容本身是 17 位 VIN 才接受；
    /// 带 "VIN:"、空格、括号等前后噪声时，提取出的 17 位必须
    /// 校验位正确才接受，避免网址/单号里凑出一段假 VIN。
    /// 非 VIN 返回 nil，调用方忽略并继续扫。
    static func vinOnly(_ value: String) -> String? {
        if let exact = ScanRecord.vinString(from: value) { return exact }
        guard let vin = ScanRecord.vinInText(value),
              ScanRecord.isValidCheckDigit(vin) else { return nil }
        return vin
    }

    /// 二维码立即接受；条形码暂存等约 0.8 秒看二维码能否识别，
    /// 超时才接受条形码。硬件解码与 Vision 兜底共用此入口。
    /// 入口再把一道：非 VIN 内容直接丢弃、继续扫，不填入。
    private func handleCode(_ rawValue: String, isQR: Bool) {
        guard let value = Self.vinOnly(rawValue) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.delivered else { return }
            if isQR {
                self.barcodeWaitTask?.cancel()
                self.barcodeWaitTask = nil
                self.pendingBarcode = nil
                self.deliver(value, method: "二维码")
                return
            }
            guard self.pendingBarcode == nil else { return }
            self.pendingBarcode = value
            self.barcodeWaitTask?.cancel()
            self.barcodeWaitTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                if Task.isCancelled { return }
                guard let self, let pending = self.pendingBarcode else { return }
                self.pendingBarcode = nil
                self.deliver(pending, method: "条码")
            }
        }
    }

    /// 条码/OCR 谁先认出谁返回，只返回一次。
    private func deliver(_ value: String, method: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.delivered else { return }
            self.delivered = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            self.sessionQueue.async { [session = self.session] in
                if session.isRunning { session.stopRunning() }
            }
            // 先回调填入，再由扫码页自己强制关闭，不只依赖 SwiftUI
            // fullScreenCover 状态（常驻视图层级下状态关闭可能失效，
            // 表现为扫到后卡在扫码页不退出）。
            self.onScan?(value, method)
            self.dismiss(animated: true)
        }
    }

    // MARK: OCR 兜底（Vision 识别 VIN 文本）

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let now = Date()
        // 节流约 0.5 秒一帧；二维码/条形码硬件解码不等此节流、始终优先。
        guard now.timeIntervalSince(lastOCRAt) >= 0.5,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastOCRAt = now

        // Vision 条码兜底（对照车架号识别 2.12.1）：硬件解码漏掉的
        // 反光/倾斜码再用 Vision 找一遍，仍按二维码 > 条形码处理。
        let barcodeRequest = VNDetectBarcodesRequest()
        let barcodeHandler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer,
                                                   orientation: .right, options: [:])
        if (try? barcodeHandler.perform([barcodeRequest])) != nil,
           let results = barcodeRequest.results {
            var barcode: String?
            for obs in results {
                guard let value = obs.payloadStringValue?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { continue }
                // 只认车架号：非 VIN 码忽略，继续看其它码/OCR。
                guard let vin = Self.vinOnly(value) else { continue }
                if obs.symbology == .qr {
                    handleCode(vin, isQR: true)
                    return
                }
                if barcode == nil { barcode = vin }
            }
            if let barcode { handleCode(barcode, isQR: false) }
        }

        // OCR 最后兜底：开扫后先给二维码/条形码约 0.8 秒优先窗口。
        guard now.timeIntervalSince(scannerOpenedAt) >= 0.8 else { return }
        guard let match = recognizeVIN(pixelBuffer: pixelBuffer),
              match.score >= 15, Self.vinCheckDigitValid(match.vin) else {
            lastOCRCandidate = nil
            return
        }
        // 连续两帧识别一致才接受：单帧即使校验通过也不填入
        // （认错两位时校验位可能互相抵消，2026-12-17 实测误读）。
        if match.vin == lastOCRCandidate {
            // 已有暂存条形码时不抢先，条形码优先于 OCR。
            if pendingBarcode == nil { deliver(match.vin, method: "OCR") }
            return
        }
        lastOCRCandidate = match.vin
    }

    /// 对照车架号识别 2.12.1 的 OCR 逻辑：fast 三方向先试，高分
    /// （score ≥ 16，校验位正确）必须 accurate 同方向复核，复核读到
    /// 不同号以复核为准；否则 accurate 三方向补齐、accurate 优先。
    /// 候选打分/单字符纠错（5↔S、8↔B、2↔Z、6↔G、O/I/Q 映射）
    /// 直接用扫码模块的 VINOCR.bestMatch。
    private func recognizeVIN(pixelBuffer: CVPixelBuffer) -> (vin: String, score: Int)? {
        // 后置摄像头缓冲为横向：.right 为竖屏正向，.up/.down 为侧向钢印。
        let orientations: [CGImagePropertyOrientation] = [.right, .up, .down]
        var bestFast: (vin: String, score: Int)?
        var bestAccurate: (vin: String, score: Int)?
        func considerFast(_ m: (vin: String, score: Int)) {
            if bestFast == nil || m.score > bestFast!.score { bestFast = m }
        }
        func considerAccurate(_ m: (vin: String, score: Int)) {
            if bestAccurate == nil || m.score > bestAccurate!.score { bestAccurate = m }
        }
        for orientation in orientations {
            guard let fast = runVINOCR(pixelBuffer: pixelBuffer, orientation: orientation, level: .fast) else { continue }
            if fast.score >= 16 {
                if let verify = runVINOCR(pixelBuffer: pixelBuffer, orientation: orientation, level: .accurate) {
                    if verify.vin == fast.vin { return fast }
                    considerAccurate(verify)
                    if verify.score >= 16 { return verify }
                    continue
                }
                return fast
            }
            considerFast(fast)
        }
        for orientation in orientations {
            if let accurate = runVINOCR(pixelBuffer: pixelBuffer, orientation: orientation, level: .accurate) {
                considerAccurate(accurate)
            }
        }
        if let bestAccurate {
            if let bestFast, bestFast.vin == bestAccurate.vin {
                return bestFast.score >= bestAccurate.score ? bestFast : bestAccurate
            }
            return bestAccurate
        }
        return bestFast
    }

    private func runVINOCR(pixelBuffer: CVPixelBuffer,
                           orientation: CGImagePropertyOrientation,
                           level: VNRequestTextRecognitionLevel) -> (vin: String, score: Int)? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer,
                                            orientation: orientation, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observations = request.results else { return nil }
        var best: (vin: String, score: Int)?
        var joined = ""
        for observation in observations {
            for candidate in observation.topCandidates(3) {
                if let match = VINOCR.bestMatch(in: candidate.string),
                   best == nil || match.score > best!.score {
                    best = (match.vin, match.score)
                }
            }
            if let line = observation.topCandidates(1).first?.string { joined += line }
        }
        // 反光把 VIN 切成两段时单行读不全，拼接后再找一次。
        if let match = VINOCR.bestMatch(in: joined), best == nil || match.score > best!.score {
            best = (match.vin, match.score)
        }
        return best
    }

    /// VIN 第 9 位校验位验证（权重法）。
    static func vinCheckDigitValid(_ vin: String) -> Bool {
        let transliteration: [Character: Int] = [
            "A": 1, "B": 2, "C": 3, "D": 4, "E": 5, "F": 6, "G": 7, "H": 8,
            "J": 1, "K": 2, "L": 3, "M": 4, "N": 5, "P": 7, "R": 9,
            "S": 2, "T": 3, "U": 4, "V": 5, "W": 6, "X": 7, "Y": 8, "Z": 9
        ]
        let weights = [8, 7, 6, 5, 4, 3, 2, 10, 0, 9, 8, 7, 6, 5, 4, 3, 2]
        let chars = Array(vin)
        guard chars.count == 17 else { return false }
        var sum = 0
        for (index, ch) in chars.enumerated() {
            let value = ch.isNumber ? ch.wholeNumberValue : transliteration[ch]
            guard let value else { return false }
            sum += value * weights[index]
        }
        let remainder = sum % 11
        let expected: Character = remainder == 10 ? "X" : Character(String(remainder))
        return chars[8] == expected
    }

    // MARK: 点按对焦

    @objc private func tapToFocus(_ gesture: UITapGestureRecognizer) {
        let point = gesture.location(in: view)
        // 点在按钮上时不抢对焦。
        if cancelButton.frame.contains(point) || torchButton.frame.contains(point) { return }
        showFocusBox(at: point)
        guard let device, let previewLayer else { return }
        let devicePoint = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        sessionQueue.async {
            guard (try? device.lockForConfiguration()) != nil else { return }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = devicePoint
            }
            if device.isFocusModeSupported(.autoFocus) {
                device.focusMode = .autoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = devicePoint
            }
            if device.isExposureModeSupported(.autoExpose) {
                device.exposureMode = .autoExpose
            }
            device.unlockForConfiguration()
        }
    }

    private func showFocusBox(at point: CGPoint) {
        focusBox.layer.borderColor = UIColor.systemYellow.cgColor
        focusBox.layer.borderWidth = 1.5
        focusBox.backgroundColor = .clear
        focusBox.isUserInteractionEnabled = false
        focusBox.frame = CGRect(x: point.x - 36, y: point.y - 36, width: 72, height: 72)
        if focusBox.superview == nil { view.addSubview(focusBox) }
        view.bringSubviewToFront(focusBox)
        focusBox.alpha = 1
        focusBox.transform = CGAffineTransform(scaleX: 1.25, y: 1.25)
        UIView.animate(withDuration: 0.25, animations: {
            self.focusBox.transform = .identity
        }) { _ in
            UIView.animate(withDuration: 0.4, delay: 0.5, animations: {
                self.focusBox.alpha = 0
            })
        }
    }

    @objc private func cancelTapped() {
        delivered = true
        pendingBarcode = nil
        barcodeWaitTask?.cancel()
        barcodeWaitTask = nil
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
        onCancel?()
        dismiss(animated: true)
    }

    @objc private func torchTapped() {
        guard let device, device.hasTorch else { return }
        let turnOn = device.torchMode != .on
        setTorch(on: turnOn)
        torchButton.setTitle(turnOn ? "关手电筒" : "手电筒", for: .normal)
    }

    private func setTorch(on: Bool) {
        guard let device, device.hasTorch,
              (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
    }
}

struct HongXunScannerView: UIViewControllerRepresentable {
    var onScan: (String, String) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> HongXunHongXunScannerViewController {
        let vc = HongXunHongXunScannerViewController()
        vc.onScan = onScan
        vc.onCancel = onCancel
        return vc
    }

    func updateUIViewController(_ uiViewController: HongXunHongXunScannerViewController, context: Context) {
        uiViewController.onScan = onScan
        uiViewController.onCancel = onCancel
    }
}

// MARK: - 主界面

/// Equatable 恒等：无外部参数，根视图状态变化不连带重算
/// 本模块 body（内部 @StateObject/@State/@AppStorage 变化
/// 仍照常更新）；常驻结构与登录态不变。
struct HongXunContentView: View, Equatable {
    static func == (lhs: HongXunContentView, rhs: HongXunContentView) -> Bool { true }
    @StateObject private var model = HongXunWebViewModel()
    @State private var showingAccount = false
    @State private var showingRecords = false
    @State private var confirmingClearRecords = false
    @State private var recordSearchText = ""
    /// 扫码查库（1.7.52）：记录页内打开扫码，只查本地记录，
    /// 不填入网页、不记新记录、不触发自动确认。
    @State private var showingLookupScanner = false
    @State private var lookupResult: ScanVinLookupResult?
    /// 检测提示开关在主页设置里，读同一键实时生效（模块常驻不重建）。
    @AppStorage("hongxun.diag.enabled") private var diagEnabled = false

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 44)
                ZStack(alignment: .bottomTrailing) {
                HongXunWebViewContainer(webView: model.webView)
                if let error = model.loadError {
                    errorOverlay(error)
                }
                }
            }
            toolbar
                .background(Color.white)
        }
        .background(Color.white)
        .preferredColorScheme(.light)
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .overlay(alignment: .top) {
            if model.isLoading {
                ProgressView()
                    .progressViewStyle(.linear)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                HStack(spacing: 6) {
                    if model.toastIsSuccess {
                        Image(systemName: "checkmark.circle.fill")
                    }
                    Text(toast).multilineTextAlignment(.center)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background((model.toastIsSuccess ? Color.green : Color.black).opacity(0.88), in: Capsule())
                .padding(.horizontal, 24)
                .padding(.bottom, 150)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if diagEnabled {
            Text(model.vinTapDiag)
                .font(.caption2)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.65), in: Capsule())
                .padding(.bottom, 8)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if let banner = model.scanLookupBanner {
                ScanVinLookupBannerView(result: banner) {
                    model.dismissScanLookupBanner()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 56)
                // 1.7.55：查库卡片纯显示、不挡点按（8 秒自动
                // 消失），不盖住入库确认弹窗的实际库位/确认入库。
                .allowsHitTesting(false)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.scanLookupBanner?.id)
        .animation(.easeInOut(duration: 0.2), value: model.toast)
        .fullScreenCover(isPresented: $model.showingScanner) {
            HongXunScannerView(
                onScan: { value, method in
                    model.showingScanner = false
                    model.scanCompleted()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        model.fillScannedValue(value, method: method)
                    }
                },
                onCancel: {
                    model.showingScanner = false
                    model.scanLookupOnNextScan = false
                    model.scanCancelled()
                }
            )
            .ignoresSafeArea()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("WorkHub.requestScan"))) { note in
            if (note.userInfo?["index"] as? Int) == 3 { startScan() }
        }
        .sheet(isPresented: $showingAccount) {
            accountSheet
        }
        .sheet(isPresented: $showingRecords) {
            recordsSheet
        }
        .alert("打开外部链接？",
               isPresented: Binding(
                   get: { model.pendingExternalURL != nil },
                   set: { if !$0 { model.pendingExternalURL = nil } }
               )) {
            Button("取消", role: .cancel) { model.pendingExternalURL = nil }
            Button("打开") {
                if let url = model.pendingExternalURL {
                    if url.scheme == "http" || url.scheme == "https" {
                        model.webView.load(URLRequest(url: url))
                    } else {
                        UIApplication.shared.open(url)
                    }
                }
                model.pendingExternalURL = nil
            }
        } message: {
            Text(model.pendingExternalURL?.absoluteString ?? "")
        }
    }


    /// 扫码记录搜索：完整车架号、后6位或任意片段均可，
    /// 不区分大小写，忽略首尾空格，输入即实时过滤。
    private var filteredScanRecords: [HongXunWebViewModel.ScanRecord] {
        let query = recordSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.scanRecords }
        return model.scanRecords.filter {
            $0.vin.localizedCaseInsensitiveContains(query)
                || $0.last6.localizedCaseInsensitiveContains(query)
        }
    }

    private var recordsSheet: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showingLookupScanner = true
                    } label: {
                        HStack {
                            Label("扫码查库", systemImage: "barcode.viewfinder")
                                .font(.body.weight(.semibold))
                            Spacer()
                            Text("只查不填")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("扫车架号只查本机上汽+鸿讯扫码记录：有记录显示之前数据，没有显示无记录。不填入网页、不记新记录。")
                }
                if model.scanRecords.isEmpty {
                    Text("还没有扫码记录。扫码成功后自动保存在本机。")
                        .foregroundStyle(.secondary)
                } else if filteredScanRecords.isEmpty {
                    Text("没有找到包含「\(recordSearchText)」的车架号记录。")
                        .foregroundStyle(.secondary)
                }
                ForEach(filteredScanRecords) { record in
                    Button {
                        UIPasteboard.general.string = record.vin
                        model.showToast("已复制 \(record.vin)")
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.vin)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("后6位 \(record.last6) · \(record.page) · \(record.method)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text(record.date.formatted(date: .abbreviated, time: .standard))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    // 搜索过滤后 offsets 对应过滤结果，按 id 删原记录。
                    let ids = offsets.map { filteredScanRecords[$0].id }
                    model.scanRecords.removeAll { ids.contains($0.id) }
                    model.saveScanRecords()
                }
            }
            .navigationTitle("扫码记录")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $recordSearchText, prompt: "搜索车架号（完整/后6位/片段）")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !model.scanRecords.isEmpty {
                        ShareLink(item: model.scanRecordsExportText) {
                            Label("导出", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack {
                        if !model.scanRecords.isEmpty {
                            Button("清空", role: .destructive) {
                                confirmingClearRecords = true
                            }
                        }
                        Button("完成") { showingRecords = false }
                    }
                }
            }
            .confirmationDialog("清空全部扫码记录？", isPresented: $confirmingClearRecords,
                                titleVisibility: .visible) {
                Button("清空", role: .destructive) { model.clearScanRecords() }
                Button("取消", role: .cancel) {}
            }
        }
        .presentationDetents([.medium, .large])
        // 扫码查库：同现有 VIN-only 扫码页；扫到只查本地记录
        // 显示结果，不调用填入/记录/自动确认任何一环。
        .fullScreenCover(isPresented: $showingLookupScanner) {
            HongXunScannerView(
                onScan: { value, _ in
                    showingLookupScanner = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        lookupResult = ScanVinLookup.lookup(
                            scannedValue: value, currentSource: "鸿讯物流",
                            currentRecords: model.scanRecords.map {
                                (id: $0.id, vin: $0.vin, page: $0.page,
                                 method: $0.method, date: $0.date)
                            })
                    }
                },
                onCancel: { showingLookupScanner = false }
            )
            .ignoresSafeArea()
        }
        .sheet(item: $lookupResult) { result in
            ScanVinLookupResultView(
                result: result,
                onRescan: {
                    lookupResult = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        showingLookupScanner = true
                    }
                },
                onClose: { lookupResult = nil })
        }
    }

    private var accountSheet: some View {
        NavigationStack {
            Form {
                Section("已保存账号") {
                    if let username = model.savedUsername {
                        LabeledContent("账号", value: username)
                        Text("密码已加密保存在本机钥匙串，不显示明文。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("还没有保存账号。手动登录成功后会自动保存，下次打开自动登录。")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Toggle("自动填充账号密码", isOn: $model.autoFillEnabled)
                    Toggle("自动登录", isOn: $model.autoLoginEnabled)
                        .disabled(!model.autoFillEnabled)
                    Toggle("点 VIN 框扫码", isOn: $model.vinTapScanEnabled)
                } footer: {
                    Text("打开软件到登录页自动填入并点登录；有验证码时只填账号密码，输完验证码自己点登录。点 VIN 输入框自动打开扫码，扫到填全部车架号并自动点确认；扫码取消后下一次点框可手动输入。")
                }
                if model.savedUsername != nil {
                    Section {
                        Button("清除已保存账号密码", role: .destructive) {
                            model.clearHongXunSavedCredential()
                        }
                    }
                }
            }
            .navigationTitle("账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingAccount = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var toolbar: some View {
        HStack(spacing: 2) {
            Button {
                model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .disabled(!model.canGoBack)
            .opacity(model.canGoBack ? 1 : 0.3)

            Button {
                model.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }

            Spacer(minLength: 4)

            Button {
                showingRecords = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 13, weight: .semibold))
                    Text("记录")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(minWidth: 58, minHeight: 44)
                .contentShape(Rectangle())
            }
            Button {
                showingAccount = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 13, weight: .semibold))
                    Text("账号")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(minWidth: 58, minHeight: 44)
                .contentShape(Rectangle())
            }
            Button {
                startScan()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "barcode.viewfinder")
                        .font(.system(size: 13, weight: .semibold))
                    Text("扫码")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(minWidth: 58, minHeight: 44)
                .contentShape(Rectangle())
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 44)
        .background(Color(.systemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }

    private func startScan() {
        model.markFocusedInput()
        model.scanLookupOnNextScan = true
        model.showingScanner = true
    }

    private func errorOverlay(_ error: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(error)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("重新加载") { model.reload() }
                .buttonStyle(.borderedProminent)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
