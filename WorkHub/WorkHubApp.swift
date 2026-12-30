import AudioToolbox
import SwiftUI
import UIKit

/// 仓储工作台：主页四个软件选择，独立进入。
/// 上汽仓储 / 车架号扫码 / 荣威预调表 / 鸿讯物流，各自独立状态常驻，
/// 左边缘右滑返回主页（跟手过渡），返回再进不刷新网页、不丢登录态；
/// 扫码相机离开时停、回来恢复。
@main
struct WorkHubApp: App {
    var body: some Scene {
        WindowGroup {
            WorkHubRootView()
        }
    }
}

struct HubApp: Identifiable {
    let id: Int
    let title: String
    let subtitle: String
    let icon: String
    let color: Color
}

/// 根导航状态。手势回调直接改这个模型，不再靠 SwiftUI 视图闭包捕获
/// @State 副本（旧版闭包可能捕获旧的 activeApp/dragOffset，右滑时
/// 主页层透明度没翻过来、滑完状态卡死，表现为白屏没反应）。
final class HubModel: ObservableObject {
    /// nil = 主页；0 上汽仓储 / 1 车架号扫码 / 2 荣威预调表 / 3 鸿讯物流
    @Published var activeApp: Int? = nil {
        didSet {
            // 同值重复赋值不发通知：tabChanged 的监听方（相机启停、
            // 定位、预调表重绘）都是同步重活，重复触发会在切换
            // 首帧叠加成一次卡顿。
            guard oldValue != activeApp else { return }
            NotificationCenter.default.post(
                name: Notification.Name("WorkHub.tabChanged"),
                object: nil,
                userInfo: ["index": activeApp ?? -1]
            )
        }
    }
    @Published var visited: Set<Int> = []
    /// 右滑回主页跟手位移（0 = 未滑动）
    @Published var dragOffset: CGFloat = 0
    /// 右侧快捷条切换多任务卡片转场进行中：期间隐藏快捷条、屏蔽左边缘
    /// 右滑与各软件层点按，动画结束复位，防中途手势叠加错位。
    @Published var isSwitching = false
    /// 窗口化模式（1.7.43）：开时左边缘右滑回主页停用（窗口用
    /// 标题栏关闭/最大化操作），关时恢复原全屏手势。
    @Published var windowMode = false
    /// 多任务形态（1.7.47）：开时左边缘右滑不回主页，改唤出
    /// 左侧缩略图栏 + 主窗口缩小圆角；点模块切换并恢复全屏。
    @Published var multitaskMode = false
    @Published var railShown = false
    /// 状态栏/Home 指示条安全区（扫码页 ignoresSafeArea 会让容器
    /// 安全区失效，故从窗口读取真实值）。
    @Published var topInset: CGFloat = 54
    @Published var bottomInset: CGFloat = 34

    /// 窗口级左边缘右滑手势目标，模型持有防释放。
    let edgePanTarget = EdgePanTarget()

    /// 导航代次：延迟执行的回主页只认发起时的代次，
    /// 期间重新进入软件则作废，避免刚进软件又被踢回主页/状态错乱。
    private(set) var navGeneration = 0

    /// 软件键盘是否在屏：收键盘前先看它。没键盘时对所有窗口
    /// endEditing(true) 会递归遍历四个常驻模块的视图树找第一
    /// 响应者，纯属切换首帧的无谓开销；有键盘才走原路径。
    private var keyboardVisible = false

    init() {
        NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillShowNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.keyboardVisible = true }
        NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil, queue: nil
        ) { [weak self] _ in self?.keyboardVisible = false }
        // 内存警告：只清可再生缓存并通知各相机停机释放帧缓冲，
        // 不清网站数据/Cookie/Keychain，不拆常驻模块，登录态不动
        // （1.7.40 闪退回桌面修复：jetsam 前先主动降内存）。
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.handleMemoryWarning() }
    }

    private func handleMemoryWarning() {
        URLCache.shared.removeAllCachedResponses()
        NotificationCenter.default.post(
            name: Notification.Name("WorkHub.memoryWarning"),
            object: nil)
    }

    /// 只挂载不激活（1.7.40 分帧打开第一步）：首次进入时把模块
    /// 视图/模型建出来常驻，但不切 activeApp、不发 tabChanged，
    /// 网页首次 load 与相机启动都等 activate 后才走，避免点击
    /// 同一帧同步挂载重模块 + 全屏合成 + 动画叠加冲内存峰值
    /// 被系统 jetsam 杀回桌面。已挂载时无操作。
    func mount(_ id: Int) {
        if !visited.contains(id) { visited.insert(id) }
    }

    /// 激活已挂载模块（分帧打开第二步）：切 activeApp 发
    /// tabChanged，网页首次 load/相机/定位在此时才启动；
    /// 调用方等帧后再启动转场动画，三者不在同一帧。
    func activate(_ id: Int) {
        navGeneration += 1
        if dragOffset != 0 { dragOffset = 0 }
        if activeApp != id { activeApp = id }
    }

    func open(_ id: Int) {
        navGeneration += 1
        // 只写真正变化的值：@Published 同值赋值照样发
        // objectWillChange，根视图连同四个常驻模块会被重复
        // 失效重算（visited 已含该 id、dragOffset 已是 0 时
        // 旧版每次切换都白写两次）。
        mount(id)
        activate(id)
    }

    /// 收起键盘：编辑状态（预调表单元格/仓储输入框/扫码设置）下
    /// 第一响应者在将被隐藏的软件层里，不主动收键盘的话返回主页后
    /// 键盘还占着下半屏、主页布局被顶走，表现为白界面。
    func dismissKeyboard() {
        guard keyboardVisible else {
            // 无软件键盘：只让第一响应者辞职（直达响应链，不遍历
            // 视图树），焦点不留在将被隐藏的模块里；无第一响应者
            // 时系统直接无操作。行为与旧版 endEditing 一致。
            UIApplication.shared.sendAction(
                #selector(UIResponder.resignFirstResponder),
                to: nil, from: nil, for: nil)
            return
        }
        keyboardVisible = false
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.endEditing(true)
            }
        }
    }

    func goHome() {
        navGeneration += 1
        dismissKeyboard()
        // 直接复位：dragOffset 强制归零，activeApp 切回主页。
        // 不用 disablesAnimations 事务（与 opacity/zIndex 同事务切换
        // 疑似留下白底合成层残留盖住主页）。同值不重复写，
        // 避免 @Published 重复失效（见 open）。
        if dragOffset != 0 { dragOffset = 0 }
        if activeApp != nil { activeApp = nil }
    }
}

