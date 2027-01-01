import SwiftUI
import WebKit
import AVFoundation
import Vision
import UIKit
import Security


// MARK: - 账号密码本机存储（Keychain）

struct SavedCredential: Codable {
    var username: String
    var password: String
}

enum CredentialStore {
    private static let service = "com.shidongliang.vwms.credentials"
    private static let account = "vwms-login"

    static func load() -> SavedCredential? {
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
        return try? JSONDecoder().decode(SavedCredential.self, from: data)
    }

    @discardableResult
    static func save(_ credential: SavedCredential) -> Bool {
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
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - 网页模型

final class VWMSWebViewModel: NSObject, ObservableObject {
    static let homeURL = URL(string: "https://vwms-pv.saicmotor.com/mobile/")!

    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var loadError: String?
    @Published var toast: String?
    @Published var toastIsSuccess = false
    @Published var pendingExternalURL: URL?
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
        guard let data = UserDefaults.standard.data(forKey: "vwms.scan.records"),
              let records = try? JSONDecoder().decode([ScanRecord].self, from: data)
        else { return [] }
        return records
    }()
    func saveScanRecords() {
        if scanRecords.count > 1000 { scanRecords = Array(scanRecords.prefix(1000)) }
        if let data = try? JSONEncoder().encode(scanRecords) {
            UserDefaults.standard.set(data, forKey: "vwms.scan.records")
        }
    }
    func clearScanRecords() {
        scanRecords = []
        UserDefaults.standard.removeObject(forKey: "vwms.scan.records")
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
    /// 正常入库/下线等业务点框扫描不比对（Ws 修正）。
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
        didSet { UserDefaults.standard.set(autoFillEnabled, forKey: "vwms.autofill.enabled") }
    }
    @Published var autoLoginEnabled: Bool {
        didSet { UserDefaults.standard.set(autoLoginEnabled, forKey: "vwms.autologin.enabled") }
    }
    /// 点 VIN 输入框自动打开原生扫码（拦截键盘）；账号页可关。
    @Published var vinTapScanEnabled: Bool {
        didSet {
            UserDefaults.standard.set(vinTapScanEnabled, forKey: "vwms.vintapscan.enabled")
            pushVinTapScanSetting()
        }
    }
    /// 下线扫描出现新的扫描成功信息后，自动进入下线驳运；账号页可关。
    /// 上汽检测提示（底部小条）：默认关闭，账号页开关独立持久化。
    @Published var diagEnabled: Bool {
        didSet { UserDefaults.standard.set(diagEnabled, forKey: "vwms.diag.enabled") }
    }
    /// 上汽点框检测显示（底部小条，不挡操作）：最近一次点按判定。
    @Published var vinTapDiag = "上汽检测：等待点 VIN 框"
    @Published var offlineScanToTransferEnabled: Bool {
        didSet {
            UserDefaults.standard.set(offlineScanToTransferEnabled,
                                      forKey: "vwms.offlineScanToTransfer.enabled")
            if !offlineScanToTransferEnabled {
                offlineScanToken += 1
                offlineTransferWatchTask?.cancel()
                offlineTransferWatchTask = nil
            }
        }
    }
    /// VIN 框点击请求打开扫码的回调（VWMSContentView 设置）。
    var onRequestScan: (() -> Void)?
    /// 本次扫码是否由点 VIN 框触发（取消后下一次点框放行手输）。
    private var vinTapScanActive = false
    private var lastVinTapScanAt: Date?
    /// 原生侧扫码抑制截止：识别填入后一段时间内网页 VIN 拦截请求一律忽略。
    /// 抑制只存网页 JS 时页面跳转/重载就丢失（新文档硬抑制为 0），
    /// 页面自动聚焦 VIN 框即误判重开扫码——循环根因之一，故原生再加一道。
    private var vinTapSuppressUntil: Date?
    /// 下线扫描成功监听：每次扫码一个 token，新扫码/关开关使旧监听失效，
    /// 保证每次扫码最多自动进一次下线驳运。
    private var offlineScanToken = 0
    private var offlineFillSucceededToken: Int?
    /// 本次填入成功时刻：同车重扫成功文案与 baseline 完全相同时，
    /// 靠「填入后宽限期仍含本次后 6 位」判定本次成功（见监听）。
    private var offlineFillSucceededAt: Date?
    private var offlineTransferWatchTask: Task<Void, Never>?
    /// 下线驳运手动结束成功监听（1.7.45）：只监听不代点，
    /// 成功后自动退回下线管理；新一次点按作废旧监听。
    private var endTransferWatchTask: Task<Void, Never>?
    private var endTransferToken = 0
    /// 快捷目标页路由记忆：子项名 → URL。手动进过一次目标页后记住，
    /// 之后快捷优先直接跳路由，不再依赖模拟点击一级模块（首页点击无效的兜底）。
    @Published var rememberedRoutes: [String: String] =
        UserDefaults.standard.dictionary(forKey: "vwms.quick.routes") as? [String: String] ?? [:]
    /// 去掉 URL query / hash-query 中的 token 类参数，只留路由本身。
    static func sanitizedRoute(_ url: String) -> String? {
        guard var comps = URLComponents(string: url),
              let host = comps.host?.lowercased(),
              host == "saicmotor.com" || host.hasSuffix(".saicmotor.com") else { return nil }
        let bad = ["token", "auth", "session", "ticket", "sign", "secret",
                   "password", "passwd", "credential", "accesskey", "apikey"]
        func keep(_ item: URLQueryItem) -> Bool {
            let name = item.name.lowercased()
            return !bad.contains { name.contains($0) } && name != "code" && name != "key"
        }
        if let items = comps.queryItems {
            let kept = items.filter(keep)
            comps.queryItems = kept.isEmpty ? nil : kept
        }
        if let frag = comps.fragment, let q = frag.firstIndex(of: "?") {
            let path = String(frag[..<q])
            let query = String(frag[frag.index(after: q)...])
            let kept = query.split(separator: "&").filter { pair in
                let name = pair.split(separator: "=").first.map(String.init)?.lowercased() ?? ""
                return !bad.contains { name.contains($0) } && name != "code" && name != "key"
            }
            comps.fragment = kept.isEmpty ? path : path + "?" + kept.joined(separator: "&")
        }
        return comps.string
    }
    static let quickRouteTargets: Set<String> = [
        "入库扫描", "入库检查", "下线扫描",
        "下线驳运", "入库驳运", "无计划移位（驳运）"
    ]
    /// 子项别名：页面写法可能与快捷名不一致时兼容匹配（规范名 → 页面可能写法）。
    static let quickChildAliases: [String: [String]] = [
        "无计划移位（驳运）": ["无计划移位（驳运）", "无计划移位(驳运)", "无计划移位"]
    ]
    /// 手动登录时捕获、等确认登录成功后再存 Keychain 的账号密码。
    /// 不弹保存确认（弹窗容易在页面跳转时被错过，导致每次重开都要手输）；
    /// 也不在点登录瞬间就存，避免把输错的密码存下来覆盖正确的。
    private var pendingCapturedCredential: SavedCredential?
    /// 暂存凭据捕获时间：过期未确认进站内就丢弃，防止错密码暂存
    /// 很久后、靠别的正确登录进站内时被误存覆盖。
    private var pendingCapturedAt: Date?
    private var credentialSaveWatchTask: Task<Void, Never>?
    /// 自动登录防循环：上次自动点击登录的时间、在途标记与本次启动点击次数。
    /// 检测可以多次重试（SPA 渲染延迟），但真正点击登录最多 3 次，
    /// 避免保存的密码已失效时反复提交触发账号锁定。
    private var lastAutoLoginAttemptAt: Date?
    private var autoLoginAttemptInFlight = false
    private var autoLoginClickCount = 0
    private var autoFillRetryTask: Task<Void, Never>?
    /// 用户手动编辑过登录框的时刻：窗口内自动登录不填不点，
    /// 不劫持手动换号（清空框想换号时不把保存账号塞回去）。
    private var lastManualLoginEditAt: Date?
    private var lastCaptchaToastAt: Date?

    let webView: WKWebView
    private var toastTask: Task<Void, Never>?

    override init() {
        UserDefaults.standard.register(defaults: ["vwms.autofill.enabled": true,
                                                  "vwms.autologin.enabled": true,
                                                  "vwms.vintapscan.enabled": true,
                                                  "vwms.offlineScanToTransfer.enabled": true,
                                                  "vwms.diag.enabled": false])
        autoFillEnabled = UserDefaults.standard.bool(forKey: "vwms.autofill.enabled")
        autoLoginEnabled = UserDefaults.standard.bool(forKey: "vwms.autologin.enabled")
        vinTapScanEnabled = UserDefaults.standard.bool(forKey: "vwms.vintapscan.enabled")
        offlineScanToTransferEnabled =
            UserDefaults.standard.bool(forKey: "vwms.offlineScanToTransfer.enabled")
        diagEnabled = UserDefaults.standard.bool(forKey: "vwms.diag.enabled")
        savedUsername = CredentialStore.load()?.username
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
            WKUserScript(source: Self.routeScript,
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: true))
        config.userContentController.addUserScript(
            WKUserScript(source: Self.vinTapScript(
                            enabled: UserDefaults.standard.bool(forKey: "vwms.vintapscan.enabled")),
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false))
        config.userContentController.addUserScript(
            WKUserScript(source: Self.endTransferScript,
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: config)
        // 强制浅色白底：刚打开顶部不要黑底，立即生效。
        webView.overrideUserInterfaceStyle = .light
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        super.init()
        // 旧版记住的路由可能带过期 token 参数，启动时统一清洗，
        // 避免快捷跳转带过期参数被踢回登录页。
        var cleaned: [String: String] = [:]
        for (child, url) in rememberedRoutes {
            if let clean = Self.sanitizedRoute(url) { cleaned[child] = clean }
        }
        if cleaned != rememberedRoutes {
            rememberedRoutes = cleaned
            UserDefaults.standard.set(cleaned, forKey: "vwms.quick.routes")
        }
        config.userContentController.add(WeakScriptMessageHandler(self), name: "vwmsCred")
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
    }

    @objc private func appDidBecomeActive() {
        scheduleAutoFillRetries()
        checkPendingCredentialSave()
    }

    private var didStartInitialLoad = false
    @objc private func hubTabChanged(_ note: Notification) {
        guard (note.userInfo?["index"] as? Int) == 0 else { return }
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
          var known = ['入库扫描','入库检查','下线扫描','下线驳运','入库驳运',
                       '无计划移位（驳运）','无计划移位(驳运)','出库扫描','库存查询'];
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
          var names = ['入库管理','下线管理','出库管理','库存管理','库内管理','备车管理'];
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
    /// 之后轮询约 3 秒，只点填入后新出现的文字恰为「确认」的按钮一次
    /// （填入前已可见的确认不点，避免误点旧弹窗/其它表单）；
    /// （Ws 要求扫完自动点确认）；只点「确认」，不点提交/保存/入库等。
    /// 系统里只要车架号后 6 位：扫码结果取最后 6 位填入，
    /// 剪贴板和提示也都是这后 6 位；结果不足 6 位则原样填入。
    func fillScannedValue(_ rawValue: String, method: String = "条码") {
        // 1.7.52：撤销 1.7.51 扫码查重弹框拦截。正常扫码
        // 识别后先查本地记录（必须在记本次记录之前查，免得
        // 把本次算进去）：有相同 VIN 显示之前数据小卡片，
        // 没有不显示；显示非阻塞，紧接着照常填后 6 位/确认/
        // 进驳运，不拦截、不延迟。查库本身不新增记录，
        // 正常流程该记的记录照常记（下面 recordScan）。
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.count > 6 ? String(trimmed.suffix(6)) : trimmed
        // 完整 VIN 只用于弹窗/列表比对（填入仍后 6 位）：从扫描结果
        // 提取 17 位完整 VIN；提取不到（只扫到后 6 位等）为空，
        // 之后不自动点选择/确认/开始驳运。
        let fullVin: String = {
            let upper = trimmed.uppercased()
            guard let re = try? NSRegularExpression(
                    pattern: "(?<![A-Z0-9])[A-HJ-NPR-Z0-9]{17}(?![A-Z0-9])"),
                  let m = re.firstMatch(
                    in: upper, range: NSRange(upper.startIndex..., in: upper)),
                  let r = Range(m.range, in: upper) else { return "" }
            return String(upper[r])
        }()
        if scanLookupOnNextScan {
            showScanLookupBannerIfFound(ScanVinLookup.lookup(
            scannedValue: rawValue, currentSource: "上汽仓储",
            currentRecords: scanRecords.map {
                (id: $0.id, vin: $0.vin, page: $0.page,
                 method: $0.method, date: $0.date)
            }))
        }
        scanLookupOnNextScan = false
        recordScan(vin: trimmed, last6: value, method: method)
        UIPasteboard.general.string = value
        offlineScanToken += 1
        let scanToken = offlineScanToken
        offlineFillSucceededToken = nil
        offlineFillSucceededAt = nil
        offlineTransferWatchTask?.cancel()
        offlineTransferWatchTask = nil
        guard offlineScanToTransferEnabled else {
            performFillScannedValue(value, fullVin: fullVin, scanToken: scanToken, offlineBaseline: nil)
            return
        }
        // 填入前先记下扫描页已有的成功信息签名。之后只有签名变化
        // （本次扫码新出现的成功信息）才自动进对应驳运，进页面时看到的
        // 旧成功记录不会误跳。下线扫描→下线驳运、入库扫描→入库驳运。
        let flows: [(scan: String, parent: String, transfer: String)] = [
            ("下线扫描", "下线管理", "下线驳运"),
            ("入库扫描", "入库管理", "入库驳运")
        ]
        func tryFlow(_ index: Int) {
            guard index < flows.count else {
                performFillScannedValue(value, fullVin: fullVin, scanToken: scanToken,
                                        offlineBaseline: nil)
                return
            }
            let flow = flows[index]
            fetchOfflineScanSnapshot(value: value, targetTitle: flow.scan,
                                     markOldSuccess: true) { [weak self] snapshot in
                guard let self, self.offlineScanToken == scanToken else { return }
                if snapshot?["title"] == flow.scan, snapshot?["hasVin"] == "1" {
                    let baseline = snapshot?["signature"] ?? ""
                    self.startOfflineTransferWatch(value: value, fullVin: fullVin,
                                                   scanToken: scanToken,
                                                   baseline: baseline,
                                                   scanTitle: flow.scan,
                                                   parent: flow.parent,
                                                   transferTitle: flow.transfer)
                    self.performFillScannedValue(value, fullVin: fullVin, scanToken: scanToken,
                                                 offlineBaseline: baseline)
                } else {
                    tryFlow(index + 1)
                }
            }
        }
        tryFlow(0)
    }

    /// 下线扫描页快照：标题判定、是否有 VIN 输入框、成功信息签名，
    /// 以及成功信息里是否含本次扫码后 6 位。
    private func fetchOfflineScanSnapshot(
        value: String,
        targetTitle: String = "下线扫描",
        markOldSuccess: Bool = false,
        completion: @escaping ([String: String]?) -> Void
    ) {
        guard let data = try? JSONSerialization.data(
                withJSONObject: [value, targetTitle, markOldSuccess ? "1" : ""]),
              let json = String(data: data, encoding: .utf8) else {
            completion(nil)
            return
        }
        let js = """
        (function(){
          var args = \(json);
          var value = (args[0] || '').toUpperCase();
          var targetTitle = args[1] || '';
          var markOld = args[2] === '1';
          function norm(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
          function visible(el){
            if (!el || !el.getBoundingClientRect) return false;
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) return false;
            var st = getComputedStyle(el);
            return st.display !== 'none' && st.visibility !== 'hidden' && st.opacity !== '0';
          }
          var hasVin = false;
          var inputs = document.querySelectorAll('input, textarea');
          for (var i = 0; i < inputs.length; i++) {
            var ph = (inputs[i].getAttribute('placeholder') || '').toUpperCase();
            if (ph.indexOf('VIN') >= 0 && visible(inputs[i])) { hasVin = true; break; }
          }
          var title = '';
          var sels = ['.van-nav-bar__title', '[class*="nav-bar__title"]',
                      '[class*="navbar__title"]', '[class*="navBar__title"]',
                      '[class*="nav-title"]', '[class*="page-title"]',
                      '[class*="header-title"]', 'header h1', 'header h2',
                      '.van-nav-bar .van-ellipsis'];
          for (var s = 0; s < sels.length && !title; s++) {
            var els = [];
            try { els = document.querySelectorAll(sels[s]); } catch(e) {}
            for (var j = 0; j < els.length; j++) {
              if (visible(els[j]) &&
                  norm(els[j].innerText || els[j].textContent || '') === targetTitle) {
                title = targetTitle;
                break;
              }
            }
          }
          if (!title) {
            var topLimit = (window.innerHeight || 0) * 0.18;
            var all = document.querySelectorAll(
              'div, span, p, h1, h2, h3, header, nav, section, a');
            for (var k = 0; k < all.length; k++) {
              var el = all[k];
              if (norm(el.innerText || el.textContent || '') !== targetTitle) continue;
              if (!visible(el)) continue;
              var r = el.getBoundingClientRect();
              if (r.top < 0 || r.top > topLimit) continue;
              var size = parseFloat(getComputedStyle(el).fontSize) || 0;
              if (size >= (hasVin ? 14 : 18)) { title = targetTitle; break; }
            }
          }
          var lines = ((document.body && document.body.innerText) || '')
            .split(/\\r?\\n/)
            .map(function(line){ return line.trim(); })
            .filter(function(line){ return !!line; });
          var relevant = [];
          for (var n = 0; n < lines.length; n++) {
            if (lines[n].indexOf('扫描成功') >= 0) {
              relevant.push(lines.slice(n, n + 8).join('|'));
            }
          }
          var successText = relevant.join('||');
          var hash = 0;
          for (var c = 0; c < successText.length; c++) {
            hash = ((hash << 5) - hash + successText.charCodeAt(c)) | 0;
          }
          // 新出现信号：填入前给已有「扫描成功」最小元素打标记；
          // 之后出现未标记的成功元素 = 本次新渲染的成功信息，
          // 即使文案与旧的逐字相同（同车重扫）也算本次成功。
          var hasNewSuccess = false;
          var cand = document.querySelectorAll('div, span, p, li, td, section');
          for (var m = 0; m < cand.length; m++) {
            var el = cand[m];
            var et = norm(el.innerText || el.textContent || '');
            if (et.indexOf('扫描成功') < 0 || et.length > 240) continue;
            var childHas = false;
            for (var ch = 0; ch < el.children.length; ch++) {
              if (norm(el.children[ch].innerText || el.children[ch].textContent || '')
                    .indexOf('扫描成功') >= 0) { childHas = true; break; }
            }
            if (childHas || !visible(el)) continue;
            if (markOld) {
              try { el.setAttribute('data-vwms-old-success', '1'); } catch(e) {}
            } else if (!el.getAttribute('data-vwms-old-success')) {
              hasNewSuccess = true;
            }
          }
          return {
            title: title,
            hasVin: hasVin ? '1' : '0',
            hasSuccess: relevant.length ? '1' : '0',
            hasNewSuccess: hasNewSuccess ? '1' : '0',
            hasValue: (value && successText.toUpperCase().indexOf(value) >= 0) ? '1' : '0',
            signature: relevant.length ? (String(hash) + ':' + successText.length) : ''
          };
        })()
        """
        webView.evaluateJavaScript(js) { result, _ in
            DispatchQueue.main.async {
                completion(result as? [String: String])
            }
        }
    }

    private func offlineScanSnapshot(value: String,
                                     targetTitle: String = "下线扫描") async -> [String: String]? {
        await withCheckedContinuation { continuation in
            fetchOfflineScanSnapshot(value: value, targetTitle: targetTitle) { snapshot in
                continuation.resume(returning: snapshot)
            }
        }
    }

    /// 本次扫码填入后监听扫描成功信息，含本次后 6 位时自动进对应
    /// 驳运。判定本次成功三路任一：签名与填入前不同（先消失再出现
    /// 也算）；出现填入前未标记的新成功元素（同车重扫文案不变但
    /// 重新渲染）；签名与 baseline 相同但本次填入已成功且过宽限期
    /// 后成功信息仍在（页面不重渲染时靠填入时间兜底——旧信息在
    /// 填入成功前/宽限期内绝不触发，填入失败监听会被取消）。
    /// 等填入/点确认流程结束后再跳，避免确认轮询误点驳运页按钮。
    private func startOfflineTransferWatch(value: String, fullVin: String, scanToken: Int,
                                           baseline: String,
                                           scanTitle: String = "下线扫描",
                                           parent: String = "下线管理",
                                           transferTitle: String = "下线驳运") {
        offlineTransferWatchTask?.cancel()
        offlineTransferWatchTask = Task { @MainActor [weak self] in
            var sawSignatureChange = baseline.isEmpty
            var sawNewSuccess = false
            for attempt in 0..<300 {
                if attempt > 0 { try? await Task.sleep(nanoseconds: 100_000_000) }
                if Task.isCancelled { return }
                guard let self,
                      self.offlineScanToken == scanToken,
                      self.offlineScanToTransferEnabled else { return }
                let snapshot = await self.offlineScanSnapshot(value: value, targetTitle: scanTitle)
                if Task.isCancelled { return }
                if (snapshot?["signature"] ?? "") != baseline {
                    sawSignatureChange = true
                }
                if snapshot?["hasNewSuccess"] == "1" {
                    sawNewSuccess = true
                }
                // 同文案兜底：baseline 非空且签名未变时，必须本次
                // 填入已成功、且距填入成功 ≥2.8 秒（给页面处理/
                // 报错时间），成功信息仍含本次后 6 位才算本次成功；
                // 单是页面留着旧信息、或本次填入失败，都不跳。
                let sameSignatureTimed = !baseline.isEmpty
                    && (snapshot?["signature"] ?? "") == baseline
                    && self.offlineFillSucceededToken == scanToken
                    && (self.offlineFillSucceededAt.map {
                            Date().timeIntervalSince($0) >= 2.8
                        } ?? false)
                guard self.offlineScanToken == scanToken,
                      self.offlineScanToTransferEnabled,
                      sawSignatureChange || sawNewSuccess || sameSignatureTimed,
                      snapshot?["title"] == scanTitle,
                      snapshot?["hasSuccess"] == "1",
                      snapshot?["hasValue"] == "1",
                      !(snapshot?["signature"] ?? "").isEmpty else {
                    continue
                }
                // 等本次填入/自动点确认结束；填入失败时监听会被取消。
                var fillWaitTicks = 0
                while self.offlineFillSucceededToken != scanToken {
                    fillWaitTicks += 1
                    if fillWaitTicks > 200 { return }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    if Task.isCancelled { return }
                    guard self.offlineScanToken == scanToken,
                          self.offlineScanToTransferEnabled else { return }
                }
                if self.isQuickNavigating { continue }
                try? await Task.sleep(nanoseconds: 100_000_000)
                if Task.isCancelled { return }
                guard self.offlineScanToken == scanToken,
                      self.offlineScanToTransferEnabled,
                      !self.isQuickNavigating else { return }
                self.offlineTransferWatchTask = nil
                self.quickNavigate(parent: parent, child: transferTitle, viaParent: true) { [weak self] _ in
                    // 不只看快捷回调：路由跳转若整页刷新，回调可能失败，
                    // 填入前还会再确认当前确实是下线驳运页。
                    self?.fillOfflineTransferAfterNavigation(value: value, fullVin: fullVin,
                                                             scanToken: scanToken,
                                                             transferTitle: transferTitle)
                }
                return
            }
        }
    }

    /// 自动进下线驳运后，把刚才扫的后 6 位填入驳运页 VIN 输入框，
    /// 触发 input/change/Enter/blur 并自动点「确认」一次（复用扫码
    /// 填入逻辑，只点确认，不点提交/保存）。其它必填项不乱填，
    /// 填完停下并 toast 提示。开关关/新扫码后不再填。
    private func fillOfflineTransferAfterNavigation(value: String, fullVin: String, scanToken: Int,
                                                    transferTitle: String = "下线驳运") {
        Task { @MainActor [weak self] in
            for _ in 0..<160 {
                guard let self,
                      self.offlineScanToken == scanToken,
                      self.offlineScanToTransferEnabled else { return }
                let snapshot = await self.offlineScanSnapshot(
                    value: value, targetTitle: transferTitle)
                if Task.isCancelled { return }
                guard self.offlineScanToken == scanToken,
                      self.offlineScanToTransferEnabled else { return }
                if snapshot?["title"] == transferTitle,
                   snapshot?["hasVin"] == "1" {
                    self.performFillScannedValue(
                        value, fullVin: fullVin, scanToken: scanToken, offlineBaseline: nil,
                        toastLabel: "已自动填入\(transferTitle)", onComplete: nil)
                    return
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
                if Task.isCancelled { return }
            }
            guard let self,
                  self.offlineScanToken == scanToken,
                  self.offlineScanToTransferEnabled else { return }
            self.showToast("未找到\(transferTitle) VIN 输入框，请手动填入 \(value)")
        }
    }

    // MARK: 下线驳运手动结束 → 自动退回下线管理（1.7.45）

    /// 只监听 Ws 手动点「结束驳运」（脚本只认 isTrusted 真实点按，
    /// 不代点、不拦截）：点后轮询页面，成功信号任一才退回下线
    /// 管理——新出现成功提示、页面已离开下线驳运、或结束按钮
    /// 持续消失且无加载/确认弹窗；出现失败提示或超时不返回。
    /// 若点了结束先弹确认框，等 Ws 手动确认（不自动点确认），
    /// 监听自动延长；取消确认则静默停。
    func handleEndTransferTap() {
        endTransferToken += 1
        let token = endTransferToken
        endTransferWatchTask?.cancel()
        endTransferWatchTask = Task { @MainActor [weak self] in
            let started = Date()
            var deadline = started.addingTimeInterval(30)
            var sawConfirmDialog = false
            var confirmGoneAt: Date?
            var endGonePolls = 0
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 200_000_000)
                if Task.isCancelled { return }
                guard let self, self.endTransferToken == token else { return }
                let snap = await self.endTransferSnapshot()
                if Task.isCancelled { return }
                guard self.endTransferToken == token, let snap else { continue }
                let title = snap["title"] ?? ""
                if snap["failure"] == "1" {
                    self.showToast("结束驳运未成功，未自动返回")
                    return
                }
                if title == "下线管理" {
                    self.showToast("操作成功：已退回下线管理", success: true)
                    return
                }
                if snap["confirmDialog"] == "1" {
                    sawConfirmDialog = true
                    confirmGoneAt = nil
                    deadline = max(deadline, Date().addingTimeInterval(60))
                    endGonePolls = 0
                    continue
                }
                if sawConfirmDialog, confirmGoneAt == nil {
                    confirmGoneAt = Date()
                }
                let elapsed = Date().timeIntervalSince(started)
                if snap["success"] == "1" {
                    self.returnToOfflineManagement(token: token)
                    return
                }
                // 页面已离开下线驳运（标题变成其它页）且无失败：算成功。
                if elapsed > 0.6, !title.isEmpty, title != "下线驳运" {
                    self.returnToOfflineManagement(token: token)
                    return
                }
                // 结束按钮持续消失 ≥1.6 秒、无加载：卡片已结束。
                if elapsed > 0.6, snap["hasEnd"] == "0", snap["loading"] == "0" {
                    endGonePolls += 1
                    if endGonePolls >= 8 {
                        self.returnToOfflineManagement(token: token)
                        return
                    }
                } else {
                    endGonePolls = 0
                }
                // 确认框消失 3 秒仍无成功信号：多半是取消，静默停。
                if let gone = confirmGoneAt,
                   Date().timeIntervalSince(gone) > 3,
                   snap["hasEnd"] == "1" {
                    return
                }
            }
        }
    }

    private func endTransferSnapshot() async -> [String: String]? {
        let js = """
        (function(){
          function norm(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
          function visible(el){
            if (!el || !el.getBoundingClientRect) return false;
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) return false;
            var st = getComputedStyle(el);
            return st.display !== 'none' && st.visibility !== 'hidden' && st.opacity !== '0';
          }
          var title = '';
          var sels = ['.van-nav-bar__title', '[class*="nav-bar__title"]',
                      '[class*="navbar__title"]', '[class*="navBar__title"]',
                      '[class*="nav-title"]', '[class*="page-title"]',
                      '[class*="header-title"]', '.van-nav-bar .van-ellipsis'];
          for (var s = 0; s < sels.length && !title; s++) {
            var els = [];
            try { els = document.querySelectorAll(sels[s]); } catch(e) {}
            for (var j = 0; j < els.length; j++) {
              if (visible(els[j])) {
                title = norm(els[j].innerText || els[j].textContent || '');
                if (title) break;
              }
            }
          }
          if (!title) {
            var topLimit = (window.innerHeight || 0) * 0.18;
            var all = document.querySelectorAll('div, span, p, h1, h2, h3, header, nav');
            for (var k = 0; k < all.length; k++) {
              var t = norm(all[k].innerText || all[k].textContent || '');
              if (t !== '下线驳运' && t !== '下线管理') continue;
              if (!visible(all[k])) continue;
              var r = all[k].getBoundingClientRect();
              if (r.top < 0 || r.top > topLimit) continue;
              if ((parseFloat(getComputedStyle(all[k]).fontSize) || 0) >= 14) { title = t; break; }
            }
          }
          var hasEnd = false, success = false, failure = false;
          var cand = document.querySelectorAll('button, a, div, span, p, li');
          for (var i = 0; i < cand.length; i++) {
            var el = cand[i];
            var et = norm(el.innerText || el.textContent || '');
            if (!et || et.length > 120) continue;
            if (!visible(el)) continue;
            if (et === '结束驳运') hasEnd = true;
            if (el.getAttribute('data-vwms-old-result')) continue;
            var childSame = false;
            for (var ch = 0; ch < el.children.length; ch++) {
              if (norm(el.children[ch].innerText || el.children[ch].textContent || '') === et) {
                childSame = true; break;
              }
            }
            if (childSame) continue;
            if (et.length <= 40 &&
                (et.indexOf('结束成功') >= 0 || et.indexOf('驳运成功') >= 0 ||
                 et.indexOf('操作成功') >= 0 || et.indexOf('提交成功') >= 0 ||
                 et === '成功' || et.indexOf('已结束') >= 0)) success = true;
            if (et.length <= 60 &&
                (et.indexOf('结束失败') >= 0 || et.indexOf('操作失败') >= 0 ||
                 et.indexOf('提交失败') >= 0)) failure = true;
          }
          var confirmDialog = false;
          var dialogs = document.querySelectorAll(
            '.van-dialog, [class*="dialog"], [class*="Dialog"], [role="dialog"], .van-popup');
          for (var d = 0; d < dialogs.length; d++) {
            if (!visible(dialogs[d])) continue;
            var dt = norm(dialogs[d].innerText || dialogs[d].textContent || '');
            if (dt.indexOf('确认') >= 0 && dt.indexOf('取消') >= 0) {
              confirmDialog = true; break;
            }
          }
          var loading = false;
          var loads = document.querySelectorAll(
            '.van-loading, [class*="loading"], [class*="Loading"]');
          for (var l = 0; l < loads.length; l++) {
            if (visible(loads[l])) { loading = true; break; }
          }
          return { title: title,
                   hasEnd: hasEnd ? '1' : '0',
                   success: success ? '1' : '0',
                   failure: failure ? '1' : '0',
                   confirmDialog: confirmDialog ? '1' : '0',
                   loading: loading ? '1' : '0' };
        })()
        """
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { result, _ in
                DispatchQueue.main.async {
                    continuation.resume(returning: result as? [String: String])
                }
            }
        }
    }

