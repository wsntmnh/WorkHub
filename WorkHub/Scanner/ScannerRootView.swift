//
//  QRScannerApp.swift
//  QRScanner
//
//  Created by 史冬亮 on 2026/8/14.
//

import SwiftUI

/// 仅在 Debug 构建里输出，Release 包不带任何日志开销
@inline(__always)
func dlog(_ message: @autoclosure () -> String) {
    #if DEBUG
    print(message())
    #endif
}



/// 启动闸门：启动页显示期间，扫码/条码/车架号三条识别通道全部静默，淡出结束后统一放开
final class ScanLaunchGate {
    static let shared = ScanLaunchGate()
    static let didFinishNotification = Notification.Name("ScanLaunchGate.didFinish")

    private(set) var finished = false

    func finish() {
        guard !finished else { return }
        finished = true
        NotificationCenter.default.post(name: Self.didFinishNotification, object: nil)
    }
}

/// 当前模块闸：仓储工作台靠 WorkHub.tabChanged 通知传递激活状态
/// （index 1 = 车架号扫码，-1 = 主页，其余为其它模块）。1.7.40
/// 分帧打开：扫码模块先挂载、等帧后才激活，挂载期间闸必须为
/// 未激活，相机/定位/权限框都等激活 tabChanged 才启动，不与
/// 挂载和打开动画同帧抢内存；初始值因此为 false，首次激活
/// 通知把它打开（pendingCameraSetup/定位意图都会补走）。
/// generation 每次切换递增，异步回调（OCR/相册/定位反解析）靠它
/// 识别自己是不是已经过期。
final class ScannerModuleGate {
    static let shared = ScannerModuleGate()
    private(set) var isActive = false
    private(set) var generation = 0

    private init() {
        // queue 传 nil 同步投递：HubModel 在主线程发通知，闸必须在
        // QRScannerViewController/LocationManager 的 tabChanged 回调之前
        // 就更新好（它们注册在闸之后），否则切回扫码时闸还停在旧状态、
        // 相机被自己挡住启动不了。用 .main 队列会异步延后一拍。
        NotificationCenter.default.addObserver(
            forName: Notification.Name("WorkHub.tabChanged"),
            object: nil, queue: nil
        ) { [weak self] notification in
            guard let self else { return }
            let active = (notification.userInfo?["index"] as? Int) == 1
            guard active != self.isActive else { return }
            self.isActive = active
            self.generation += 1
        }
    }

    /// 异步任务发起时记下代次，回调时仍是同一代次且模块仍激活才算有效
    func isCurrent(_ generation: Int) -> Bool {
        isActive && generation == self.generation
    }
}

/// 根视图：先显示启动页，淡出后交给主界面
struct ScannerRootView: View, Equatable {
    var topInset: CGFloat = 54
    /// 是否为当前模块：非激活时停扫描线 TimelineView，
    /// 不再以 30fps 在后台重算扫码界面（切换动画时与
    /// 卡片合成抢主线程）。只比这两个外部参数。
    var isActive: Bool = true

    static func == (lhs: ScannerRootView, rhs: ScannerRootView) -> Bool {
        lhs.topInset == rhs.topInset && lhs.isActive == rhs.isActive
    }
    /// 启动页停留时长
    private let splashHold: Double = 1.15
    /// 淡出时长
    private let splashFade: Double = 0.45

    @State private var showSplash = true

    var body: some View {
        ZStack {
            ScannerContentView(topInset: topInset, isActive: isActive)

            if showSplash {
                LaunchSplashView()
                    .transition(.opacity)
                    .zIndex(10)
            }
        }
        .preferredColorScheme(showSplash ? .dark : nil)
        .task {
            // 主题固定跟随系统：清掉历史遗留的强制外观
            AppearanceController.apply(UIUserInterfaceStyle.unspecified)
            try? await Task.sleep(nanoseconds: UInt64(splashHold * 1_000_000_000))
            withAnimation(.easeInOut(duration: splashFade)) {
                showSplash = false
            }
            // 等淡出真正结束再放开识别：启动页期间一律不识别
            try? await Task.sleep(nanoseconds: UInt64(splashFade * 1_000_000_000))
            ScanLaunchGate.shared.finish()
        }
    }
}

/// 启动页图标里的光效：白条呼吸 + 青色光带 1.2 秒一轮循环扫过。
/// 用 TimelineView 按时间算位置，避免 withAnimation(repeatForever) 在部分系统上不跑。
struct LogoSheen: View {
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let sweepProgress = t.truncatingRemainder(dividingBy: 1.2) / 1.2
            let bandX = -175 + 350 * sweepProgress
            let glow = 0.55 + 0.45 * (0.5 + 0.5 * sin(t * 2 * Double.pi / 1.6))

