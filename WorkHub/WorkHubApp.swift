import SwiftUI
import UIKit

/// 仓储工作台：主页三个软件选择，独立进入。
/// 上汽仓储 / 车架号扫码 / 荣威预调表，各自独立状态常驻，
/// 返回主页再进不刷新网页、不丢登录态；扫码相机离开时停、回来恢复。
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

struct WorkHubRootView: View {
    /// nil = 主页；0 上汽仓储 / 1 车架号扫码 / 2 荣威预调表 / 3 鸿讯物流
    @State private var activeApp: Int? = nil
    @State private var visited: Set<Int> = []
    /// 状态栏安全区高度（扫码页 ignoresSafeArea 会让容器安全区失效，
    /// 故从窗口读取真实值，仓储/鸿讯工具栏据此避开状态栏）。
    @State private var topInset: CGFloat = 54
    @State private var bottomInset: CGFloat = 34
    /// 窗口级左边缘右滑手势目标（见 EdgePanTarget）。
    @State private var edgePanTarget = EdgePanTarget()
    /// 右滑回主页跟手位移（0 = 未滑动）；页面跟手右移、主页在底下露出。
    @State private var dragOffset: CGFloat = 0
    @State private var screenWidth: CGFloat = 390

    private let apps: [HubApp] = [
        HubApp(id: 0, title: "上汽仓储", subtitle: "入库 · 下线 · 驳运", icon: "building.2.fill", color: .teal),
        HubApp(id: 1, title: "车架号扫码", subtitle: "扫码识别 · 方向台账", icon: "barcode.viewfinder", color: .blue),
        HubApp(id: 2, title: "荣威预调表", subtitle: "腾讯文档预调表", icon: "tablecells.fill", color: .orange),
        HubApp(id: 3, title: "鸿讯物流", subtitle: "扫码填全部车架号", icon: "truck.box.fill", color: .indigo),
    ]