    /// 退回下线管理：点页面返回箭头（最多 3 级）/找「下线管理」
    /// 入口点击，标题确认到达才算成功；已在下线管理直接提示。
    private func returnToOfflineManagement(token: Int) {
        let body = """
        function sleep(ms){ return new Promise(function(r){ setTimeout(r, ms); }); }
        function norm(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
        function visible(el){
          if (!el || !el.getBoundingClientRect) return false;
          var r = el.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return false;
          var st = getComputedStyle(el);
          return st.display !== 'none' && st.visibility !== 'hidden' && st.opacity !== '0';
        }
        function topTitleIs(wantText){
          var want = norm(wantText);
          var sels = ['.van-nav-bar__title', '[class*="nav-bar__title"]',
                      '[class*="navbar__title"]', '[class*="navBar__title"]',
                      '[class*="nav-title"]', '[class*="page-title"]',
                      '[class*="header-title"]', '.van-nav-bar .van-ellipsis'];
          for (var s = 0; s < sels.length; s++) {
            var els = [];
            try { els = document.querySelectorAll(sels[s]); } catch(e) {}
            for (var i = 0; i < els.length; i++) {
              if (visible(els[i]) &&
                  norm(els[i].innerText || els[i].textContent || '') === want) return true;
            }
          }
          var topLimit = (window.innerHeight || 0) * 0.18;
          var all = document.querySelectorAll('div, span, p, h1, h2, h3, header, nav, section, a');
          for (var k = 0; k < all.length; k++) {
            if (norm(all[k].innerText || all[k].textContent || '') !== want) continue;
            if (!visible(all[k])) continue;
            var r = all[k].getBoundingClientRect();
            if (r.top < 0 || r.top > topLimit) continue;
            if ((parseFloat(getComputedStyle(all[k]).fontSize) || 0) >= 14) return true;
          }
          return false;
        }
        function tap(el){
          try { el.scrollIntoView({block: 'center'}); } catch(e) {}
          var r = el.getBoundingClientRect();
          var x = r.left + r.width / 2, y = r.top + r.height / 2;
          try {
            el.dispatchEvent(new MouseEvent('click',
              {bubbles: true, cancelable: true, composed: true,
               clientX: x, clientY: y, button: 0, buttons: 1, view: window}));
          } catch(e) { try { el.click(); } catch(e2) {} }
        }
        async function waitTitle(ms){
          var waited = 0;
          while (waited <= ms) {
            if (topTitleIs('下线管理')) return true;
            await sleep(60);
            waited += 60;
          }
          return topTitleIs('下线管理');
        }
        if (topTitleIs('下线管理')) return 'ok';
        for (var back = 0; back < 3; back++) {
          var sels = ['.van-nav-bar__left', '.van-icon-arrow-left',
                      '[class*="nav-bar__left"]', '[class*="icon-arrow-left"]',
                      '.van-nav-bar .van-icon'];
          var tapped = false;
          for (var s = 0; s < sels.length && !tapped; s++) {
            var els = [];
            try { els = document.querySelectorAll(sels[s]); } catch(e) {}
            for (var i = 0; i < els.length; i++) {
              if (visible(els[i])) { tap(els[i]); tapped = true; break; }
            }
          }
          if (!tapped) { try { history.back(); } catch(e) {} }
          if (await waitTitle(1500)) return 'ok';
          if (topTitleIs('下线驳运')) continue;
          // 已退到其它页：找「下线管理」入口点进去。
          var all = document.querySelectorAll('a, button, div, span, li, p, section');
          var best = null;
          for (var j = 0; j < all.length; j++) {
            var t = norm(all[j].innerText || all[j].textContent || '');
            if (t !== '下线管理' || !visible(all[j])) continue;
            var rr = all[j].getBoundingClientRect();
            if (!best || rr.width * rr.height < best.area) {
              best = { el: all[j], area: rr.width * rr.height };
            }
          }
          if (best) {
            tap(best.el);
            if (await waitTitle(2000)) return 'ok';
          }
        }
        return topTitleIs('下线管理') ? 'ok' : 'fail';
        """
        webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.endTransferToken == token else { return }
                if case .success(let value) = result, (value as? String) == "ok" {
                    self.showToast("操作成功：结束驳运，已退回下线管理", success: true)
                } else {
                    self.showToast("结束驳运成功，请手动返回下线管理")
                }
            }
        }
    }

    /// 监听手动点「结束驳运」：只认下线驳运页标题下的真实点按，
    /// 点前给已有成功/失败提示打标记（旧提示不算本次结果），
    /// 不拦截、不代点，网页原流程照常。
    static let endTransferScript = """
    (function(){
      if (window.__vwmsEndTransferInstalled) return;
      window.__vwmsEndTransferInstalled = true;
      function norm(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
      function visible(el){
        if (!el || !el.getBoundingClientRect) return false;
        var r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return false;
        var st = getComputedStyle(el);
        return st.display !== 'none' && st.visibility !== 'hidden' && st.opacity !== '0';
      }
      function topTitleIs(want){
        var sels = ['.van-nav-bar__title', '[class*="nav-bar__title"]',
                    '[class*="navbar__title"]', '[class*="navBar__title"]',
                    '[class*="nav-title"]', '[class*="page-title"]',
                    '[class*="header-title"]', '.van-nav-bar .van-ellipsis'];
        for (var s = 0; s < sels.length; s++) {
          var els = [];
          try { els = document.querySelectorAll(sels[s]); } catch(e) {}
          for (var i = 0; i < els.length; i++) {
            if (visible(els[i]) &&
                norm(els[i].innerText || els[i].textContent || '') === want) return true;
          }
        }
        var topLimit = (window.innerHeight || 0) * 0.18;
        var all = document.querySelectorAll('div, span, p, h1, h2, h3, header, nav');
        for (var k = 0; k < all.length; k++) {
          if (norm(all[k].innerText || all[k].textContent || '') !== want) continue;
          if (!visible(all[k])) continue;
          var r = all[k].getBoundingClientRect();
          if (r.top < 0 || r.top > topLimit) continue;
          if ((parseFloat(getComputedStyle(all[k]).fontSize) || 0) >= 14) return true;
        }
        return false;
      }
      document.addEventListener('click', function(ev){
        try {
          if (!ev.isTrusted) return;
          var cur = ev.target, hit = false;
          for (var d = 0; d < 5 && cur; d++) {
            if (norm(cur.innerText || cur.textContent || '') === '结束驳运') {
              hit = true; break;
            }
            cur = cur.parentElement;
          }
          if (!hit) return;
          if (!topTitleIs('下线驳运')) return;
          var cand = document.querySelectorAll('div, span, p, li');
          for (var i = 0; i < cand.length; i++) {
            var et = norm(cand[i].innerText || cand[i].textContent || '');
            if (et.length <= 60 &&
                (et.indexOf('成功') >= 0 || et.indexOf('失败') >= 0 ||
                 et.indexOf('已结束') >= 0)) {
              try { cand[i].setAttribute('data-vwms-old-result', '1'); } catch(e) {}
            }
          }
          window.webkit.messageHandlers.vwmsCred.postMessage({type: 'endTransferTap'});
        } catch(e) {}
      }, true);
    })()
    """

    private func performFillScannedValue(_ value: String, fullVin: String, scanToken: Int,
                                         offlineBaseline: String?,
                                         toastLabel: String = "已填入",
                                         onComplete: ((Bool) -> Void)? = nil) {
        guard let data = try? JSONSerialization.data(withJSONObject: [value, fullVin]),
              let json = String(data: data, encoding: .utf8) else {
            if offlineBaseline != nil, offlineScanToken == scanToken {
                offlineTransferWatchTask?.cancel()
                offlineTransferWatchTask = nil
            }
            showToast("已复制 \(value)，长按输入框粘贴")
            return
        }
        let js = """
          var v = \(json)[0];
          var fullVin = (\(json)[1] || '').toUpperCase();
          // 连扫作废旧轮询：每次填入递增 window 级 token，旧一轮
          // 确认轮询发现 token 变了立即退出，不误点新一轮的确认。
          window.__vwmsFillToken = (window.__vwmsFillToken || 0) + 1;
          var fillToken = window.__vwmsFillToken;
          if (window.__vwmsVinTapSuppress) window.__vwmsVinTapSuppress(8000);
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
          var bodyText = (document.body.innerText||'');
          var isNoPlan = bodyText.indexOf('无计划移位') >= 0;
          // 阶段隔离：开始驳运只在驳运页自动点；扫描页只选择/确认；
          // 查询/检查页只确认；无计划点匹配 VIN 的选择/确认一次后停。
          var isTransfer = !isNoPlan && (bodyText.indexOf('下线驳运') >= 0 || bodyText.indexOf('入库驳运') >= 0);
          var isScanPage = bodyText.indexOf('下线扫描') >= 0 || bodyText.indexOf('入库扫描') >= 0;
          var isQueryPage = !isTransfer && !isScanPage && (bodyText.indexOf('库存查询') >= 0 || bodyText.indexOf('入库检查') >= 0 || bodyText.indexOf('车辆查询') >= 0);
          var startHref = location.href;
          function isNonVinBox(el){
            if (!el) return true;
            var ph = (el.getAttribute && el.getAttribute('placeholder')) || '';
            if (/库位|库区|库道|目的/.test(ph)) return true;
            var cur = el.parentElement;
            for (var i = 0; i < 3 && cur; i++) {
              var t = ((cur.innerText || cur.textContent || '') + '').trim();
              if (t.length <= 40 && /目的库区|目的库道|目的库位|电检库位/.test(t)) return true;
              cur = cur.parentElement;
            }
            return false;
          }
          var target = null;
          // 优先 placeholder 含 VIN 的输入框（操作页的 VIN 输入框）。
          for (var d0 = 0; d0 < allDocs.length && !target; d0++) {
            var vinList = allDocs[d0].querySelectorAll('input, textarea');
            for (var vi = 0; vi < vinList.length; vi++) {
              var ph = (vinList[vi].getAttribute('placeholder') || '').toUpperCase();
              if (ph.indexOf('VIN') >= 0 && usable(vinList[vi])) { target = vinList[vi]; break; }
            }
          }
          for (var d = 0; d < allDocs.length && !target && !isNoPlan; d++) {
            var marked = allDocs[d].querySelector('[data-vwms-target]');
            if (usable(marked) && !isNonVinBox(marked)) target = marked;
          }
          if (!target) {
            for (var d2 = 0; d2 < allDocs.length && !target && !isNoPlan; d2++) {
              var a = allDocs[d2].activeElement;
              if (usable(a) && !isNonVinBox(a)) target = a;
            }
          }
          // 多框不猜第一个（同步鸿讯）：找不到 VIN/标记/聚焦框就报 nofield。
          if (!target) return 'nofield';
          function sleep(ms){ return new Promise(function(r){ setTimeout(r, ms); }); }
          function normText(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
          function namedButtons(names){
            var list = [];
            for (var d = 0; d < allDocs.length; d++) {
              var els = allDocs[d].querySelectorAll(
                'button, a, [role="button"], input[type="button"], input[type="submit"], div, span');
              for (var i = 0; i < els.length; i++) {
                var el = els[i];
                if (el.disabled) continue;
                var text = normText(el.innerText || el.textContent || el.value || '');
                if (names.indexOf(text) < 0) continue;
                var r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0) continue;
                var st = el.ownerDocument.defaultView.getComputedStyle(el);
                if (st.display === 'none' || st.visibility === 'hidden' || st.opacity === '0') continue;
                list.push(el);
              }
            }
            return list;
          }
          function confirmSig(el){
            var r = el.getBoundingClientRect();
            return Math.round(r.left / 4) + ',' + Math.round(r.top / 4) + ','
              + Math.round(r.width / 4) + ',' + Math.round(r.height / 4);
          }
          // 只点填入后新出现的「确认」：填入前已可见的（同一元素，
          // 或重渲染后同位置同尺寸的）一律不点。
          // 完整 VIN 比对（Ws 2026-12-29，所有上汽流程）：弹窗/列表/
          // 卡片里的完整 VIN 与扫描识别完整 VIN 全等才自动点
          // 选择/确认/开始驳运；不相同不点；按钮关联容器里找不到
          // 完整 VIN、或本次没扫到完整 VIN，也不自动点（不能只比后6位）。
          var vinBlocked = '';
          function vinVerdict(el){
            if (!fullVin) return 'unverified';
            var node = el;
            for (var up = 0; up < 8 && node; up++) {
              var t = normText(node.innerText || node.textContent || '').toUpperCase();
              if (t.length <= 300 && /失败|错误|异常|过期|删除|不存在|无权限/.test(t)) return 'unverified';
              var found = [];
              var re = /[A-HJ-NPR-Z0-9]{17}/g, m;
              while ((m = re.exec(t)) !== null) {
                var before = m.index > 0 ? t.charAt(m.index - 1) : '';
                var after = t.charAt(m.index + 17);
                if (/[A-Z0-9]/.test(before) || /[A-Z0-9]/.test(after)) continue;
                found.push(m[0]);
              }
              if (found.length) return found.indexOf(fullVin) >= 0 ? 'match' : 'mismatch';
              if (t.length > 500) break;
              node = node.parentElement;
            }
            return 'unverified';
          }
          function newNamedButton(names, preExisting, preSigs, matchVin){
            var best = null, bestArea = 0;
            var list = namedButtons(names);
            for (var i = 0; i < list.length; i++) {
              var el = list[i];
              if (preExisting.indexOf(el) >= 0) continue;
              if (preSigs.indexOf(confirmSig(el)) >= 0) continue;
              var verdict = matchVin ? vinVerdict(el) : 'match';
              if (verdict !== 'match') {
                if (verdict === 'mismatch') vinBlocked = 'mismatch';
                else if (!vinBlocked) vinBlocked = 'unverified';
                continue;
              }
              var r = el.getBoundingClientRect();
              var area = r.width * r.height;
              if (!best || area < bestArea) { best = el; bestArea = area; }
            }
            return best;
          }
          function tapEl(el){
            var r = el.getBoundingClientRect();
            var x = r.left + r.width / 2, y = r.top + r.height / 2;
            var win = el.ownerDocument.defaultView || window;
            // 只发 click 一次：pointer+click 双监听页面会双触发。
            ['click']
              .forEach(function(type){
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
          // 填入前记录已有「确认」集合，之后只点新出现的确认。
          var autoNames = isNoPlan ? ['确认','选择'] : (isTransfer ? ['确认','选择','开始驳运'] : (isQueryPage ? ['确认'] : ['确认','选择']));
          var preExistingConfirms = namedButtons(autoNames);
          var preConfirmSigs = preExistingConfirms.map(confirmSig);
          var __oldIM = target.getAttribute('inputmode'); target.setAttribute('inputmode','none');
          target.focus();
          var curVal = target.isContentEditable ? (target.textContent || '') : (target.value || '');
          var alreadySame = curVal.replace(/\\s+/g,'').toUpperCase() === v.replace(/\\s+/g,'').toUpperCase();
          if (!alreadySame) {
            if (target.isContentEditable) {
              target.textContent = v;
            } else {
              var proto = target.tagName === 'TEXTAREA' ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
              var setter = Object.getOwnPropertyDescriptor(proto, 'value');
              if (setter && setter.set) { setter.set.call(target, v); } else { target.value = v; }
            }
            // 单 input 事件（同安卓方案）：change/Enter/blur 多处提交会重复。
            try { target.dispatchEvent(new InputEvent('input', {bubbles: true, inputType: 'insertText', data: v})); }
            catch(e) { target.dispatchEvent(new Event('input', {bubbles: true})); }
          }
          target.blur();
          if (__oldIM === null) target.removeAttribute('inputmode'); else target.setAttribute('inputmode', __oldIM);
          target.removeAttribute('data-vwms-target');
          // 轮询约 3 秒等填入后新出现的「确认」（查询结果/弹窗），
          // 出现点一次；连扫新一轮开始后本轮轮询立即作废。
          // 填入后自动链：新出现「选择」（完整VIN弹窗与扫描完整VIN全等才点）
          // → 车辆卡片「开始驳运」；无弹窗时点新出现「确认」。
          // 每种只点一次，token 防连扫重复；不点提交/保存。
          var clicked = {};
          var waited = 0, lastActionAt = 0;
          while (waited <= 6000) {
            if (window.__vwmsFillToken !== fillToken) return 'superseded';
            if (location.href !== startHref) return (clicked['确认'] || clicked['选择'] || clicked['开始驳运']) ? ('confirmed:' + Object.keys(clicked).join('+')) : 'filled';
            var acted = false;
            vinBlocked = '';
            // 无计划移位：弹窗「选择」须完整 VIN 与扫描全等才点，点一次立即停，
            // 不再点「开始驳运」/「确认」，避免二次提交。
            if (!isQueryPage && !clicked['选择']) {
              var sel = newNamedButton(['选择'], preExistingConfirms, preConfirmSigs, true);
              if (sel) { tapEl(sel); clicked['选择'] = true; acted = true;
                if (isNoPlan) return 'confirmed:' + Object.keys(clicked).join('+'); }
            }
            // 驳运页：选择已点、或无选择弹窗（等约0.9秒）时，
            // 卡片完整 VIN 比对相同才点开始驳运；不一致绝不点。
            if (isTransfer && !acted && vinBlocked !== 'mismatch' && (clicked['选择'] || waited > 900) && !clicked['开始驳运']) {
              var start = newNamedButton(['开始驳运'], preExistingConfirms, preConfirmSigs, true);
              if (start) { tapEl(start); clicked['开始驳运'] = true; acted = true; }
            }
            if (!acted && vinBlocked !== 'mismatch' && !clicked['确认'] && !clicked['选择']) {
              var btn = newNamedButton(['确认'], preExistingConfirms, preConfirmSigs, true);
              if (btn) { tapEl(btn); clicked['确认'] = true; acted = true;
                // 无计划移位点完确认立即停，不再轮询等后续按钮（含开始驳运）。
                if (isNoPlan) return 'confirmed:' + Object.keys(clicked).join('+'); }
            }
            if (clicked['开始驳运']) return 'confirmed:' + Object.keys(clicked).join('+');
            // 弹窗完整 VIN 与扫描不一致：等约 0.9 秒仍无匹配行就停住不点。
            if (!clicked['选择'] && !clicked['确认'] && vinBlocked === 'mismatch' && waited > 900) return 'vinmismatch';
            if (acted) { lastActionAt = waited; }
            if (waited - lastActionAt > 1200 && (clicked['确认'] || clicked['选择'])) break;
            if (!clicked['确认'] && !clicked['选择'] && waited > 3000) break;
            await sleep(60);
            waited += 60;
          }
          if (window.__vwmsFillToken !== fillToken) return 'superseded';
          if (clicked['确认'] || clicked['选择']) return 'confirmed:' + Object.keys(clicked).join('+');
          if (vinBlocked === 'mismatch') return 'vinmismatch';
          if (vinBlocked === 'unverified') return 'vinunverified';
          return 'filled';
        """
        webView.callAsyncJavaScript(js, arguments: [:], in: nil, in: .page) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                // 连扫新一轮已开始：旧一轮填入回调作废，不 toast、
                // 不取消新一轮的驳运监听。
                guard self.offlineScanToken == scanToken else { return }
                var code = ""
                if case .success(let resultValue) = result,
                   let text = resultValue as? String {
                    code = text
                }
                // 填入完成后续抑制窗口：页面响应后自动聚焦 VIN 框
                // （准备下一辆）不重开扫码，真实点按不受影响。
                if code.hasPrefix("confirmed") || code == "filled"
                    || code == "vinmismatch" || code == "vinunverified" {
                    // 真实点按尽快放行：原生抑制只挡扫码页关闭动画
                    // 期间的延迟点按，0.8 秒足够，不叠加长窗口。
                    self.vinTapSuppressUntil = Date().addingTimeInterval(0.8)
                    self.webView.evaluateJavaScript(
                        "window.__vwmsVinTapSuppress && window.__vwmsVinTapSuppress(5000);",
                        completionHandler: nil)
                }
                switch code {
                case "superseded":
                    // 同一扫码内被后一次填入（如进驳运页填入）作废，静默。
                    break
                case _ where code.hasPrefix("confirmed"):
                    if self.offlineScanToken == scanToken {
                        self.offlineFillSucceededToken = scanToken
                        self.offlineFillSucceededAt = Date()
                    }
                    let actions = code.dropFirst("confirmed:".count)
                    self.showToast("操作成功：\(toastLabel) \(value)" + (actions.isEmpty ? " 并点确认" : "，已点\(actions)"), success: true)
                    onComplete?(true)
                case "vinmismatch":
                    if offlineBaseline != nil,
                       self.offlineScanToken == scanToken {
                        self.offlineTransferWatchTask?.cancel()
                        self.offlineTransferWatchTask = nil
                    }
                    self.showToast("车架号不一致，未自动确认，请核对")
                    onComplete?(false)
                case "vinunverified":
                    if offlineBaseline != nil,
                       self.offlineScanToken == scanToken {
                        self.offlineTransferWatchTask?.cancel()
                        self.offlineTransferWatchTask = nil
                    }
                    self.showToast("未比对到完整车架号，未自动确认，请核对")
                    onComplete?(false)
                case "filled":
                    if self.offlineScanToken == scanToken {
                        self.offlineFillSucceededToken = scanToken
                        self.offlineFillSucceededAt = Date()
                    }
                    self.showToast("操作成功：\(toastLabel) \(value)", success: true)
                    onComplete?(true)
                default:
                    if offlineBaseline != nil,
                       self.offlineScanToken == scanToken {
                        self.offlineTransferWatchTask?.cancel()
                        self.offlineTransferWatchTask = nil
                    }
                    self.showToast("已复制 \(value)，点输入框长按粘贴")
                    onComplete?(false)
                }
            }
        }
    }


    // MARK: 快捷直达

    @Published var isQuickNavigating = false

    /// 快捷直达：按文字匹配点击一级模块，轮询等待二级子项出现后点击。
    /// 文字匹配宽容（去空白后精确优先、包含次之，取文本最短的可见元素）；
    /// 点击派发真实触摸/指针事件序列，目标及其向上 3 层祖先逐层尝试，
    /// 每层点完检查页面是否变化，成功即停（页面可能只认触摸事件，
    /// 或点击处理绑在卡片祖先上，单纯 el.click() 点文字没反应）。
    /// 已在二级页时直接点子项；找不到时点「首页」或自动返回上一级
    /// （最多 2 级）再重试；失败按卡住的步骤提示，方便截图反馈。
    /// 只点菜单入口，不点任何提交/确认按钮。
    /// 已记住目标页路由时优先直接跳路由（真机证实首页模拟点击一级
    /// 模块无效、二级页点子项有效，路由直达绕开首页点击）。
    func quickNavigate(parent: String, child: String,
                       viaParent: Bool = false,
                       completion: ((Bool) -> Void)? = nil) {
        guard !isQuickNavigating else {
            // 忙时不吞 completion：回调 false + 提示，调用方
            // （驳运填入等）能走自己的兜底，不会一直等。
            showToast("正在打开页面，请稍候再点")
            completion?(false)
            return
        }
        isQuickNavigating = true
        // 原生超时兜底：JS 不回调也不永久忙。
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !Task.isCancelled { self?.isQuickNavigating = false }
        }
        showToast("正在打开\(child)…")
        let body = """
        function sleep(ms){ return new Promise(function(r){ setTimeout(r, ms); }); }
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
          if (!el || !el.getBoundingClientRect) return false;
          var r = el.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return false;
          var s = el.ownerDocument.defaultView.getComputedStyle(el);
          return s.display !== 'none' && s.visibility !== 'hidden' && s.opacity !== '0';
        }
        function norm(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
        // 宽容文字匹配：去空白后精确优先，包含次之；
        // 同级取文本最短、面积最小的可见元素（卡片里的文字标签）。
        function findText(text){
          var want = norm(text);
          var all = docs(document, []);
          var best = null, bestScore = null;
          for (var d = 0; d < all.length; d++) {
            var els = all[d].querySelectorAll('a, button, div, span, li, p, td, section, article, [role="button"]');
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              var t = norm(el.innerText || el.textContent || '');
              if (!t) continue;
              var exact = (t === want);
              if (!exact && t.indexOf(want) < 0) continue;
              if (!exact && t.length > want.length + 6) continue;
              if (!visible(el)) continue;
              var r = el.getBoundingClientRect();
              var score = [(exact ? 0 : 1), t.length, r.width * r.height];
              if (!bestScore || score[0] < bestScore[0] ||
                  (score[0] === bestScore[0] && (score[1] < bestScore[1] ||
                   (score[1] === bestScore[1] && score[2] < bestScore[2])))) {
                best = el; bestScore = score;
              }
            }
          }
          return best;
        }
        function pageMark(){
          try { return location.href + '|' + norm((document.body && document.body.innerText) || '').slice(0, 300); }
          catch(e) { return ''; }
        }
        function hasVinInput(){
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            var list = all[d].querySelectorAll('input, textarea');
            for (var i = 0; i < list.length; i++) {
              var ph = (list[i].getAttribute('placeholder') || '').toUpperCase();
              if (ph.indexOf('VIN') >= 0 && visible(list[i])) return true;
            }
          }
          return false;
        }
        // 派发一个带坐标的事件；构造器不支持时退回普通 Event 并补属性。
        function fire(el, type, x, y){
          var win = el.ownerDocument.defaultView || window;
          var ev = null;
          try {
            if (type.indexOf('pointer') === 0 && win.PointerEvent) {
              ev = new win.PointerEvent(type, {bubbles: true, cancelable: true, composed: true,
                clientX: x, clientY: y, screenX: x, screenY: y,
                pointerId: 1, pointerType: 'touch', isPrimary: true, button: 0, buttons: 1});
            } else if (type.indexOf('touch') === 0 && win.TouchEvent) {
              var touch = null;
              try {
                touch = new win.Touch({identifier: 1, target: el,
                  clientX: x, clientY: y, screenX: x, screenY: y, pageX: x, pageY: y});
              } catch(e) {}
              var touches = touch ? [touch] : [];
              ev = new win.TouchEvent(type, {bubbles: true, cancelable: true, composed: true,
                touches: (type === 'touchend' ? [] : touches),
                targetTouches: (type === 'touchend' ? [] : touches),
                changedTouches: touches});
            } else if (win.MouseEvent) {
              ev = new win.MouseEvent(type, {bubbles: true, cancelable: true, composed: true,
                clientX: x, clientY: y, screenX: x, screenY: y, button: 0, buttons: 1, view: win});
            }
          } catch(e) { ev = null; }
          if (!ev) {
            ev = el.ownerDocument.createEvent('Event');
            ev.initEvent(type, true, true);
            try { ev.clientX = x; ev.clientY = y; } catch(e) {}
          }
          try { el.dispatchEvent(ev); } catch(e) {}
        }
        function fireTap(el){
          try { el.scrollIntoView({block: 'center'}); } catch(e) {}
          var r = el.getBoundingClientRect();
          var x = r.left + r.width / 2;
          var y = r.top + r.height / 2;
          var seq = ['click'];
          for (var i = 0; i < seq.length; i++) fire(el, seq[i], x, y);
        }
        // 目标及向上 3 层祖先逐层真实点击；每层点完轮询 check，
        // 成功即停，避免多层重复触发。check 返回 true 表示已生效。
        async function tapChain(el, check){
          var chain = [];
          function pushCand(c){
            if (c && visible(c) && chain.indexOf(c) < 0 &&
                c.tagName !== 'BODY' && c.tagName !== 'HTML') chain.push(c);
          }
          pushCand(el);
          // 首页模块卡片：文字中心坐标处最上层元素（可能盖着图标/遮罩，
          // 事件绑在它身上，点文字本身没反应）。
          try {
            el.scrollIntoView({block: 'center'});
            var er = el.getBoundingClientRect();
            var top = el.ownerDocument.elementFromPoint(
              er.left + er.width / 2, er.top + er.height / 2);
            pushCand(top);
          } catch(e) {}
          var cur = el;
          var levels = 0;
          while (cur && levels < 4) {
            pushCand(cur);
            cur = cur.parentElement;
            levels++;
          }
          // 卡片容器：向上找面积明显变大的祖先（整张卡片可点时点它）。
          try {
            var base = el.getBoundingClientRect();
            var baseArea = Math.max(base.width * base.height, 1);
            var anc = el.parentElement;
            var depth = 0;
            while (anc && depth < 6) {
              var ar = anc.getBoundingClientRect();
              if (ar.width * ar.height >= baseArea * 6 && ar.width >= 120) {
                pushCand(anc);
                break;
              }
              anc = anc.parentElement;
              depth++;
            }
          } catch(e) {}
          chain = chain.slice(0, 4);
          for (var i = 0; i < chain.length; i++) {
            fireTap(chain[i]);
            if (check()) return true;
            var waited = 0;
            while (waited < 900) {
              await sleep(40);
              waited += 40;
              if (check()) return true;
            }
          }
          return check();
        }
        async function waitFor(text, timeoutMs){
          var waited = 0;
          while (waited <= timeoutMs) {
            var el = findText(text);
            if (el) return el;
            await sleep(40);
            waited += 40;
          }
          return null;
        }
        // 子项别名兼容（如无计划移位（驳运）/无计划移位(驳运)/无计划移位）。
        var childNames = ((childAliases || child) + '').split('|');
        function findChild(){
          for (var i = 0; i < childNames.length; i++) {
            var el = findText(childNames[i]);
            if (el) return el;
          }
          return null;
        }
        async function waitForChild(timeoutMs){
          var waited = 0;
          while (waited <= timeoutMs) {
            var el = findChild();
            if (el) return el;
            await sleep(40);
            waited += 40;
          }
          return null;
        }
        function isChildTitle(t){
          for (var i = 0; i < childNames.length; i++) {
            if (t === norm(childNames[i])) return true;
          }
          return false;
        }
        // 返回上一级：先真实点击页面左上返回元素，找不到用 history.back()。
        async function goBack(){
          var sels = ['.van-nav-bar__left', '.van-icon-arrow-left',
                      '[class*="nav-bar__left"]', '[class*="icon-arrow-left"]',
                      '.van-nav-bar .van-icon'];
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            for (var s = 0; s < sels.length; s++) {
              var els = [];
              try { els = all[d].querySelectorAll(sels[s]); } catch(e) {}
              for (var i = 0; i < els.length; i++) {
                if (!visible(els[i])) continue;
                var before = pageMark();
                var ok = await tapChain(els[i], function(){ return pageMark() !== before; });
                if (ok) return true;
                // 点了没反应也算尝试过，交给外层决定是否再返回。
                return false;
              }
            }
          }
          try {
            var beforeH = pageMark();
            history.back();
            var waited = 0;
            while (waited <= 1000) {
              await sleep(40);
              waited += 40;
              if (pageMark() !== beforeH) return true;
            }
          } catch(e) {}
          return false;
        }
        function navTitle(){
          if (isChildTitle(norm(document.title || ''))) return norm(child);
          var sels = ['.van-nav-bar__title', '[class*="nav-bar__title"]',
                      '[class*="navbar__title"]', '[class*="navBar__title"]',
                      '[class*="nav-title"]', '[class*="page-title"]',
                      '[class*="header-title"]', '.van-nav-bar .van-ellipsis'];
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            for (var s = 0; s < sels.length; s++) {
              var els = [];
              try { els = all[d].querySelectorAll(sels[s]); } catch(e) {}
              for (var i = 0; i < els.length; i++) {
                if (visible(els[i]) &&
                    isChildTitle(norm(els[i].innerText || els[i].textContent || ''))) {
                  return norm(child);
                }
              }
            }
          }
          // 顶部 18% 区域大字号精确文字（与路由学习脚本同一判定）。
          var topLimit = (window.innerHeight || 0) * 0.18;
          for (var d2 = 0; d2 < all.length; d2++) {
            var els2 = all[d2].querySelectorAll(
              'div, span, p, h1, h2, h3, header, nav, section, a');
            for (var j = 0; j < els2.length; j++) {
              var el = els2[j];
              if (!isChildTitle(norm(el.innerText || el.textContent || ''))) continue;
              if (!visible(el)) continue;
              var r = el.getBoundingClientRect();
              if (r.top < 0 || r.top > topLimit) continue;
              var win = el.ownerDocument.defaultView || window;
              var size = parseFloat(win.getComputedStyle(el).fontSize) || 0;
              if (size >= 14) return norm(child);
            }
          }
          return '';
        }
        function topTitleIs(wantText){
          var want = norm(wantText);
          var sels = ['.van-nav-bar__title', '[class*="nav-bar__title"]',
                      '[class*="navbar__title"]', '[class*="navBar__title"]',
                      '[class*="nav-title"]', '[class*="page-title"]',
                      '[class*="header-title"]', '.van-nav-bar .van-ellipsis'];
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            for (var si = 0; si < sels.length; si++) {
              var els = [];
              try { els = all[d].querySelectorAll(sels[si]); } catch(e) {}
              for (var i = 0; i < els.length; i++) {
                if (visible(els[i]) &&
                    norm(els[i].innerText || els[i].textContent || '') === want) return true;
              }
            }
          }
          var topLimit = (window.innerHeight || 0) * 0.18;
          for (var d2 = 0; d2 < all.length; d2++) {
            var els2 = all[d2].querySelectorAll('div, span, p, h1, h2, h3, header, nav, section, a');
            for (var j = 0; j < els2.length; j++) {
              var el = els2[j];
              if (norm(el.innerText || el.textContent || '') !== want) continue;
              if (!visible(el)) continue;
              var r = el.getBoundingClientRect();
              if (r.top < 0 || r.top > topLimit) continue;
              var win = el.ownerDocument.defaultView || window;
              if ((parseFloat(win.getComputedStyle(el).fontSize) || 0) >= 14) return true;
            }
          }
          return false;
        }
        function arrived(){
          if (viaParent) return navTitle() === norm(child);
          return navTitle() === norm(child);
        }
        // 路由记忆直达：已记住目标页 URL 时直接跳，轮询确认到达；
        // 跳不过去（路由失效/被登录拦截）再落回下面的模拟点击。
        if (savedRoute) {
          if (arrived()) return 'ok';
          var hashOnly = false;
          try {
            var u = new URL(savedRoute);
            if (u.origin === location.origin) {
              if (u.pathname === location.pathname && u.search === location.search) {
                // SPA hash 路由：只改 hash，不整页 reload，快得多。
                hashOnly = true;
                if (u.hash && u.hash !== location.hash) {
                // 保留当前 hash 里的登录参数，只换路由路径。
                var curQ = location.hash.indexOf('?') >= 0 ? location.hash.slice(location.hash.indexOf('?')) : '';
                var newPath = u.hash.indexOf('?') >= 0 ? u.hash.slice(0, u.hash.indexOf('?')) : u.hash;
                location.hash = newPath + curQ;
              }
              } else if (u.href !== location.href) {
                location.href = u.href;
              }
            }
          } catch(e) {}
          if (arrived()) return 'ok';
          // hash 跳转通常几百毫秒内到达；等不到再落回模拟点击，
          // 不再干等满 3 秒（hash 已相同说明路由没变，更应早落回）。
          var routeTimeout = hashOnly ? 2000 : 2000;
          var routeWaited = 0;
          while (routeWaited < routeTimeout) {
            await sleep(40);
            routeWaited += 40;
            if (arrived()) return 'ok';
          }
        }
        var deadline = Date.now() + (viaParent ? 7000 : 10000);
        var backs = 0;
        var enteredParent = false;
        var visitedParent = false;
        while (Date.now() < deadline) {
          if (viaParent && !visitedParent) {
            // 先真退到管理页：标题是父项且子项可见，才允许点子项。
            if (topTitleIs(parent) && findChild()) {
              visitedParent = true;
              enteredParent = true;
            } else if (topTitleIs(parent)) {
              // 已在管理页但找不到子项：只等短暂渲染（1.2 秒），
              // 还没有就报 child-notfound，不反复点父项标题空转
              // 到总超时。
              var waitedChild = await waitForChild(1200);
              if (!waitedChild) return 'child-notfound';
              visitedParent = true;
              enteredParent = true;
            } else if (findText(parent) && !hasVinInput() && !topTitleIs(child)) {
              // 在首页等上级页：点父项进管理页。
              var pEl = findText(parent);
              var bP = pageMark();
              await tapChain(pEl, function(){
                return topTitleIs(parent) || pageMark() !== bP;
              });
              await sleep(120);
              continue;
            } else {
              if (backs >= 3) return 'parent-notfound';
              backs++;
              await goBack();
              await sleep(120);
              continue;
            }
          }
          // 已在操作页（有 VIN 输入框且子项文字是标题）：直接算到达。
          if (!viaParent && navTitle() === norm(child)) return 'ok';
          // 已在二级页（子项直接可见）：真实点击子项，页面变化算成功。
          var childEl = findChild();
          // 二级页标题就是一级模块名，所以子项可见时优先点子项。
          if (childEl) {
            var beforeChild = pageMark();
            var childOk = await tapChain(childEl, function(){
              return viaParent ? navTitle() === norm(child)
                               : (pageMark() !== beforeChild || hasVinInput());
            });
            return childOk ? 'ok' : 'child-no-reaction';
          }
          var parentEl = findText(parent);
          if (!parentEl) {
            // 首页底部有「首页」页签时先点它再找一级模块。
            var homeEl = findText('首页');
            if (homeEl) {
              var beforeHome = pageMark();
              await tapChain(homeEl, function(){
                return pageMark() !== beforeHome || !!findText(parent);
              });
              parentEl = await waitFor(parent, 1200);
            }
          }
          if (parentEl) {
            var beforeParent = pageMark();
            var parentOk = await tapChain(parentEl, function(){
              return !!findChild() || pageMark() !== beforeParent;
            });
            if (!parentOk) return 'parent-no-reaction';
            enteredParent = true;
            var target = await waitForChild(1500);
            if (!target) return 'child-notfound';
            var beforeTarget = pageMark();
            var targetOk = await tapChain(target, function(){
              return viaParent ? navTitle() === norm(child)
                               : (pageMark() !== beforeTarget || hasVinInput());
            });
            return targetOk ? 'ok' : 'child-no-reaction';
          }
          if (backs >= 2) break;
          backs++;
          var wentBack = await goBack();
          if (!wentBack && backs >= 2) break;
          await sleep(60);
        }
        return enteredParent ? 'child-notfound' : 'parent-notfound';
        """
        webView.callAsyncJavaScript(body,
                                    arguments: ["parent": parent, "child": child,
                                                "childAliases": (Self.quickChildAliases[child] ?? [child]).joined(separator: "|"),
                                                "savedRoute": viaParent ? "" : (rememberedRoutes[child] ?? ""),
                                                "viaParent": viaParent ? "1" : ""],
                                    in: nil,
                                    in: .page) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isQuickNavigating = false
                var code = "notfound"
                if case .success(let value) = result, let text = value as? String {
                    code = text
                }
                switch code {
                case "ok":
                    self.showToast("操作成功：已打开\(child)", success: true)
                    completion?(true)
                case "parent-no-reaction":
                    self.showToast("点\(parent)没反应，请截图反馈")
                    completion?(false)
                case "child-notfound":
                    self.showToast("进了\(parent)，没找到\(child)，请截图反馈")
                    completion?(false)
                case "child-no-reaction":
                    self.showToast("点\(child)没反应，请截图反馈")
                    completion?(false)
                case "parent-notfound":
                    self.showToast("没找到\(parent)入口，请手动点")
                    completion?(false)
                default:
                    self.showToast("没找到\(child)入口，请手动点")
                    completion?(false)
                }
            }
        }
    }

    // MARK: 点 VIN 框自动扫码

    /// 注入网页：点/聚焦 placeholder 含 VIN 的输入框时拦截键盘，
    /// 通知原生打开扫码。扫码取消后原生调 __vwmsVinTapSkipNext，
    /// 下一次点框放行手动输入，再下一次恢复拦截。
    static func vinTapScript(enabled: Bool) -> String {
        return """
        (function(){
          if (window.__vwmsVinTapInstalled) return;
          window.__vwmsVinTapInstalled = true;
          window.__vwmsVinTapScanEnabled = \(enabled ? "true" : "false");
          var skipNextUntil = 0;
          var allowUntil = 0;
          var awaiting = false;
          var awaitingTimer = null;
          var hardSuppressUntil = 0;
          function diag(msg){
            try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'vinTapDiag', msg:msg}); } catch(err) {}
          }
          function setAwaiting(){
            awaiting = true;
            if (awaitingTimer) clearTimeout(awaitingTimer);
            // 等待标记 3 秒自动重置：原生没打开扫码页时，
            // 下一次点框仍能重新触发，不会一直卡住不跳。
            awaitingTimer = setTimeout(function(){ awaiting = false; }, 3000);
          }
          function clearAwaiting(){
            awaiting = false;
            if (awaitingTimer) { clearTimeout(awaitingTimer); awaitingTimer = null; }
          }
          // 取消扫码后下一次点框放行手输，10 秒过期：过期后点框
          // 恢复开扫码，不会隔很久点框突然不开扫码。
          window.__vwmsVinTapSkipNext = function(){
            skipNextUntil = Date.now() + 10000;
            clearAwaiting();
          };
          window.__vwmsVinTapReset = function(){ clearAwaiting(); };
          // 填入抑制：合成事件（isTrusted=false）本就永不触发；
          // 硬抑制只挡扫码页关闭动画期间落到网页的延迟点按，
          // 封顶 600ms，真实 isTrusted 点按尽快放行，不再多处
          // 叠加数秒窗口把用户点框扫下一辆挡住。ms 参数仅兼容旧调用。
          window.__vwmsVinTapSuppress = function(ms){
            skipNextUntil = 0;
            hardSuppressUntil = Date.now() + Math.min(ms || 600, 600);
            clearAwaiting();
          };
          function isVinInput(el){
            if (!el || (el.tagName !== 'INPUT' && el.tagName !== 'TEXTAREA')) return false;
            if (el.disabled || el.readOnly) return false;
            var ph = (el.getAttribute('placeholder') || '').toUpperCase();
            return ph.indexOf('VIN') >= 0;
          }
          // 事件委托挂 document（capture）：不绑单个元素，
          // SPA 重渲染换掉输入框也不失效。只认 VIN 输入框本身
          // （含与框同尺寸的组件包裹层）和扫码图标区；同带内
          // 框左缘以右的任何文字按钮（查询/确认等）不拦截、
          // 不开扫码，VIN 标签/行容器空白处也不触发。
          function findVinInput(target, x, y){
            if (isVinInput(target)) return target;
            // 库位/库区等非 VIN 输入框（及下拉）直接放行手动输入，
            // 不开扫码、不自动填车架号。
            if (target && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA'
                || target.tagName === 'SELECT' || target.isContentEditable)) return null;
            // 目的库区/库道/库位区域不自动输入车架号、不开扫码
            var rowText = '';
            var rc = target;
            for (var rd = 0; rd < 4 && rc; rd++) {
              var rr = rc.getBoundingClientRect ? rc.getBoundingClientRect() : null;
              if (rr && rr.height > 0 && rr.height <= 90) { rowText = rc.innerText || ''; break; }
              rc = rc.parentElement;
            }
            if (/目的库|库区|库道|库位|请选择/.test(rowText)) return null;
            if (typeof x !== 'number' || typeof y !== 'number') return null;
            // 图标特征（class/id/aria/title 含 scan 等）与清除类排除。
            var iconish = false, clearish = false, cur = target;
            for (var d2 = 0; d2 < 4 && cur; d2++) {
              var hint = (((cur.className || '') + '') + ' ' + (cur.id || '') + ' '
                + (cur.getAttribute && (cur.getAttribute('aria-label') || '')) + ' '
                + (cur.getAttribute && (cur.getAttribute('title') || ''))).toLowerCase();
              if (hint.indexOf('scan') >= 0 || hint.indexOf('qrcode') >= 0
                  || hint.indexOf('qr-code') >= 0 || hint.indexOf('camera') >= 0
                  || hint.indexOf('扫码') >= 0 || hint.indexOf('扫描') >= 0) iconish = true;
              if (hint.indexOf('clear') >= 0 || hint.indexOf('close') >= 0
                  || hint.indexOf('delete') >= 0 || hint.indexOf('清除') >= 0) clearish = true;
              cur = cur.parentElement;
            }
            // 文字按钮（查询/确认/搜索…）：同带框左缘以右也不开
            // 扫码，放行网页原功能；扫码图标按钮除外。
            var textualButton = false;
            if (!iconish) {
              cur = target;
              for (var bd = 0; bd < 4 && cur; bd++) {
                var role = cur.getAttribute && cur.getAttribute('role');
                var type = ((cur.type || '') + '').toLowerCase();
                if (cur.tagName === 'BUTTON' || cur.tagName === 'A'
                    || role === 'button' || type === 'button' || type === 'submit') {
                  var bt = ((cur.innerText || cur.value || '') + '')
                    .replace(/[\\s\\u00a0\\u3000]+/g, '');
                  if (bt) { textualButton = true; break; }
                }
                cur = cur.parentElement;
              }
            }
            if (textualButton || clearish) return null;
            var tr = target && target.getBoundingClientRect
              ? target.getBoundingClientRect() : null;
            var allInputs = document.querySelectorAll('input, textarea');
            for (var j = 0; j < allInputs.length; j++) {
              if (!isVinInput(allInputs[j])) continue;
              var ir = allInputs[j].getBoundingClientRect();
              // 点按须在 VIN 框同一水平带（上下各放宽 10px）。
              if (y < ir.top - 10 || y > ir.bottom + 10) continue;
              // 扫码图标区：带 scan 特征，或框右端内 48px /
              // 框右外 64px 的图标位（文字按钮已在上面排除）。
              if (iconish) return allInputs[j];
              if (x >= ir.right - 48 && x <= ir.right + 64) return allInputs[j];
              // 与 VIN 框同尺寸的组件包裹层盖住框时，点包裹层
              // 等同点框本身（坐标须落在框内）。
              if (tr && x >= ir.left && x <= ir.right
                  && Math.abs(tr.left - ir.left) <= 8
                  && Math.abs(tr.top - ir.top) <= 8
                  && Math.abs(tr.width - ir.width) <= 16
                  && Math.abs(tr.height - ir.height) <= 16) return allInputs[j];
            }
            return null;
          }
          function handle(target, e){
            if (!window.__vwmsVinTapScanEnabled) { diag('点框判定：扫码开关关'); return false; }
            // touchstart/touchend 没有 clientX/clientY，坐标在 touches 里；
            // 不取出来位置判断会失效，下方区域点按误开扫码（与鸿讯同类问题）
            var ex = e && e.clientX, ey = e && e.clientY;
            if ((ex === undefined || ey === undefined) && e) {
              var t = (e.touches && e.touches[0]) || (e.changedTouches && e.changedTouches[0]);
              if (t) { ex = t.clientX; ey = t.clientY; }
            }
            // 合成指针事件（自动点「确认」等程序派发，isTrusted=false）
            // 不是用户点按，永不触发扫码。
            if (!e || !e.isTrusted) return false;
            if (Date.now() < hardSuppressUntil) {
              var hel = findVinInput(target, ex, ey);
              if (hel) {
                if (e) { e.preventDefault(); e.stopPropagation(); }
                try { hel.blur(); } catch(err) {}
                return true;
              }
              return false;
            }
            var el = findVinInput(target, ex, ey);
            if (!el) { diag('点框判定：没认出 VIN 框'); return false; }
            var now = Date.now();
            if (now < allowUntil) return false;
            if (skipNextUntil) {
              var skipArmed = now < skipNextUntil;
              skipNextUntil = 0;
              if (skipArmed) {
                allowUntil = now + 1200;
                return false;
              }
            }
            if (e) { e.preventDefault(); e.stopPropagation(); }
            try { el.blur(); } catch(err) {}
            diag('点框判定：认出 VIN 框，开扫码');
            if (awaiting) return true;
            setAwaiting();
            try {
              window.webkit.messageHandlers.vwmsCred.postMessage({type: 'vinTapScan'});
            } catch(err) { clearAwaiting(); }
            return true;
          }
          ['pointerdown', 'touchstart', 'click', 'touchend', 'mouseup'].forEach(function(type){
            document.addEventListener(type, function(e){
              handle(e.target, e);
            }, true);
          });
        })();
        """
    }

    func pushVinTapScanSetting() {
        let flag = vinTapScanEnabled ? "true" : "false"
        webView.evaluateJavaScript(
            "window.__vwmsVinTapScanEnabled = \(flag);", completionHandler: nil)
    }

    /// 网页点 VIN 框请求扫码：开关开且不重复时通知界面打开扫码页。
    func handleVinTapScanRequest() {
        guard vinTapScanEnabled else {
            vinTapDiag = "上汽检测：收到扫码请求但开关关"
            return
        }
        let now = Date()
        // 原生抑制门：只挡扫码关闭动画期 0.8 秒的延迟请求；
        // 能走到这里的请求源于真实点按（JS 已滤合成事件），
        // 窗口过后立即放行。悬浮扫码按钮不走这里。
        if let until = vinTapSuppressUntil, now < until { return }
        if let last = lastVinTapScanAt, now.timeIntervalSince(last) < 0.6 { return }
        lastVinTapScanAt = now
        vinTapScanActive = true
        vinTapDiag = "上汽检测：已收到扫码请求，打开扫码页"
        onRequestScan?()
    }

    /// 扫码成功：清等待标记并开抑制窗口，填入的程序 focus/确认点击
    /// 不重开扫码；真实点 VIN 框仍可立即扫下一辆。
    func scanCompleted() {
        vinTapScanActive = false
        lastVinTapScanAt = nil
        vinTapSuppressUntil = Date().addingTimeInterval(0.8)
        webView.evaluateJavaScript(
            "window.__vwmsVinTapSuppress ? window.__vwmsVinTapSuppress(8000) : (window.__vwmsVinTapReset && window.__vwmsVinTapReset());",
            completionHandler: nil)
    }

    /// 扫码取消：若是点 VIN 框触发的，下一次点框放行手动输入。
    func scanCancelled() {
        lastVinTapScanAt = nil
        if vinTapScanActive {
            vinTapScanActive = false
            webView.evaluateJavaScript(
                "window.__vwmsVinTapSkipNext && window.__vwmsVinTapSkipNext();",
                completionHandler: nil)
            showToast("已取消，再点 VIN 框可手动输入")
        } else {
            webView.evaluateJavaScript(
                "window.__vwmsVinTapReset && window.__vwmsVinTapReset();",
                completionHandler: nil)
        }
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
      if (window.__vwmsCredInstalled) return;
      window.__vwmsCredInstalled = true;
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
        var user = null;
        for (var j = 0; j < inputs.length; j++) {
          if (inputs[j] === pw) break;
          var t = (inputs[j].type || 'text').toLowerCase();
          if (['text','email','tel','number',''].indexOf(t) >= 0 && visible(inputs[j]) && !inputs[j].readOnly) user = inputs[j];
        }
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
        try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'credential', username:u, password:p}); } catch(e) {}
      }
      function ready(){
        if (fields()) {
          try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'loginReady'}); } catch(e) {}
        }
      }
      // 手动编辑登录框（真实输入）：通知原生暂停自动填/点，
      // 不劫持手动换号。程序 setVal 派发的 input 不可信，不触发。
      var lastManualSent = 0;
      document.addEventListener('input', function(e){
        if (!e.isTrusted) return;
        var t = e.target;
        if (!t || t.tagName !== 'INPUT') return;
        var f = fields();
        if (!f || (t !== f.user && t !== f.pw)) return;
        window.__vwmsManualLoginEditAt = Date.now();
        var now = Date.now();
        if (now - lastManualSent < 1000) return;
        lastManualSent = now;
        try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'manualLoginEdit'}); } catch(err) {}
      }, true);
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
      var lastReady = 0;
      var lastSentCred = '';
      var lastInside = 0;
      function pwHash(p){
        var h = 5381;
        for (var i = 0; i < p.length; i++) h = ((h << 5) + h + p.charCodeAt(i)) | 0;
        return h;
      }
      function checkReady(){
        var now = Date.now();
        var f = fields();
        if (f) {
          if (now - lastReady >= 1000) { lastReady = now; ready(); }
          // 账号密码都填了就先报给原生暂存（原生等确认进站内才存），
          // 登录按钮是 div 等非标准元素时也不会漏存导致每次手输。
          // 去重键含密码哈希：同长度改密码（错密码改对）也会重报，
          // 不会把暂存的错密码留到登录成功时存下。
          var key = (f.user.value || '').trim() + '|' + pwHash(f.pw.value || '')
            + '|' + (f.pw.value || '').length;
          if (f.user.value && f.pw.value && key !== lastSentCred) {
            lastSentCred = key; send();
          }
          return;
        }
        lastSentCred = '';
        // 已在站内（模块卡片出现且无密码框）：通知原生重置自动登录计数。
        if (now - lastInside >= 3000) {
          var text = (document.body && document.body.innerText) || '';
          var names = ['入库管理','下线管理','出库管理','库存管理','库内管理','备车管理'];
          var n = 0;
          for (var i = 0; i < names.length; i++) if (text.indexOf(names[i]) >= 0) n++;
          if (n >= 3) {
            lastInside = now;
            try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'inside'}); } catch(e) {}
          }
        }
      }
      setInterval(checkReady, 1000);
      try {
        new MutationObserver(checkReady).observe(document.documentElement, {childList:true, subtree:true});
      } catch(e) {}
      setTimeout(checkReady, 300);
      setTimeout(checkReady, 1200);
    })();
    """


    /// 注入网页：轮询 + MutationObserver 持续检测当前页标题，
    /// 多路判定（document.title / 导航标题选择器 / 视口顶部大字号
    /// 精确文字，VIN 输入框佐证），命中快捷目标页即把完整 URL
    /// 报给原生持久化。1.2.5 只认 .van-nav-bar__title 等选择器，
    /// 真机标题元素不命中导致路由没记住，故放宽判定。
    static let routeScript = """
    (function(){
      if (window.__vwmsRouteInstalled) return;
      window.__vwmsRouteInstalled = true;
      var targets = ['入库扫描','入库检查','下线扫描',
                     '下线驳运','入库驳运','无计划移位（驳运）'];
      // 页面写法别名 → 规范名（无计划移位三种写法都记到同一快捷项）。
      var aliases = {'无计划移位(驳运)': '无计划移位（驳运）',
                     '无计划移位': '无计划移位（驳运）'};
      function canon(t){ return aliases[t] || t; }
      function norm(t){ return ((t || '') + '').replace(/[\\s\\u00a0\\u3000]+/g, ''); }
      function visible(el){
        if (!el || !el.getBoundingClientRect) return false;
        var r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return false;
        var st = getComputedStyle(el);
        return st.display !== 'none' && st.visibility !== 'hidden' && st.opacity !== '0';
      }
      function hasVinInput(){
        var list = document.querySelectorAll('input, textarea');
        for (var i = 0; i < list.length; i++) {
          var ph = (list[i].getAttribute('placeholder') || '').toUpperCase();
          if (ph.indexOf('VIN') >= 0 && visible(list[i])) return true;
        }
        return false;
      }
      function detectTitle(){
        var dt = norm(document.title || '');
        if (targets.indexOf(canon(dt)) >= 0) return canon(dt);
        var sels = ['.van-nav-bar__title', '[class*="nav-bar__title"]',
                    '[class*="navbar__title"]', '[class*="navBar__title"]',
                    '[class*="nav-title"]', '[class*="page-title"]',
                    '[class*="header-title"]', 'header h1', 'header h2',
                    '.van-nav-bar .van-ellipsis'];
        for (var s = 0; s < sels.length; s++) {
          var els = [];
          try { els = document.querySelectorAll(sels[s]); } catch(e) {}
          for (var i = 0; i < els.length; i++) {
            if (!visible(els[i])) continue;
            var t = canon(norm(els[i].innerText || els[i].textContent || ''));
            if (targets.indexOf(t) >= 0) return t;
          }
        }
        // 顶部区域大字号精确文字：操作页标题在视口顶部居中，
        // 二级页同名卡片在更下方，不会误报。
        var vin = hasVinInput();
        var topLimit = (window.innerHeight || 0) * 0.18;
        var all = document.querySelectorAll(
          'div, span, p, h1, h2, h3, header, nav, section, a');
        var best = '', bestSize = 0;
        for (var j = 0; j < all.length; j++) {
          var el = all[j];
          var text = canon(norm(el.innerText || el.textContent || ''));
          if (targets.indexOf(text) < 0) continue;
          if (!visible(el)) continue;
          var r = el.getBoundingClientRect();
          if (r.top < 0 || r.top > topLimit) continue;
          var size = parseFloat(getComputedStyle(el).fontSize) || 0;
          if (size < (vin ? 14 : 16)) continue;
          if (size > bestSize) { best = text; bestSize = size; }
        }
        return best;
      }
      var lastSent = '';
      function check(){
        var title = detectTitle();
        if (!title) { lastSent = ''; return; }
        var key = title + '|' + location.href;
        if (key === lastSent) return;
        lastSent = key;
        try {
          window.webkit.messageHandlers.vwmsCred.postMessage(
            {type: 'route', child: title, url: location.href});
        } catch(e) {}
      }
      var timer = null;
      function schedule(){
        if (timer) return;
        timer = setTimeout(function(){ timer = null; check(); }, 300);
      }
      window.addEventListener('hashchange', schedule);
      window.addEventListener('popstate', schedule);
      try {
        new MutationObserver(schedule).observe(document.documentElement,
          {childList: true, subtree: true, characterData: true});
      } catch(e) {}
      setInterval(check, 800);
      setTimeout(check, 300);
      setTimeout(check, 1200);
    })();
    """

    func rememberRoute(child: String, url: String) {
        guard Self.quickRouteTargets.contains(child),
              let clean = Self.sanitizedRoute(url) else { return }
        if rememberedRoutes[child] == clean { return }
        rememberedRoutes[child] = clean
        UserDefaults.standard.set(rememberedRoutes, forKey: "vwms.quick.routes")
    }

    /// 手动点登录时捕获账号密码：不弹确认，等检测到登录成功
    /// （密码框消失且已进入站内页面）后直接存 Keychain 并提示。
    func handleCapturedCredential(_ credential: SavedCredential) {
        if let existing = CredentialStore.load(),
           existing.username == credential.username,
           existing.password == credential.password {
            savedUsername = existing.username
            pendingCapturedCredential = nil
            pendingCapturedAt = nil
            return
        }
        pendingCapturedCredential = credential
        pendingCapturedAt = Date()
        startCredentialSaveWatch()
    }

    private func startCredentialSaveWatch() {
        credentialSaveWatchTask?.cancel()
        // 同一性守卫：捕获本次暂存的账号+时刻，超时清理只清
        // 这一份；期间用户改输新账号暂存了新的一份，旧监听
        // 不得把新暂存清掉或把旧（错）密码存下。
        let watched = pendingCapturedCredential
        let watchedAt = pendingCapturedAt
        credentialSaveWatchTask = Task { [weak self] in
            // 前约 20 秒密检（登录跳转/SPA 渲染），之后降频检到
            // 180 秒窗口结束（手动输验证码慢登录也覆盖）。
            for attempt in 0..<60 {
                let delay: UInt64 = attempt < 28 ? 700_000_000 : 5_000_000_000
                try? await Task.sleep(nanoseconds: delay)
                if Task.isCancelled { return }
                guard let self else { return }
                if await self.checkPendingCredentialSaveOnce() { return }
                if let watchedAt,
                   Date().timeIntervalSince(watchedAt) > 180 { break }
            }
            guard let self, let watched,
                  self.pendingCapturedCredential?.username == watched.username,
                  self.pendingCapturedCredential?.password == watched.password,
                  self.pendingCapturedAt == watchedAt else { return }
            self.pendingCapturedCredential = nil
            self.pendingCapturedAt = nil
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
        let capturedAt = pendingCapturedAt
        if let capturedAt, Date().timeIntervalSince(capturedAt) > 180 {
            // 180 秒窗口过期只清同一份暂存。
            if pendingCapturedCredential?.username == credential.username,
               pendingCapturedCredential?.password == credential.password,
               pendingCapturedAt == capturedAt {
                pendingCapturedCredential = nil
                pendingCapturedAt = nil
            }
            return true
        }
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
          var markers = ['入库管理','下线管理','出库管理','库存管理','库内管理','备车管理'];
          var n = 0;
          for (var j = 0; j < markers.length; j++) {
            if (text.indexOf(markers[j]) >= 0) n++;
          }
          // 明确站内标记（至少 3 个模块名且无可见密码框）才算登录
          // 成功；错密码停留/报错页/未知页一律不存，避免覆盖正确密码。
          return n >= 3 ? 'inside' : 'unknown';
        })()
        """
        let result = await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(js) { value, _ in
                continuation.resume(returning: value as? String)
            }
        }
        // await 期间暂存可能已被新一次手动登录替换：只存本次
        // 检查的这一份，且仍在 180 秒窗口内，旧错密码不误存、
        // 新暂存不被顺带清掉。
        guard result == "inside",
              pendingCapturedCredential?.username == credential.username,
              pendingCapturedCredential?.password == credential.password,
              pendingCapturedAt == capturedAt,
              capturedAt.map({ Date().timeIntervalSince($0) <= 180 }) ?? false
        else { return false }
        pendingCapturedCredential = nil
        pendingCapturedAt = nil
        credentialSaveWatchTask?.cancel()
        credentialSaveWatchTask = nil
        let isFirstSave = CredentialStore.load() == nil
        if CredentialStore.save(credential) {
            savedUsername = credential.username
            autoLoginClickCount = 0
            showToast(isFirstSave ? "操作成功：账号已保存，下次自动登录" : "操作成功：已更新保存的账号密码", success: true)
        } else {
            showToast("账号保存失败，请在账号页检查")
        }
        return true
    }

    func clearSavedCredential() {
        CredentialStore.delete()
        savedUsername = nil
        pendingCapturedCredential = nil
        pendingCapturedAt = nil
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
    /// 提交锁账号）；框里是手动输入的其它账号时不覆盖不点。
    func autoFillCredential() {
        guard autoFillEnabled, let credential = CredentialStore.load() else { return }
        let now = Date()
        // 不劫持手动换号：刚手动编辑过登录框（180 秒内）不填不点，
        // 清空框想换号时不把保存账号塞回去自动提交。
        if let editedAt = lastManualLoginEditAt,
           now.timeIntervalSince(editedAt) < 180 { return }
        // 已有与保存账号不同的手动暂存（正手动登录别的账号）时
        // 不插手；暂存过期（>180 秒）先清掉再恢复自动登录。
        if let pending = pendingCapturedCredential,
           (pending.username != credential.username
            || pending.password != credential.password) {
            if let capturedAt = pendingCapturedAt,
               now.timeIntervalSince(capturedAt) > 180 {
                pendingCapturedCredential = nil
                pendingCapturedAt = nil
            } else {
                return
            }
        }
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
            var contains = null;
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              if (!visible(el)) continue;
              if ((el.getAttribute('aria-disabled') || '') === 'true') continue;
              if (((el.className || '') + '').indexOf('disabled') >= 0) continue;
              var text = ((el.innerText || el.value || el.getAttribute('aria-label') || '') + '')
                .split(' ').join('').split('\\t').join('').split('\\n').join('').toLowerCase();
              if (['登录','登陆','立即登录','signin','login'].indexOf(text) >= 0) {
                if (!contains || el.getBoundingClientRect().width * el.getBoundingClientRect().height
                    < contains.getBoundingClientRect().width * contains.getBoundingClientRect().height) contains = el;
                continue;
              }
              if (!contains && (text.indexOf('登录') >= 0 || text.indexOf('登陆') >= 0
                  || text.indexOf('signin') >= 0)) contains = el;
            }
            return contains;
          }
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            var inputs = all[d].querySelectorAll('input');
            var pw = null, pwIndex = -1;
            for (var i = 0; i < inputs.length; i++) {
              if ((inputs[i].type || '').toLowerCase() === 'password' && visible(inputs[i]) && !inputs[i].readOnly) { pw = inputs[i]; pwIndex = i; break; }
            }
            if (!pw) continue;
            var user = null;
            for (var j = 0; j < pwIndex; j++) {
              var t = (inputs[j].type || 'text').toLowerCase();
              if (['text','email','tel','number',''].indexOf(t) >= 0 && visible(inputs[j]) && !inputs[j].readOnly) user = inputs[j];
            }
            if (!user) continue;
            // 刚手动编辑过登录框：不填不点（手动换号优先）。
            if (window.__vwmsManualLoginEditAt
                && Date.now() - window.__vwmsManualLoginEditAt < 180000) return 'manual';
            // 框里已有手动输入的其它账号或密码：不覆盖、不填
            // 保存密码、不自动点。只输了别的账号、密码还空着
            // 也算手动换号，不能把保存密码配上去提交。
            if ((user.value && user.value.trim() !== vals[0])
                || (pw.value && pw.value !== vals[1])) return 'manual';
            if (!user.value) setVal(user, vals[0]);
            if (!pw.value) setVal(pw, vals[1]);
            if (!vals[2]) return 'filled';
            var captcha = captchaField(inputs, user, pw);
            if (captcha && !captcha.value) return 'captcha';
            var nowMs = Date.now();
            if (window.__vwmsAutoLoginAt && nowMs - window.__vwmsAutoLoginAt < 8000) return 'throttled';
            var btn = loginButton(all[d]);
            if (btn) {
              window.__vwmsAutoLoginAt = nowMs;
              setTimeout(function(){
                // 延迟期间用户改了账号/密码（手动换号）：放弃点击。
                if (user.value.trim() !== vals[0] || pw.value !== vals[1]) return;
                try {
                  var r = btn.getBoundingClientRect();
                  var x = r.left + r.width / 2, y = r.top + r.height / 2;
                  ['pointerdown','mousedown','touchstart','pointerup','mouseup','touchend','click']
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
                if (user.value.trim() !== vals[0] || pw.value !== vals[1]) return;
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

extension VWMSWebViewModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadError = nil
        syncState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        loadError = nil
        syncState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncState()
        pushVinTapScanSetting()
        // 页面跳转/重载后 JS 抑制丢失：原生抑制未到期时给新文档补上。
        if let until = vinTapSuppressUntil {
            let remain = until.timeIntervalSinceNow
            if remain > 0 {
                webView.evaluateJavaScript(
                    "window.__vwmsVinTapSuppress && window.__vwmsVinTapSuppress(\(Int(remain * 1000)));",
                    completionHandler: nil)
            }
        }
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
            let ownSite = host == "saicmotor.com" || host.hasSuffix(".saicmotor.com")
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
        if host == "saicmotor.com" || host.hasSuffix(".saicmotor.com") {
            decisionHandler(.grant)
        } else {
            decisionHandler(.deny)
        }
    }

    // 网页 JS 弹窗：用系统弹窗呈现，不然网页确认框点了没反应。
    // completion 必须恰好调用一次（与鸿讯同步）：已有弹窗/找不到
    // 可呈现 VC 时走兜底回调默认值，网页 JS 不挂死。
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

    /// 返回是否已开始呈现；无前台窗口/根控制器未上屏/已有系统
    /// 弹窗时返回 false，调用方必须走 completion 兜底。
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
        guard top.view.window != nil, !top.isBeingDismissed else { return false }
        top.present(alert, animated: true)
        return true
    }
}


extension VWMSWebViewModel: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        // 只接收上汽域名页面发来的消息，防止其它页面套取/写入凭据。
        let host = message.frameInfo.securityOrigin.host.lowercased()
        guard host == "saicmotor.com" || host.hasSuffix(".saicmotor.com") else { return }
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if type == "route",
               let child = body["child"] as? String,
               let url = body["url"] as? String {
                self.rememberRoute(child: child, url: url)
            } else if type == "vinTapDiag", let msg = body["msg"] as? String {
                self.vinTapDiag = "上汽检测：" + msg
            } else if type == "vinTapScan" {
                self.handleVinTapScanRequest()
            } else if type == "endTransferTap" {
                self.handleEndTransferTap()
            } else if type == "manualLoginEdit" {
                self.lastManualLoginEditAt = Date()
            } else if type == "inside" {
                self.autoLoginClickCount = 0
                self.lastAutoLoginAttemptAt = nil
                self.lastManualLoginEditAt = nil
                self.checkPendingCredentialSave()
            } else if type == "loginReady" {
                self.autoFillCredential()
            } else if type == "credential",
                      let username = body["username"] as? String,
                      let password = body["password"] as? String,
                      !username.isEmpty, !password.isEmpty {
                self.handleCapturedCredential(SavedCredential(username: username, password: password))
            }
        }
    }
}

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView {
        webView.overrideUserInterfaceStyle = .light
        webView.backgroundColor = .white
        return webView
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {
        if uiView.overrideUserInterfaceStyle != .light {
            uiView.overrideUserInterfaceStyle = .light
        }
    }
}

