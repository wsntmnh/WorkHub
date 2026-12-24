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

private struct HubApp: Identifiable {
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
    /// 状态栏/Home 指示条安全区（扫码页 ignoresSafeArea 会让容器
    /// 安全区失效，故从窗口读取真实值）。
    @Published var topInset: CGFloat = 54
    @Published var bottomInset: CGFloat = 34

    /// 窗口级左边缘右滑手势目标，模型持有防释放。
    let edgePanTarget = EdgePanTarget()

    func open(_ id: Int) {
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
        dismissKeyboard()
        // 无动画一次性复位，避免滑出动画与状态切换互相打架卡在白屏。
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            activeApp = nil
            dragOffset = 0
        }
    }
}

struct WorkHubRootView: View {
    @StateObject private var model = HubModel()

    private let apps: [HubApp] = [
        HubApp(id: 0, title: "上汽仓储", subtitle: "入库 · 下线 · 驳运", icon: "building.2.fill", color: .teal),
        HubApp(id: 1, title: "车架号扫码", subtitle: "扫码识别 · 方向台账", icon: "barcode.viewfinder", color: .blue),
        HubApp(id: 2, title: "荣威预调表", subtitle: "腾讯文档预调表", icon: "tablecells.fill", color: .orange),
        HubApp(id: 3, title: "鸿讯物流", subtitle: "扫码填全部车架号", icon: "truck.box.fill", color: .indigo),
    ]

    var body: some View {
        // 根视图整屏布局，安全区只在这里手动加一次，避免各模块
        // 再叠加系统安全区造成顶部大片空白。
        GeometryReader { geo in
            let contentTop = max(model.topInset - 20, 38)
            let progress = geo.size.width > 0
                ? min(max(model.dragOffset / geo.size.width, 0), 1) : 0
            ZStack {
                // 主页层常驻渲染在软件层底下，永远不透明：
                // 右滑跟手时主页四卡片真实露出，不会白屏。
                homeView
                    .padding(.top, contentTop)
                    .padding(.bottom, model.bottomInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
                    .offset(x: model.activeApp == nil ? 0 : -30 + 30 * progress)
                    .overlay {
                        // 软件盖住主页时压暗，右滑露出时逐渐变亮
                        if model.activeApp != nil {
                            Color.black.opacity(0.15 * (1 - progress))
                                .ignoresSafeArea()
                        }
                    }
                    .allowsHitTesting(model.activeApp == nil && model.dragOffset == 0)
                    .accessibilityHidden(model.activeApp != nil)
                    .zIndex(0)

                // 当前软件在上层，跟手右移；回主页后整层透明且不拦截触摸，
                // 主页卡片可点。各软件常驻不销毁，状态/登录态保留。
                ZStack {
                    if model.visited.contains(0) {
                        VWMSContentView(onHome: { model.goHome() })
                            .padding(.top, contentTop)
                            .padding(.bottom, model.bottomInset)
                            .opacity(model.activeApp == 0 ? 1 : 0)
                            .allowsHitTesting(model.activeApp == 0)
                            .accessibilityHidden(model.activeApp != 0)
                    }
                    if model.visited.contains(1) {
                        ScannerRootView(onHome: { model.goHome() }, topInset: model.topInset)
                            .opacity(model.activeApp == 1 ? 1 : 0)
                            .allowsHitTesting(model.activeApp == 1)
                            .accessibilityHidden(model.activeApp != 1)
                    }
                    if model.visited.contains(2) {
                        YuDiaoBiaoContentView(onHome: { model.goHome() })
                            .padding(.top, contentTop)
                            .padding(.bottom, model.bottomInset)
                            .opacity(model.activeApp == 2 ? 1 : 0)
                            .allowsHitTesting(model.activeApp == 2)
                            .accessibilityHidden(model.activeApp != 2)
                    }
                    if model.visited.contains(3) {
                        HongXunContentView(onHome: { model.goHome() })
                            .padding(.top, contentTop)
                            .padding(.bottom, model.bottomInset)
                            .opacity(model.activeApp == 3 ? 1 : 0)
                            .allowsHitTesting(model.activeApp == 3)
                            .accessibilityHidden(model.activeApp != 3)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white)
                .offset(x: model.dragOffset)
                .shadow(color: .black.opacity(model.dragOffset > 0 ? 0.25 : 0), radius: 12, x: -4)
                .opacity(model.activeApp == nil ? 0 : 1)
                .allowsHitTesting(model.activeApp != nil)
                .zIndex(1)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        // 键盘弹出/收起不改变根布局，编辑后返回主页四卡片位置不变
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(Color.white)
        .preferredColorScheme(model.activeApp == 1 ? nil : .light)
        .onAppear { applyWindowStyle(); installEdgePan() }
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
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = style
                if model.activeApp != 1 { window.backgroundColor = .white }
                if window.safeAreaInsets.top > 0 {
                    model.topInset = window.safeAreaInsets.top
                }
                model.bottomInset = window.safeAreaInsets.bottom
            }
        }
    }

    // MARK: - 主页

    private var homeView: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            VStack(spacing: 6) {
                Text("仓储工作台")
                    .font(.system(size: 30, weight: .bold))
                Text("选择要进入的软件")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 32)

            VStack(spacing: 16) {
                ForEach(apps) { app in
                    Button {
                        model.open(app.id)
                    } label: {
                        HStack(spacing: 16) {
                            Image(systemName: app.icon)
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 60, height: 60)
                                .background(app.color.gradient, in: RoundedRectangle(cornerRadius: 16))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(app.title)
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(.primary)
                                Text(app.subtitle)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(18)
                        .background(Color(red: 0.95, green: 0.96, blue: 0.97), in: RoundedRectangle(cornerRadius: 20))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 20)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.white)
        .preferredColorScheme(.light)
    }
}

/// 左边缘右滑手势处理：跟手右移露出主页，松手按距离/速度完成或回弹，
/// 像系统返回手势。与其它手势同时识别，网页滚动/扫码手势不会把它吞掉。
final class EdgePanTarget: NSObject, UIGestureRecognizerDelegate {
    weak var model: HubModel?

    @objc func handle(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard let model, model.activeApp != nil else { return }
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
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.23) { [weak model] in
                    model?.goHome()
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
        model?.activeApp != nil
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}