    var body: some View {
        // 根视图整屏布局，安全区只在这里手动加一次：
        // 仓储/预调表/鸿讯顶部留状态栏高度、底部留 Home 指示条高度，
        // 扫码页全屏（其顶部栏自己按 topInset 定位）。避免各模块
        // 再叠加系统安全区造成顶部大片空白。
        GeometryReader { geo in
            // 内容顶部留白调小：工具栏紧贴状态栏下方，不再留大片空白。
            // 工具栏中间是空的，略微上移不会压灵动岛/时间。
            let contentTop = max(topInset - 20, 38)
            ZStack(alignment: .topLeading) {
                // 主页在底下：右滑时随页面右移逐渐露出
                homeView
                    .padding(.top, contentTop)
                    .padding(.bottom, bottomInset)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .opacity(activeApp == nil || dragOffset > 0 ? 1 : 0)
                    .allowsHitTesting(activeApp == nil)
                    .accessibilityHidden(activeApp != nil)
                    .zIndex(0)

                // 当前软件在上层，跟手右移
                ZStack {
                    if visited.contains(0) {
                        VWMSContentView(onHome: { activeApp = nil })
                            .padding(.top, contentTop)
                            .padding(.bottom, bottomInset)
                            .opacity(activeApp == 0 ? 1 : 0)
                            .allowsHitTesting(activeApp == 0)
                            .accessibilityHidden(activeApp != 0)
                    }
                    if visited.contains(1) {
                        ScannerRootView(onHome: { activeApp = nil }, topInset: topInset)
                            .opacity(activeApp == 1 ? 1 : 0)
                            .allowsHitTesting(activeApp == 1)
                            .accessibilityHidden(activeApp != 1)
                    }
                    if visited.contains(2) {
                        YuDiaoBiaoContentView(onHome: { activeApp = nil })
                            .padding(.top, contentTop)
                            .padding(.bottom, bottomInset)
                            .opacity(activeApp == 2 ? 1 : 0)
                            .allowsHitTesting(activeApp == 2)
                            .accessibilityHidden(activeApp != 2)
                    }
                    if visited.contains(3) {
                        HongXunContentView(onHome: { activeApp = nil })
                            .padding(.top, contentTop)
                            .padding(.bottom, bottomInset)
                            .opacity(activeApp == 3 ? 1 : 0)
                            .allowsHitTesting(activeApp == 3)
                            .accessibilityHidden(activeApp != 3)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .background(Color.white)
                .offset(x: dragOffset)
                .shadow(color: .black.opacity(dragOffset > 0 ? 0.25 : 0), radius: 12, x: -4)
                .opacity(activeApp == nil ? 0 : 1)
                .allowsHitTesting(activeApp != nil)
                .zIndex(1)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .onAppear { screenWidth = geo.size.width }
            .onChange(of: geo.size.width) { _, w in screenWidth = w }
        }
        .ignoresSafeArea()
        .background(Color.white)
        .preferredColorScheme(activeApp == 1 ? nil : .light)
        .onAppear { applyWindowStyle(); installEdgePan() }
        .onChange(of: activeApp) { _, newValue in
            applyWindowStyle()
            installEdgePan()
            NotificationCenter.default.post(
                name: Notification.Name("WorkHub.tabChanged"),
                object: nil,
                userInfo: ["index": newValue ?? -1]
            )
        }
    }

    /// 左边缘右滑回主页（唯一返回方式，无主页按钮）：装在窗口上的
    /// UIScreenEdgePanGestureRecognizer，不被 WKWebView 滚动/扫码层吞掉。
    /// SwiftUI DragGesture 在网页/相机层上抢不到手势，故用 UIKit 边缘手势。
    private func installEdgePan() {
        edgePanTarget.isActive = { activeApp != nil }
        edgePanTarget.onDrag = { dx in
            dragOffset = min(max(dx, 0), screenWidth)
        }
        edgePanTarget.onEnd = { dx, velocity in
            // 滑过 1/3 屏或快速甩动：滑出完成回主页；否则回弹
            if dx > screenWidth * 0.33 || (dx > 60 && velocity > 500) {
                withAnimation(.easeOut(duration: 0.22)) {
                    dragOffset = screenWidth
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.23) {
                    activeApp = nil
                    dragOffset = 0
                }
            } else {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                    dragOffset = 0
                }
            }
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                let exists = window.gestureRecognizers?.contains {
                    $0.name == "WorkHub.edgePanHome"
                } ?? false
                if exists { continue }
                let pan = UIScreenEdgePanGestureRecognizer(
                    target: edgePanTarget,
                    action: #selector(EdgePanTarget.handle(_:)))
                pan.edges = .left
                pan.name = "WorkHub.edgePanHome"
                pan.delegate = edgePanTarget
                pan.cancelsTouchesInView = false
                window.addGestureRecognizer(pan)
            }
        }
    }

    /// 窗口级外观：非扫码页强制浅色，进入立即生效不闪黑。
    private func applyWindowStyle() {
        let style: UIUserInterfaceStyle = activeApp == 1 ? .unspecified : .light
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = style
                if activeApp != 1 { window.backgroundColor = .white }
                if window.safeAreaInsets.top > 0 {
                    topInset = window.safeAreaInsets.top
                }
                bottomInset = window.safeAreaInsets.bottom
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
                        visited.insert(app.id)
                        activeApp = app.id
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
    var isActive: () -> Bool = { false }
    var onDrag: (CGFloat) -> Void = { _ in }
    var onEnd: (CGFloat, CGFloat) -> Void = { _, _ in }

    @objc func handle(_ pan: UIScreenEdgePanGestureRecognizer) {
        guard isActive() else { return }
        let dx = pan.translation(in: pan.view).x
        switch pan.state {
        case .began, .changed:
            onDrag(dx)
        case .ended:
            onEnd(dx, pan.velocity(in: pan.view).x)
        case .cancelled, .failed:
            onEnd(0, 0)
        default:
            break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}
