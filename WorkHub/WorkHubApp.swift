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
            ZStack(alignment: .topLeading) {
                ZStack {
                    if visited.contains(0) {
                        VWMSContentView(onHome: { activeApp = nil })
                            .padding(.top, topInset)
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
                            .padding(.top, topInset)
                            .padding(.bottom, bottomInset)
                            .opacity(activeApp == 2 ? 1 : 0)
                            .allowsHitTesting(activeApp == 2)
                            .accessibilityHidden(activeApp != 2)
                    }
                    if visited.contains(3) {
                        HongXunContentView(onHome: { activeApp = nil })
                            .padding(.top, topInset)
                            .padding(.bottom, bottomInset)
                            .opacity(activeApp == 3 ? 1 : 0)
                            .allowsHitTesting(activeApp == 3)
                            .accessibilityHidden(activeApp != 3)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .opacity(activeApp == nil ? 0 : 1)
                .allowsHitTesting(activeApp != nil)
                .zIndex(0)

                homeView
                    .padding(.top, topInset)
                    .padding(.bottom, bottomInset)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .opacity(activeApp == nil ? 1 : 0)
                    .allowsHitTesting(activeApp == nil)
                    .accessibilityHidden(activeApp != nil)
                    .zIndex(1)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        .background(Color.white)
        .preferredColorScheme(activeApp == 1 ? nil : .light)
        .gesture(edgeBackGesture)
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

    /// 左边缘右滑回主页：装在窗口上的 UIScreenEdgePanGestureRecognizer，
    /// 不被 WKWebView 滚动/扫码层手势吞掉；与主页按钮并存。
    /// SwiftUI DragGesture 在网页/相机层上抢不到手势，故用 UIKit 边缘手势。
    private func installEdgePan() {
        edgePanTarget.binding = $activeApp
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

    /// 左边缘右滑返回主页
    private var edgeBackGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard activeApp != nil else { return }
                if value.startLocation.x < 28,
                   value.translation.width > 70,
                   abs(value.translation.height) < 60 {
                    activeApp = nil
                }
            }
    }
}

/// 左边缘右滑手势处理：右滑超过 60pt 即回主页（一次手势只触发一次）。
/// 与其它手势同时识别，网页滚动/扫码手势不会把它吞掉。
final class EdgePanTarget: NSObject, UIGestureRecognizerDelegate {
    var binding: Binding<Int?>?
    private var fired = false

    @objc func handle(_ pan: UIScreenEdgePanGestureRecognizer) {
        switch pan.state {
        case .began:
            fired = false
        case .changed:
            guard !fired, binding?.wrappedValue != nil else { return }
            if pan.translation(in: pan.view).x > 60 {
                fired = true
                binding?.wrappedValue = nil
            }
        case .ended, .cancelled, .failed:
            if !fired, binding?.wrappedValue != nil,
               pan.translation(in: pan.view).x > 45 {
                binding?.wrappedValue = nil
            }
            fired = false
        default:
            break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool { true }
}
