//
//  QRScannerView.swift
//  QRScanner
//
//  Created by 史冬亮 on 2026/8/14.
//

import UIKit
import AVFoundation
import Vision
import CoreImage
import ImageIO

/// 手机型号：utsname 机器标识（如 iPhone17,2）映射为可读名，水印里显示一行；
/// 未收录的新机型回退显示标识本身，不会空白
enum DeviceModel {
    static let displayName: String = {
        var systemInfo = utsname()
        uname(&systemInfo)
        let identifier = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        return names[identifier] ?? identifier
    }()

    private static let names: [String: String] = [
        "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X",
        "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max", "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max",
        "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)",
        "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air",
        "iPad13,4": "iPad Pro 11-inch (3rd generation)", "iPad13,5": "iPad Pro 11-inch (3rd generation)",
        "iPad13,6": "iPad Pro 11-inch (3rd generation)", "iPad13,7": "iPad Pro 11-inch (3rd generation)",
        "iPad13,8": "iPad Pro 12.9-inch (5th generation)", "iPad13,9": "iPad Pro 12.9-inch (5th generation)",
        "iPad13,10": "iPad Pro 12.9-inch (5th generation)", "iPad13,11": "iPad Pro 12.9-inch (5th generation)",
        "iPad14,3": "iPad Pro 11-inch (4th generation)", "iPad14,4": "iPad Pro 11-inch (4th generation)",
        "iPad14,5": "iPad Pro 12.9-inch (6th generation)", "iPad14,6": "iPad Pro 12.9-inch (6th generation)",
        "iPad16,3": "iPad Pro 11-inch (M4)", "iPad16,4": "iPad Pro 11-inch (M4)",
        "iPad16,5": "iPad Pro 13-inch (M4)", "iPad16,6": "iPad Pro 13-inch (M4)",
        "iPad14,1": "iPad mini (6th generation)", "iPad14,2": "iPad mini (6th generation)",
        "iPad16,1": "iPad mini (A17 Pro)", "iPad16,2": "iPad mini (A17 Pro)",
        "iPad13,16": "iPad Air (5th generation)", "iPad13,17": "iPad Air (5th generation)",
        "iPad14,8": "iPad Air 11-inch (M2)", "iPad14,9": "iPad Air 11-inch (M2)",
        "iPad14,10": "iPad Air 13-inch (M2)", "iPad14,11": "iPad Air 13-inch (M2)",
        "iPad15,3": "iPad Air 11-inch (M3)", "iPad15,4": "iPad Air 11-inch (M3)",
        "iPad15,5": "iPad Air 13-inch (M3)", "iPad15,6": "iPad Air 13-inch (M3)",
        "iPad13,18": "iPad (10th generation)", "iPad13,19": "iPad (10th generation)",
        "iPad15,7": "iPad (A16)", "iPad15,8": "iPad (A16)"
    ]
}

/// 码制名称映射（相机元数据 / Vision / 相册识别共用一份，避免三处各写一份、名称不一致）
enum CodeSymbologyName {
    static func vision(_ symbology: VNBarcodeSymbology) -> String {
        let raw = symbology.rawValue.replacingOccurrences(of: "VNBarcodeSymbology", with: "")
        switch raw {
        case "Code128": return "Code 128"
        case "Code39", "Code39Checksum", "Code39FullASCII", "Code39FullASCIIChecksum": return "Code 39"
        case "Code93", "Code93i": return "Code 93"
        case "Codabar": return "Codabar"
        case "EAN8": return "EAN-8"
        case "EAN13": return "EAN-13"
        case "UPCE": return "UPC-E"
        case "ITF14": return "ITF-14"
        case "I2of5", "I2of5Checksum": return "Interleaved 2 of 5"
        case "GS1DataBar": return "GS1 DataBar"
        case "GS1DataBarExpanded": return "GS1 DataBar Expanded"
        case "GS1DataBarLimited": return "GS1 DataBar Limited"
        case "QR": return "QR Code"
        case "DataMatrix": return "Data Matrix"
        case "PDF417", "MicroPDF417": return "PDF417"
        case "Aztec": return "Aztec"
        default: return "条形码"
        }
    }

    static func metadata(_ type: AVMetadataObject.ObjectType) -> String {
        if #available(iOS 15.0, *) {
            switch type {
            case .gs1DataBar: return "GS1 DataBar"
            case .gs1DataBarLimited: return "GS1 DataBar Limited"
            case .gs1DataBarExpanded: return "GS1 DataBar Expanded"
            default: break
            }
        }
        switch type {
        case .qr: return "QR Code"
        case .aztec: return "Aztec"
        case .pdf417: return "PDF417"
        case .dataMatrix: return "Data Matrix"
        case .ean8: return "EAN-8"
        case .ean13: return "EAN-13"
        case .upce: return "UPC-E"
        case .code39, .code39Mod43: return "Code 39"
        case .code93: return "Code 93"
        case .code128: return "Code 128"
        case .interleaved2of5: return "Interleaved 2 of 5"
        case .itf14: return "ITF14"
        default: return "未知"
        }
    }
}