struct WorkHubRootView: View {
    @StateObject private var model = HubModel()
    /// 主页四卡片排序（app id 顺序，逗号分隔），上移/下移按钮调整后记住。
    @AppStorage("workhub.home.order") private var homeOrder = "0,1,2,3"
    /// 排序锁定：锁定后隐藏排序按钮防误触，状态记住。
    @AppStorage("workhub.home.locked") private var homeLocked = false
    /// 启动画面：蓝紫渐变，短暂显示后淡出进主页
    @State private var showSplash = true
    /// 主页设置入口：上汽/鸿讯检测提示开关（默认关闭，独立持久化，
    /// 与各模块底部检测条读同一 UserDefaults 键）。
    @State private var showingHomeSettings = false
    @AppStorage("vwms.diag.enabled") private var vwmsDiagEnabled = false
    @AppStorage("hongxun.diag.enabled") private var hongxunDiagEnabled = false
    /// 窗口化模式（1.7.43，MilkyWay 风格自研，不装插件）：主页
    /// 设置开关，默认关。开后四模块小窗口（拖标题栏移动、右下角
    /// 缩放、点窗口置前、标题栏关闭/最大化回全屏），主页在底下
    /// 可点开其它窗口；关开关恢复原全屏。窗口只改 frame/offset/
    /// clip，模块常驻不重建，扫码/填 VIN/自动确认规则不变；
    /// 相机只在聚焦窗口激活（activeApp），非聚焦窗口不跑分析。
    @AppStorage("workhub.window.enabled") private var windowEnabled = false
    /// 多任务形态（1.7.47）：主页设置开关，默认关。开后只做左边：
    /// 左侧竖排四模块缩略图栏点切换，主窗口大圆角卡片；底部
    /// Dock 不要。关恢复原样。与窗口化互斥（开一个关另一个）。
    @AppStorage("workhub.multitask.enabled") private var multitaskEnabled = false
    @State private var winOrigin: [Int: CGPoint] = [:]
    @State private var winSize: [Int: CGSize] = [:]
    @State private var winZ: [Int: Int] = [:]
    @State private var winZTop = 0
    @State private var winClosed: Set<Int> = []
    @State private var winMaximized: Set<Int> = []
    @State private var winDragBase: [Int: CGPoint] = [:]
    @State private var winResizeBase: [Int: CGSize] = [:]
    /// 打开软件展开动画进行中：期间快捷条暂不出现、重复点按
    /// 忽略；动画结束精确复位。主页在展开期间不露出，避免主页
    /// 卡片阴影透过/衬在放大中的软件层边缘形成阴影残留。
    @State private var isOpening = false
    /// 软件层由小变大展开只用 scale 合成变换（中心放大、不透明，
    /// 不淡入），不对含 WKWebView 的整层做 3D 变换（每帧重合成
    /// 网页层是卡顿主因）；玻璃效果卡片/快捷条不变。
    @State private var enteringScale: CGFloat = 1
    /// 卡片上浮（1.7.43，Animate UI 风格复刻，Ws 选第 3 个）：
    /// 打开/切换时新软件 scale 0.88→1 + 下移 14pt 上浮到 0 +
    /// 透明度 0.6→1，弹簧约 0.55 秒。只动 scale/offset/opacity
    /// 合成变换，无 compositingGroup/大阴影/模糊滤镜，保留
    /// 1.7.40 分帧挂载/延迟加载防闪退。
    @State private var enteringOffsetY: CGFloat = 0
    @State private var enteringOpacity: Double = 1
    /// 打开代次：延迟复位只认发起时的代次，期间右滑回主页再
    /// 打开别的软件时旧复位作废，不误改新一轮放大动画。
    @State private var openingGeneration = 0
    /// 右侧快捷条切换软件转场：iOS 多任务卡片样式。旧/新
    /// 软件作两张圆角卡片叠放滑动缩放：旧卡缩小（→0.84）、
    /// 向反方向滑开退到后层，新卡从目标方向屏外以 0.88
    /// 缩放滑入、放大到全屏转正，圆角随缩放收放（卡片时
    /// 约 38~44pt、贴合全屏时 0），方向按目标在主页顺序
    /// 中的位置（目标在后新卡从右侧来，目标在前反之），
    /// 弹簧约 0.55 秒收尾。无深色衬底、无变暗遮罩、无描边、
    /// 无阴影，卡片外是白色底，不留黑边。cardPhase 0→1 经
    /// Animatable 修饰器逐帧驱动 scale/offset/圆角（只动
    /// 合成变换，无滤镜/阴影/3D 形变、无全屏预合成），
    /// 网页层不逐帧重绘，目标 60fps。模块只做变换不重建，
    /// 常驻与登录态不变；主页打开由小变大 0.65 秒、玻璃
    /// 卡片/快捷条、快捷条拖动防误触/顺滑均不走此动画。
    @State private var cardFrom: Int? = nil
    @State private var cardTo: Int? = nil
    @State private var cardDirection: CGFloat = 1
    @State private var cardPhase: CGFloat = 0
    @State private var cardGeneration = 0

    private let apps: [HubApp] = [
        HubApp(id: 0, title: "上汽仓储", subtitle: "荣威，名爵出入库", icon: "building.2.fill", color: .teal),
        HubApp(id: 1, title: "车架号扫码", subtitle: "扫描拍照", icon: "barcode.viewfinder", color: .blue),
        HubApp(id: 2, title: "荣威预调表", subtitle: "腾讯文档预调表", icon: "tablecells.fill", color: .orange),
        HubApp(id: 3, title: "鸿讯物流", subtitle: "尚界出入库", icon: "truck.box.fill", color: .indigo),
    ]

    var body: some View {
        // 根导航单一状态来源 model.activeApp，结构刻意简单：
        // - 主页层永远渲染；activeApp==nil 时主页在最上层（zIndex 2），
        //   任何路径回主页都保证四卡片显示可点，不会被软件层/键盘层盖住。
        // - 软件层常驻保留登录态，activeApp!=nil 时在主页之上跟手右移，
        //   右滑时底下主页真实露出；软件层不设白色背景，避免透明度/位移
        //   状态异常时整屏白。
        // - 不用 GeometryReader 定尺寸（键盘弹出会改变其高度、把主页
        //   卡片顶出屏幕表现为白界面），只用全屏 frame + 手动安全区内边距。
        let contentTop = max(model.topInset - 20, 38)
        ZStack {
            // 主页永远在最底层、永远渲染、布局固定（顶部固定间距，
            // 不依赖安全区/键盘高度）。1.2.7 白屏根因：回主页时靠
            // opacity 0 + zIndex 交换把带白底的软件层藏起来，两者与
            // offset 归零在同一无动画事务里切换，合成层可能残留白底
            // 软件层盖在主页上（白屏、点按无反应）。现改为软件层在
            // 主页状态下直接 hidden() 整层不渲染，不再有残留可能。
            homeView
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: model.railShown ? 24 : 0))
                .padding(.leading, model.railShown ? 68 : 0)
                .padding(.trailing, model.railShown ? 8 : 0)
                .padding(.vertical, model.railShown ? 8 : 0)
                // 软件全屏盖住时主页不参与合成；只在右滑露出时
                // 恢复作背景。打开放大期间主页保持隐藏（白底），
                // 主页卡片阴影不透出、不衬边。
                .opacity(windowEnabled || model.activeApp == nil || model.dragOffset > 0 ? 1 : 0)
                .allowsHitTesting(windowEnabled || (model.activeApp == nil && !isOpening))
                .accessibilityHidden(model.activeApp != nil)