// MARK: - 原生扫码

final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate,
    AVCaptureVideoDataOutputSampleBufferDelegate {
    var onScan: ((String, String) -> Void)?
    var onCancel: (() -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "vwms.scanner.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var device: AVCaptureDevice?
    private var delivered = false
    /// OCR 兜底：玻璃后标签反光/倾斜时条码读不出，识别画面中
    /// 17 位 VIN 文本。节流约 0.5 秒一帧。准确性把关（Ws 强调
    /// 不能有错）：必须校验位通过且连续两帧识别一致才接受，
    /// 单帧/校验不过一律不填入、继续扫，宁可多扫不能填错车。
    /// 条码/二维码识别优先（硬件解码先到先返回）。
    private let ocrQueue = DispatchQueue(label: "vwms.scanner.ocr")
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
        hintLabel.text = "相机权限未打开：设置 → 上汽仓储 → 相机"
        hintLabel.isHidden = false
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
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

struct ScannerView: UIViewControllerRepresentable {
    var onScan: (String, String) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.onScan = onScan
        vc.onCancel = onCancel
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {
        uiViewController.onScan = onScan
        uiViewController.onCancel = onCancel
    }
}

// MARK: - 主界面

/// Equatable 恒等：无外部参数，根视图状态变化不连带重算
/// 本模块 body（内部 @StateObject/@State/@AppStorage 变化
/// 仍照常更新）；常驻结构与登录态不变。
struct VWMSContentView: View, Equatable {
    static func == (lhs: VWMSContentView, rhs: VWMSContentView) -> Bool { true }
    @StateObject private var model = VWMSWebViewModel()
    @State private var showingScanner = false
    @State private var showingAccount = false
    @State private var showingQuick = false
    @State private var showingRecords = false
    @State private var confirmingClearRecords = false
    @State private var recordSearchText = ""
    /// 扫码查库（1.7.52）：记录页内打开扫码，只查本地记录，
    /// 不填入网页、不记新记录、不触发自动确认。
    @State private var showingLookupScanner = false
    @State private var lookupResult: ScanVinLookupResult?
    /// 检测提示开关在主页设置里，读同一键实时生效（模块常驻不重建）。
    @AppStorage("vwms.diag.enabled") private var diagEnabled = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack(alignment: .bottomTrailing) {
                WebViewContainer(webView: model.webView)
                if let error = model.loadError {
                    errorOverlay(error)
                }
            }
        }
        .background(Color.white)
        .preferredColorScheme(.light)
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
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: model.scanLookupBanner?.id)
        .animation(.easeInOut(duration: 0.2), value: model.toast)
        .fullScreenCover(isPresented: $showingScanner) {
            ScannerView(
                onScan: { value, method in
                    showingScanner = false
                    model.scanCompleted()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        model.fillScannedValue(value, method: method)
                    }
                },
                onCancel: {
                    showingScanner = false
                    model.scanLookupOnNextScan = false
                    model.scanCancelled()
                }
            )
            .ignoresSafeArea()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("WorkHub.requestScan"))) { note in
            if (note.userInfo?["index"] as? Int) == 0 { startScan() }
        }
        .onAppear {
            model.onRequestScan = { model.scanLookupOnNextScan = false; showingScanner = true }
        }
        .sheet(isPresented: $showingAccount) {
            accountSheet
        }
        .sheet(isPresented: $showingQuick) {
            quickSheet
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


    /// 常用直达：一级模块 → 二级子项（按 Ws 截图的菜单结构）。
    private static let quickShortcuts: [(parent: String, child: String, icon: String)] = [
        ("入库管理", "入库扫描", "tray.and.arrow.down.fill"),
        ("入库管理", "入库检查", "checkmark.shield.fill"),
        ("下线管理", "下线扫描", "barcode.viewfinder"),
        ("下线管理", "下线驳运", "arrow.2.squarepath"),
        ("入库管理", "入库驳运", "arrow.right.to.line.compact"),
        ("库内管理", "无计划移位（驳运）", "arrow.3.trianglepath")
    ]

    private var quickSheet: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Self.quickShortcuts, id: \.child) { item in
                        Button {
                            // 立即关面板并开始跳转，不等关闭动画。
                            showingQuick = false
                            model.quickNavigate(parent: item.parent, child: item.child)
                        } label: {
                            HStack {
                                Label(item.child, systemImage: item.icon)
                                    .font(.body.weight(.medium))
                                Spacer()
                                if model.rememberedRoutes[item.child] != nil {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                        .disabled(model.isQuickNavigating)
                    }
                } footer: {
                    Text("首次手动进一次目标页，之后快捷可从首页直达（带勾的已记住，已记住 \(Self.quickShortcuts.filter { model.rememberedRoutes[$0.child] != nil }.count) 个）。扫码填入后自动点「确认」。")
                }
            }
            .navigationTitle("快捷")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingQuick = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    /// 扫码记录搜索：完整车架号、后6位或任意片段均可，
    /// 不区分大小写，忽略首尾空格，输入即实时过滤。
    private var filteredScanRecords: [VWMSWebViewModel.ScanRecord] {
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
            ScannerView(
                onScan: { value, _ in
                    showingLookupScanner = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        lookupResult = ScanVinLookup.lookup(
                            scannedValue: value, currentSource: "上汽仓储",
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
                    Toggle("扫描后自动进驳运", isOn: $model.offlineScanToTransferEnabled)
                } footer: {
                    Text("打开软件到登录页自动填入并点登录；有验证码时只填账号密码，输完验证码自己点登录。点 VIN 输入框自动打开扫码，扫到填后 6 位并自动点确认；扫码取消后下一次点框可手动输入。下线扫描出现新的扫描成功信息后，自动进入下线驳运并填入后 6 位、自动点确认。")
                }
                if model.savedUsername != nil {
                    Section {
                        Button("清除已保存账号密码", role: .destructive) {
                            model.clearSavedCredential()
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
                    .frame(width: 30, height: 44)
            }
            .disabled(!model.canGoBack)
            .opacity(model.canGoBack ? 1 : 0.3)

            Button {
                model.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 30, height: 44)
            }

            Spacer(minLength: 4)

            Button {
                showingQuick = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 13, weight: .semibold))
                    Text("快捷")
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 5)
                .frame(height: 44)
                .contentShape(Rectangle())
            }
            .disabled(model.isQuickNavigating)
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
                .padding(.horizontal, 5)
                .frame(height: 44)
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
                .padding(.horizontal, 5)
                .frame(height: 44)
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
                .padding(.horizontal, 5)
                .frame(height: 44)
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
        showingScanner = true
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