class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate, AVCapturePhotoCaptureDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    static let torchStateDidChangeNotification = Notification.Name("QRScannerViewController.torchStateDidChange")
    var onScan: ((String, String) -> Void)?
    /// 识别范围：true = 任何二维码/条形码都识别；false = 只识别 L 开头的 17 位车架号
    var recognizeAnyCode = true
    var onPhotoCaptured: ((UIImage) -> Void)?
    var onPhotoCaptureFailed: ((String) -> Void)?
    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?
    /// setupCamera 防重入标记：调用当下同步置位（不等后台队列排到），
    /// 并发/连点的第二次调用直接返回，不会建出两个会话互相抢相机
    private var isSettingUpCamera = false
    private let setupLock = NSLock()
    /// 切走模块时相机还没建好/没权限：记下待办，切回扫码模块时再走权限+建会话，
    /// 不在其它模块里启动相机或弹相机权限框
    private var pendingCameraSetup = false

    // 取景框（视图坐标）：只有框内的码/文字才算识别
    private var scanRegionInView: CGRect?
    private var metadataScanRect: CGRect?
    /// 取景框换算时用的视图尺寸（在主线程更新，供后台识别线程读取）
    private var scanRegionViewSize: CGSize = .zero
    private var photoOutput: AVCapturePhotoOutput?
    private var hasScanned = false
    private var lastScanTime: Date?
    private let scanCooldown: TimeInterval = 1.5
    private var device: AVCaptureDevice?
    private var pendingWatermarkContent: String?
    /// 最近一张照片的原始图（未加水印，JPEG 压缩保存）：选完入库/出库后用它重绘水印。
    /// 存 Data 而不是 UIImage，是为了避免同时常驻两张全分辨率位图（大图容易触发内存告警被系统杀掉）
    private(set) var lastProcessedJPEG: Data?
    /// 最近一张照片的拍摄参数诊断（ISO/快门/镜头/焦距/像素），预览页显示，
    /// 用于定位夜间模糊是焦点、快门还是镜头问题。
    private(set) var lastCaptureDiagnostic: String = ""
    /// 最近一张照片的原始 EXIF 元数据：保存时写回 JPEG，相册照片信息里能看到
    /// ISO/快门/焦距（Ws 要求进照片信息，不要进水印）。
    private(set) var lastPhotoMetadata: [String: Any] = [:]
    /// 拍照进行中标记：防重入，第一张没处理完时新的拍照请求直接忽略，
    /// 避免连拍两张、后拍的顶掉预览。
    private var isCapturingPhoto = false
    /// 拍照超时看门狗：delegate 一直不回调（会话中断等）时强制收尾，
    /// 否则 isCapturingPhoto 永远为 true，之后所有拍照都被忽略、界面锁死
    private var captureWatchdog: DispatchWorkItem?
    /// 当前这张照片的 uniqueID：看门狗/中断收尾后迟到的 delegate 回调靠它识别并丢弃，
    /// 不会把一张过期照片弹到下一单的界面上
    private var activeCaptureID: Int64?
    /// 会话是否应该运行（预览暂停/退后台时为 false）：中断结束/运行时错误恢复时据此决定要不要重启，
    /// 避免把预览期间故意停掉的取景又打开
    private var wantsSessionRunning = false
    /// 点按对焦代次：旧的恢复定时器不能覆盖新一次点按/正在进行的拍照
    private var tapFocusGeneration = 0
    /// 用户最近点按对焦的位置（设备坐标）和时间：5 秒内拍照用这个点，
    /// 不被扫码框中心覆盖（Ws 2026-12-18 选加回这一条）
    private var lastTapFocusPoint: CGPoint?
    private var lastTapFocusTime: Date?
    /// 用户当前想要的手电筒状态（用于停工/换镜头/拍照后把状态与 UI 对齐）
    private var desiredTorchOn = false

    // MARK: - Vision 条形码兜底识别
    /// 条形码（尤其细窄、弯曲、反光的一维码）用系统元数据输出经常读不出，
    /// 这里额外挂一路视频帧，用 Vision 在帧上找码，作为第二道识别通道
    private var videoDataOutput: AVCaptureVideoDataOutput?
    private let frameQueue = DispatchQueue(label: "com.shidongliang.qrscanner.frames", qos: .userInitiated)
    private var lastVisionDate = Date.distantPast
    /// 0.5 秒一次足够：元数据通道是实时识别的，这里只是兜底；0.35 秒会让 CPU 长期高负载
    private let visionInterval: TimeInterval = 0.5
    // MARK: - 车架号（钢印）自动识别
    /// 钢印打刻字没有条码，条码通道读不出来：这里在视频帧上跑文字识别，
    /// 命中 17 位车架号（优先校验位对得上的）就自动出结果，不用手动拍照
    /// 复用一个 CIContext：每次新建都会重新编译内核，又慢又费电
    private static let vinCIContext = CIContext(options: [.cacheIntermediates: false])
    private let vinQueue = DispatchQueue(label: "com.shidongliang.qrscanner.vin", qos: .userInitiated)
    private var lastVINDate = Date.distantPast
    /// 车架号 OCR 改回 0.5 秒一次（和条码通道同频）：识别快优先，耗电其次
    private let vinInterval: TimeInterval = 0.5
    private var vinBusy = false
    private var pendingVIN: String?
    private var pendingVINCount = 0


    // MARK: - 镜头切换相关
    /// 当前生效的相机输入（切换镜头时用于移除旧输入）
    private var currentVideoInput: AVCaptureDeviceInput?
    /// 后置镜头组：标题（0.5x/1x/3x…）、设备、相对广角的倍率，按倍率升序
    private var rearLenses: [(title: String, device: AVCaptureDevice, zoom: CGFloat)] = []
    private var currentRearIndex = 0
    /// 镜头列表/选中项发生变化时回调给 SwiftUI
    var onLensesChanged: (([String], Int) -> Void)?
    /// 当前绝对倍率（以 1x 广角为 1）：连续变焦、切换档位时回调
    private(set) var absoluteZoom: CGFloat = 1
    var onZoomChanged: ((CGFloat) -> Void)?
    /// 串行化会话重配置，避免多次快速切换互相打断
    private let sessionQueue = DispatchQueue(label: "com.shidongliang.qrscanner.session", qos: .userInitiated)

    // MARK: - 手动对焦
    /// 是否处于手动对焦模式（true 时点按对焦失效，由滑杆控制）
    private var isManualFocus = false
    /// 手动焦距 0（最近）~ 1（无穷远）
    private var manualFocusPosition: Float = 0.5
    private var focusApplyWorkItem: DispatchWorkItem?
    /// 拍照前等对焦的代次：新的拍照请求会让旧的等待链过期，避免连拍两张
    private var focusWaitGeneration = 0

    /// 当前设备是否支持自定义焦距锁定（绝大多数 iPhone 支持，少数外接/老设备不支持）
    var supportsManualFocus: Bool {
        device?.isLockingFocusWithCustomLensPositionSupported ?? false
    }

    private let allSymbologies: [AVMetadataObject.ObjectType] = {
        var types: [AVMetadataObject.ObjectType] = [
            .qr, .aztec, .pdf417, .dataMatrix,
            .ean8, .ean13, .upce,
            .code39, .code39Mod43, .code93, .code128,
            .interleaved2of5, .itf14
        ]
        if #available(iOS 15.0, *) {
            types.append(contentsOf: [.gs1DataBar, .gs1DataBarLimited, .gs1DataBarExpanded])
        }
        return types
    }()

    private let scanLock = NSLock()

    /// 扫码回调队列：旧实现把元数据回调放在主线程，连续识别时会占满主线程，
    /// 导致点按对焦手势响应延迟甚至“点了没反应”，这里改为独立串行队列
    private let videoQueue = DispatchQueue(label: "com.shidongliang.qrscanner.metadata", qos: .userInitiated)

    /// 点按对焦时显示的黄色对焦框（也是用户判断“点按是否生效”的唯一视觉反馈）
    private lazy var focusReticle: UIView = {
        let v = UIView()
        v.layer.borderColor = UIColor.systemYellow.cgColor
        v.layer.borderWidth = 1.5
        v.layer.cornerRadius = 6
        v.isUserInteractionEnabled = false
        v.alpha = 0
        return v
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        // 先碰一下模块闸让它注册 tabChanged 监听（注册顺序在下面本类
        // 监听之前，切换时闸先更新、本类回调里读到的就是新状态）
        _ = ScannerModuleGate.shared
        checkPermission()

        if launchHolding {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(launchDidFinish),
                name: ScanLaunchGate.didFinishNotification,
                object: nil
            )
            let work = DispatchWorkItem { [weak self] in self?.launchDidFinish() }
            launchReleaseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(workHubTabChanged(_:)),
            name: Notification.Name("WorkHub.tabChanged"),
            object: nil
        )
        // 内存警告（根视图转发）：停相机释放帧缓冲，稍后仍在
        // 扫码模块则自动恢复，不动记录/登录/设置
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(workHubMemoryWarning),
            name: Notification.Name("WorkHub.memoryWarning"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        // 会话中断（来电、切后台抢占相机等）与运行时错误：不处理的话取景会停在黑屏/定格，
        // 拍照 delegate 也可能永远不回调
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionWasInterrupted(_:)),
            name: AVCaptureSession.wasInterruptedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionInterruptionEnded(_:)),
            name: AVCaptureSession.interruptionEndedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sessionRuntimeError(_:)),
            name: AVCaptureSession.runtimeErrorNotification,
            object: nil
        )
    }

    @objc private func sessionWasInterrupted(_ notification: Notification) {
        guard let session = notification.object as? AVCaptureSession, session === captureSession else { return }
        // 中断期间拍的那张基本拿不回来了：立刻按失败收尾解锁界面，
        // 迟到的 delegate 回调会被 activeCaptureID 挡掉
        if isCapturingPhoto {
            failPendingCapture(message: "相机被中断，拍照未完成，请重试")
        }
    }

    @objc private func sessionInterruptionEnded(_ notification: Notification) {
        guard let session = notification.object as? AVCaptureSession, session === captureSession else { return }
        if wantsSessionRunning, ScannerModuleGate.shared.isActive {
            startSessionIfNeeded()
            if desiredTorchOn { setTorch(on: true) }
        }
    }

    @objc private func sessionRuntimeError(_ notification: Notification) {
        guard let session = notification.object as? AVCaptureSession, session === captureSession else { return }
        if isCapturingPhoto {
            failPendingCapture(message: "相机出错，拍照未完成，请重试")
        }
        guard wantsSessionRunning, ScannerModuleGate.shared.isActive else { return }
        // 运行时错误后会话可能已停：停干净再重启一次
        sessionQueue.async { [weak self] in
            guard let self, let session = self.captureSession, self.wantsSessionRunning,
                  ScannerModuleGate.shared.isActive else { return }
            if session.isRunning { session.stopRunning() }
            session.startRunning()
            if self.desiredTorchOn { self.setTorch(on: true) }
        }
    }

    /// 拍照无结果收尾（看门狗超时 / 会话中断 / 运行时错误共用）：
    /// 清掉进行中标记、恢复对焦、通知界面恢复；迟到的照片回调会被丢弃
    private func failPendingCapture(message: String) {
        // 作废对焦等待代次：看门狗/中断收尾后，迟到的等对焦链不能再按下快门
        focusWaitGeneration += 1
        captureWatchdog?.cancel()
        captureWatchdog = nil
        activeCaptureID = nil
        isCapturingPhoto = false
        if let device = device {
            applyFocusMode(on: device)
        }
        DispatchQueue.main.async { [weak self] in
            self?.onPhotoCaptureFailed?(message)
        }
    }

    /// 启动页结束：放开识别，并清掉启动期残留的锁定/冷却状态
    @objc private func launchDidFinish() {
        launchReleaseWork?.cancel()
        launchReleaseWork = nil
        scanLock.lock()
        launchHolding = false
        hasScanned = false
        lastScanTime = nil
        scanLock.unlock()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// 启动页是否还在显示：true 期间条码元数据、Vision 码、车架号 OCR 三条通道全部静默。
    /// 结束信号由 RootView 在启动页淡出完成后发出（ScanLaunchGate 通知），另有 4 秒兜底，
    /// 保证不会出现"启动页过了还扫不动"。
    private var launchHolding = !ScanLaunchGate.shared.finished
    private var launchReleaseWork: DispatchWorkItem?

    /// 所有 startRunning / stopRunning 都走 sessionQueue：
    /// AVFoundation 不允许在多个线程上同时启停同一个 Session，否则可能直接崩溃
    private func startSessionIfNeeded() {
        wantsSessionRunning = true
        // 模块闸：切走扫码模块后任何路径（回前台/resetScan/预设变更等）
        // 都不能把相机启动起来；意图先记下，切回时 tabChanged 再真正启动。
        // 队列里再查一次，堵住入队后才切走的竞态。
        guard ScannerModuleGate.shared.isActive else { return }
        sessionQueue.async { [weak self] in
            guard let self, let session = self.captureSession, !session.isRunning,
                  self.wantsSessionRunning, ScannerModuleGate.shared.isActive else { return }
            session.startRunning()
        }
    }

    /// 识别结果投递到 SwiftUI 前最后一道闸：识别在后台通道命中、回调
    /// 还没跑到主线程时用户切走了模块，就丢弃这条结果（不入库/不复制/
    /// 不拍照），同时解锁识别，免得切回来扫码锁死。
    private func deliverScan(_ value: String, _ name: String, generation: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard ScannerModuleGate.shared.isCurrent(generation) else {
                self.scanLock.lock()
                self.hasScanned = false
                self.lastScanTime = nil
                self.scanLock.unlock()
                self.pendingVIN = nil
                self.pendingVINCount = 0
                // 已经切回来了（代次变了但模块激活）：相机刚才没启动，补启动
                if ScannerModuleGate.shared.isActive {
                    self.startSessionIfNeeded()
                }
                return
            }
            self.onScan?(value, name)
        }
    }

    private func stopSessionIfNeeded() {
        wantsSessionRunning = false
        sessionQueue.async { [weak self] in
            guard let self, let session = self.captureSession, session.isRunning else { return }
            session.stopRunning()
        }
    }

    /// 仓储工作台页签切换：离开扫码页签停相机（不占 VWMS 扫码），回来恢复
    @objc private func workHubTabChanged(_ notification: Notification) {
        let active = (notification.userInfo?["index"] as? Int) == 1
        if active {
            if pendingCameraSetup {
                pendingCameraSetup = false
                checkPermission()
            } else {
                scanLock.lock(); let shouldStart = !hasScanned; scanLock.unlock()
                if shouldStart { startSessionIfNeeded() }
            }
        } else {
            pendingVIN = nil
            pendingVINCount = 0
            // 拍照进行中切走：立刻按失败收尾解锁，不等看门狗，
            // 也不让等对焦链在别的模块里按下快门（代次已作废）
            if isCapturingPhoto {
                failPendingCapture(message: "已切换模块，拍照未完成，请重试")
            }
            if desiredTorchOn { setTorch(on: false) }
            stopSessionIfNeeded()
        }
    }

    /// 内存警告：立即停相机+关灯释放帧缓冲（jetsam 前降内存）；
    /// 拍照进行中按失败收尾解锁。1 秒后若仍在扫码模块且此前
    /// 相机在运行、未处于扫码锁定，自动恢复取景，用户不用重进。
    @objc private func workHubMemoryWarning() {
        let wasRunning = wantsSessionRunning
        if isCapturingPhoto {
            failPendingCapture(message: "内存不足，拍照未完成，请重试")
        }
        if desiredTorchOn { setTorch(on: false) }
        stopSessionIfNeeded()
        guard wasRunning else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, ScannerModuleGate.shared.isActive else { return }
            self.scanLock.lock()
            let shouldStart = !self.hasScanned
            self.scanLock.unlock()
            if shouldStart { self.startSessionIfNeeded() }
        }
    }

    @objc private func appDidEnterBackground() {
        stopSessionIfNeeded()
        setTorch(on: false)
    }

    @objc private func appWillEnterForeground() {
        scanLock.lock()
        let shouldStart = !hasScanned
        scanLock.unlock()

        if shouldStart {
            startSessionIfNeeded()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 不要在这里解锁识别：拍照后弹方向选择/提示框都会让页面重新出现，
        // 无条件清 hasScanned 会让同一个码再触发一次、连拍两张，后拍的顶掉预览
        // （Ws 2026-12-17 反馈两声快门）。解锁只走 resetScan() 显式调用。
        pendingVIN = nil
        pendingVINCount = 0
        // 预览暂停期间页面重新出现（弹层关闭等）不要擅自重启取景：
        // wantsSessionRunning 为 false 时保持停，恢复只走 resetScan()
        if wantsSessionRunning {
            startSessionIfNeeded()
            sessionQueue.async { [weak self] in
                guard let self, let session = self.captureSession, session.isRunning else { return }
                // Session 重启会把灯关掉，用户此前开着灯则补回来
                if self.desiredTorchOn {
                    self.setTorch(on: true)
                }
            }
        }
    }

    /// 手动拍照时调用：暂停扫码识别，但相机继续运行（拍照需要 Session 处于运行状态）。
    /// 与 pauseCapture 的区别：后者停掉取景，用于预览期间省电；前者只锁定识别标记。
    func pauseScanning() {
        scanLock.lock()
        hasScanned = true
        scanLock.unlock()
    }

    // MARK: - 暂停取景（用于照片预览期间省电、降温）
    func pauseCapture() {
        // 停掉 Session 时系统会强制把手电筒关掉，这里同步状态并通知 UI，
        // 否则按钮会一直停留在“关闭”字样，而灯其实已经灭了
        if desiredTorchOn {
            setTorch(on: false)
        }
        stopSessionIfNeeded()
    }

    func resetScan() {
        scanLock.lock()
        hasScanned = false
        scanLock.unlock()
        // 清掉 OCR 两帧确认的残留：不清的话上一辆车读到的第一帧会算进
        // 下一次扫描，两帧确认就退化成单帧放行
        pendingVIN = nil
        pendingVINCount = 0
        // 兜底：不管上一次拍照的对焦有没有恢复，这里都回到连续自动对焦，
        // 否则单次对焦 / 锁定一旦残留，下一辆车再怎么对都不会动，看起来就是“自动对焦坏了”
        if let device = device {
            applyFocusMode(on: device)
        }
        startSessionIfNeeded()
    }

    func updateSessionPreset() {
        guard let session = captureSession else { return }
        let newPreset = SettingsManager.shared.photoQuality.sessionPreset
        guard session.sessionPreset != newPreset else { return }
        guard session.canSetSessionPreset(newPreset) else { return }

        sessionQueue.async { [weak self] in
            session.stopRunning()
            session.beginConfiguration()
            session.sessionPreset = newPreset
            session.commitConfiguration()
            // 预设改变后同一台设备支持的码制会变（低分辨率流往往不支持 GS1 DataBar 等），
            // 必须重算交集，否则会残留无效类型导致整批码制设置失败
            if let metadata = session.outputs.compactMap({ $0 as? AVCaptureMetadataOutput }).first,
               let self = self {
                let supported = metadata.availableMetadataObjectTypes
                metadata.metadataObjectTypes = self.allSymbologies.filter { supported.contains($0) }
            }
            self?.updateMaxPhotoDimensions()
            self?.scanLock.lock()
            let shouldStart = !(self?.hasScanned ?? true)
            self?.scanLock.unlock()
            if shouldStart {
                self?.wantsSessionRunning = true
                if ScannerModuleGate.shared.isActive {
                    session.startRunning()
                }
            }
        }
    }

    // MARK: - 重新初始化（启动失败兜底）
    func restartCamera() {
        guard ScannerModuleGate.shared.isActive else {
            pendingCameraSetup = true
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            if captureSession == nil {
                setupCamera()
            } else if let session = captureSession, !session.isRunning {
                startSessionIfNeeded()
            }
        default:
            checkPermission()
        }
    }

    // MARK: - 连续变焦（和系统相机一样的绝对倍率）
    /// 设置绝对倍率：0.5x~12x。switchLens = false 时只在当前镜头上做数码变焦
    /// （拖动过程中用，避免频繁切换设备卡顿），松手时再传 true 跨镜头切换。
    func setZoom(_ target: CGFloat, switchLens: Bool = true) {
        guard let currentDevice = device else { return }
        let desired = min(max(target, 0.5), 30)
        let baseZoom = lensZoom(for: currentDevice)

        if switchLens, let lens = lensFor(absolute: desired), lens.device != currentDevice {
            switchCamera(to: lens.device) { [weak self] applied in
                guard let self else { return }
                let base = self.lensZoom(for: applied)
                self.absoluteZoom = desired
                self.applyZoom(desired / base, on: applied, smooth: true)
                self.applyFocusMode(on: applied)
                DispatchQueue.main.async {
                    self.currentRearIndex = self.rearLenses.firstIndex { $0.device == applied } ?? self.currentRearIndex
                    self.onLensesChanged?(self.rearLenses.map { $0.title }, self.currentRearIndex)
                    self.onZoomChanged?(self.absoluteZoom)
                }
            }
            return
        }

        absoluteZoom = desired
        applyZoom(desired / baseZoom, on: currentDevice, smooth: switchLens)
        notifyZoom()
    }

    private func notifyZoom() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.onZoomChanged?(self.absoluteZoom)
        }
    }

    /// 某个设备对应的绝对倍率（0.5 / 1 / 3 …），不在列表里按广角算
    private func lensZoom(for device: AVCaptureDevice?) -> CGFloat {
        guard let device else { return 1 }
        return rearLenses.first { $0.device == device }?.zoom ?? 1
    }

    /// 目标倍率应该用哪颗镜头：取不超过目标的最高档
    private func lensFor(absolute: CGFloat) -> (title: String, device: AVCaptureDevice, zoom: CGFloat)? {
        guard !rearLenses.isEmpty else { return nil }
        return rearLenses.last { $0.zoom <= absolute + 0.001 } ?? rearLenses.first
    }

    // MARK: - 镜头切换（后置多档）
    /// 重建相机输入：移除旧 input → 添加新 input → 重新求可用码制交集
    /// completion 在会话配置完成后回调，参数为真正生效的设备（失败时可能是回滚的原设备）
    private func switchCamera(to newDevice: AVCaptureDevice, completion: ((AVCaptureDevice) -> Void)? = nil) {
        sessionQueue.async { [weak self] in
            guard let self = self, let session = self.captureSession else { return }
            let previousDevice = self.device

            session.beginConfiguration()
            if let oldInput = self.currentVideoInput {
                session.removeInput(oldInput)
                self.currentVideoInput = nil
            }

            var applied = false
            do {
                let input = try AVCaptureDeviceInput(device: newDevice)
                if session.canAddInput(input) {
                    session.addInput(input)
                    self.currentVideoInput = input
                    applied = true
                }
            } catch {
                dlog("切换镜头失败: \(error.localizedDescription)")
            }

            // 新镜头加不进去时回滚到原设备，避免出现黑屏
            if !applied, let previous = previousDevice,
               let fallback = try? AVCaptureDeviceInput(device: previous),
               session.canAddInput(fallback) {
                session.addInput(fallback)
                self.currentVideoInput = fallback
            }

            // 换设备后支持的码制可能变化（前置常缺一维码），重新求交集
            if let metadata = session.outputs.compactMap({ $0 as? AVCaptureMetadataOutput }).first {
                let supported = metadata.availableMetadataObjectTypes
                metadata.metadataObjectTypes = self.allSymbologies.filter { supported.contains($0) }
            }
            session.commitConfiguration()

            if applied {
                self.device = newDevice
                self.updateMaxPhotoDimensions()
                // 换镜头不解锁识别：方向未选/预览未关时切镜头若清掉 hasScanned，
                // 同一个码会再触发一次、重复入库。解锁只走 resetScan()
                // 换镜头后统一回到 1x 变焦，避免上一颗镜头的放大倍数残留
                self.applyZoom(1.0, on: newDevice)
                // 换了镜头后沿用当前对焦方式（手动焦距保持不变）
                self.applyFocusMode(on: newDevice)
                // 新镜头的手电筒默认是关的，按用户意图补开；不支持则把 UI 同步为关
                if self.desiredTorchOn {
                    if !self.setTorch(on: true) {
                        self.desiredTorchOn = false
                        NotificationCenter.default.post(name: Self.torchStateDidChangeNotification, object: nil, userInfo: ["isOn": false])
                    }
                } else {
                    NotificationCenter.default.post(name: Self.torchStateDidChangeNotification, object: nil, userInfo: ["isOn": false])
                }
            }

            DispatchQueue.main.async {
                self.onLensesChanged?(self.rearLenses.map { $0.title }, self.currentRearIndex)
            }
            completion?(self.device ?? newDevice)
        }
    }

    // MARK: - 手动对焦
    /// 切换对焦方式：true = 锁定手动焦距，false = 回到连续自动对焦
    func setManualFocus(enabled: Bool) {
        guard let device = device else { return }
        if enabled && !device.isLockingFocusWithCustomLensPositionSupported {
            // 设备不支持自定义焦距，保持自动，避免 UI 状态与实际不符
            isManualFocus = false
            applyFocusMode(on: device)
            return
        }
        isManualFocus = enabled
        applyFocusMode(on: device)
    }

    /// 滑杆拖动：0 = 最近 … 1 = 无穷远
    func setManualFocusPosition(_ position: Float) {
        manualFocusPosition = min(max(position, 0), 1)
        guard isManualFocus, let device = device,
              device.isLockingFocusWithCustomLensPositionSupported else { return }
        // 60ms 去抖：拖动会连续触发，避免高频 lockForConfiguration 卡顿
        focusApplyWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self, weak device] in
            guard let self = self, let device = device else { return }
            do {
                try device.lockForConfiguration()
                device.setFocusModeLocked(lensPosition: self.manualFocusPosition, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}
        }
        focusApplyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: work)
    }

    private func applyFocusMode(on device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            if isManualFocus, device.isLockingFocusWithCustomLensPositionSupported {
                device.setFocusModeLocked(lensPosition: manualFocusPosition, completionHandler: nil)
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            // 连续自动曝光：条码黑条与白底反差是解码前提，曝光漂移会直接把条码“糊”掉
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            // 点按对焦留下的对焦点/曝光点一并回中心：只恢复模式不恢复点，
            // 曝光会一直按上次点按的位置算，换个场景画面就偏亮/偏暗
            if !isManualFocus {
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
            }
            device.unlockForConfiguration()
        } catch {
            dlog("设置对焦模式失败: \(error.localizedDescription)")
        }
    }

    /// 设置数码变焦。smooth = true 时用系统相机那种平滑推进（ramp），
    /// 档位切换、点选倍率走这条；拖动过程用即时值，跟手。
    private func applyZoom(_ factor: CGFloat, on device: AVCaptureDevice, smooth: Bool = false) {
        do {
            try device.lockForConfiguration()
            let maxZoom = min(device.activeFormat.videoMaxZoomFactor, 30)
            let minZoom = device.minAvailableVideoZoomFactor
            let target = min(max(factor, minZoom), maxZoom)
            if smooth {
                device.cancelVideoZoomRamp()
                device.ramp(toVideoZoomFactor: target, withRate: 10)
            } else {
                device.cancelVideoZoomRamp()
                device.videoZoomFactor = target
            }
            device.unlockForConfiguration()
        } catch {
            dlog("设置变焦失败: \(error.localizedDescription)")
        }
    }

    // MARK: - 手电筒控制（只有手动开关，没有自动模式）
    /// 底部手电筒按钮：点一下开/关
    func toggleTorch() -> Bool {
        guard let device = device, device.hasTorch else { return false }
        let newOn = device.torchMode == .off
        return setTorch(on: newOn)
    }

    @discardableResult
    func setTorch(on: Bool) -> Bool {
        guard let device = device, device.hasTorch else { return false }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            device.torchMode = on ? .on : .off
            if on {
                try device.setTorchModeOn(level: 1.0)
            }
            // 以设备真实状态回传，避免 UI 与硬件不一致
            let actualOn = device.torchMode != .off
            desiredTorchOn = actualOn
            NotificationCenter.default.post(name: Self.torchStateDidChangeNotification, object: nil, userInfo: ["isOn": actualOn])
            return true
        } catch {
            return false
        }
    }

    // MARK: - 权限检查
    private func checkPermission() {
        // 切走模块时不启动相机、也不弹权限框；切回时 tabChanged 补走
        guard ScannerModuleGate.shared.isActive else {
            pendingCameraSetup = true
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.setupCamera() }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    // 等用户点权限期间切走了模块：结果先记下，切回再处理
                    guard ScannerModuleGate.shared.isActive else {
                        self.pendingCameraSetup = true
                        return
                    }
                    granted ? self.setupCamera() : self.showPermissionAlert()
                }
            }
        default:
            showPermissionAlert()
        }
    }

    // MARK: - 相机设置
    /// 相机配置全部放到 sessionQueue 上做：设备枚举、输入输出装配、startRunning 都可能耗时，
    /// 放在主线程会让启动画面卡住（表现就是一直白屏）。主线程只负责建预览层和回调 UI。
    private func setupCamera() {
        guard ScannerModuleGate.shared.isActive else {
            pendingCameraSetup = true
            return
        }
        // 同步防重入：标记在调用当下就置位，第二次调用（连点重启/
        // 权限回调与启动兜底撞车）直接返回，不排队建第二个会话
        setupLock.lock()
        if isSettingUpCamera {
            setupLock.unlock()
            return
        }
        isSettingUpCamera = true
        setupLock.unlock()
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            defer {
                self.setupLock.lock()
                self.isSettingUpCamera = false
                self.setupLock.unlock()
            }
            // 入队后切走了模块：不建会话，切回时补走
            guard ScannerModuleGate.shared.isActive else {
                DispatchQueue.main.async { self.pendingCameraSetup = true }
                return
            }
            // 重建前先停旧会话并摘掉旧预览层，避免两个会话同时占相机、
            // 旧预览层残留在新层下面
            if let old = self.captureSession {
                if old.isRunning { old.stopRunning() }
                self.captureSession = nil
                self.photoOutput = nil
                self.videoDataOutput = nil
                self.currentVideoInput = nil
                DispatchQueue.main.async { [weak self] in
                    self?.previewLayer?.removeFromSuperlayer()
                    self?.previewLayer = nil
                }
            }

            let session = AVCaptureSession()
            // 能力判断：并非所有设备都支持 .photo 预设，直接赋值会抛异常
            let preset = SettingsManager.shared.photoQuality.sessionPreset
            if session.canSetSessionPreset(preset) {
                session.sessionPreset = preset
            }

            // 后置镜头组：按设备真实拥有的镜头动态生成 0.5x / 1x / 2x / 3x
            let rear = self.discoverRearLenses()
            guard let defaultLens = rear.first(where: { abs($0.zoom - 1) < 0.01 }) ?? rear.first else {
                self.showError("无法访问后置摄像头")
                return
            }
            self.rearLenses = rear

            do {
                let input = try AVCaptureDeviceInput(device: defaultLens.device)
                guard session.canAddInput(input) else {
                    self.showError("无法添加相机输入")
                    return
                }
                session.addInput(input)
                self.currentVideoInput = input
            } catch {
                self.showError("相机初始化失败: \(error.localizedDescription)")
                return
            }

            let metadataOutput = AVCaptureMetadataOutput()
            guard session.canAddOutput(metadataOutput) else {
                self.showError("无法添加扫码输出")
                return
            }
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: self.videoQueue)
            // 只启用当前设备 + 当前分辨率预设下真正支持的码制，
            // 直接整体赋值会导致一维码识别能力静默失效
            let supported = metadataOutput.availableMetadataObjectTypes
            metadataOutput.metadataObjectTypes = self.allSymbologies.filter { supported.contains($0) }

            // 视频帧输出：给 Vision 兜底识别用（一维码识别率明显高于纯元数据输出）
            let videoDataOutput = AVCaptureVideoDataOutput()
            videoDataOutput.alwaysDiscardsLateVideoFrames = true
            // 只给 Vision 用，不需要原始全分辨率（.photo 预设下是 4032×3024，每帧 20MB+，
            // 30fps 光是内存带宽就非常费电）。1280×960 对框内识别足够。
            videoDataOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange),
                kCVPixelBufferWidthKey as String: 1280,
                kCVPixelBufferHeightKey as String: 960
            ]
            if session.canAddOutput(videoDataOutput) {
                session.addOutput(videoDataOutput)
                videoDataOutput.setSampleBufferDelegate(self, queue: self.frameQueue)
                // 竖屏取景：把帧旋转到正向，否则 Vision 会在横向坐标系里找码
                if let connection = videoDataOutput.connection(with: .video),
                   connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
                self.videoDataOutput = videoDataOutput
            }

            let photoOutput = AVCapturePhotoOutput()
            guard session.canAddOutput(photoOutput) else {
                self.showError("无法添加照片输出")
                return
            }
            session.addOutput(photoOutput)
            self.photoOutput = photoOutput

            self.device = defaultLens.device
            self.updateMaxPhotoDimensions()
            self.currentRearIndex = rear.firstIndex(where: { $0.device == defaultLens.device }) ?? 0
            self.captureSession = session

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                let layer = AVCaptureVideoPreviewLayer(session: session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.bounds
                layer.backgroundColor = UIColor.black.cgColor
                self.view.layer.insertSublayer(layer, at: 0)
                self.previewLayer = layer
                self.refreshMetadataScanRect()

                // 初始化对焦/曝光基线：连续自动对焦 + 连续自动曝光，中心区域优先
                self.applyFocusMode(on: defaultLens.device)
                self.addTapToFocus()

                // 告诉 UI：当前设备支持哪些档位
                self.absoluteZoom = self.rearLenses.indices.contains(self.currentRearIndex)
                    ? self.rearLenses[self.currentRearIndex].zoom : 1
                self.onLensesChanged?(self.rearLenses.map { $0.title }, self.currentRearIndex)
                self.onZoomChanged?(self.absoluteZoom)
            }

            self.wantsSessionRunning = true
            // 建会话期间切走了模块：会话留着但不启动，切回时 tabChanged 启动
            if ScannerModuleGate.shared.isActive {
                session.startRunning()
            }
        }
    }

    /// 枚举后置摄像头，用「相对广角的视野比」换算成 0.5x / 1x / 2x / 3x 档位。
    /// 这样不依赖机型硬编码，iPhone 13/15/16 各代超广角、长焦倍率都能得到正确标签。
    private func discoverRearLenses() -> [(title: String, device: AVCaptureDevice, zoom: CGFloat)] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera],
            mediaType: .video,
            position: .back
        )
        let devices = discovery.devices
        guard let wide = devices.first(where: { $0.deviceType == .builtInWideAngleCamera }) else {
            // 兜底：老设备只有广角一颗
            if let single = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
                return [("1x", single, 1.0)]
            }
            return []
        }

        let wideFOV = Double(wide.activeFormat.videoFieldOfView)
        var result: [(title: String, device: AVCaptureDevice, zoom: CGFloat)] = []
        for device in devices {
            let fov = Double(max(device.activeFormat.videoFieldOfView, 1))
            let rawZoom = wideFOV / fov
            let rounded = max(0.5, (rawZoom * 2).rounded() / 2)
            let title: String
            if abs(rounded - 1) < 0.01 {
                title = "1x"
            } else if rounded < 1 {
                title = String(format: "%.1fx", rounded)
            } else {
                title = String(format: "%.0fx", rounded)
            }
            result.append((title, device, CGFloat(rounded)))
        }
        return result.sorted { $0.zoom < $1.zoom }
    }

    // MARK: - 视频帧回调：Vision 兜底识别（一维码优先）
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output === videoDataOutput else { return }

        // 启动页期间 / 正在处理一次识别 / 还在冷却期，就跳过这一帧
        scanLock.lock()
        let holding = launchHolding
        let busy = hasScanned
        let cooling = lastScanTime.map { Date().timeIntervalSince($0) < scanCooldown } ?? false
        scanLock.unlock()
        if holding || busy || cooling { return }

        let now = Date()
        if now.timeIntervalSince(lastVisionDate) < visionInterval { return }
        lastVisionDate = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // 只切取景框内那一块：框外像素根本不进入识别，取景框没算出来就整帧不识别
        guard let frame = croppedFrame(pixelBuffer) else { return }

        let request = VNDetectBarcodesRequest()
        let handler = VNImageRequestHandler(cgImage: frame, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return
        }

        guard let observations = request.results, !observations.isEmpty else {
            scheduleVINRecognition(frame: frame)
            return
        }

        // 一维码优先，其次取置信度最高、码面面积最大的
        let candidates = observations.compactMap { obs -> (VNBarcodeObservation, String)? in
            guard let value = obs.payloadStringValue, !value.isEmpty else { return nil }
            if obs.confidence < 0.3 { return nil }
            return (obs, value)
        }
        let allowed = candidates.filter { self.passesRecognitionFilter($0.1) }
        guard let best = allowed.sorted(by: { a, b in
            let a1D = self.isOneDimensional(a.0.symbology)
            let b1D = self.isOneDimensional(b.0.symbology)
            if a1D != b1D { return a1D }
            return a.0.boundingBox.width * a.0.boundingBox.height > b.0.boundingBox.width * b.0.boundingBox.height
        }).first else {
            // 画面里的码被识别规则挡掉了，继续找车架号钢印
            scheduleVINRecognition(frame: frame)
            return
        }

        scanLock.lock()
        if hasScanned {
            scanLock.unlock()
            return
        }
        hasScanned = true
        lastScanTime = Date()
        scanLock.unlock()

        let name = CodeSymbologyName.vision(best.0.symbology)
        deliverScan(best.1, name, generation: ScannerModuleGate.shared.generation)
    }

    /// 识别范围过滤：开关关闭时只放行 L 开头的 17 位车架号（L 是国产车 VIN 的 WMI 首位）
    private func passesRecognitionFilter(_ text: String) -> Bool {
        if recognizeAnyCode { return true }
        guard let vin = ScanRecord.vinInText(text) else { return false }
        return vin.hasPrefix("L")
    }

    // MARK: - 车架号自动识别
    private func scheduleVINRecognition(frame: CGImage) {
        let now = Date()
        if vinBusy || now.timeIntervalSince(lastVINDate) < vinInterval { return }
        lastVINDate = now
        vinBusy = true
        let generation = ScannerModuleGate.shared.generation

        // frame 已经是取景框内那一块（框外像素在切帧时就丢掉了），体积只有整帧的 1/10 左右
        vinQueue.async { [weak self] in
            guard let self else { return }
            let match = self.recognizeVIN(in: frame)
            DispatchQueue.main.async {
                self.vinBusy = false
                // OCR 跑完时已切走模块（或切走又切回）：这帧结果作废，
                // 不入库/不复制/不拍照，两帧确认计数一并清掉
                guard ScannerModuleGate.shared.isCurrent(generation) else {
                    self.pendingVIN = nil
                    self.pendingVINCount = 0
                    return
                }
                if let match {
                    self.handleVINMatch(match)
                } else {
                    self.pendingVIN = nil
                    self.pendingVINCount = 0
                }
            }
        }
    }

    /// 框内画面（已裁好）上跑一次文字识别：一次把三个方向都试了（钢印常常竖排），
    /// 方向按常见程度排（横排 .up 最先），校验位对得上就停，不用等下一轮。
    /// 原来是 .fast 一认到就直接返回，低分误读会抢占本该认对的号（fast 认错一个
    /// 字符、校验位就对不上，之后要连续两次读到同一个错号才放行，常常就一直认不出来）；
    /// 现在：fast 三个方向都试、只认高分（score ≥ 16，校验位正确）才立即返回，
    /// 否则再补 accurate 三个方向，取分数最高的一条。
    private func recognizeVIN(in scanImage: CGImage) -> (vin: String, score: Int)? {
        let orientations: [CGImagePropertyOrientation] = [.up, .right, .left]
        // fast 与 accurate 分开记最好结果：accurate 复检读到不同的号时，
        // fast 的高分不能再把复检结果覆盖掉（旧实现 best 先被复检写入、
        // 紧接着又被同轮 fast 高分盖回去，复检等于白做）
        var bestFast: (vin: String, score: Int)?
        var bestAccurate: (vin: String, score: Int)?
        func considerFast(_ match: (vin: String, score: Int)) {
            if bestFast == nil || match.score > bestFast!.score { bestFast = match }
        }
        func considerAccurate(_ match: (vin: String, score: Int)) {
            if bestAccurate == nil || match.score > bestAccurate!.score { bestAccurate = match }
        }
        // 先走 .fast：钢印字大、笔画实，fast 大多能认出来，速度是 accurate 的 3~5 倍
        for orientation in orientations {
            guard let fast = runVINOCR(on: scanImage, orientation: orientation, level: .fast) else { continue }
            if fast.score >= 16 {
                // 校验位对得上也可能是认错两位互相抵消（2026-12-17 实测：
                // 标签 LSJEM4095TK077874 被 fast 读成 LSJEM4096TK0T1874，
                // 校验位居然也对）。高分结果必须再用 accurate 同方向复核：
                // 复核读到不同的号就以复核为准、丢弃这条 fast，
                // 复核分不够高则继续走下面的 accurate 全方向流程，读不到才用 fast。
                if let verify = runVINOCR(on: scanImage, orientation: orientation, level: .accurate) {
                    if verify.vin == fast.vin { return fast }
                    considerAccurate(verify)
                    if verify.score >= 16 { return verify }
                    continue
                }
                return fast
            }
            considerFast(fast)
        }
        // fast 只认到低分号，或复检与 fast 不一致，补 accurate 全方向再比
        for orientation in orientations {
            if let accurate = runVINOCR(on: scanImage, orientation: orientation, level: .accurate) {
                considerAccurate(accurate)
            }
        }
        // 两边读到不同的号时以 accurate 为准（哪怕分低一些）：
        // fast 的高分可能正是认错两位、校验位互相抵消的那种
        if let bestAccurate {
            if let bestFast, bestFast.vin == bestAccurate.vin {
                return bestFast.score >= bestAccurate.score ? bestFast : bestAccurate
            }
            return bestAccurate
        }
        return bestFast
    }

    private func runVINOCR(
        on image: CGImage,
        orientation: CGImagePropertyOrientation,
        level: VNRequestTextRecognitionLevel
    ) -> (vin: String, score: Int)? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        let handler = VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:])
        guard (try? handler.perform([request])) != nil, let results = request.results else { return nil }

        var best: (vin: String, score: Int)?
        var joined = ""
        for observation in results {
            for candidate in observation.topCandidates(3) {
                if let match = VINOCR.bestMatch(in: candidate.string),
                   best == nil || match.score > best!.score {
                    best = (match.vin, match.score)
                }
            }
            if let line = observation.topCandidates(1).first?.string {
                joined += line
            }
        }
        // 反光把钢印切成两段时，单行读不全，拼接后再找一次
        if let match = VINOCR.bestMatch(in: joined), best == nil || match.score > best!.score {
            best = (match.vin, match.score)
        }
        return best
    }

    private func handleVINMatch(_ match: (vin: String, score: Int)) {
        guard ScannerModuleGate.shared.isActive else {
            pendingVIN = nil
            pendingVINCount = 0
            return
        }
        // 只认 L 开头的车架号时，其他 VIN 静默忽略
        if !recognizeAnyCode && !match.vin.hasPrefix("L") { return }
        scanLock.lock()
        let holding = launchHolding
        let busy = hasScanned
        let cooling = lastScanTime.map { Date().timeIntervalSince($0) < scanCooldown } ?? false
        scanLock.unlock()
        if holding || busy || cooling { return }

        // OCR 通道一律要求连续两帧读到同一个号才出结果（条码通道不受影响，
        // 仍是即时出结果）。原来校验位对得上就单帧放行，但认错两位时校验位
        // 可能互相抵消仍然对得上（2026-12-17 标签误读实测），单帧不可靠。
        // 两帧确认也给条码通道留出抢先解码的机会：有条码时以条码为准。
        if pendingVIN == match.vin {
            pendingVINCount += 1
        } else {
            pendingVIN = match.vin
            pendingVINCount = 1
        }
        guard pendingVINCount >= 2 else { return }

        scanLock.lock()
        guard !hasScanned else {
            scanLock.unlock()
            return
        }
        hasScanned = true
        lastScanTime = Date()
        scanLock.unlock()

        pendingVIN = nil
        pendingVINCount = 0
        deliverScan(match.vin, "车架号·钢印OCR", generation: ScannerModuleGate.shared.generation)
    }

    /// 是否为一维（条形）码
    private func isOneDimensional(_ symbology: VNBarcodeSymbology) -> Bool {
        let raw = symbology.rawValue
        // 二维码的 Vision 标识里带这些关键字，其余按一维码处理
        let twoD = ["QR", "DataMatrix", "PDF417", "Aztec", "MicroQR", "MicroPDF"]
        return !twoD.contains { raw.contains($0) }
    }

    // MARK: - 扫码回调
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        scanLock.lock()
        defer { scanLock.unlock() }

        guard !hasScanned, !launchHolding else { return }

        // 冷却时间检查：两次扫描间隔至少 1.5 秒
        if let lastTime = lastScanTime, Date().timeIntervalSince(lastTime) < scanCooldown {
            return
        }

        // 遍历全部码：画面里常同时有多个码（框外一个、框内一个），
        // 只看第一个时框外/被过滤的码会把框内真正要扫的码一直挡住
        guard let region = scanRegionInView else { return }
        var matched: (object: AVMetadataMachineReadableCodeObject, value: String)?
        for case let object as AVMetadataMachineReadableCodeObject in metadataObjects {
            guard let value = object.stringValue, !value.isEmpty else { continue }
            // 只在取景框内识别：码面中心落在框外一律当没看到；框还没就绪时也不识别
            if let layer = previewLayer, let transformed = layer.transformedMetadataObject(for: object) {
                let center = CGPoint(x: transformed.bounds.midX, y: transformed.bounds.midY)
                guard region.contains(center) else { continue }
            } else if let rect = metadataScanRect {
                let center = CGPoint(x: object.bounds.midX, y: object.bounds.midY)
                guard rect.contains(center) else { continue }
            } else {
                continue
            }
            // 识别范围不符：当作没有识别到，继续看下一个码，不锁定、不回调
            guard passesRecognitionFilter(value) else { continue }
            matched = (object, value)
            break
        }
        guard let (object, value) = matched else { return }

        hasScanned = true
        lastScanTime = Date()

        let name = CodeSymbologyName.metadata(object.type)
        // 回调本身在 videoQueue 上，回到主线程再交给 SwiftUI（过模块闸）
        deliverScan(value, name, generation: ScannerModuleGate.shared.generation)
    }

    // MARK: - 拍照（扫描后自动调用，生成预览图）
    func capturePhoto(watermarkContent: String? = nil) {
        // 忙时也必须回调失败：旧实现直接 return，调用方已把用途设成
        // 在拍状态却永远等不到结果，扫码锁死只能杀 App
        guard !isCapturingPhoto else {
            DispatchQueue.main.async { [weak self] in
                self?.onPhotoCaptureFailed?("上一张照片还在处理，请稍后重试")
            }
            return
        }
        guard ScannerModuleGate.shared.isActive else {
            DispatchQueue.main.async { [weak self] in
                self?.onPhotoCaptureFailed?("已切换模块，拍照未完成，请重试")
            }
            return
        }
        guard let photoOutput = photoOutput else {
            DispatchQueue.main.async { [weak self] in
                self?.onPhotoCaptureFailed?("相机尚未就绪，请稍后重试")
            }
            return
        }

        // 不手动播快门声：系统拍照本身会响一声，手动再播就是两声

        isCapturingPhoto = true
        self.pendingWatermarkContent = watermarkContent
        // 超时看门狗：等对焦最多 1.5 秒 + 夜间多帧融合几秒，10 秒还没回调
        // 基本就是会话中断/系统没给结果，强制按失败收尾，别把界面锁死
        captureWatchdog?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isCapturingPhoto else { return }
            self.failPendingCapture(message: "拍照超时，请重试")
        }
        captureWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: watchdog)

        // 识别到车架号那一刻镜头往往还在追焦（连续自动对焦 + 手刚举稳），
        // 立刻拍就是糊的。先对扫码框中心单次对焦（钢印字小、反差低，连续自动
        // 对焦常常对到背景上），再等镜头停稳再拍；手动对焦锁定了就不用等。
        // 刚触发对焦时 isAdjustingFocus 可能还没置位，先等 0.15 秒再开始轮询，
        // 避免镜头还没动就直接拍。
        focusWaitGeneration += 1
        let generation = focusWaitGeneration
        // 隔着车窗玻璃拍标签时自动对焦要找更久（反光 / 水珠会干扰），
        // 最多等 1.5 秒，给镜头留够时间对上标签（2.10.1 逻辑，Ws 要求恢复）
        let deadline = Date().addingTimeInterval(1.5)
        if !isManualFocus {
            focusOnScanCenter()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.waitForFocusThenCapture(photoOutput: photoOutput, generation: generation, deadline: deadline)
            }
        } else {
            waitForFocusThenCapture(photoOutput: photoOutput, generation: generation, deadline: deadline)
        }
    }

    /// 拍照前对扫码框中心单次对焦：钢印字小、反差低，连续自动对焦常常对到背景上，
    /// 等 isAdjustingFocus 停稳也未必是对在车架号上。手动对焦模式下不改动（用户已锁焦）。
    private func focusOnScanCenter() {
        guard !isManualFocus, let device = device, let previewLayer = previewLayer else { return }
        if let tapPoint = lastTapFocusPoint, let tapTime = lastTapFocusTime,
           Date().timeIntervalSince(tapTime) < 5 {
            applyFocusAndExposure(device: device, point: tapPoint)
            return
        }
        let center: CGPoint
        if let rect = scanRegionInView, !rect.isEmpty {
            center = CGPoint(x: rect.midX, y: rect.midY)
        } else {
            center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        }
        let converted = previewLayer.captureDevicePointConverted(fromLayerPoint: center)
        let focusPoint = CGPoint(
            x: min(max(converted.x, 0.05), 0.95),
            y: min(max(converted.y, 0.05), 0.95)
        )
        applyFocusAndExposure(device: device, point: focusPoint)
    }

    private func applyFocusAndExposure(device: AVCaptureDevice, point focusPoint: CGPoint) {
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = focusPoint
                device.focusMode = .autoFocus
            }
        } catch {
            dlog("拍照前对焦失败: \(error.localizedDescription)")
        }
    }

    /// 等镜头停稳再拍：每 0.1 秒看一次，对焦和曝光都停稳（或到上限）就拍。
    /// 只等对焦不等曝光时，夜里曝光还没调整完就按下快门，快门拖长手抖就糊。
    /// 新的拍照请求会让旧的等待链过期（generation 对不上就直接丢弃），不会连拍两张。
    private func waitForFocusThenCapture(photoOutput: AVCapturePhotoOutput, generation: Int, deadline: Date) {
        // 代次对不上 = 已被看门狗/中断/切模块收尾并回调过失败，直接丢弃
        guard generation == focusWaitGeneration else { return }
        guard ScannerModuleGate.shared.isActive else {
            if isCapturingPhoto {
                failPendingCapture(message: "已切换模块，拍照未完成，请重试")
            }
            return
        }
        if let device, device.isAdjustingFocus, Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.waitForFocusThenCapture(photoOutput: photoOutput, generation: generation, deadline: deadline)
            }
            return
        }
        takePhotoNow(photoOutput: photoOutput)
    }

    /// 照片分辨率：开到 4032 宽（约 1200 万像素）封顶。
    /// 以前没开高分辨率，照片被会话预设封顶（中档只有 1920×1080）不够清；
    /// 开到 4800 万像素又太慢。4032 宽拍完再按档位缩放，清晰度和速度平衡。
    /// 只能在 sessionQueue 上调用。
    private func updateMaxPhotoDimensions() {
        guard let photoOutput, let device else { return }
        if let capped = device.activeFormat.supportedMaxPhotoDimensions
            .filter({ $0.width <= 4032 })
            .max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
            photoOutput.maxPhotoDimensions = capped
        }
    }

    private func takePhotoNow(photoOutput: AVCapturePhotoOutput) {
        // 对上焦后把焦点锁住，曝光期间焦点不再漂移（隔着玻璃时连续自动对焦
        // 容易被反光 / 水珠带跑）；拍完由 didFinishProcessingPhoto 恢复连续自动对焦。
        // 手动对焦模式下不动（用户已锁焦）。
        if !isManualFocus, let device = device, device.isFocusModeSupported(.locked) {
            do {
                try device.lockForConfiguration()
                device.focusMode = .locked
                device.unlockForConfiguration()
            } catch {
                dlog("锁定对焦失败: \(error.localizedDescription)")
            }
        }
        let settings = AVCapturePhotoSettings()
        // 高质量优先：开启系统夜间多帧融合（Ws 2026-12-18 选加回这一条）
        if photoOutput.maxPhotoQualityPrioritization.rawValue >= AVCapturePhotoOutput.QualityPrioritization.quality.rawValue {
            settings.photoQualityPrioritization = .quality
        }
        // 按 4032 宽封顶的分辨率拍，再由 processPhoto 按档位缩放，缩下来反而更锐
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        // 闪光灯按设置里的模式来（自动/开/关）；无闪光灯的机型/前置镜头直接赋 .auto 会抛异常，
        // 必须先判断能力，不支持的档位就不设（保持系统默认）
        let desiredFlash: AVCaptureDevice.FlashMode
        switch SettingsManager.shared.flashMode {
        case .auto: desiredFlash = .auto
        case .on: desiredFlash = .on
        case .off: desiredFlash = .off
        }
        if photoOutput.supportedFlashModes.contains(desiredFlash) {
            settings.flashMode = desiredFlash
        }
        // 手持防抖：自动拍一张最稳的，抵消手抖造成的糊
        if photoOutput.isStillImageStabilizationSupported {
            settings.isAutoStillImageStabilizationEnabled = true
        }
        activeCaptureID = settings.uniqueID
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    // MARK: - AVCapturePhotoCaptureDelegate
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        // 看门狗/中断已收尾的过期照片直接丢弃，别弹到下一单界面上
        guard photo.resolvedSettings.uniqueID == activeCaptureID else { return }
        activeCaptureID = nil
        captureWatchdog?.cancel()
        captureWatchdog = nil
        isCapturingPhoto = false
        // 照片已拍完，对焦回到连续自动对焦，下一辆车换距离也能对上
        // （手动对焦模式下 applyFocusMode 会保持用户锁定的焦距，不会改动）
        defer {
            if let device = device {
                applyFocusMode(on: device)
            }
        }
        // 修复：拍照失败时通过回调通知 SwiftUI 恢复界面，避免永久卡在"正在生成预览..."
        if let error = error {
            dlog("拍照失败: \(error.localizedDescription)")
            DispatchQueue.main.async { [weak self] in
                self?.onPhotoCaptureFailed?("拍照失败: \(error.localizedDescription)")
            }
            return
        }

        guard let imageData = photo.fileDataRepresentation(),
              let image = UIImage(data: imageData) else {
            DispatchQueue.main.async { [weak self] in
                self?.onPhotoCaptureFailed?("照片数据处理失败，请重试")
            }
            return
        }

        // 拍摄参数诊断：EXIF 里的 ISO/快门/等效焦距 + 设备焦距位置/变焦/像素
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.intValue ?? Int(device?.iso ?? 0)
        let exposure = exif[kCGImagePropertyExifExposureTime as String] as? NSNumber
        let shutter = exposure.map { $0.doubleValue > 0 ? "1/\(Int((1 / $0.doubleValue).rounded()))s" : "-" } ?? "-"
        let focal35 = (exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.intValue ?? 0
        let lensName: String
        switch device?.deviceType {
        case .builtInUltraWideCamera: lensName = "超广角"
        case .builtInTelephotoCamera: lensName = "长焦"
        default: lensName = "主摄"
        }
        lastPhotoMetadata = photo.metadata
        lastCaptureDiagnostic = "诊断 ISO \(iso) · 快门 \(shutter) · \(lensName) \(focal35)mm · 变焦 \(String(format: "%.1f", absoluteZoom))x · 焦距位置 \(String(format: "%.2f", device?.lensPosition ?? 0)) · \(Int(image.size.width))×\(Int(image.size.height))"

        // 按“照片清晰度”档位缩放 + 锐化：保持原始宽高比，不再把画面硬拉伸成固定尺寸
        let processedImage = SettingsManager.shared.processPhoto(image)
        lastProcessedJPEG = processedImage.jpegData(compressionQuality: 0.94)

        let watermarkedImage = watermarked(processedImage, content: pendingWatermarkContent, direction: nil)

        // 将带水印的照片传回 SwiftUI 进行预览
        DispatchQueue.main.async { [weak self] in
            self?.onPhotoCaptured?(watermarkedImage)
        }
    }

    /// 拍照彻底结束：processing 没回调但这里带了错误（中断等）时按失败收尾；
    /// processing 已正常处理过的 activeCaptureID 已清空，这里直接忽略，不重复回调
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        guard resolvedSettings.uniqueID == activeCaptureID else { return }
        if let error = error {
            failPendingCapture(message: "拍照失败: \(error.localizedDescription)")
        }
        // 无错误又没走 processing 的极端情况交给看门狗收尾
    }

    // MARK: - 添加水印（时间 + 扫码内容 + 可选位置信息）
    /// 生成带水印的照片。direction 传入「入库 / 出库 / 移库 / 电检 / 维护」时，
    /// 水印里会多出一行项目名，照片本身就是这次操作的凭证
    func watermarked(_ image: UIImage, content: String?, direction: String? = nil) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = image.scale

        UIGraphicsBeginImageContextWithOptions(size, false, scale)
        defer { UIGraphicsEndImageContext() }

        image.draw(in: CGRect(origin: .zero, size: size))

        guard let context = UIGraphicsGetCurrentContext() else { return image }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.locale = Locale(identifier: "zh_CN")
        let timeString = formatter.string(from: Date())

        let displayContent = content ?? ""
        let maxContentLength = 30
        let truncatedContent = displayContent.count > maxContentLength
            ? String(displayContent.prefix(maxContentLength)) + "..."
            : displayContent

        // 水印字号支持在设置中调整（小/中/大）+ 精细倍率，
        // 以 1280 宽为设计基准等比放大字号与内边距，保证“最高清晰度”下大图上的水印观感一致、不显得过小
        let fontSizeSetting = SettingsManager.shared.watermarkFontSize
        let layoutScale = max(size.width / SettingsManager.watermarkDesignWidth, 1.0)
        // 用户可调的额外倍率（1.0 为档位原始大小）
        let userScale = CGFloat(SettingsManager.shared.watermarkFontScale)
        // 字号与文本框内边距随倍率一起变，保证背景框始终贴合文字
        let textScale = layoutScale * userScale
        let timeFont = UIFont.systemFont(ofSize: fontSizeSetting.timeFontSize * textScale, weight: .semibold)
        let contentFont = UIFont.systemFont(ofSize: fontSizeSetting.contentFontSize * textScale, weight: .medium)
        // 位置行单独加粗：中文地址笔画密，半粗体比常规体清楚得多
        let locationFont = UIFont.systemFont(ofSize: fontSizeSetting.contentFontSize * textScale, weight: .semibold)
        let textColor = SettingsManager.shared.resolvedWatermarkColor

        // 注意：不要再加描边（.strokeWidth 负值）：描边会吃掉笔画内侧，
        // 中文小字描边后糊成一团，位置行最明显；对比度由下面的深色底框保证

        let leftMargin: CGFloat = 16 * layoutScale
        let bottomMargin: CGFloat = 30 * layoutScale
        let padding: CGFloat = 12 * textScale
        let cornerPaddingH: CGFloat = 10 * textScale
        // 主水印/右下角框能占的最大文字宽：长签名、大字号倍率下先缩字号、再截断，
        // 不能让文字画出底框甚至画出照片（旧实现按自然宽度撑框，长签名框直接出界）
        let maxTextWidth = max(size.width - leftMargin * 2 - padding * 2, 40)
        let maxCornerTextWidth = max(size.width - leftMargin * 2 - cornerPaddingH * 2, 40)

        /// 单行文字适配到 maxWidth：放得下原样返回；放不下先等比缩字号（最低缩到 55%），
        /// 还放不下就截尾加省略号。返回绘制用的字符串、实际尺寸和实际字体
        func fittedText(_ string: String, font: UIFont, maxWidth: CGFloat)
            -> (text: NSAttributedString, size: CGSize, font: UIFont) {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            func make(_ value: String, _ useFont: UIFont) -> NSAttributedString {
                NSAttributedString(string: value, attributes: [
                    .font: useFont,
                    .foregroundColor: textColor,
                    .paragraphStyle: paragraph
                ])
            }
            var useFont = font
            var value = string
            var measured = make(value, useFont).size()
            if measured.width > maxWidth, measured.width > 0 {
                let shrink = max(maxWidth / measured.width, 0.55)
                useFont = font.withSize(font.pointSize * shrink)
                measured = make(value, useFont).size()
            }
            while measured.width > maxWidth, value.count > 1 {
                value = String(value.dropLast())
                measured = make(value + "…", useFont).size()
                if measured.width <= maxWidth {
                    value += "…"
                    break
                }
            }
            let text = make(value, useFont)
            let fittedSize = CGSize(width: ceil(min(text.size().width, maxWidth)),
                                    height: ceil(text.size().height))
            return (text, fittedSize, useFont)
        }

        // 出入库等项目名：单独一行、加粗，字号略大于内容行
        let directionTitle = (direction ?? "").trimmingCharacters(in: .whitespaces)
        let directionFont = UIFont.systemFont(ofSize: fontSizeSetting.contentFontSize * textScale * 1.25, weight: .bold)

        let (timeText, timeSize, _) = fittedText(timeString, font: timeFont, maxWidth: maxTextWidth)
        let (contentText, contentSize, _) = fittedText(truncatedContent, font: contentFont, maxWidth: maxTextWidth)
        let directionFitted = directionTitle.isEmpty ? nil
            : fittedText(directionTitle, font: directionFont, maxWidth: maxTextWidth)
        let directionText = directionFitted?.text
        let directionSize = directionFitted?.size ?? .zero

        // 可选：位置信息水印（与内容水印同字号、同色；手动选的位置优先，否则用自动定位）
        var locationText: NSAttributedString? = nil
        var locationSize: CGSize = .zero
        if SettingsManager.shared.showLocationInWatermark,
           let address = SettingsManager.shared.watermarkLocationText,
           !address.isEmpty {
            let truncatedAddress = address.count > maxContentLength
                ? String(address.prefix(maxContentLength)) + "..."
                : address
            let fitted = fittedText(truncatedAddress, font: locationFont, maxWidth: maxTextWidth)
            locationText = fitted.text
            locationSize = fitted.size
        }

        // 手机型号（Ws 要求进水印，右下角单独显示）：与内容行同字号、同色
        let (deviceText, deviceSize, deviceFont) = fittedText(
            DeviceModel.displayName, font: contentFont, maxWidth: maxCornerTextWidth)

        // 文字签名（设置 → 水印 → 文字签名）：右下角上方（型号在下），所选字体绘制，
        // 字号约内容行 1.35 倍——比内容行略大、与时间行接近，不喧宾夺主
        let signatureName = SettingsManager.shared.watermarkSignatureText
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var signatureText: NSAttributedString? = nil
        var signatureSize: CGSize = .zero
        var signatureFontSize: CGFloat = fontSizeSetting.contentFontSize * textScale * 1.35
        if !signatureName.isEmpty {
            let signatureFont = SettingsManager.shared.signatureFont(size: signatureFontSize)
            let fitted = fittedText(signatureName, font: signatureFont, maxWidth: maxCornerTextWidth)
            signatureText = fitted.text
            signatureSize = fitted.size
            signatureFontSize = fitted.font.pointSize
        }

        let interItemSpacing: CGFloat = 4 * textScale
        var watermarkHeight = timeSize.height + padding * 2
        if directionText != nil {
            watermarkHeight += directionSize.height + interItemSpacing
        }
        if !truncatedContent.isEmpty {
            watermarkHeight += contentSize.height + interItemSpacing
        }
        if locationText != nil {
            watermarkHeight += locationSize.height + interItemSpacing
        }
        let watermarkWidth = max(timeSize.width, max(directionSize.width, max(contentSize.width, locationSize.width))) + padding * 2

        let watermarkX = leftMargin
        let watermarkY = max(size.height - watermarkHeight - bottomMargin, 0)
        let watermarkRect = CGRect(x: watermarkX, y: watermarkY, width: watermarkWidth, height: watermarkHeight)

        // 底框保持半透明（0.45），不挡住后面的照片内容；
        // 字清楚靠不描边 + 不透明字色 + 位置行加粗，不靠加深底框
        context.setFillColor(UIColor.black.withAlphaComponent(0.45).cgColor)
        let path = UIBezierPath(roundedRect: watermarkRect, cornerRadius: 10 * textScale)
        context.addPath(path.cgPath)
        context.fillPath()

        var drawY = watermarkRect.minY + padding
        timeText.draw(at: CGPoint(x: watermarkRect.minX + padding, y: drawY))
        drawY += timeSize.height + interItemSpacing

        if let directionText = directionText {
            directionText.draw(at: CGPoint(x: watermarkRect.minX + padding, y: drawY))
            drawY += directionSize.height + interItemSpacing
        }

        if !truncatedContent.isEmpty {
            contentText.draw(at: CGPoint(x: watermarkRect.minX + padding, y: drawY))
            drawY += contentSize.height + interItemSpacing
        }

        if let locationText = locationText {
            locationText.draw(at: CGPoint(x: watermarkRect.minX + padding, y: drawY))
            drawY += locationSize.height + interItemSpacing
        }

        // 文字签名（上）+ 手机型号（下）：照片右下角单独显示（Ws 要求），与主水印同风格半透明底框，右对齐
        // 框高按两行文字实际高度紧贴（Ws 反馈 2.10.19 框太高）：
        // boundingRect 的行高含字体 leading（签名艺术字体尤其虚高），这里把每行高度
        // 收紧到字号的 1.15 倍，绘制时上移半个差值让字形在行内居中；
        // 内边距也比主水印小（上下 6、左右 10），行距 2，不留多余空白
        let cornerPaddingV: CGFloat = 6 * textScale
        let cornerSpacing: CGFloat = 2 * textScale
        let deviceLineHeight = min(deviceSize.height, deviceFont.pointSize * 1.15)
        let signatureLineHeight = signatureText == nil ? 0
            : min(signatureSize.height, signatureFontSize * 1.15)
        let cornerContentWidth = ceil(max(deviceSize.width, signatureSize.width))
        var cornerHeight = deviceLineHeight + cornerPaddingV * 2
        if signatureText != nil {
            cornerHeight += signatureLineHeight + cornerSpacing
        }
        let cornerWidth = cornerContentWidth + cornerPaddingH * 2
        let cornerRect = CGRect(x: max(size.width - cornerWidth - leftMargin, leftMargin),
                                y: max(size.height - cornerHeight - bottomMargin, 0),
                                width: cornerWidth, height: cornerHeight)
        context.setFillColor(UIColor.black.withAlphaComponent(0.45).cgColor)
        let cornerPath = UIBezierPath(roundedRect: cornerRect, cornerRadius: 8 * textScale)
        context.addPath(cornerPath.cgPath)
        context.fillPath()

        var cornerY = cornerRect.minY + cornerPaddingV
        if let signatureText = signatureText {
            // 行高收紧后，绘制起点上移 (原行高-收紧行高)/2，字形仍在行内居中不偏下
            let drawOffset = (signatureSize.height - signatureLineHeight) / 2
            signatureText.draw(at: CGPoint(x: cornerRect.maxX - cornerPaddingH - signatureSize.width,
                                           y: cornerY - drawOffset))
            cornerY += signatureLineHeight + cornerSpacing
        }
        let deviceDrawOffset = (deviceSize.height - deviceLineHeight) / 2
        deviceText.draw(at: CGPoint(x: cornerRect.maxX - cornerPaddingH - deviceSize.width,
                                    y: cornerY - deviceDrawOffset))

        return UIGraphicsGetImageFromCurrentImageContext() ?? image
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
        refreshMetadataScanRect()
    }

    // MARK: - 取景框（框外不识别）
    /// SwiftUI 下发的取景框（视图坐标），换算成元数据输出坐标后用于过滤
    func setScanRegion(_ rect: CGRect) {
        let target = rect.standardized
        if let old = scanRegionInView, old.equalTo(target) { return }
        scanRegionInView = target.isEmpty ? nil : target
        if Thread.isMainThread {
            refreshMetadataScanRect()
        } else {
            DispatchQueue.main.async { [weak self] in self?.refreshMetadataScanRect() }
        }
    }

    private func refreshMetadataScanRect() {
        // 帧裁切换算要用屏幕尺寸：放在最前面无条件更新，避免启动早期一直是 0 导致框内什么都不识别
        scanRegionViewSize = view.bounds.size
        guard let rect = scanRegionInView,
              let layer = previewLayer,
              layer.bounds.width > 1, layer.bounds.height > 1 else {
            metadataScanRect = nil
            return
        }
        scanRegionViewSize = view.bounds.size
        metadataScanRect = layer.metadataOutputRectConverted(fromLayerRect: rect)
    }

    /// 取景框内的画面（像素坐标，左上原点）：框外一律裁掉，识别只可能看到框内内容。
    /// 统一走这一条路径，条码识别和车架号 OCR 共用同一块区域，不会再出现"框外也识别"。
    private func croppedFrame(_ pixelBuffer: CVPixelBuffer) -> CGImage? {
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        // 帧若还是横的（旋转没生效、或外接设备），先转到竖屏，保证和取景框坐标系一致
        if image.extent.width > image.extent.height {
            image = image.oriented(.right)
        }
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        guard let roi = frameRectInImage(extent.size) else { return nil }

        // CIImage 原点在左下：把左上原点的像素矩形翻过来再裁
        let ciRect = CGRect(
            x: roi.minX,
            y: extent.height - roi.maxY,
            width: roi.width,
            height: roi.height
        ).integral.intersection(extent)
        guard ciRect.width > 16, ciRect.height > 16 else { return nil }
        return Self.vinCIContext.createCGImage(image, from: ciRect)
    }

    /// 取景框（视图坐标，左上原点）→ 帧像素坐标（左上原点）
    /// 换算依据是 resizeAspectFill：帧按 max 比例铺满屏幕，两侧/上下对称裁掉
    private func frameRectInImage(_ imageSize: CGSize) -> CGRect? {
        guard let rect = scanRegionInView else { return nil }
        let viewSize = scanRegionViewSize
        guard viewSize.width > 1, viewSize.height > 1,
              imageSize.width > 1, imageSize.height > 1 else { return nil }

        let scale = max(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let offX = (imageSize.width * scale - viewSize.width) / 2
        let offY = (imageSize.height * scale - viewSize.height) / 2

        let pixelRect = CGRect(
            x: (rect.minX + offX) / scale,
            y: (rect.minY + offY) / scale,
            width: rect.width / scale,
            height: rect.height / scale
        ).integral
        let bounds = CGRect(origin: .zero, size: imageSize)
        let clipped = pixelRect.intersection(bounds)
        guard clipped.width > 16, clipped.height > 16 else { return nil }
        return clipped
    }

    // MARK: - 点按对焦 / 曝光
    private func addTapToFocus() {
        // 会话重建会再次走到这里：手势只装一次，免得叠多个重复触发对焦
        if view.gestureRecognizers?.contains(where: { $0 is UITapGestureRecognizer }) == true {
            return
        }
        // 允许同时识别（不影响 SwiftUI 层按钮，这些按钮在宿主视图之上）
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTapToFocus(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = true
        tap.delaysTouchesEnded = false
        view.addGestureRecognizer(tap)
    }

    @objc private func handleTapToFocus(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended else { return }
        // 手动对焦模式下由滑杆控制焦距，点按不再改焦
        guard !isManualFocus else { return }
        guard let device = device, let previewLayer = previewLayer else { return }

        let point = gesture.location(in: view)

        // 先给视觉与触感反馈：旧实现只设了焦点、屏幕上没有任何提示，
        // 用户无法判断点按是否生效，表现为“点了没反应”
        showFocusReticle(at: point)
        let feedback = UIImpactFeedbackGenerator(style: .light)
        feedback.prepare()
        feedback.impactOccurred()

        // 预览层是 resizeAspectFill，坐标必须先换算成设备坐标，再裁到合法范围
        let converted = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        let focusPoint = CGPoint(
            x: min(max(converted.x, 0.05), 0.95),
            y: min(max(converted.y, 0.05), 0.95)
        )
        lastTapFocusPoint = focusPoint
        lastTapFocusTime = Date()
        tapFocusGeneration += 1
        let tapGeneration = tapFocusGeneration

        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }

            // 单次对焦，0.5 秒后回落连续自动对焦，避免条码再次入框时对不上
            if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.autoFocus) {
                device.focusPointOfInterest = focusPoint
                device.focusMode = .autoFocus
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                // 设备不支持指定点对焦（例如部分固定焦点机型）时至少触发一次连续对焦
                device.focusMode = .continuousAutoFocus
            }

            if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.autoExpose) {
                device.exposurePointOfInterest = focusPoint
                device.exposureMode = .autoExpose
            }
        } catch {
            dlog("对焦失败: \(error.localizedDescription)")
        }

        // 0.5 秒后对焦/曝光一起恢复连续自动 + 中心点：旧实现只恢复对焦模式，
        // 曝光点一直残留在点按位置，换场景画面偏亮/偏暗。
        // 期间又点了新位置（代次变了）或已开始拍照（拍照结束会统一恢复）则不抢着改
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.tapFocusGeneration == tapGeneration, !self.isCapturingPhoto,
                  !self.isManualFocus, let device = self.device else { return }
            self.applyFocusMode(on: device)
        }
    }

    /// 在点按位置绘制对焦框：放大弹出 → 停留 → 淡出
    private func showFocusReticle(at point: CGPoint) {
        let side: CGFloat = 84
        focusReticle.removeFromSuperview()
        focusReticle.frame = CGRect(x: point.x - side / 2, y: point.y - side / 2, width: side, height: side)
        focusReticle.transform = CGAffineTransform(scaleX: 1.5, y: 1.5)
        focusReticle.alpha = 1
        view.addSubview(focusReticle)

        UIView.animate(
            withDuration: 0.2,
            delay: 0,
            options: [.curveEaseOut, .beginFromCurrentState]
        ) {
            self.focusReticle.transform = .identity
        } completion: { _ in
            UIView.animate(
                withDuration: 0.25,
                delay: 0.55,
                options: [.curveEaseIn, .beginFromCurrentState]
            ) {
                self.focusReticle.alpha = 0
            }
        }
    }

    private func showPermissionAlert() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.presentedViewController == nil else { return }
            self.presentPermissionAlert()
        }
    }

    private func presentPermissionAlert() {
        let alert = UIAlertController(title: "需要相机权限", message: "请在设置中允许此应用访问相机", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "去设置", style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        })
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(alert, animated: true)
    }

    private func showError(_ message: String) {
        // setupCamera 在后台队列上跑，弹窗必须回主线程
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.presentedViewController == nil else { return }
            self.presentErrorAlert(message)
        }
    }

    private func presentErrorAlert(_ message: String) {
        let alert = UIAlertController(title: "错误", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "确定", style: .default))
        present(alert, animated: true)
    }

    override var prefersStatusBarHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    }