            ZStack {
                if model.visited.contains(0) {
                    // equatable：根状态变化（切换/转场/安全区）不连带
                    // 重算常驻模块 body，模块内部状态变化照常更新
                    VWMSContentView()
                        .equatable()
                        .padding(.top, windowEnabled ? 38 : contentTop)
                        .padding(.bottom, windowEnabled ? 0 : model.bottomInset)
                        .modifier(cardFace(for: 0))
                        .modifier(windowFace(for: 0))
                        .zIndex(cardZIndex(for: 0))
                        .allowsHitTesting(windowEnabled ? !winClosed.contains(0) : (model.activeApp == 0 && !model.isSwitching))
                        .accessibilityHidden(windowEnabled ? winClosed.contains(0) : model.activeApp != 0)
                }
                if model.visited.contains(1) {
                    ScannerRootView(topInset: model.topInset,
                                    isActive: model.activeApp == 1)
                        .equatable()
                        .padding(.top, windowEnabled ? 38 : 0)
                        .modifier(cardFace(for: 1))
                        .modifier(windowFace(for: 1))
                        .zIndex(cardZIndex(for: 1))
                        .allowsHitTesting(windowEnabled ? !winClosed.contains(1) : (model.activeApp == 1 && !model.isSwitching))
                        .accessibilityHidden(windowEnabled ? winClosed.contains(1) : model.activeApp != 1)
                }
                if model.visited.contains(2) {
                    YuDiaoBiaoContentView()
                        .equatable()
                        .padding(.top, windowEnabled ? 38 : contentTop)
                        .padding(.bottom, windowEnabled ? 0 : model.bottomInset)
                        .modifier(cardFace(for: 2))
                        .modifier(windowFace(for: 2))
                        .zIndex(cardZIndex(for: 2))
                        .allowsHitTesting(windowEnabled ? !winClosed.contains(2) : (model.activeApp == 2 && !model.isSwitching))
                        .accessibilityHidden(windowEnabled ? winClosed.contains(2) : model.activeApp != 2)
                }
                if model.visited.contains(3) {
                    HongXunContentView()
                        .equatable()
                        .padding(.top, windowEnabled ? 38 : max(model.topInset - 12, 44))
                        .padding(.bottom, windowEnabled ? 0 : model.bottomInset)
                        .modifier(cardFace(for: 3))
                        .modifier(windowFace(for: 3))
                        .zIndex(cardZIndex(for: 3))
                        .allowsHitTesting(windowEnabled ? !winClosed.contains(3) : (model.activeApp == 3 && !model.isSwitching))
                        .accessibilityHidden(windowEnabled ? winClosed.contains(3) : model.activeApp != 3)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(model.railShown ? Color.white : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: model.railShown ? 24 : 0))
            .padding(.leading, model.railShown ? 68 : 0)
            .padding(.trailing, model.railShown ? 8 : 0)
            .padding(.vertical, model.railShown ? 8 : 0)
            // 主页状态下软件层整层透明隐藏（保留各模块 @StateObject
            // 与 WebView 登录态，只是不显示、不拦截）。旧版
            // offset(10000) 把四个全屏层平移到屏外极远处，合成器
            // 仍为每层保留全屏 backing 并参与合成，是点击闪退的
            // 内存峰值嫌疑之一（1.7.40 改透明隐藏，闲置层不合成；
            // 各闲置模块自身 opacity 亦为 0，双重保证不露白底）。
            // 进入软件/右滑时按 dragOffset 定位。
            .scaleEffect(enteringScale, anchor: .center)
            .offset(x: model.dragOffset, y: enteringOffsetY)
            .opacity(windowEnabled ? 1 : (model.activeApp == nil ? 0 : enteringOpacity))
            // 右滑过渡：简单跟手右移露出主页（系统返回式），
            // 不缩小不淡出；滑不够回弹恢复原样。整层不挂
            // shadow：旧版常驻阴影修饰器在放大/切换/右滑后
            // 会留下阴影残留与黑边，现已删除。
            .allowsHitTesting(windowEnabled || model.activeApp != nil)
            // 常驻保证：四个模块首次进入后视图与 @StateObject 模型
            // 一直留在层级里（只改透明度/位移），主程序不退出时
            // 右滑回主页再进入保持原操作界面，不刷新不重置。

            // 快捷条在模块内常驻挂载，转场/打开/右滑期间只改
            // 透明度与命中，不拆装：旧版条件插入/移除会在切换
            // 首尾各拆建一次毛玻璃层并触发 onDisappear 状态重置，
            // 与卡片动画抢同一帧。回主页才真正移除。
            if let active = model.activeApp, !windowEnabled, !model.railShown {
                let switcherShown = model.dragOffset == 0 && !isOpening && !model.isSwitching
                SideSwitcherView(active: active, apps: apps, model: model,
                                 onSwitch: { switchWithCards(to: $0) })
                    .opacity(switcherShown ? 1 : 0)
                    .allowsHitTesting(switcherShown)
                    .accessibilityHidden(!switcherShown)
                    .zIndex(9)
            }

            if multitaskEnabled && model.railShown {
                // 点主窗口任意处收起栏、恢复全屏（不切换模块）
                Color.clear
                    .contentShape(Rectangle())
                    .padding(.leading, 68)
                    .onTapGesture { model.railShown = false }
                    .zIndex(7)
                multitaskRail
                    .transition(.move(edge: .leading))
                    .zIndex(8)
            }

            if showSplash {
                splashView
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(model.railShown ? Color(red: 0.11, green: 0.14, blue: 0.20) : Color.white)
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: model.railShown)
        .preferredColorScheme(model.activeApp == 1 ? nil : .light)
        .onAppear {
            model.windowMode = windowEnabled
            model.multitaskMode = multitaskEnabled
            applyWindowStyle(); installEdgePan()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                withAnimation(.easeOut(duration: 0.35)) { showSplash = false }
            }
        }
        .onChange(of: multitaskEnabled) { _, enabled in
            model.multitaskMode = enabled
            if !enabled { model.railShown = false }
            if enabled, windowEnabled { windowEnabled = false }
            enteringScale = 1; enteringOffsetY = 0; enteringOpacity = 1
            if model.dragOffset != 0 { model.dragOffset = 0 }
        }
        .onChange(of: windowEnabled) { _, enabled in
            if enabled, multitaskEnabled { multitaskEnabled = false }
            model.windowMode = enabled
            enteringScale = 1; enteringOffsetY = 0; enteringOpacity = 1
            if model.dragOffset != 0 { model.dragOffset = 0 }
            if enabled {
                for id in model.visited { ensureWindow(id) }
                if let active = model.activeApp { focusWindow(active) }
            } else {
                winClosed.removeAll(); winMaximized.removeAll()
            }
        }
        .onChange(of: model.activeApp) { oldValue, newValue in
            if newValue == nil { model.dismissKeyboard() }
            // 窗口外观只取决于「是不是扫码页」：模块间切换
            // （上汽↔鸿讯↔预调表）外观不变，不重复设置
            // overrideUserInterfaceStyle 触发整窗 trait 传播、
            // 也不重复读安全区异步回写引发二次重算。
            if (oldValue == 1) != (newValue == 1) || oldValue == nil {
                applyWindowStyle()
            }
            // 左边缘手势在 onAppear 已装到窗口，模块间切换
            // 不重复遍历窗口查找；从主页进模块时补装一次
            // 兜底（窗口在启动后才就绪的情形）。
            if oldValue == nil, newValue != nil {
                installEdgePan()
            }
        }
    }

    /// 左边缘右滑回主页（唯一返回方式，无主页按钮）：装在窗口上的
    /// UIScreenEdgePanGestureRecognizer，不被 WKWebView 滚动/扫码层吞掉。
    /// 手势目标只持有模型弱引用，回调读到的永远是最新状态。
    private func installEdgePan() {
        model.edgePanTarget.model = model
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                let exists = window.gestureRecognizers?.contains {
                    $0.name == "WorkHub.edgePanHome"
                } ?? false
                if exists { continue }
                let pan = UIScreenEdgePanGestureRecognizer(
                    target: model.edgePanTarget,
                    action: #selector(EdgePanTarget.handle(_:)))
                pan.edges = .left
                pan.name = "WorkHub.edgePanHome"
                pan.delegate = model.edgePanTarget
                pan.cancelsTouchesInView = false
                window.addGestureRecognizer(pan)
            }
        }
    }

    /// 窗口级外观：非扫码页强制浅色，进入立即生效不闪黑。
    private func applyWindowStyle() {
        let style: UIUserInterfaceStyle = model.activeApp == 1 ? .unspecified : .light
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows where window.isKeyWindow {
                // 同值不重复赋值，避免无谓的 trait 传播/重绘
                if window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
                if model.activeApp != 1, window.backgroundColor != .white {
                    window.backgroundColor = .white
                }
                // 安全区只读主窗口、异步赋值，避免在视图更新中改
                // @Published 触发重绘循环/布局异常（键盘窗口等非主
                // 窗口的安全区会把主页内容顶出屏幕）。
                let top = window.safeAreaInsets.top
                let bottom = window.safeAreaInsets.bottom
                DispatchQueue.main.async { [model] in
                    if top > 0, abs(model.topInset - top) > 0.5 {
                        model.topInset = top
                    }
                    if abs(model.bottomInset - bottom) > 0.5 {
                        model.bottomInset = bottom
                    }
                }
            }
        }
    }

    /// 多任务卡片修饰器工厂：参与转场的两张卡传当前
    /// cardPhase（Animatable 逐帧插值），非参与层 phase
    /// 恒 0、只按 activeApp 显隐，不参与动画不逐帧重算。
    private func cardFace(for id: Int) -> CardFaceModifier {
        let role: CardFaceModifier.Role =
            id == cardFrom ? .from : (id == cardTo ? .to : .idle)
        return CardFaceModifier(
            role: role,
            direction: cardDirection,
            phase: role == .idle ? 0 : cardPhase,
            idleOpacity: windowEnabled ? (winClosed.contains(id) ? 0 : 1) : (model.activeApp == id ? 1 : 0))
    }

    /// 叠放层次：新卡在旧卡之上滑入放大，旧卡退后层变暗。
    private func cardZIndex(for id: Int) -> Double {
        if windowEnabled { return Double(winZ[id] ?? 0) }
        if id == cardTo { return 2 }
        if id == cardFrom { return 1 }
        return 0
    }

    // MARK: 窗口化（1.7.43）

    private func ensureWindow(_ id: Int) {
        let screen = UIScreen.main.bounds.size
        if winSize[id] == nil {
            winSize[id] = CGSize(width: max(screen.width - 56, 260),
                                 height: screen.height * 0.62)
        }
        if winOrigin[id] == nil {
            winOrigin[id] = CGPoint(x: 16 + CGFloat(id) * 14,
                                    y: 72 + CGFloat(id) * 22)
        }
        if winZ[id] == nil { winZTop += 1; winZ[id] = winZTop }
    }

    private func focusWindow(_ id: Int) {
        guard windowEnabled else { return }
        ensureWindow(id)
        if winZ[id] != winZTop { winZTop += 1; winZ[id] = winZTop }
        if model.activeApp != id { model.activate(id) }
    }

    private func closeWindow(_ id: Int) {
        // 关闭只藏窗口，模块常驻不拆、登录态保留，主页点卡片重开
        winClosed.insert(id)
        winMaximized.remove(id)
        if model.activeApp == id {
            let next = model.visited.filter { !winClosed.contains($0) }
                .max { (winZ[$0] ?? 0) < (winZ[$1] ?? 0) }
            if let next { model.activate(next) } else { model.goHome() }
        }
    }

    private func windowFace(for id: Int) -> WindowFaceModifier {
        let screen = UIScreen.main.bounds.size
        let app = apps.first { $0.id == id } ?? apps[0]
        let maximized = winMaximized.contains(id)
        let size = !windowEnabled || maximized
            ? screen : (winSize[id] ?? CGSize(width: screen.width - 56,
                                              height: screen.height * 0.62))
        let origin = !windowEnabled || maximized
            ? CGPoint.zero
            : (winOrigin[id] ?? CGPoint(x: 16 + CGFloat(id) * 14,
                                        y: 72 + CGFloat(id) * 22))
        return WindowFaceModifier(
            enabled: windowEnabled, title: app.title, icon: app.icon,
            color: app.color, focused: model.activeApp == id,
            maximized: maximized, origin: origin, size: size,
            onFocus: { focusWindow(id) },
            onClose: { closeWindow(id) },
            onMaximize: {
                focusWindow(id)
                if winMaximized.contains(id) { winMaximized.remove(id) }
                else { winMaximized.insert(id) }
            },
            onDrag: { translation, ended in
                guard windowEnabled, !winMaximized.contains(id) else { return }
                if winDragBase[id] == nil { winDragBase[id] = winOrigin[id] ?? origin }
                let base = winDragBase[id] ?? origin
                let w = (winSize[id] ?? size).width
                winOrigin[id] = CGPoint(
                    x: min(max(base.x + translation.width, -w + 90), screen.width - 90),
                    y: min(max(base.y + translation.height, 44), screen.height - 70))
                if ended { winDragBase[id] = nil }
            },
            onResize: { translation, ended in
                guard windowEnabled, !winMaximized.contains(id) else { return }
                if winResizeBase[id] == nil { winResizeBase[id] = winSize[id] ?? size }
                let base = winResizeBase[id] ?? size
                winSize[id] = CGSize(
                    width: min(max(base.width + translation.width, 240), screen.width),
                    height: min(max(base.height + translation.height, 320), screen.height - 60))
                if ended { winResizeBase[id] = nil }
            })
    }

    /// 右侧快捷按钮切换软件：iOS 多任务卡片转场——旧卡
    /// 缩小滑开、新卡从目标方向屏外滑入放大到全屏，
    /// 圆角随缩放收放，方向按目标在主页顺序中的位置，
    /// 弹簧约 0.55 秒。只动合成变换，模块常驻、登录态
    /// 不变；主页放大进入/右滑回主页/快捷条拖动防误触
    /// 均不走此动画、不受影响。转场中重复切换、左边缘
    /// 右滑、各层点按均屏蔽（isSwitching），结束复位。
    private func switchWithCards(to target: Int) {
        guard let current = model.activeApp, current != target,
              !model.isSwitching, !isOpening, model.dragOffset == 0 else { return }
        let order = orderedApps.map(\.id)
        let fromIndex = order.firstIndex(of: current) ?? current
        let toIndex = order.firstIndex(of: target) ?? target
        let firstVisit = !model.visited.contains(target)
        cardGeneration += 1
        let generation = cardGeneration
        model.dismissKeyboard()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // 1.7.40 分帧切换（点任一软件闪退回桌面修复）：旧版同一
        // 点击里同步挂载重模块（建 WKWebView/相机）+ 切 activeApp
        // 触发首次 load/相机 + 全屏预合成层 + 卡片动画，内存峰值
        // 叠在同一帧疑似被 jetsam 杀掉。现拆三步、步间等帧：
        // ① 只挂载目标模块（不激活、不 load、不启相机，目标层
        //    透明隐藏，当前软件照常显示），等帧让挂载帧提交；
        // ② 置卡片起始位并激活（tabChanged 后网页首次 load/
        //    相机才启动），再等两帧让起始帧与 load 启动错开；
        // ③ 才启动卡片弹簧动画。业务流程与动画参数不变。
        model.isSwitching = true
        model.mount(target)
        CardFrameWaiter.wait(frames: firstVisit ? 2 : 1) {
            guard cardGeneration == generation else { return }
            guard model.activeApp == current else {
                model.isSwitching = false
                return
            }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                if enteringScale != 1 { enteringScale = 1 }
                if enteringOffsetY != 0 { enteringOffsetY = 0 }
                if enteringOpacity != 1 { enteringOpacity = 1 }
                cardFrom = current
                cardTo = target
                cardDirection = toIndex > fromIndex ? 1 : -1
                cardPhase = 0
            }
            model.activate(target)
            CardFrameWaiter.wait(frames: 2) {
                guard cardGeneration == generation else { return }
                guard cardFrom != nil, model.activeApp == target else {
                    finishCardSwitch(generation: generation)
                    return
                }
                // 弹簧收尾像 iOS 多任务滑动：response 0.52、
                // damping 0.88 近乎无过冲（约 0.3%），phase
                // 轻微越界由修饰器钳制圆角、缩放位移
                // 线性外推不跳变；约 0.55 秒基本落定。
                // 复位挂动画完成回调 + 1.2 秒兜底计时器，
                // 复位幂等，先到者生效。
                withAnimation(.spring(response: 0.5, dampingFraction: 0.86),
                              completionCriteria: .logicallyComplete) {
                    cardPhase = 1
                } completion: {
                    finishCardSwitch(generation: generation)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    finishCardSwitch(generation: generation)
                }
            }
        }
    }

    /// 卡片转场复位（幂等）：动画完成回调与兜底计时器
    /// 谁先到谁复位，另一路因 cardFrom 已空直接返回，
    /// 不重复写状态、不重复失效重算。
    private func finishCardSwitch(generation: Int) {
        guard cardGeneration == generation, cardFrom != nil else { return }
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) {
            cardFrom = nil
            cardTo = nil
            cardPhase = 0
            model.isSwitching = false
        }
    }

    /// 打开软件效果：点主页卡片后软件界面由小变大展开——中心
    /// 放大（scale 0.70→1、不透明），弹簧约 0.65 秒平滑展开；
    /// 只做 scale 合成变换，不淡入（旧版 opacity 0→1 会让主页
    /// 卡片阴影透过软件层、边缘留阴影），不对网页层做 3D
    /// 变换，玻璃效果保留。右滑返回/快捷条切换不走此动画，
    /// 常驻与登录态不变。展开中重复点按忽略，防状态错乱；
    /// 结束无动画精确复位 scale=1，不留缩放残边。
    private func openWithZoom(_ app: HubApp) {
        guard !isOpening, windowEnabled || model.activeApp == nil else { return }
        if windowEnabled {
            // 窗口化打开：分帧挂载后激活置前（保留 1.7.40 防闪退），
            // 不走全屏上浮变换，窗口本身即小窗形态
            isOpening = true
            openingGeneration += 1
            let generation = openingGeneration
            let firstVisit = !model.visited.contains(app.id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            model.mount(app.id)
            winClosed.remove(app.id)
            ensureWindow(app.id)
            CardFrameWaiter.wait(frames: firstVisit ? 2 : 1) {
                guard openingGeneration == generation else { return }
                focusWindow(app.id)
                isOpening = false
            }
            return
        }
        isOpening = true
        openingGeneration += 1
        let generation = openingGeneration
        let firstVisit = !model.visited.contains(app.id)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // 1.7.40 分帧打开（点任一软件闪退回桌面修复）：旧版点击
        // 同一帧同步挂载重模块 + 切 activeApp 触发首次 load/相机
        // + 全屏预合成层放大，内存峰值叠加疑似 jetsam。现拆三步：
        // ① 只挂载（不激活、不 load、不启相机，主页照常显示、
        //    点按已屏蔽），等帧让挂载帧提交；
        // ② 置缩小起始位并激活（网页首次 load/相机此时才启动），
        //    再等两帧让起始帧与 load 启动错开；
        // ③ 才启动由小变大弹簧。动画参数与业务流程不变。
        model.mount(app.id)
        CardFrameWaiter.wait(frames: firstVisit ? 2 : 1) {
            guard openingGeneration == generation else { return }
            guard model.activeApp == nil else {
                finishOpening(generation: generation)
                return
            }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                enteringScale = 0.88
                enteringOffsetY = 14
                enteringOpacity = 0.6
            }
            model.activate(app.id)
            CardFrameWaiter.wait(frames: 2) {
                guard openingGeneration == generation else { return }
                guard model.activeApp == app.id else {
                    // 等待期间已右滑回主页：复位，不把动画补到主页上
                    finishOpening(generation: generation)
                    return
                }
                // 复位挂动画完成回调 + 1.2 秒兜底计时器防
                // isOpening 卡死、快捷条不回来；复位幂等。
                withAnimation(.spring(response: 0.5, dampingFraction: 0.86),
                              completionCriteria: .logicallyComplete) {
                    enteringScale = 1
                    enteringOffsetY = 0
                    enteringOpacity = 1
                } completion: {
                    finishOpening(generation: generation)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    finishOpening(generation: generation)
                }
            }
        }
    }

    /// 打开放大复位（幂等）：完成回调与兜底计时器先到者生效。
    private func finishOpening(generation: Int) {
        guard openingGeneration == generation, isOpening else { return }
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) {
            enteringScale = 1
            enteringOffsetY = 0
            enteringOpacity = 1
            isOpening = false
        }
    }

    /// 左侧多任务缩略图栏（1.7.47，只左边、无底部 Dock）：
    /// 主页 + 四模块竖排缩略图，点切换；当前模块高亮描边。
    private var multitaskRail: some View {
        VStack(spacing: 10) {
            railThumb(title: "主页", icon: "house.fill", color: .gray,
                      selected: model.activeApp == nil) {
                model.railShown = false
                if model.activeApp != nil { model.goHome() }
            }
            ForEach(orderedApps) { app in
                railThumb(title: app.title, icon: app.icon, color: app.color,
                          selected: model.activeApp == app.id) {
                    // 点软件：栏收起、恢复正常大小全屏，再切换
                    model.railShown = false
                    if model.activeApp == nil { openWithZoom(app) }
                    else if model.activeApp != app.id { switchWithCards(to: app.id) }
                }
            }
            Spacer()
        }
        .padding(.top, 54)
        .padding(.horizontal, 6)
        .frame(width: 60)
        .frame(maxHeight: .infinity)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func railThumb(title: String, icon: String, color: Color,
                           selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(color.gradient, in: RoundedRectangle(cornerRadius: 12))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(width: 52, height: 72)
            .background(Color.white.opacity(selected ? 0.22 : 0.08),
                        in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14)
                .stroke(selected ? Color.blue : Color.clear, lineWidth: 2.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var orderedApps: [HubApp] {
        let ids = homeOrder.split(separator: ",").compactMap { Int($0) }
        let valid = ids.filter { id in apps.contains { $0.id == id } }
        let missing = apps.map(\.id).filter { !valid.contains($0) }
        return (valid + missing).compactMap { id in apps.first { $0.id == id } }
    }

    /// 上移/下移排序：解锁状态下卡片右侧显示按钮，点按交换相邻位置，
    /// 顺序实时写入 AppStorage 记住；不靠长按拖拽手势（真机拖动无效）。
    private func move(_ app: HubApp, by delta: Int) {
        guard !homeLocked else { return }
        var ids = orderedApps.map(\.id)
        guard let from = ids.firstIndex(of: app.id) else { return }
        let to = from + delta
        guard ids.indices.contains(to) else { return }
        ids.swapAt(from, to)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeInOut(duration: 0.2)) {
            homeOrder = ids.map(String.init).joined(separator: ",")
        }
    }


    /// 启动画面选1蓝紫渐变：渐变底 + 图标 + 仓储工作台 + 荣威·名爵·尚界
    private var splashView: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.15, green: 0.35, blue: 0.95),
                                    Color(red: 0.55, green: 0.25, blue: 0.9)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: 18) {
                LazyVGrid(columns: [GridItem(.fixed(44)), GridItem(.fixed(44))], spacing: 12) {
                    ForEach(["building.2.fill", "barcode.viewfinder", "tablecells.fill", "truck.box.fill"], id: \.self) { icon in
                        Image(systemName: icon)
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                Text("仓储工作台")
                    .font(.system(size: 34, weight: .bold))
                    .foregroundStyle(.white)
                Text("荣威 · 名爵 · 尚界")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private var homeView: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 72)
            VStack(spacing: 6) {
                Text("仓储工作台")
                    .font(.system(size: 30, weight: .bold))
                Text("选择要进入的软件")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 32)

            HStack {
                Button {
                    showingHomeSettings = true
                } label: {
                    Label("设置", systemImage: "gearshape.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.75), in: Capsule())
                        .overlay(Capsule().stroke(
                            LinearGradient(colors: [.white.opacity(0.9), .white.opacity(0.25)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 1))
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            VStack(spacing: 16) {
                ForEach(Array(orderedApps.enumerated()), id: \.element.id) { index, app in
                    HStack(spacing: 16) {
                        Button { openWithZoom(app) } label: {
                        HStack(spacing: 16) {
                        Image(systemName: app.icon)
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 54, height: 54)
                            .background(app.color.gradient, in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16).stroke(
                                LinearGradient(colors: [.white.opacity(0.85), .white.opacity(0.15)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                lineWidth: 1))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.title)
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.primary)
                            Text(app.subtitle)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        }
                        .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if homeLocked {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        } else {
                            VStack(spacing: 6) {
                                Button { move(app, by: -1) } label: {
                                    Image(systemName: "chevron.up")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundStyle(index == 0 ? Color.secondary.opacity(0.3) : Color.blue)
                                        .frame(width: 44, height: 30)
                                        .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                                .disabled(index == 0)
                                Button { move(app, by: 1) } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundStyle(index == orderedApps.count - 1 ? Color.secondary.opacity(0.3) : Color.blue)
                                        .frame(width: 44, height: 30)
                                        .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                                }
                                .buttonStyle(.plain)
                                .disabled(index == orderedApps.count - 1)
                            }
                        }
                    }
                    .padding(16)
                    // 静态玻璃：半透明白+渐变高光代替实时毛玻璃模糊，
                    // 动画每帧不再重算 backdrop blur
                    .background(
                        LinearGradient(colors: [.white.opacity(0.82), .white.opacity(0.55)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).stroke(
                        LinearGradient(colors: [.white.opacity(0.95), app.color.opacity(0.35), .white.opacity(0.25)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 1.2))
                    .shadow(color: app.color.opacity(0.12), radius: 6, x: 0, y: 3)
                    // 预合成整卡为一层（静态玻璃渐变+高光边框保留），
                    // 打开动画只变换软件层，卡片本身不做变换
                    .compositingGroup()
                    .drawingGroup(opaque: false)
                }
            }
            .padding(.horizontal, 20)

            Spacer()

            // 主页底部显示软件版本号，自动读取不写死
            Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.bottom, 28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            ZStack {
                LinearGradient(colors: [Color(red: 0.92, green: 0.96, blue: 1.0),
                                        Color(red: 0.96, green: 0.94, blue: 1.0),
                                        Color.white],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                // 光晕用静态径向渐变代替大半径 blur，零实时模糊
                Circle().fill(RadialGradient(colors: [Color.teal.opacity(0.20), .clear],
                                             center: .center, startRadius: 0, endRadius: 190))
                    .frame(width: 380, height: 380).offset(x: -130, y: -260)
                Circle().fill(RadialGradient(colors: [Color.indigo.opacity(0.18), .clear],
                                             center: .center, startRadius: 0, endRadius: 210))
                    .frame(width: 420, height: 420).offset(x: 150, y: 240)
            }
        )
        .preferredColorScheme(.light)
        .sheet(isPresented: $showingHomeSettings) {
            homeSettingsSheet
        }
    }

    private var homeSettingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("主页排序锁定", isOn: $homeLocked)
                } footer: {
                    Text("锁定后主页卡片隐藏上移/下移排序按钮防误触；关掉锁定可调整四个软件顺序。")
                }
                Section {
                    Toggle("窗口化模式", isOn: $windowEnabled)
                } footer: {
                    Text("默认关闭。打开后四个软件变小窗口：拖标题栏移动、右下角缩放、点窗口置前、标题栏关闭/最大化回全屏；关掉恢复原全屏。")
                }
                Section {
                    Toggle("多任务形态", isOn: $multitaskEnabled)
                } footer: {
                    Text("默认关闭。打开后在软件里往右滑显示左边缩略图栏、主窗口缩小圆角，点软件切换并恢复全屏正常大小（无底部 Dock，不常驻占宽）；关掉恢复原样。与窗口化模式互斥。")
                }
                Section {
                    Toggle("上汽检测提示", isOn: $vwmsDiagEnabled)
                    Toggle("鸿讯检测提示", isOn: $hongxunDiagEnabled)
                } footer: {
                    Text("默认关闭。打开后对应软件底部显示检测小条（点框判定/扫码请求），排查问题时用；两个开关独立保存。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingHomeSettings = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// 右侧隐藏切换条（独立视图，拖动只重绘自己，不卡网页层）
struct SideSwitcherView: View {
    let active: Int
    let apps: [HubApp]
    let model: HubModel
    /// 切换软件走根视图多任务卡片转场，不再直接 model.open 瞬切
    let onSwitch: (Int) -> Void
    @State private var switcherExpanded = false
    @State private var switcherWork: DispatchWorkItem?
    /// 已提交位置（持久化）：只在松手时写一次，拖动中绝不写
    /// （旧版 onChanged 每帧写多个 @State，整面板含毛玻璃每帧重建）。
    @AppStorage("workhub.switcher.y") private var switcherY: Double = 0
    /// 临时拖动量：@GestureState 只驱动 offset transform，松手自动归零；
    /// offset = 已提交位置 + 临时量（成熟方案的 committed + gesture）。
    @GestureState private var switcherDragY: Double = 0
    /// 本次拖动是否已做过一次性处理（取消收起定时器）：只在起拖时
    /// 写一次，避免每帧写 @State 触发整层重绘。
    @State private var switcherDragStarted = false
    /// 拖动防误触锁存：拖动达到 8pt 即置位，拦截松手时随即到达的
    /// Button 点击（展开/扫码/切换软件）；松手后 0.3 秒自动解除，
    /// 正常轻点（位移不足 8pt）不置位、照常启动。
    @State private var suppressTapAfterDrag = false
    /// 锁存清除代次：新拖动开始后旧的延迟清除作废，不误清新锁存。
    @State private var suppressClearGeneration = 0

    /// 面板估算高度：每项图标 46 + 标签约 14 + 间距，上下内边距 14。
    /// 上汽/鸿讯多一个扫码项。钳制拖动范围时按它算，保证面板不拖出屏外。
    private var panelHeight: Double {
        let itemCount = Double(apps.filter { $0.id != active }.count
                               + ((active == 0 || active == 3) ? 1 : 0))
        return itemCount * 64 + max(itemCount - 1, 0) * 14 + 28
    }

    /// 按屏高钳制纵向偏移：面板居中为 0，上下最多到面板边缘贴近屏幕边缘
    /// （留 12pt 边距）。旧版写死 ±320，小屏会拖出屏外、大屏又拖不到位。
    private func clampedY(_ y: Double, screenHeight: Double) -> Double {
        let limit = max(screenHeight / 2 - panelHeight / 2 - 12, 0)
        return min(max(y, -limit), limit)
    }

    /// 拖动中的橡皮筋阻尼：界内 1:1 跟手，越界后只跟随超出量的
    /// 约 1/3（上限再多 56pt），不再像旧版硬 clamp 到界突然粘住、
    /// 手指继续动面板纹丝不动；松手弹簧吸附回合法范围。
    private func rubberBandedY(_ y: Double, screenHeight: Double) -> Double {
        let limit = max(screenHeight / 2 - panelHeight / 2 - 12, 0)
        let magnitude = abs(y)
        guard magnitude > limit else { return y }
        let excess = magnitude - limit
        let damped = limit + min(excess * 0.32, 56)
        return y < 0 ? -damped : damped
    }

    /// 排 3 秒无操作自动收起（展开、拖动结束都重新排，拖动中取消）
    private func scheduleSwitcherCollapse() {
        switcherWork?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeIn(duration: 0.22)) { switcherExpanded = false }
        }
        switcherWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// 本次点击是否来自拖动松手：是则吞掉并解除锁存（锁存至多吞一次
    /// 点击，手势被系统取消时也不会把后续正常轻点永久堵死）。
    private func tapWasDrag() -> Bool {
        guard suppressTapAfterDrag else { return false }
        suppressTapAfterDrag = false
        return true
    }

    /// 快捷条上下拖动（把手与展开面板共用）：与 Button 同时识别，
    /// 面板跟手移动使手指始终落在按钮内，单靠 Button 自身不会因
    /// 拖动取消，松手仍会触发启动/展开——故拖动达到 8pt 锁存
    /// suppressTapAfterDrag，由各按钮动作先行拦截；位移不足 8pt
    /// 的正常轻点不进此手势（minimumDistance 8），照常启动。
    private func switcherDragGesture(screenHeight: Double,
                                     rescheduleCollapse: Bool) -> some Gesture {
        // minimumDistance 小阈值 2：旧版 8 使手势识别瞬间 translation
        // 已约 8pt、面板起拖先跳一截；2pt 起拖近乎无跳变，轻点仍由
        // Button 同时识别，拖过 8pt 才锁存取消点击防误触。
        // coordinateSpace .global：旧版默认 .local，面板被 offset 移动
        // 后本地坐标原点跟着动，translation 反馈抖动、跟手发涩。
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .updating($switcherDragY) { value, state, transaction in
                // 拖动中无动画 1:1 跟随，不让隐式动画拖出残影/滞后
                transaction.animation = nil
                state = value.translation.height
            }
            .onChanged { value in
                // 一次性处理只在起拖时做：旧版每帧写 @State + 取消
                // 定时器，整面板（含毛玻璃）每帧重建是卡顿主因之一。
                if !switcherDragStarted {
                    switcherDragStarted = true
                    switcherWork?.cancel()
                }
                if !suppressTapAfterDrag,
                   hypot(value.translation.width, value.translation.height) >= 8 {
                    suppressTapAfterDrag = true
                    suppressClearGeneration += 1
                }
            }
            .onEnded { value in
                switcherDragStarted = false
                let dragged = hypot(value.translation.width,
                                    value.translation.height) >= 8
                if dragged {
                    // 松手带速度惯性滑行后吸附：以 predictedEndTranslation
                    // （含松手速度）为落点、clamp 到合法范围，可打断
                    // spring 平滑收尾；@GestureState 同事务归零，offset
                    // 从当前跟手位置连续动画到落点，不跳变。位置只在
                    // 此处写一次 @AppStorage 持久化。
                    let target = clampedY(
                        switcherY + value.predictedEndTranslation.height,
                        screenHeight: screenHeight)
                    withAnimation(.interactiveSpring(response: 0.38,
                                                     dampingFraction: 0.86)) {
                        switcherY = target
                    }
                }
                // 位移不足 8pt 视为轻点：不改位置，临时量归零无跳变，
                // Button 点击照常展开/启动。
                // 展开面板拖完重新排 3 秒收起，不被旧定时器立刻收掉；
                // 把手拖动不展开、不排收起。
                if rescheduleCollapse { scheduleSwitcherCollapse() }
                // 松手后短暂保留锁存，拦截随即到达的 Button 点击
                // （与 onEnded 先后不定）；之后自动解除。
                let generation = suppressClearGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    if suppressClearGeneration == generation {
                        suppressTapAfterDrag = false
                    }
                }
            }
    }

    /// 右侧隐藏切换条：收起时只露小把手，点开显示扫码（上汽/鸿讯）+ 另外
    /// 三个软件图标，3 秒无操作自动收起，点图标直接切换（常驻不刷新）。
    /// 把手与面板共用同一纵向偏移，展开/收起不跳位；拖动时禁用动画 +
    /// compositingGroup 整层合成，避免拖动残影。
    var body: some View {
        GeometryReader { geo in
            // offset = 已提交位置 + 临时拖动量，越界橡皮筋阻尼；
            // 拖动中只有这一 transform 变化，玻璃层 compositingGroup
            // 预合成后整体位移，不逐帧重算模糊/重建内容。
            let liveY = rubberBandedY(switcherY + switcherDragY,
                                      screenHeight: geo.size.height)
            HStack {
                Spacer()
                if switcherExpanded {
                    VStack(spacing: 14) {
                        if active == 0 || active == 3 {
                            Button {
                                // 拖动松手不启动扫码
                                guard !tapWasDrag() else { return }
                                switcherExpanded = false
                                switcherWork?.cancel()
                                NotificationCenter.default.post(
                                    name: Notification.Name("WorkHub.requestScan"),
                                    object: nil, userInfo: ["index": active])
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "barcode.viewfinder")
                                        .font(.system(size: 22, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 46, height: 46)
                                        .background(Color.blue.gradient, in: RoundedRectangle(cornerRadius: 13))
                                    Text("扫码")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(apps.filter { $0.id != active }) { app in
                            Button {
                                // 拖动松手不切换软件
                                guard !tapWasDrag() else { return }
                                switcherExpanded = false
                                switcherWork?.cancel()
                                onSwitch(app.id)
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: app.icon)
                                        .font(.system(size: 22, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 46, height: 46)
                                        .background(app.color.gradient, in: RoundedRectangle(cornerRadius: 13))
                                    Text(app.title)
                                        .font(.system(size: 10, weight: .medium))
                                        .lineLimit(1)
                                        .fixedSize()
                                        .foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 14)
                    .frame(width: 76)
                    .background(.ultraThinMaterial,
                                in: UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 22))
                    .background(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.12)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 22))
                    .overlay(UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 22).stroke(
                        LinearGradient(colors: [.white.opacity(0.9), .white.opacity(0.2)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 1))
                    // 整层合成再位移防拖动残影；不用 drawingGroup
                    // （默认不透明栅格化会把圆角外填成黑底）
                    .compositingGroup()
                    .simultaneousGesture(
                        switcherDragGesture(screenHeight: geo.size.height,
                                            rescheduleCollapse: true)
                    )
                    .offset(y: liveY)
                    // 拖动无动画由手势 updating 的 transaction 保证；
                    // 松手 spring 只动画已提交位置，可打断。
                    // 只从右侧滑入，不叠 opacity（半透明过渡是残影来源之一）
                    .transition(.identity)
                } else {
                    Button {
                        // 拖动把手松手不展开，正常轻点才展开
                        guard !tapWasDrag() else { return }
                        withAnimation(.easeOut(duration: 0.22)) { switcherExpanded = true }
                        scheduleSwitcherCollapse()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(Color.blue)
                            .frame(width: 18, height: 64)
                            .background(.ultraThinMaterial,
                                        in: UnevenRoundedRectangle(topLeadingRadius: 9, bottomLeadingRadius: 9))
                            .background(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.12)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                                        in: UnevenRoundedRectangle(topLeadingRadius: 9, bottomLeadingRadius: 9))
                            .overlay(UnevenRoundedRectangle(topLeadingRadius: 9, bottomLeadingRadius: 9).stroke(
                                Color.white.opacity(0.8), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    // 把手也可上下拖动改位置（与展开面板同一偏移、同一
                    // 防误触锁存）；此前把手无拖动手势，拖它只会误展开
                    .simultaneousGesture(
                        switcherDragGesture(screenHeight: geo.size.height,
                                            rescheduleCollapse: false)
                    )
                    // 把手跟随面板偏移：拖到哪收起把手就在哪，展开不跳位
                    .compositingGroup()
                    .offset(y: liveY)
                    .transition(.identity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .trailing)
        }
        .onDisappear {
            switcherWork?.cancel()
            switcherWork = nil
            switcherExpanded = false
            switcherDragStarted = false
            suppressTapAfterDrag = false
        }
    }
}

/// 多任务卡片一张（Animatable 修饰器）：phase 0→1 由
/// SwiftUI 逐帧插值，每帧现算缩放/位移/圆角。
/// 旧卡：缩放 1→0.84、向反方向滑开 0.58 屏宽退后层；
/// 新卡：缩放 0.88→1、从目标方向 0.96 屏宽外（起始完全
/// 在屏外不露边）滑入到 0、贴合全屏。中途两卡叠放（新卡
/// 在上），就是 iOS 多任务卡片滑动的样子；direction=+1
/// （目标在主页顺序靠后）新卡从右侧来。圆角随缩放收放：
/// 320×(1-缩放) 钳 0~44，卡片态约 38~44pt、贴合全屏时
/// 0，起止帧与全屏严丝合缝不跳。无变暗遮罩、无描边、
/// 无阴影、无深色衬底，卡片外白底，不留黑边/阴影残留。
/// 性能（1.7.40 闪退修复）：旧版每层常驻 compositingGroup
/// 全屏预合成 + clipShape 全屏蒙版，四个常驻模块各一份全屏
/// backing，打开放大/卡片转场时再整体变换，内存峰值疑似
/// jetsam 杀回桌面。现去掉 compositingGroup 与 clipShape：
/// 转场只动 scale/offset 合成变换（WKWebView/相机预览本就
/// 是独立图层，变换由合成器完成、不逐帧重绘网页），圆角
/// 改 layer 级 cornerRadius 且只在转场层半径 >0、闲置层
/// 半径 0 不裁剪不建蒙版。修饰器链结构常驻不变（不因
/// 转场增删修饰器而重建 WKWebView/丢登录态）。弹簧 phase
/// 轻微越界时缩放/位移线性外推、圆角钳制，不跳变。
private struct CardFaceModifier: ViewModifier, Animatable {
    enum Role { case idle, from, to }

    var role: Role
    var direction: CGFloat
    var phase: CGFloat
    var idleOpacity: Double

    var animatableData: CGFloat {
        get { phase }
        set { phase = newValue }
    }

    func body(content: Content) -> some View {
        var scale: CGFloat = 1
        var offsetY: CGFloat = 0
        var opacity = idleOpacity
        switch role {
        case .idle:
            break
        case .from:
            // 旧卡：缩小 + 上移 + 淡出，退到后层
            scale = 1 - 0.06 * phase
            offsetY = -8 * phase
            opacity = 1 - 0.4 * Double(phase)
        case .to:
            // 新卡上浮：scale 0.88→1、下移 14pt→0、透明度 0.6→1
            scale = 0.88 + 0.12 * phase
            offsetY = 14 * (1 - phase)
            opacity = 0.6 + 0.4 * Double(phase)
        }
        // 圆角量化到整数 pt：半径每帧微变会让图层反复
        // 重算裁剪，量化后只在整数变化时更新，视觉无差。
        // 闲置层 scale=1 半径恒 0：cornerRadius(0) 不裁剪、
        // 不建全屏蒙版；只有转场层半径 >0 才裁圆角。
        let radius = min(max(320 * (1 - scale), 0), 44).rounded()
        return content
            .background(Color.white)
            .cornerRadius(radius)
            .scaleEffect(scale, anchor: .center)
            .opacity(opacity)
            .offset(y: offsetY)
    }
}

/// 窗口化外壳（1.7.43）：结构常驻不变（开/关窗口模式不重建
/// 模块、不丢登录态），只改 frame/position/clip 与标题栏显隐。
/// 全屏时 frame=整屏、标题栏透明不拦截，与原全屏一致；窗口时
/// 圆角 16 + 细边框 + 小阴影，标题栏拖动、右下角缩放、点按置前。
/// 无 compositingGroup/模糊滤镜，保留 1.7.40 防闪退。
private struct WindowFaceModifier: ViewModifier {
    var enabled: Bool
    var title: String
    var icon: String
    var color: Color
    var focused: Bool
    var maximized: Bool
    var origin: CGPoint
    var size: CGSize
    var onFocus: () -> Void
    var onClose: () -> Void
    var onMaximize: () -> Void
    var onDrag: (CGSize, Bool) -> Void
    var onResize: (CGSize, Bool) -> Void

    func body(content: Content) -> some View {
        content
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .top) { titleBar }
            .overlay(alignment: .bottomTrailing) { resizeHandle }
            .clipShape(RoundedRectangle(cornerRadius: enabled && !maximized ? 16 : 0))
            .overlay(
                RoundedRectangle(cornerRadius: enabled && !maximized ? 16 : 0)
                    .stroke(Color.black.opacity(enabled ? 0.18 : 0), lineWidth: 1))
            .shadow(color: Color.black.opacity(enabled && !maximized ? 0.22 : 0),
                    radius: enabled ? 12 : 0, x: 0, y: 4)
            .position(x: origin.x + size.width / 2,
                      y: origin.y + size.height / 2)
            .simultaneousGesture(TapGesture().onEnded { onFocus() })
    }

    private var titleBar: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
            Text(title)
                .font(.system(size: 15, weight: .semibold))
            Spacer()
            Button { onMaximize() } label: {
                Image(systemName: maximized
                      ? "arrow.down.right.and.arrow.up.left"
                      : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { onClose() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .foregroundStyle(.white)
        .padding(.leading, 12)
        .frame(height: 38)
        .background(color.opacity(focused ? 0.96 : 0.72))
        .opacity(enabled ? 1 : 0)
        .allowsHitTesting(enabled)
        .gesture(DragGesture(minimumDistance: 2)
            .onChanged { onDrag($0.translation, false) }
            .onEnded { onDrag($0.translation, true) })
    }

    private var resizeHandle: some View {
        Image(systemName: "arrow.down.right")
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(color.opacity(0.85), in: Circle())
            .padding(6)
            .opacity(enabled && !maximized ? 1 : 0)
            .allowsHitTesting(enabled && !maximized)
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { onResize($0.translation, false) }
                .onEnded { onResize($0.translation, true) })
    }
}

/// 等 N 个显示帧再回调（CADisplayLink 一次性）：多任务卡片转场
/// 启动前让起始帧/新模块首帧先提交栅格，避免首帧掉帧。
/// 回调在主线程；等待期间状态由 generation 守卫作废。
final class CardFrameWaiter: NSObject {
    private var link: CADisplayLink?
    private var remaining: Int
    private let completion: () -> Void
    private static var active: [CardFrameWaiter] = []

    private init(frames: Int, completion: @escaping () -> Void) {
        remaining = max(frames, 1)
        self.completion = completion
    }

    static func wait(frames: Int, completion: @escaping () -> Void) {
        let waiter = CardFrameWaiter(frames: frames, completion: completion)
        active.append(waiter)
        let link = CADisplayLink(target: waiter, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        waiter.link = link
    }

    @objc private func tick() {
        remaining -= 1
        guard remaining <= 0 else { return }
        link?.invalidate()
        link = nil
        Self.active.removeAll { $0 === self }
        completion()
    }
}

/// 左边缘右滑手势处理：跟手右移露出主页，松手按距离/速度完成或回弹，
/// 像系统返回手势。与其它手势同时识别，网页滚动/扫码手势不会把它吞掉。
final class EdgePanTarget: NSObject, UIGestureRecognizerDelegate {
    weak var model: HubModel?

    @objc func handle(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let model, model.activeApp != nil, !model.isSwitching, !model.windowMode else { return }
        if model.multitaskMode {
            // 多任务形态：右滑唤出左边缩略图栏 + 主窗口缩小圆角，
            // 不回主页；滑不够收起回弹。点模块后栏收起恢复全屏。
            let dx = pan.translation(in: pan.view).x
            switch pan.state {
            case .began:
                model.dismissKeyboard()
            case .changed:
                if dx > 36, !model.railShown {
                    withAnimation(.spring(response: 0.38, dampingFraction: 0.86)) {
                        model.railShown = true
                    }
                }
            case .ended:
                if dx <= 60, pan.velocity(in: pan.view).x <= 500 {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                        model.railShown = false
                    }
                } else {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            case .cancelled, .failed:
                break
            default:
                break
            }
            return
        }
        let width = pan.view?.bounds.width ?? 390
        let dx = pan.translation(in: pan.view).x
        switch pan.state {
        case .began:
            // 编辑中右滑：先收键盘，跟手过渡时主页不被键盘顶走
            model.dismissKeyboard()
            let offset = min(max(dx, 0), width)
            if model.dragOffset != offset { model.dragOffset = offset }
        case .changed:
            // 同值不重复写 @Published，避免手势回调重复失效重算
            let offset = min(max(dx, 0), width)
            if model.dragOffset != offset { model.dragOffset = offset }
        case .ended:
            // 滑过 1/3 屏或快速甩动：滑出完成回主页；否则回弹
            if dx > width * 0.33 || (dx > 60 && pan.velocity(in: pan.view).x > 500) {
                // 右滑成功回主页：轻提示音 + 震动；滑不够回弹不响
                AudioServicesPlaySystemSound(1105)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                withAnimation(.easeOut(duration: 0.22)) {
                    model.dragOffset = width
                }
                let generation = model.navGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.23) { [weak model] in
                    guard let model, model.navGeneration == generation else { return }
                    model.goHome()
                }
            } else {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    model.dragOffset = 0
                }
            }
        case .cancelled, .failed:
            withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                model.dragOffset = 0
            }
        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        model?.activeApp != nil && model?.isSwitching == false && model?.windowMode == false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}