            ZStack {
                Capsule()
                    .fill(Color.white)
                    .frame(width: 30, height: 2)
                    .opacity(glow)
                    .shadow(color: Color.white.opacity(0.6), radius: 4)

                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.clear,
                                Color(red: 0.42, green: 0.96, blue: 1.0).opacity(0.85),
                                Color.clear
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: 64, height: 240)
                    .rotationEffect(.degrees(-30))
                    .offset(x: bandX)
                    .blendMode(.plusLighter)
            }
        }
    }
}

// MARK: - 启动页
struct LaunchSplashView: View {
    @State private var logoIn = false

    private let baseColor = Color(red: 0.043, green: 0.051, blue: 0.078)

    var body: some View {
        ZStack {
            baseColor.ignoresSafeArea()

            // 背景柔光：左上蓝、右下紫
            Circle()
                .fill(Color(red: 0.22, green: 0.40, blue: 0.98).opacity(0.55))
                .frame(width: 460, height: 460)
                .blur(radius: 130)
                .offset(x: -150, y: -300)
            Circle()
                .fill(Color(red: 0.54, green: 0.26, blue: 0.94).opacity(0.45))
                .frame(width: 460, height: 460)
                .blur(radius: 140)
                .offset(x: 160, y: 320)

            // 主体：图标 + 标题
            VStack(spacing: 26) {
                logo
                VStack(spacing: 9) {
                    Text("扫码识别")
                        .font(.system(size: 27, weight: .bold))
                        .tracking(3)
                        .foregroundStyle(.white)
                    Text("VIN · 二维码识别")
                        .font(.system(size: 12.5, weight: .regular))
                        .tracking(1)
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .offset(y: -62)
            .scaleEffect(logoIn ? 1 : 0.94)
            .opacity(logoIn ? 1 : 0)

            // 底部版本
            VStack {
                Spacer()
                HStack(spacing: 10) {
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                        .frame(width: 22, height: 1)
                    Text(versionText)
                        .font(.system(size: 11, weight: .medium))
                        .tracking(1)
                        .foregroundStyle(.white.opacity(0.28))
                    Capsule()
                        .fill(Color.white.opacity(0.18))
                        .frame(width: 22, height: 1)
                }
                .padding(.bottom, 34)
            }
        }
        .task {
            withAnimation(.easeOut(duration: 0.55)) { logoIn = true }
        }
    }

    private var logo: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 27, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.36, green: 0.62, blue: 1.0),
                            Color(red: 0.56, green: 0.33, blue: 0.98)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            ViewfinderCorners()
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                .frame(width: 46, height: 46)

            // 呼吸光条 + 循环扫过的青色光带（由时间驱动，不会停在半路）
            LogoSheen()
        }
        .frame(width: 118, height: 118)
        .clipShape(RoundedRectangle(cornerRadius: 27, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 27, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.60), Color.white.opacity(0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: Color(red: 0.32, green: 0.42, blue: 1.0).opacity(0.45), radius: 26, x: 0, y: 16)
    }

    private var versionText: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return v.isEmpty ? "QRScanner" : "v\(v)"
    }
}

/// 取景框四角
struct ViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let w = rect.width
        let h = rect.height
        let arm = w * 0.30
        let radius = w * 0.16

        // 左上
        path.move(to: CGPoint(x: 0, y: arm))
        path.addLine(to: CGPoint(x: 0, y: radius))
        path.addArc(center: CGPoint(x: radius, y: radius),
                    radius: radius,
                    startAngle: .degrees(180),
                    endAngle: .degrees(270),
                    clockwise: false)
        path.addLine(to: CGPoint(x: arm, y: 0))

        // 右上
        path.move(to: CGPoint(x: w - arm, y: 0))
        path.addLine(to: CGPoint(x: w - radius, y: 0))
        path.addArc(center: CGPoint(x: w - radius, y: radius),
                    radius: radius,
                    startAngle: .degrees(270),
                    endAngle: .degrees(0),
                    clockwise: false)
        path.addLine(to: CGPoint(x: w, y: arm))

        // 右下
        path.move(to: CGPoint(x: w, y: h - arm))
        path.addLine(to: CGPoint(x: w, y: h - radius))
        path.addArc(center: CGPoint(x: w - radius, y: h - radius),
                    radius: radius,
                    startAngle: .degrees(0),
                    endAngle: .degrees(90),
                    clockwise: false)
        path.addLine(to: CGPoint(x: w - arm, y: h))

        // 左下
        path.move(to: CGPoint(x: arm, y: h))
        path.addLine(to: CGPoint(x: radius, y: h))
        path.addArc(center: CGPoint(x: radius, y: h - radius),
                    radius: radius,
                    startAngle: .degrees(90),
                    endAngle: .degrees(180),
                    clockwise: false)
        path.addLine(to: CGPoint(x: 0, y: h - arm))

        return path
    }
}
