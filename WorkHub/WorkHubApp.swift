import SwiftUI

/// 仓储工作台：上汽仓储 / 车架号扫码 / 荣威预调表 三合一。
/// 三个页签各自独立状态，首次打开后常驻，切换不刷新网页、不丢扫码状态。
@main
struct WorkHubApp: App {
    var body: some Scene {
        WindowGroup {
            WorkHubRootView()
        }
    }
}

struct WorkHubRootView: View {
    @State private var selection = 0
    @State private var visited: Set<Int> = [0]

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if visited.contains(0) {
                    VWMSContentView()
                        .opacity(selection == 0 ? 1 : 0)
                        .allowsHitTesting(selection == 0)
                        .accessibilityHidden(selection != 0)
                }
                if visited.contains(1) {
                    ScannerRootView()
                        .opacity(selection == 1 ? 1 : 0)
                        .allowsHitTesting(selection == 1)
                        .accessibilityHidden(selection != 1)
                }
                if visited.contains(2) {
                    YuDiaoBiaoContentView()
                        .opacity(selection == 2 ? 1 : 0)
                        .allowsHitTesting(selection == 2)
                        .accessibilityHidden(selection != 2)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            HStack(spacing: 0) {
                tabButton(index: 0, title: "上汽仓储", icon: "building.2")
                tabButton(index: 1, title: "车架号扫码", icon: "barcode.viewfinder")
                tabButton(index: 2, title: "荣威预调表", icon: "tablecells")
            }
            .padding(.top, 6)
            .padding(.bottom, 2)
            .background(.bar)
        }
        .onChange(of: selection) { _, newValue in
            visited.insert(newValue)
            NotificationCenter.default.post(name: Notification.Name("WorkHub.tabChanged"), object: nil, userInfo: ["index": newValue])
        }
    }

    private func tabButton(index: Int, title: String, icon: String) -> some View {
        Button {
            visited.insert(index)
            selection = index
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                Text(title)
                    .font(.system(size: 11))
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(selection == index ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
    }
}
