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
    /// 右侧快捷条切换折叠翻页进行中：期间隐藏快捷条、屏蔽左边缘
    /// 右滑与各软件层点按，动画结束复位，防中途手势叠加错位。
    @Published var isSwitching = false
    /// 状态栏/Home 指示条安全区（扫码页 ignoresSafeArea 会让容器
    /// 安全区失效，故从窗口读取真实值）。
    @Published var topInset: CGFloat = 54
    @Published var bottomInset: CGFloat = 34

    /// 窗口级左边缘右滑手势目标，模型持有防释放。
    let edgePanTarget = EdgePanTarget()

    /// 导航代次：延迟执行的回主页只认发起时的代次，
    /// 期间重新进入软件则作废，避免刚进软件又被踢回主页/状态错乱。
    private(set) var navGeneration = 0

    func open(_ id: Int) {
        navGeneration += 1
        visited.insert(id)
        dragOffset = 0
        activeApp = id
    }

    /// 收起键盘：编辑状态（预调表单元格/仓储输入框/扫码设置）下
    /// 第一响应者在将被隐藏的软件层里，不主动收键盘的话返回主页后
    /// 键盘还占着下半屏、主页布局被顶走，表现为白界面。
    func dismissKeyboard() {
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
        // 疑似留下白底合成层残留盖住主页）。
        dragOffset = 0
        activeApp = nil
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
    /// 打开软件展开动画进行中：期间主页保持露出作淡入背景、快捷条
    /// 暂不出现、重复点按忽略；动画结束复位。
    @State private var isOpening = false
    /// 软件层由小变大展开只用 scale/opacity 合成变换（中心放大+
    /// 淡入），不对含 WKWebView 的整层做 rotation3D/翻转（每帧
    /// 重合成网页层是卡顿主因）；玻璃效果卡片/快捷条不变。
    @State private var enteringScale: CGFloat = 1
    @State private var enteringOpacity: Double = 1
    /// 右侧快捷条切换 Foldy 折叠分屏（仿 insanearts/foldy 的
    /// 折叠展开感，纯 SwiftUI 实现、不引入第三方依赖）：旧软件
    /// 绕一侧竖直铰链 rotation3D（Y 轴+透视）折叠翻走，新软件
    /// 从另一侧铰链折叠状态展开翻正，两屏像折叠屏两半同时
    /// 开合；折叠面带渐变变暗/白色毛玻璃感与铰链阴影，角度
    /// 上限 70° 不翻到背面、不镜像。foldFrom/foldTo 为两屏 id，
    /// foldDirection +1 = 目标顺序在后（旧屏铰链在左、向左
    /// 翻走，新屏铰链在右、从右侧展开），-1 反之；foldPhase
    /// 0→1 只驱动角度/位移/缩放/遮罩透明度等合成变换
    /// （transform-only，不带亮度/饱和度滤镜），约 0.52 秒。模块只
    /// 做变换不重建，常驻与登录态不变。
    @State private var foldFrom: Int? = nil
    @State private var foldTo: Int? = nil
    @State private var foldDirection: CGFloat = 1
    @State private var foldPhase: CGFloat = 0
    @State private var foldGeneration = 0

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
                // 软件全屏盖住时主页不参与合成；右滑露出、打开展开
                // 动画淡入期间恢复作背景
                .opacity(model.activeApp == nil || model.dragOffset > 0 || isOpening ? 1 : 0)
                .allowsHitTesting(model.activeApp == nil)
                .accessibilityHidden(model.activeApp != nil)

            // 折叠翻页期间的深色衬底：两屏折起露出的缝隙是暗色
            // 纵深而不是白底，衬出折叠屏开合的立体感
            if model.isSwitching {
                LinearGradient(colors: [Color(red: 0.10, green: 0.11, blue: 0.16),
                                        Color(red: 0.16, green: 0.17, blue: 0.24)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            ZStack {
                if model.visited.contains(0) {
                    VWMSContentView()
                        .padding(.top, contentTop)
                        .padding(.bottom, model.bottomInset)
                        .overlay { foldShade(for: 0) }
                        // 预合成：整层先合成一张再做折叠变换，
                        // 动画只动变换矩阵，网页层不逐帧重绘
                        .compositingGroup()
                        .scaleEffect(x: foldScaleX(for: 0),
                                     y: foldScaleY(for: 0),
                                     anchor: foldAnchor(for: 0))
                        .rotation3DEffect(.degrees(foldAngle(for: 0)),
                                          axis: (x: 0, y: 1, z: 0),
                                          anchor: foldAnchor(for: 0),
                                          perspective: 0.38)
                        .opacity(foldOpacity(for: 0))
                        .offset(x: foldOffset(for: 0))
                        .zIndex(foldZIndex(for: 0))
                        .allowsHitTesting(model.activeApp == 0 && !model.isSwitching)
                        .accessibilityHidden(model.activeApp != 0)
                }
                if model.visited.contains(1) {
                    ScannerRootView(topInset: model.topInset)
                        .overlay { foldShade(for: 1) }
                        // 预合成：整层先合成一张再做折叠变换，
                        // 动画只动变换矩阵，网页层不逐帧重绘
                        .compositingGroup()
                        .scaleEffect(x: foldScaleX(for: 1),
                                     y: foldScaleY(for: 1),
                                     anchor: foldAnchor(for: 1))
                        .rotation3DEffect(.degrees(foldAngle(for: 1)),
                                          axis: (x: 0, y: 1, z: 0),
                                          anchor: foldAnchor(for: 1),
                                          perspective: 0.38)
                        .opacity(foldOpacity(for: 1))
                        .offset(x: foldOffset(for: 1))
                        .zIndex(foldZIndex(for: 1))
                        .allowsHitTesting(model.activeApp == 1 && !model.isSwitching)
                        .accessibilityHidden(model.activeApp != 1)
                }
                if model.visited.contains(2) {
                    YuDiaoBiaoContentView()
                        .padding(.top, contentTop)
                        .padding(.bottom, model.bottomInset)
                        .overlay { foldShade(for: 2) }
                        // 预合成：整层先合成一张再做折叠变换，
                        // 动画只动变换矩阵，网页层不逐帧重绘
                        .compositingGroup()
                        .scaleEffect(x: foldScaleX(for: 2),
                                     y: foldScaleY(for: 2),
                                     anchor: foldAnchor(for: 2))
                        .rotation3DEffect(.degrees(foldAngle(for: 2)),
                                          axis: (x: 0, y: 1, z: 0),
                                          anchor: foldAnchor(for: 2),
                                          perspective: 0.38)
                        .opacity(foldOpacity(for: 2))
                        .offset(x: foldOffset(for: 2))
                        .zIndex(foldZIndex(for: 2))
                        .allowsHitTesting(model.activeApp == 2 && !model.isSwitching)
                        .accessibilityHidden(model.activeApp != 2)
                }
                if model.visited.contains(3) {
                    HongXunContentView()
                        .padding(.top, max(model.topInset - 12, 44))
                        .padding(.bottom, model.bottomInset)
                        .overlay { foldShade(for: 3) }
                        // 预合成：整层先合成一张再做折叠变换，
                        // 动画只动变换矩阵，网页层不逐帧重绘
                        .compositingGroup()
                        .scaleEffect(x: foldScaleX(for: 3),
                                     y: foldScaleY(for: 3),
                                     anchor: foldAnchor(for: 3))
                        .rotation3DEffect(.degrees(foldAngle(for: 3)),
                                          axis: (x: 0, y: 1, z: 0),
                                          anchor: foldAnchor(for: 3),
                                          perspective: 0.38)
                        .opacity(foldOpacity(for: 3))
                        .offset(x: foldOffset(for: 3))
                        .zIndex(foldZIndex(for: 3))
                        .allowsHitTesting(model.activeApp == 3 && !model.isSwitching)
                        .accessibilityHidden(model.activeApp != 3)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 主页状态下软件层整层移出屏幕（保留各模块 @StateObject
            // 与 WebView 登录态，只是不在屏内、不拦截），杜绝白底
            // 合成层残留盖住主页。进入软件/右滑时按 dragOffset 定位。
            .scaleEffect(enteringScale, anchor: .center)
            .opacity(enteringOpacity)
            .offset(x: model.activeApp == nil ? 10000 : model.dragOffset)
            // 右滑过渡：简单跟手右移露出主页（系统返回式），
            // 不缩小不淡出；滑不够回弹恢复原样。
            .shadow(color: .black.opacity(model.dragOffset > 0 ? 0.25 : 0),
                    radius: model.dragOffset > 0 ? 12 : 0, x: -4)
            .allowsHitTesting(model.activeApp != nil)
            // 常驻保证：四个模块首次进入后视图与 @StateObject 模型
            // 一直留在层级里（只改透明度/位移），主程序不退出时
            // 右滑回主页再进入保持原操作界面，不刷新不重置。

            if let active = model.activeApp, model.dragOffset == 0, !isOpening, !model.isSwitching {
                SideSwitcherView(active: active, apps: apps, model: model,
                                 onSwitch: { switchWithFold(to: $0) })
                    .zIndex(9)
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
        .background(Color.white)
        .preferredColorScheme(model.activeApp == 1 ? nil : .light)
        .onAppear {
            applyWindowStyle(); installEdgePan()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                withAnimation(.easeOut(duration: 0.35)) { showSplash = false }
            }
        }
        .onChange(of: model.activeApp) { _, newValue in
            if newValue == nil { model.dismissKeyboard() }
            applyWindowStyle()
            installEdgePan()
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
                window.overrideUserInterfaceStyle = style
                if model.activeApp != 1 { window.backgroundColor = .white }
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

    /// 折叠铰链位置：旧屏铰链在它翻走的那一侧（目标在后
    /// foldDirection=+1 时旧屏向左翻、铰链在左缘；目标在前
    /// 反之），新屏铰链在另一侧、从那一侧展开翻正。非参与层
    /// 中心锚点、角度为 0，恒等变换不影响常驻层。
    private func foldAnchor(for id: Int) -> UnitPoint {
        if id == foldFrom { return foldDirection > 0 ? .leading : .trailing }
        if id == foldTo { return foldDirection > 0 ? .trailing : .leading }
        return .center
    }

    /// 折叠角度（Y 轴）：旧屏 0→70° 绕铰链折叠翻走，新屏
    /// 70°→0 从折叠状态展开翻正；两屏符号相反，像折叠屏
    /// 两半相对开合。上限 70°（旧版 78°+透视 0.45 形变过
    /// 猛、采样面积大）不越过 90°，不露背面、不镜像。
    private func foldAngle(for id: Int) -> Double {
        if id == foldFrom { return Double(-foldDirection * 70 * foldPhase) }
        if id == foldTo { return Double(foldDirection * 70 * (1 - foldPhase)) }
        return 0
    }

    /// 折叠位移：旧屏随折叠向铰链侧轻移出画，新屏从铰链侧
    /// 轻移入位，与透视压缩叠加出拉伸感；幅度小不露大缝。
    private func foldOffset(for id: Int) -> CGFloat {
        let width = UIScreen.main.bounds.width
        if id == foldFrom { return -foldDirection * width * 0.07 * foldPhase }
        if id == foldTo { return foldDirection * width * 0.07 * (1 - foldPhase) }
        return 0
    }

    /// 折叠压缩/拉伸：横向随折叠略收、纵向略缩，强化透视
    /// 折叠的形变感（rotation3D 已做主要透视压缩，这里只
    /// 补一点，避免露缝过大）。
    private func foldScaleX(for id: Int) -> CGFloat {
        if id == foldFrom { return 1 - 0.05 * foldPhase }
        if id == foldTo { return 1 - 0.05 * (1 - foldPhase) }
        return 1
    }

    private func foldScaleY(for id: Int) -> CGFloat {
        if id == foldFrom { return 1 - 0.02 * foldPhase }
        if id == foldTo { return 1 - 0.02 * (1 - foldPhase) }
        return 1
    }

    /// 折叠中旧/新两屏都全不透明（不淡入淡出，避免半透明
    /// 叠加与网页层重合成）；其余仍按 activeApp。
    private func foldOpacity(for id: Int) -> Double {
        if id == foldFrom || id == foldTo { return 1 }
        return model.activeApp == id ? 1 : 0
    }

    /// 旧屏在上折叠翻走、逐步露出底下展开的新屏；其余在下。
    private func foldZIndex(for id: Int) -> Double {
        if id == foldFrom { return 2 }
        if id == foldTo { return 1 }
        return 0
    }

    /// 折叠面渐变遮罩（随表面一起折叠）：自由边一侧渐暗 +
    /// 铰链侧一道白色高光，模拟折叠面受光与铰链阴影。
    /// 渐变本身静态（固定色标、只栅格化一次），动画只改
    /// 遮罩整体 opacity——旧版把 foldPhase 写进渐变颜色
    /// 透明度，渐变色标不可插值、起始帧就跳到全暗，且与
    /// 整层 brightness/saturation 滤镜叠加，每帧对含
    /// WKWebView 的全屏层做滤镜离屏渲染，是卡顿主因。
    /// 非参与层无遮罩；遮罩不拦截点按。
    @ViewBuilder
    private func foldShade(for id: Int) -> some View {
        if id == foldFrom || id == foldTo {
            let isFrom = id == foldFrom
            let amount = isFrom ? foldPhase : 1 - foldPhase
            // 渐暗方向：旧屏自由边在铰链对侧、新屏自由边也在
            // 铰链对侧，两者渐暗都朝各自自由边
            let darkStart: UnitPoint = (foldDirection > 0) == isFrom ? .leading : .trailing
            let darkEnd: UnitPoint = darkStart == .leading ? .trailing : .leading
            ZStack {
                LinearGradient(colors: [.clear,
                                        Color.black.opacity(0.38)],
                               startPoint: darkStart, endPoint: darkEnd)
                LinearGradient(colors: [Color.white.opacity(0.16),
                                        .clear],
                               startPoint: darkStart, endPoint: darkEnd)
            }
            .opacity(Double(amount))
            .allowsHitTesting(false)
        }
    }

    /// 右侧快捷按钮切换软件：Foldy 折叠分屏过渡——旧软件绕
    /// 竖直铰链折叠翻走、新软件从另一侧折叠展开翻正，方向按
    /// 目标在主页顺序中的位置（目标在后：旧屏向左翻、新屏
    /// 从右侧展开；目标在前反之），约 0.52 秒。只动画合成
    /// 变换，模块常驻、登录态不变；主页放大进入/右滑回主页/
    /// 快捷条拖动防误触均不走此动画、不受影响。折叠中重复
    /// 切换、左边缘右滑、各层点按均屏蔽（isSwitching），
    /// 结束复位，防重复切换叠加错位。
    private func switchWithFold(to target: Int) {
        guard let current = model.activeApp, current != target,
              !model.isSwitching, !isOpening, model.dragOffset == 0 else { return }
        let order = orderedApps.map(\.id)
        let fromIndex = order.firstIndex(of: current) ?? current
        let toIndex = order.firstIndex(of: target) ?? target
        foldGeneration += 1
        let generation = foldGeneration
        model.isSwitching = true
        model.dismissKeyboard()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // 先无动画把新屏置于折叠起始位、旧屏原位，再切 activeApp
        // （新模块首次进入也在此常驻挂载），下一帧才启动折叠，
        // 保证起始帧真实渲染不被合并掉
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) {
            enteringScale = 1
            enteringOpacity = 1
            foldFrom = current
            foldTo = target
            foldDirection = toIndex > fromIndex ? 1 : -1
            foldPhase = 0
        }
        model.open(target)
        // 等两帧再启动：新模块首次挂载（WKWebView 建层/首帧
        // 栅格）与起始折叠位先真实提交一帧再动，旧版
        // DispatchQueue.main.async 同一轮 runloop 就开动画，
        // 首帧挂载+栅格与动画抢同一帧，起步必掉帧。
        FoldFrameWaiter.wait(frames: 2) {
            guard foldGeneration == generation else { return }
            withAnimation(.timingCurve(0.32, 0.72, 0, 1, duration: 0.52)) {
                foldPhase = 1
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.58) {
                guard foldGeneration == generation else { return }
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) {
                    foldFrom = nil
                    foldTo = nil
                    foldPhase = 0
                    model.isSwitching = false
                }
            }
        }
    }

    /// 打开软件效果：点主页卡片后软件界面由小变大展开——中心
    /// 放大（scale 0.70→1）+ 淡入（opacity 0→1），弹簧约
    /// 0.65 秒平滑展开（旧版 0.85 起、0.38 秒太快看不出由
    /// 小变大）；只做 scale/opacity 合成变换，不对网页层
    /// 做 3D 变换，玻璃效果保留。右滑返回/快捷条切换不走此
    /// 动画，常驻与登录态不变。展开中重复点按忽略，防状态错乱。
    private func openWithZoom(_ app: HubApp) {
        guard !isOpening, model.activeApp == nil else { return }
        isOpening = true
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // 先无动画把软件层置为小而透明的起始状态再切入，
        // 下一帧才启动放大淡入，保证起始帧真实渲染不被合并掉
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) {
            enteringScale = 0.70
            enteringOpacity = 0
        }
        model.open(app.id)
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.65, dampingFraction: 0.84)) {
                enteringScale = 1
                enteringOpacity = 1
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                isOpening = false
            }
        }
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
                    // 打开动画只变换软件层，卡片本身不再翻转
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
    /// 切换软件走根视图折叠翻页过渡，不再直接 model.open 瞬切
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

/// 等 N 个显示帧再回调（CADisplayLink 一次性）：折叠动画
/// 启动前让起始帧/新模块首帧先提交栅格，避免首帧掉帧。
/// 回调在主线程；等待期间状态由 generation 守卫作废。
final class FoldFrameWaiter: NSObject {
    private var link: CADisplayLink?
    private var remaining: Int
    private let completion: () -> Void
    private static var active: [FoldFrameWaiter] = []

    private init(frames: Int, completion: @escaping () -> Void) {
        remaining = max(frames, 1)
        self.completion = completion
    }

    static func wait(frames: Int, completion: @escaping () -> Void) {
        let waiter = FoldFrameWaiter(frames: frames, completion: completion)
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
        guard let model, model.activeApp != nil, !model.isSwitching else { return }
        let width = pan.view?.bounds.width ?? 390
        let dx = pan.translation(in: pan.view).x
        switch pan.state {
        case .began:
            // 编辑中右滑：先收键盘，跟手过渡时主页不被键盘顶走
            model.dismissKeyboard()
            model.dragOffset = min(max(dx, 0), width)
        case .changed:
            model.dragOffset = min(max(dx, 0), width)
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
        model?.activeApp != nil && model?.isSwitching == false
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}

