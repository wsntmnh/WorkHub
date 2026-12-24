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

    private let apps: [HubApp] = [
        HubApp(id: 0, title: "上汽仓储", subtitle: "入库 · 下线 · 驳运", icon: "building.2.fill", color: .teal),
        HubApp(id: 1, title: "车架号扫码", subtitle: "扫码识别 · 方向台账", icon: "barcode.viewfinder", color: .blue),
        HubApp(id: 2, title: "荣威预调表", subtitle: "腾讯文档预调表", icon: "tablecells.fill", color: .orange),
        HubApp(id: 3, title: "鸿讯物流", subtitle: "扫码填全部车架号", icon: "truck.box.fill", color: .indigo),
    ]

    var body: some View {
        ZStack {
            homeView
                .opacity(activeApp == nil ? 1 : 0)
                .allowsHitTesting(activeApp == nil)
                .accessibilityHidden(activeApp != nil)

            if activeApp != nil {
                // 三个软件都全屏显示，不加白色标题栏；
                // 只在左上角悬浮无背景「‹ 主页」文字按钮，不占内容高度。
                ZStack(alignment: .topLeading) {
                    ZStack {
                        if visited.contains(0) {
                            VWMSContentView()
                                .padding(.top, topInset)
                                .opacity(activeApp == 0 ? 1 : 0)
                                .allowsHitTesting(activeApp == 0)
                                .accessibilityHidden(activeApp != 0)
                        }
                        if visited.contains(1) {
                            ScannerRootView()
                                .opacity(activeApp == 1 ? 1 : 0)
                                .allowsHitTesting(activeApp == 1)
                                .accessibilityHidden(activeApp != 1)
                        }
                        if visited.contains(2) {
                            YuDiaoBiaoContentView()
                                .opacity(activeApp == 2 ? 1 : 0)
                                .allowsHitTesting(activeApp == 2)
                                .accessibilityHidden(activeApp != 2)
                        }
                        if visited.contains(3) {
                            HongXunContentView()
                                .padding(.top, topInset)
                                .opacity(activeApp == 3 ? 1 : 0)
                                .allowsHitTesting(activeApp == 3)
                                .accessibilityHidden(activeApp != 3)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    homeButton
                }
                .background(Color.white)
                .transition(.move(edge: .trailing))
            }
        }
        .background(Color.white)
        // 主页/仓储/预调表强制浅色白底，不闪黑；扫码页保持原样。
        .preferredColorScheme(activeApp == 1 ? nil : .light)
        .animation(.easeInOut(duration: 0.25), value: activeApp)
        .gesture(edgeBackGesture)
        .onAppear { applyWindowStyle() }
        .onChange(of: activeApp) { _, newValue in
            applyWindowStyle()
            // index -1 表示在主页，扫码相机据此停/启
            NotificationCenter.default.post(
                name: Notification.Name("WorkHub.tabChanged"),
                object: nil,
                userInfo: ["index": newValue ?? -1]
            )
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

    // MARK: - 悬浮主页按钮（返回主页）

    /// 无背景文字按钮，悬浮在左上角状态栏下方可点区域，不占内容、不挡各软件自身按钮。
    private var homeButton: some View {
        Button {
            activeApp = nil
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .semibold))
                Text("主页")
                    .font(.system(size: 13, weight: .semibold))
            }
            // 不要背景底色，只要文字；轻微阴影保证扫码画面上看得清。
            .foregroundStyle(Color.teal)
            .shadow(color: .white.opacity(0.9), radius: 3)
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
            .padding(.horizontal, 8)
            // 点击热区至少 44pt 高，状态栏下方可点区域（不进状态栏，
            // 之前贴在时间位置点不到）。
            .frame(minWidth: 64, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.leading, 4)
        // 扫码页全屏，按钮留在状态栏区；其余在状态栏下方工具栏行，
        // 不与时间重叠且可点。
        .padding(.top, activeApp == 1 ? 2 : topInset + 2)
        .accessibilityLabel("返回主页")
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
