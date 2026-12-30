//
//  ScannerContentView.swift
//  QRScanner
//
//  Created by 史冬亮 on 2026/8/14.
//

import SwiftUI
import Photos
import ImageIO
import Vision
import MapKit
import Combine
import AVFoundation

struct ScannerContentView: View {
    var topInset: CGFloat = 54
    /// 是否为当前模块（根视图传入）：非激活时不挂扫描线
    /// TimelineView，避免常驻后台 30fps 重算。
    var isActive: Bool = true
    /// 启动画面是否还在显示：期间不做任何识别
    @StateObject private var settings = SettingsManager.shared
    @ObservedObject private var historyManager = HistoryManager.shared
    @State private var showError = false
    @State private var errorMessage = ""
    @State private var showImagePicker = false
    @State private var showSuccess = false
    /// 扫到码时取景框角闪绿光的开关，0.7 秒后自动熄灭
    @State private var scanFlash = false
    @State private var successMessage = ""
    @State private var isTorchOn = false
    @State private var scannerController: QRScannerViewController?
    @State private var showSettings = false
    @State private var showTodaySummary = false
    @State private var lastScanSource: ScanRecord.ScanSource = .camera

    // 变焦：绝对倍率（1x 广角为 1）、转盘是否展开、捏合与拖动起点
    @State private var zoom: CGFloat = 1
    @State private var showZoomDial = false
    @State private var pinchBase: CGFloat?
    @State private var dragStartZoom: CGFloat?

    // 照片预览
    @State private var previewImage: UIImage?
    @State private var showFullPhoto = false
    @State private var fullPhotoImage: UIImage?
    @State private var showPreview = false
    @State private var isSavingPhoto = false
    // 手动拍照：剪贴板车架号确认（确认后水印里带车架号）
    @State private var showManualVINConfirm = false
    @State private var manualVINToConfirm = ""

    // 镜头切换：后置档位列表
    @State private var lensTitles: [String] = []

    // 对焦方式：自动 / 手动（0 = 最近，1 = 无穷远）
    @State private var manualFocus = false
    @State private var focusPosition: Double = 0.5

    // 启动兜底：相机长时间没起来时给出可操作的提示，而不是停在空白画面
    @State private var showBootFallback = false

    // 取景框：只有框内识别（视图坐标，全屏坐标系）
    @State private var scanRegion: CGRect = .zero

    // 出入库：记录先落库，等照片拍完再让用户选择方向（未拍照时直接弹）
    @State private var pendingDirectionRecordID: UUID?
    @State private var pendingDirectionText: String?
    @State private var pendingPhoto: UIImage?
    @State private var pendingRawPhoto: Data?
    @State private var showDirectionPicker = false
    /// 识别成功后立刻展示的照片（成功遮罩 / 方向选择里都显示）
    @State private var scanThumb: UIImage?
    /// 当前在拍的照片用途：照片回来时按用途分流，不能靠 pending 状态猜。
    /// 旧实现用 captureForThumbOnly 一个布尔 + pendingDirection 猜：
    /// 非自动拍照时选方向快于照片回来，布尔被清掉，照片被误判成手动拍照弹预览/剪贴板确认；
    /// 照片先回来、选完方向又没人解锁，扫码锁死。用途在拍照发起时定死，回来只认用途。
    private enum PhotoCapturePurpose {
        case none
        /// 非自动保存：只为结果里显示缩略图，不进预览、不保存
        case thumbOnly
        /// 自动保存：拍完选方向，选完进预览
        case scanDirection
        /// 手动拍照：拍完进预览，保存时可确认剪贴板车架号
        case manual
        /// 复制模式 + 自动拍照：拍完不弹方向选择/预览，水印照片直接存相册后解锁连扫
        case copyAutoSave
    }
    @State private var photoCapturePurpose: PhotoCapturePurpose = .none
    /// 方向已选完/已取消、但照片还在拍：照片回来时按已解决处理（解锁或进预览），不重开选择
    @State private var directionResolvedWhileCapturing = false
    @State private var resolvedDirectionTitle: String?
    @State private var resolvedDirectionContent: String?
    /// 已取消/重复跳过：回来的照片直接丢弃，不弹预览、不当手动拍照
    @State private var discardArrivingPhoto = false
    /// 启动自检定时器（权限弹窗期间推迟，不误报相机没启动）
    @State private var bootCheckWork: DispatchWorkItem?
    /// 当前预览是否来自手动拍照：是才在点「保存到相册」后走剪贴板车架号确认
    @State private var manualPhotoPreview = false
    /// 复制模式的短暂提示（不遮挡取景、不用点掉，方便连扫下一辆）
    @State private var copyToastMessage: String?
    /// 提示隐藏与解锁各用一个代次：照片保存失败的迟到提示不能顶掉下一单的解锁定时器
    @State private var copyToastGeneration = 0
    @State private var copyUnlockGeneration = 0
    /// 相册识别代次：每次选图 +1，相机扫码/手动拍照开始也 +1 作废在途相册结果，
    /// 迟到的相册结果不能顶掉当前方向选择/拍照/预览流程
    @State private var albumRecognitionGeneration = 0
    /// 预览代次：每进一次预览 +1、关预览 +1；保存回调只认发起时的代次，
    /// 保存中重扫/下一单预览不会被上一单的保存回调关掉或重复保存
    @State private var previewGeneration = 0

    var body: some View {
        ZStack {
            ScannerWrapperView(onScan: { result, symbology in
                handleScanResult(result: result, symbology: symbology)
            }, onPhotoCaptured: { image in
                handlePhotoCaptured(image: image)
            }, onPhotoCaptureFailed: { message in
                handlePhotoCaptureFailed(message)
            }, controller: $scannerController,
               lensTitles: $lensTitles,
               scanRegion: $scanRegion,
               onZoomChanged: { value in zoom = value })
            .ignoresSafeArea()

            // 取景框 + 框内上下移动的扫描线：只有框内区域参与识别
            // 不参与触摸命中，否则会吞掉点按对焦手势
            GeometryReader { geo in
                let rect = scanRegionRect(in: geo.size)
                ZStack(alignment: .topLeading) {
                    // 框外做磨砂玻璃：只有取景框内保持通透
                    ScanGlassScrim(region: rect, transparency: settings.scanGlassTransparency)
                    ScanFrameOverlay(region: rect, highlight: scanFlash)
                    if isActive {
                        ScanLineOverlay(region: rect, screenWidth: geo.size.width)
                    }
                    // 框下提示：新手一眼知道对准什么
                    VStack(spacing: 3) {
                        Text("将车架号放入框内")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                        Text("支持二维码 / 条形码 / 钢印识别")
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.65))
                    }
                    .shadow(color: .black.opacity(0.6), radius: 4)
                    .position(x: rect.midX, y: min(rect.maxY + 34, geo.size.height - 250))
                }
                .onAppear { scanRegion = rect }
                .onChange(of: rect) { _, newValue in scanRegion = newValue }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // 顶部按钮栏
            VStack {
                HStack(spacing: 8) {
                    // 今日计数：点开看今日数据
                    Button(action: {
                        showTodaySummary = true
                    }) {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                            Text("今日已扫 \(todayCount)")
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Color.black.opacity(0.4))
                        .clipShape(Capsule())
                    }
                    Spacer()
                    // 闪光灯开关（和手机相机一样）：点一下循环 自动 → 开 → 关
                    Button(action: {
                        settings.flashMode = settings.flashMode.next
                    }) {
                        HStack(spacing: 5) {
                            Image(systemName: settings.flashMode == .off ? "bolt.slash.fill" : "bolt.fill")
                                .font(.system(size: 12))
                            Text(settings.flashMode.rawValue)
                                .font(.system(size: 13, weight: .semibold))
                        }
                        .foregroundColor(settings.flashMode == .on ? .yellow : .white)
                        .padding(.horizontal, 12)
                        .frame(height: 36)
                        .background(Color.black.opacity(0.4))
                        .clipShape(Capsule())
                    }
                    Button(action: {
                        showSettings = true
                    }) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 20))
                            .foregroundColor(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.black.opacity(0.4))
                            .clipShape(Circle())
                    }
                }
                .padding(.top, max(topInset - 6, 44))
                .padding(.horizontal, 12)
                Spacer()
            }

            // 底部工具栏
            VStack {
                Spacer()

                // 变焦转盘（展开时盖在按钮上方）
                if showZoomDial && !lensTitles.isEmpty {
                    ZoomDialView(
                        stops: dialStops,
                        mmLabels: mmLabels,
                        maxZoom: maxStop,
                        zoom: $zoom,
                        onLive: { liveZoom($0) },
                        onEnd: { _ in
                            snapZoom()
                            hideDialSoon()
                        },
                        onPick: { stop in
                            zoom = stop
                            scannerController?.setZoom(stop, switchLens: true)
                            hideDialSoon()
                        }
                    )
                    .frame(height: 210)
                    .transition(.opacity)
                }

                // 手动对焦滑杆（仅手动模式下出现，独占一行，不挤按钮）
                if manualFocus {
                    HStack(spacing: 6) {
                        Text("近")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.65))
                        Slider(value: $focusPosition, in: 0...1)
                            .frame(width: 170)
                            .tint(.yellow)
                            .onChange(of: focusPosition) { _, newValue in
                                scannerController?.setManualFocusPosition(Float(newValue))
                            }
                        Text("远")
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.65))
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 34)
                    .background(Capsule().fill(Color.black.opacity(0.4)))
                    .padding(.bottom, 10)
                }

                // 自动对焦 / 变焦 / 复制快捷开关：排成一行
                HStack(spacing: 10) {
                    focusButton

                    if !lensTitles.isEmpty {
                        zoomPill
                    }

                    copyQuickToggle
                }
                .padding(.bottom, 10)

                // 快捷焦距：一排 0.5 / 1 / 2 / 5，直接点就切镜头
                if quickStops.count >= 2 {
                    lensButtons
                        .padding(.bottom, 14)
                }

                // 「历史」已移到设置页，底部只保留相册 / 拍照 / 手电筒三个高频操作
                HStack(spacing: 44) {
                    Button(action: {
                        // 拍照/选方向/预览保存进行中不进相册，避免相册结果和回来的照片互相顶掉
                        guard photoCapturePurpose == .none, pendingDirectionRecordID == nil,
                              !showDirectionPicker, !showPreview, !showManualVINConfirm,
                              !isSavingPhoto else { return }
                        showImagePicker = true
                    }) {
                        VStack(spacing: 6) {
                            Image(systemName: "photo.on.rectangle")
                                .font(.system(size: 22))
                            Text("相册")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundColor(.white)
                        .frame(width: 60, height: 60)
                        .background(Color.black.opacity(0.5))
                        .clipShape(Circle())
                    }

                    Button(action: {
                        capturePhotoManually()
                    }) {
                        VStack(spacing: 6) {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 22))
                            Text("拍照")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundColor(.white)
                        .frame(width: 60, height: 60)
                        .background(Color.black.opacity(0.5))
                        .clipShape(Circle())
                    }

                    Button(action: {
                        toggleTorch()
                    }) {
                        VStack(spacing: 6) {
                            Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.system(size: 22))
                            Text(isTorchOn ? "关闭" : "手电筒")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundColor(isTorchOn ? .yellow : .white)
                        .frame(width: 60, height: 60)
                        .background(Color.black.opacity(0.5))
                        .clipShape(Circle())
                    }

                }
                .padding(.bottom, 50)
            }

            // 复制成功遮罩
            if showSuccess {
                VStack(spacing: 16) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 70))
                        .foregroundColor(.green)

                    Text("已复制到剪贴板")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundColor(.white)

                    if let thumb = scanThumb {
                        Button {
                            fullPhotoImage = thumb
                            withAnimation(.easeOut(duration: 0.18)) { showFullPhoto = true }
                        } label: {
                            Image(uiImage: thumb)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: 150, height: 110)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.25), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    } else if settings.autoSavePhoto && lastScanSource == .camera {
                        Text("正在拍照...")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.8))
                    }

                    Text(successMessage)
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.8))
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 40)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.8))
                .ignoresSafeArea()
                .transition(.opacity)
            }

            // 车架号出入库选择
            if showDirectionPicker, let content = pendingDirectionText {
                let vin = ScanRecord.vinInText(content)
                VStack(spacing: 18) {
                    if let thumb = scanThumb {
                        Button {
                            fullPhotoImage = thumb
                            withAnimation(.easeOut(duration: 0.18)) { showFullPhoto = true }
                        } label: {
                            ZStack(alignment: .bottomTrailing) {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 250, height: 132)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.25), lineWidth: 1))
                                HStack(spacing: 3) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 9, weight: .semibold))
                                    Text("点击查看")
                                        .font(.system(size: 10, weight: .medium))
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.black.opacity(0.55)))
                                .padding(6)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    VStack(spacing: 6) {
                        Text(vin != nil ? "识别到车架号" : "识别到扫码内容")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.7))
                        Text(vin ?? content)
                            .font(.system(size: vin != nil ? 17 : 15, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .lineLimit(3)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                    }

                    VStack(spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                confirmVINDirection(.inbound)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.down.to.line")
                                        .font(.system(size: 13))
                                    Text("入库")
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 96, height: 42)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.9)))
                            }

                            Button {
                                confirmVINDirection(.outbound)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.up.to.line")
                                        .font(.system(size: 13))
                                    Text("出库")
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 96, height: 42)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.9)))
                            }

                            Button {
                                confirmVINDirection(.transfer)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "arrow.left.arrow.right")
                                        .font(.system(size: 13))
                                    Text("移库")
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 96, height: 42)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.blue.opacity(0.9)))
                            }
                        }

                        HStack(spacing: 8) {
                            Button {
                                confirmVINDirection(.inspection)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 13))
                                    Text("电检")
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 96, height: 42)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.purple.opacity(0.9)))
                            }

                            Button {
                                confirmVINDirection(.maintenance)
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "wrench.and.screwdriver.fill")
                                        .font(.system(size: 13))
                                    Text("维护")
                                }
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 96, height: 42)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.teal.opacity(0.9)))
                            }
                        }
                    }

                    Button {
                        confirmVINDirection(nil)
                    } label: {
                        Text("跳过，不记录方向")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.65))
                    }
                }
                .padding(24)
                .background(RoundedRectangle(cornerRadius: 18).fill(Color.black.opacity(0.85)))
                .overlay(alignment: .topTrailing) {
                    Button {
                        cancelDirectionPick()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.white.opacity(0.75))
                            .frame(width: 28, height: 28)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.45))
                .ignoresSafeArea()
                .transition(.opacity)
            }

            // 复制模式短暂提示：顶部小条，不遮挡取景、不用点掉
            if let toast = copyToastMessage {
                VStack {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.green)
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 38)
                    .background(Capsule().fill(Color.black.opacity(0.78)))
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.2), lineWidth: 0.8))
                    .padding(.horizontal, 24)
                    Spacer()
                }
                .padding(.top, 64)
                .allowsHitTesting(false)
                .transition(.opacity)
                .zIndex(800)
            }

            // 启动兜底：相机没起来时给出明确原因与「重新初始化」按钮
            if showBootFallback {
                VStack(spacing: 16) {
                    Image(systemName: "camera.badge.ellipsis")
                        .font(.system(size: 46))
                        .foregroundColor(.white)

                    Text("相机没有启动")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(.white)

                    Text("请确认「设置 → QRScanner → 相机」已允许访问；\n也可以点下面按钮重新初始化相机。")
                        .font(.system(size: 13))
                        .foregroundColor(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 30)

                    Button {
                        showBootFallback = false
                        scannerController?.restartCamera()
                        scheduleBootCheck()
                    } label: {
                        Text("重新初始化相机")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 24)
                            .frame(height: 42)
                            .background(Capsule().fill(Color.blue))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.82))
                .ignoresSafeArea()
            }

            // 照片预览弹窗
            if showPreview, let image = previewImage {
                PhotoPreviewView(
                    image: image,
                    content: successMessage,
                    isSaving: isSavingPhoto,
                    onSave: { confirmSavePreviewPhoto(image: image) },
                    onCancel: { dismissPreview() }
                )
                .transition(.opacity)
            }

            // 确认车架号弹窗（自绘卡片：系统 alert 不渲染彩色文字，车架号要红色只能自己画）
            if showManualVINConfirm {
                ZStack {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                    VStack(alignment: .leading, spacing: 12) {
                        Text("确认车架号")
                            .font(.system(size: 20, weight: .bold))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("剪贴板里的车架号：")
                            Text(manualVINToConfirm)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.red)
                        }
                        Text("确认后水印里加上这个车架号再保存。")
                            .foregroundColor(.secondary)
                        HStack(spacing: 12) {
                            Button("不添加") {
                                showManualVINConfirm = false
                                if let image = previewImage {
                                    savePreviewPhoto(image: image)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Capsule().fill(Color.gray.opacity(0.18)))
                            .foregroundColor(.primary)
                            Button("确认添加") {
                                showManualVINConfirm = false
                                addVINAndSavePreviewPhoto()
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Capsule().fill(Color.gray.opacity(0.18)))
                            .foregroundColor(.primary)
                        }
                        .font(.system(size: 17, weight: .semibold))
                    }
                    .padding(20)
                    .frame(maxWidth: 340)
                    .background(RoundedRectangle(cornerRadius: 28).fill(Color(.systemBackground).opacity(0.95)))
                    .shadow(radius: 20)
                    .padding(.horizontal, 28)
                }
                .transition(.opacity)
                .zIndex(900)
            }

            // 照片全屏查看：置于最顶层，任何遮罩之上
            if showFullPhoto, let image = fullPhotoImage {
                FullPhotoView(image: image) {
                    withAnimation(.easeOut(duration: 0.15)) { showFullPhoto = false }
                }
                .transition(.opacity)
                .zIndex(1000)
            }
        }
        .sheet(isPresented: $showImagePicker) {
            ImagePicker(sourceType: .photoLibrary) { image in
                if let image = image {
                    processImage(image)
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showTodaySummary) {
            TodaySummaryView()
        }
        .alert("提示", isPresented: $showError) {
            Button("确定") {}
        } message: {
            Text(errorMessage)
        }
        .simultaneousGesture(
            MagnificationGesture()
                .onChanged { scale in
                    if pinchBase == nil { pinchBase = zoom }
                    guard let base = pinchBase else { return }
                    liveZoom(base * scale)
                }
                .onEnded { _ in
                    pinchBase = nil
                    snapZoom()
                }
        )
        .onAppear {
            // 手电筒状态完全由相机层通知驱动，保证与设备实际状态一致
            NotificationCenter.default.addObserver(forName: QRScannerViewController.torchStateDidChangeNotification, object: nil, queue: .main) { notification in
                if let isOn = notification.userInfo?["isOn"] as? Bool {
                    isTorchOn = isOn
                }
            }
            // 进入应用即开始定位：水印位置和照片 GPS 信息都要用，
            // 只看水印开关的话，关着水印位置时照片就写不进定位（2.10.15 的漏洞）
            LocationManager.shared.startUpdating()
            scheduleBootCheck()
        }
        .onChange(of: settings.showLocationInWatermark) { _, isOn in
            // 关水印位置也不能停定位，照片 GPS 信息还要用
            if isOn {
                LocationManager.shared.startUpdating()
            }
        }
        .onChange(of: settings.photoQuality) { _, _ in
            scannerController?.updateSessionPreset()
        }
        .onChange(of: settings.recognizeAnyCode) { _, any in
            scannerController?.recognizeAnyCode = any
        }
        // 相机真正起来（镜头列表到了）就撤掉启动兜底遮罩，别一直盖着取景
        .onChange(of: lensTitles) { _, titles in
            if !titles.isEmpty {
                bootCheckWork?.cancel()
                bootCheckWork = nil
                if showBootFallback {
                    withAnimation { showBootFallback = false }
                }
            }
        }
        // 弹出设置 / 相册 / 全屏看图时暂停识别：避免在设置页里还在后台自动识别、自动拍照
        .onChange(of: showSettings) { _, isOn in
            if isOn {
                scannerController?.pauseScanning()
            } else {
                resumeScanningIfSafe()
            }
        }
        .onChange(of: showImagePicker) { _, isOn in
            if isOn {
                scannerController?.pauseScanning()
            } else {
                resumeScanningIfSafe()
            }
        }
        .onChange(of: showFullPhoto) { _, isOn in
            if isOn {
                scannerController?.pauseScanning()
            } else {
                resumeScanningIfSafe()
            }
        }
        .onChange(of: showTodaySummary) { _, isOn in
            if isOn {
                scannerController?.pauseScanning()
            } else {
                resumeScanningIfSafe()
            }
        }
    }

    // MARK: - 取景框
    /// 取景框：宽度约为屏宽 78%，高宽比 0.875（和系统相机取景框观感一致），
    /// 垂直位置在顶部按钮之下、底部按钮之上自动居中偏上，间距随屏幕自适应。
    private func scanRegionRect(in size: CGSize) -> CGRect {
        let w = size.width
        let h = size.height
        guard w > 1, h > 1 else { return .zero }

        let topLimit = max(h * 0.10, 84)
        let bottomLimit = h - 236
        let avail = max(bottomLimit - topLimit, 160)

        var boxW = min(w * 0.78, 560)
        var boxH = boxW / 0.875
        if boxH > avail {
            boxH = avail
            boxW = boxH * 0.875
        }
        let y = topLimit + max((avail - boxH) * 0.18, 0)
        return CGRect(x: (w - boxW) / 2, y: y, width: boxW, height: boxH)
    }

    /// 今天已扫的记录数（左上角计数）
    private var todayCount: Int {
        historyManager.records.filter { Calendar.current.isDateInToday($0.timestamp) }.count
    }

    // MARK: - 启动自检
    /// 相机初始化是异步的，等 4 秒还没拿到控制器/镜头列表就认为启动失败，弹出兜底提示。
    /// 但首次启动的相机权限弹窗可能停留超过 4 秒：权限未决期间不误报「相机没有启动」，
    /// 每秒复查一次，用户点完允许、相机起来后遮罩自动消失（lensTitles 变化也会撤遮罩）。
    private func scheduleBootCheck() {
        bootCheckWork?.cancel()
        let work = DispatchWorkItem { checkBoot() }
        bootCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    private func checkBoot() {
        if scannerController != nil, !lensTitles.isEmpty {
            if showBootFallback {
                withAnimation { showBootFallback = false }
            }
            return
        }
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            let work = DispatchWorkItem { checkBoot() }
            bootCheckWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
            return
        }
        withAnimation { showBootFallback = true }
    }

    /// 关闭设置/相册/全屏看图/今日汇总后恢复识别的唯一入口：
    /// 方向未选、预览未关、照片还在拍、还有弹层开着时绝不解锁，
    /// 否则弹层后面同一个码会再触发一次、重复入库。解锁等流程真正结束时再做。
    private func resumeScanningIfSafe() {
        guard pendingDirectionRecordID == nil,
              !showDirectionPicker,
              !showPreview,
              !showManualVINConfirm,
              !showSettings,
              !showImagePicker,
              !showFullPhoto,
              !showTodaySummary,
              !isSavingPhoto,
              photoCapturePurpose == .none else { return }
        scannerController?.resetScan()
    }

    /// 当前没有方向选择/拍照/预览（含保存中）流程，相册结果才可以落地
    private var isAlbumFlowIdle: Bool {
        pendingDirectionRecordID == nil && !showDirectionPicker
            && !showPreview && !showManualVINConfirm && !isSavingPhoto
            && photoCapturePurpose == .none
    }

    /// 相册识别回调是否仍是最新一次选图、且没有被相机新一单/手动拍照作废、
    /// 当前也没有方向/拍照/预览流程在进行
    private func isCurrentAlbumRecognition(_ generation: Int) -> Bool {
        generation == albumRecognitionGeneration && isAlbumFlowIdle
    }

    /// 复制模式短暂提示：显示约 1.4 秒自动消失，不用点掉。
    /// unlockAfter 为 true 时提示期间保持锁定（给用户把手机移到下一辆的时间，
    /// 否则同一辆还在框内会立刻再触发去重提示），约 1.2 秒后安全解锁连扫；
    /// 弹层开着时不解锁，弹层关闭走 resumeScanningIfSafe 时再解锁。
    private func showCopyToast(_ message: String, unlockAfter: Bool) {
        // 1.7.46：成功提示关闭，只留失败/重复警告；解锁逻辑照常。
        if !message.contains("失败") && !message.contains("未重复") && !message.contains("未拍成") {
            if unlockAfter {
                copyUnlockGeneration += 1
                let unlockGeneration = copyUnlockGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    guard copyUnlockGeneration == unlockGeneration else { return }
                    resumeScanningIfSafe()
                }
            }
            return
        }
        copyToastGeneration += 1
        let toastGeneration = copyToastGeneration
        withAnimation { copyToastMessage = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            guard copyToastGeneration == toastGeneration else { return }
            withAnimation { copyToastMessage = nil }
        }
        if unlockAfter {
            copyUnlockGeneration += 1
            let unlockGeneration = copyUnlockGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard copyUnlockGeneration == unlockGeneration else { return }
                resumeScanningIfSafe()
            }
        }
    }

    // MARK: - 变焦
    /// 物理镜头档位（从 "0.5x" / "1x" / "5x" 解析）
    private var lensStops: [CGFloat] {
        lensTitles.compactMap {
            Double($0.replacingOccurrences(of: "x", with: "").trimmingCharacters(in: .whitespaces))
                .map { CGFloat($0) }
        }.sorted()
    }

    /// 转盘最右档：长焦机型取「长焦 × 5」（5x → 25x，和系统相机一致）
    private var maxStop: CGFloat {
        let p = lensStops
        guard let tele = p.last else { return 1 }
        if p.count >= 2, tele >= 3 { return min(tele * 5, 30) }
        return p.count >= 2 ? 10 : 5
    }

    /// 转盘档位：物理镜头 + 2x（长焦机型）+ 最大数码倍率
    private var dialStops: [CGFloat] {
        var list = lensStops
        if list.count >= 2, (list.last ?? 1) >= 5, !list.contains(where: { abs($0 - 2) < 0.01 }) {
            list.append(2)
        }
        list.append(maxStop)
        // 去掉重复，升序
        var uniq: [CGFloat] = []
        for z in list.sorted() where !uniq.contains(where: { abs($0 - z) < 0.01 }) { uniq.append(z) }
        return uniq
    }

    /// 快捷焦距按钮：物理镜头 + 2x，不含最大数码倍率（0.5 / 1 / 2 / 5）
    private var quickStops: [CGFloat] {
        dialStops.filter { $0 < maxStop }
    }

    /// 某个档位的按钮文字：整数显示 "1x"，0.5 显示 "0.5x"
    private func stopLabel(_ stop: CGFloat) -> String {
        if abs(stop - stop.rounded()) < 0.01 {
            return "\(Int(stop.rounded()))x"
        }
        return String(format: "%.1fx", stop)
    }

    /// 快捷焦距：一排 0.5 / 1 / 2 / 5 按钮，点一下就切镜头；当前档位是黄色
    private var lensButtons: some View {
        HStack(spacing: 8) {
            ForEach(quickStops, id: \.self) { stop in
                Button {
                    zoom = stop
                    scannerController?.setZoom(stop, switchLens: true)
                    if showZoomDial {
                        withAnimation(.easeInOut(duration: 0.2)) { showZoomDial = false }
                    }
                } label: {
                    Text(stopLabel(stop))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(abs(zoom - stop) < 0.06 ? .yellow : .white)
                        .frame(width: 48, height: 32)
                        .background(Capsule().fill(Color.black.opacity(abs(zoom - stop) < 0.06 ? 0.62 : 0.40)))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8))
                }
            }
        }
    }

    /// 焦段标注只给物理镜头：0.5 → 13MM、1 → 24MM、5 → 120MM
    private var mmLabels: [CGFloat: String] {
        var map: [CGFloat: String] = [:]
        for z in lensStops {
            if abs(z - 0.5) < 0.01 { map[z] = "13MM" }
            else if abs(z - 1) < 0.01 { map[z] = "24MM" }
            else { map[z] = "\(Int((24 * z).rounded()))MM" }
        }
        return map
    }

    private var zoomText: String {
        if abs(zoom - zoom.rounded()) < 0.06, zoom < 10 {
            return "\(Int(zoom.rounded()))x"
        }
        return String(format: "%.1fx", zoom)
    }

    private func liveZoom(_ value: CGFloat) {
        let clamped = min(max(value, 0.5), maxStop)
        zoom = clamped
        scannerController?.setZoom(clamped, switchLens: false)
    }

    /// 松手时吸附到最近的镜头档位（跨镜头切设备），离得远就停在当前倍率
    private func snapZoom() {
        guard !dialStops.isEmpty else { return }
        let nearest = dialStops.min { abs($0 - zoom) < abs($1 - zoom) } ?? 1
        if abs(nearest - zoom) / max(zoom, 0.001) < 0.18 {
            zoom = nearest
            scannerController?.setZoom(nearest, switchLens: true)
        } else {
            scannerController?.setZoom(zoom, switchLens: true)
        }
    }

    private func hideDialSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            if showZoomDial {
                withAnimation(.easeInOut(duration: 0.2)) { showZoomDial = false }
            }
        }
    }

    /// 变焦胶囊：点一下展开转盘，横向拉动直接变焦
    private var zoomPill: some View {
        Text(zoomText)
            .font(.system(size: 13, weight: .bold))
            .foregroundColor(.yellow)
            .frame(width: 56, height: 38)
            .background(Capsule().fill(Color.black.opacity(showZoomDial ? 0.62 : 0.40)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.8))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !showZoomDial {
                            withAnimation(.easeOut(duration: 0.15)) { showZoomDial = true }
                        }
                        if dragStartZoom == nil { dragStartZoom = zoom }
                        guard let base = dragStartZoom else { return }
                        liveZoom(base * pow(1.0045, -value.translation.width))
                    }
                    .onEnded { value in
                        let isTap = abs(value.translation.width) < 6 && abs(value.translation.height) < 6
                        dragStartZoom = nil
                        if isTap {
                            withAnimation(.easeInOut(duration: 0.2)) { showZoomDial.toggle() }
                        } else {
                            snapZoom()
                            hideDialSoon()
                        }
                    }
            )
    }

    /// 「扫描后复制车架号」快捷开关：与设置页同一状态，点一下切换并持久化。
    /// 开 = 绿色高亮 + 实心图标；关 = 半透明黑底 + 空心图标，一眼能分清。
    private var copyQuickToggle: some View {
        Button {
            settings.scanCopyOnly.toggle()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: settings.scanCopyOnly ? "doc.on.doc.fill" : "doc.on.doc")
                    .font(.system(size: 12))
                Text("复制")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(.white)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Capsule().fill(settings.scanCopyOnly
                                       ? Color.green.opacity(0.85)
                                       : Color.black.opacity(0.3)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(settings.scanCopyOnly ? 0.35 : 0.18), lineWidth: 0.8))
        }
        .accessibilityLabel("扫描后复制车架号")
        .accessibilityValue(settings.scanCopyOnly ? "已打开" : "已关闭")
    }

    /// 对焦方式按钮：自动 / 手动（与变焦同高同一行）
    private var focusButton: some View {
        Button {
            if manualFocus {
                manualFocus = false
                scannerController?.setManualFocus(enabled: false)
            } else {
                guard let controller = scannerController, controller.supportsManualFocus else {
                    showError(message: "当前设备不支持手动对焦")
                    return
                }
                manualFocus = true
                controller.setManualFocus(enabled: true)
                controller.setManualFocusPosition(Float(focusPosition))
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: manualFocus ? "hand.point.up.left.fill" : "viewfinder")
                    .font(.system(size: 12))
                Text(manualFocus ? "手动" : "自动")
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundColor(manualFocus ? .yellow : .white)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Capsule().fill(Color.black.opacity(manualFocus ? 0.6 : 0.3)))
        }
    }

    // MARK: - 扫描结果处理
    private func handleScanResult(result: String, symbology: String, source: ScanRecord.ScanSource = .camera) {
        // 已切走扫码模块的迟到结果：不入库、不复制、不拍照
        guard ScannerModuleGate.shared.isActive else { return }
        if source == .camera {
            // 相机新一单开始：在途的相册识别结果整条作废，迟到也不能顶掉这一单
            albumRecognitionGeneration += 1
            // 上一单还没选完方向/拍完照片/看完预览（含保存中）时，新的扫描直接忽略，
            // 防止连拍顶掉方向选择/预览、或在保存回调前重复入库
            guard pendingDirectionRecordID == nil, !showDirectionPicker,
                  !showPreview, !showManualVINConfirm, !isSavingPhoto,
                  photoCapturePurpose == .none else { return }
        } else {
            // 相册迟到结果：当前已有方向/拍照/预览流程时整条丢弃，不入库不弹提示
            guard isAlbumFlowIdle else { return }
        }
        scanThumb = nil
        // 只有车架号 OCR 通道才在整段文字里找 17 位 VIN；普通二维码/条码
        // （如 URL、商品码）里也可能恰好有 17 个字母数字，直接用 vinInText
        // 会把原文截成一段假 VIN、丢掉原内容。普通通道只认严格的 17 位 VIN。
        let normalized: String
        if symbology.contains("车架号") {
            normalized = ScanRecord.vinInText(result) ?? result
        } else {
            normalized = ScanRecord.vinString(from: result) ?? result
        }

        // 车架号通道：认到以后再校验一次完整性，缺位 / 错字直接提示重扫，不入库
        if symbology.contains("车架号"), let reason = ScanRecord.incompleteReason(normalized) {
            showError(message: reason)
            scannerController?.resetScan()
            return
        }

        // 扫描后复制车架号：识别成功先把车架号复制到剪贴板；
        // 记录自动保存不记方向，不弹方向选择/照片预览，短暂提示后连扫（见 finishScan）
        if settings.scanCopyOnly {
            UIPasteboard.general.string = ScanRecord.vinInText(normalized) ?? normalized
        }

        // 同样的数据只记一次：相机几秒内反复上报同一条 → 直接跳过
        if source == .camera, HistoryManager.shared.hasRecentRecord(content: normalized, within: 5) {
            // 不重复入库，但把内容照旧复制到剪贴板，方便直接粘贴使用
            UIPasteboard.general.string = settings.scanCopyOnly
                ? (ScanRecord.vinInText(normalized) ?? normalized)
                : normalized
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            if settings.scanCopyOnly {
                // 复制模式不弹方向框、也不用模态提示打断连扫：短暂提示后解锁
                showCopyToast("刚记录过，未重复添加（已复制）", unlockAfter: true)
            } else {
                showError(message: "刚记录过，未重复添加（已复制到剪贴板）")
                scannerController?.resetScan()
            }
            return
        }
        // 相册导入：5 分钟内记过完全相同的内容就不再新增（超过 5 分钟允许再录入）
        if source == .photoLibrary, HistoryManager.shared.hasAnyRecord(content: normalized) {
            UIPasteboard.general.string = normalized
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            showError(message: "该内容 5 分钟内已记过，未重复记录（已复制到剪贴板）")
            resumeScanningIfSafe()
            return
        }

        finishScan(result: normalized, symbology: symbology, source: source, direction: nil)
    }

    /// 选定入库/出库后回填到已保存的记录上，再看照片预览
    private func confirmVINDirection(_ direction: ScanRecord.VINDirection?) {
        var duplicateSkipped = false
        if let id = pendingDirectionRecordID {
            if let direction = direction {
                // 同一车架号 + 同一方向已经记过：把刚记的这条撤掉，不产生重复行
                if HistoryManager.shared.hasRecord(content: pendingDirectionText.flatMap { ScanRecord.vinInText($0) } ?? "",
                                                   direction: direction, excluding: id) {
                    HistoryManager.shared.removeRecord(id: id)
                    duplicateSkipped = true
                } else {
                    HistoryManager.shared.updateDirection(recordID: id, direction: direction)
                }
            }
        }
        let chosenTitle = direction?.rawValue
        let contentForWatermark = pendingDirectionText

        withAnimation {
            showDirectionPicker = false
            showSuccess = false
        }
        pendingDirectionRecordID = nil
        pendingDirectionText = nil

        if duplicateSkipped {
            pendingPhoto = nil
            pendingRawPhoto = nil
            if let text = contentForWatermark {
                UIPasteboard.general.string = ScanRecord.vinInText(text) ?? text
            }
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            showError(message: "该车架号 5 分钟内已记过\(direction?.rawValue ?? "")，未重复添加（已复制到剪贴板）")
            if photoCapturePurpose != .none {
                // 照片还在拍：等它回来丢弃并解锁，别让它被误判成手动拍照弹预览
                directionResolvedWhileCapturing = true
                discardArrivingPhoto = true
            } else {
                scannerController?.resetScan()
            }
            return
        }

        // 自动拍照模式下照片已拍好：用原图按选定的入库/出库重绘水印再进预览
        if let raw = pendingRawPhoto, pendingPhoto != nil, let rawImage = UIImage(data: raw) {
            pendingRawPhoto = nil
            if let redone = scannerController?.watermarked(rawImage, content: contentForWatermark, direction: chosenTitle) {
                pendingPhoto = nil
                showPreviewPhoto(redone)
                return
            }
        }
        if let image = pendingPhoto {
            pendingPhoto = nil
            pendingRawPhoto = nil
            showPreviewPhoto(image)
            return
        }

        // 照片还没回来就选完了方向（快速选方向）：
        // 缩略图模式等照片回来只更新缩略图并解锁，绝不进预览/剪贴板确认；
        // 自动拍照模式等照片回来按已选方向重绘水印进预览
        switch photoCapturePurpose {
        case .thumbOnly:
            directionResolvedWhileCapturing = true
            discardArrivingPhoto = false
        case .scanDirection:
            directionResolvedWhileCapturing = true
            discardArrivingPhoto = false
            resolvedDirectionTitle = chosenTitle
            resolvedDirectionContent = contentForWatermark
        case .copyAutoSave:
            // 复制模式不弹方向选择，正常走不到这里；照片回来时自行存相册并解锁，
            // 这里不能提前解锁，否则下一单拍照会被正在拍的这张顶掉
            break
        case .manual, .none:
            // 照片已回来（缩略图模式）或拍照已失败：选完方向立刻解锁，
            // 旧实现这里不解锁，非自动拍照选完方向后扫码锁死、只能杀 App
            pendingRawPhoto = nil
            scannerController?.resetScan()
        }
    }

    private func finishScan(result: String, symbology: String, source: ScanRecord.ScanSource, direction: ScanRecord.VINDirection?) {
        lastScanSource = source
        let generator = UINotificationFeedbackGenerator()
        generator.notificationOccurred(.success)

        // 扫到时框角闪一下绿光（仅相机扫码；相册导入不闪取景框）
        if source == .camera {
            withAnimation { scanFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                withAnimation { scanFlash = false }
            }
        }

        let recordID = HistoryManager.shared.addRecord(content: result, source: source, symbology: symbology, direction: direction)
        // 开关打开时剪贴板里是纯车架号（扫码内容里嵌着车架号时只取车架号那段）
        UIPasteboard.general.string = settings.scanCopyOnly
            ? (ScanRecord.vinInText(result) ?? result)
            : result

        successMessage = result

        // 相册识别不触发拍照
        if source == .photoLibrary {
            if settings.scanCopyOnly {
                showCopyToast("已复制 \(ScanRecord.vinInText(result) ?? result)", unlockAfter: false)
                resumeScanningIfSafe()
                return
            }
            withAnimation {
                showSuccess = true
            }
            // 延迟收提示只认本单代次：期间相机扫了新一单（代次已作废）时，
            // 不能把新一单的成功提示关掉、更不能提前解锁
            let generation = albumRecognitionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard albumRecognitionGeneration == generation else { return }
                withAnimation {
                    showSuccess = false
                }
                resumeScanningIfSafe()
            }
            return
        }

        // 复制模式：记录已自动保存（不记方向，同「跳过，不记录方向」），
        // 车架号已复制；不弹方向选择、不弹照片预览，短暂提示后直接连扫下一辆。
        // 自动拍照开着时照片照常拍，拍完水印照片直接存相册（见 handlePhotoCaptured），
        // 拍照期间保持锁定，照片回来再解锁，避免下一单拍照被这张顶掉；
        // 自动拍照关着时不拍照（方向框的缩略图也用不上了），提示后解锁。
        if settings.scanCopyOnly {
            if settings.autoSavePhoto {
                photoCapturePurpose = .copyAutoSave
                directionResolvedWhileCapturing = false
                discardArrivingPhoto = false
                showCopyToast("已复制 \(ScanRecord.vinInText(result) ?? result)", unlockAfter: false)
                scannerController?.capturePhoto(watermarkContent: result)
            } else {
                showCopyToast("已复制 \(ScanRecord.vinInText(result) ?? result)", unlockAfter: true)
            }
            return
        }

        if settings.autoSavePhoto {
            withAnimation {
                showSuccess = true
            }
            // 照片拍完后再弹入库/出库选择（见 handlePhotoCaptured）
            pendingDirectionRecordID = recordID
            pendingDirectionText = result
            photoCapturePurpose = .scanDirection
            directionResolvedWhileCapturing = false
            discardArrivingPhoto = false
            scannerController?.capturePhoto(watermarkContent: result)
        } else {
            withAnimation {
                showSuccess = true
            }
            // 没开「拍照预览」：仍然拍一张，仅用于在识别结果里和车架号一起显示
            pendingDirectionRecordID = recordID
            pendingDirectionText = result
            photoCapturePurpose = .thumbOnly
            directionResolvedWhileCapturing = false
            discardArrivingPhoto = false
            withAnimation { showDirectionPicker = true }
            scannerController?.capturePhoto(watermarkContent: result)
            // 只收起成功提示；方向没选完之前不要放开识别，否则弹层后面还能再扫一单、把待确认记录顶掉
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                withAnimation {
                    showSuccess = false
                }
            }
        }
    }

    // MARK: - 退出确认：丢弃本次记录，不写库
    private func cancelDirectionPick() {
        if let id = pendingDirectionRecordID {
            HistoryManager.shared.removeRecord(id: id)
        }
        pendingDirectionRecordID = nil
        pendingDirectionText = nil
        pendingPhoto = nil
        pendingRawPhoto = nil
        scanThumb = nil
        successMessage = ""
        withAnimation {
            showDirectionPicker = false
            showSuccess = false
        }
        if photoCapturePurpose != .none {
            // 照片还在拍：等它回来丢弃并解锁，别误判成手动拍照弹预览
            directionResolvedWhileCapturing = true
            discardArrivingPhoto = true
        } else {
            scannerController?.resetScan()
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    // MARK: - 照片拍摄完成，显示预览
    /// 照片回来只认拍照发起时定死的用途，不靠 pending 状态猜，
    /// 快速选方向/取消/重复跳过都不会把这张照片误判成手动拍照
    private func handlePhotoCaptured(image: UIImage) {
        let purpose = photoCapturePurpose
        photoCapturePurpose = .none
        switch purpose {
        case .none:
            // 过期照片（看门狗/中断收尾后迟到等）：直接丢弃
            return
        case .thumbOnly:
            if discardArrivingPhoto {
                discardArrivingPhoto = false
                directionResolvedWhileCapturing = false
                pendingRawPhoto = nil
                scannerController?.resetScan()
                return
            }
            scanThumb = image
            pendingRawPhoto = scannerController?.lastProcessedJPEG
            if directionResolvedWhileCapturing {
                // 方向已经选完：只更新缩略图并解锁，不进预览、不走剪贴板确认
                directionResolvedWhileCapturing = false
                pendingRawPhoto = nil
                scannerController?.resetScan()
            }
            // 方向还没选：保持锁定，等选完/取消时解锁
        case .scanDirection:
            if discardArrivingPhoto {
                discardArrivingPhoto = false
                directionResolvedWhileCapturing = false
                resolvedDirectionTitle = nil
                resolvedDirectionContent = nil
                pendingRawPhoto = nil
                scannerController?.resetScan()
                return
            }
            scanThumb = image
            pendingRawPhoto = scannerController?.lastProcessedJPEG
            if directionResolvedWhileCapturing {
                // 方向已先选完：按已选方向重绘水印直接进预览，不再弹选择
                let title = resolvedDirectionTitle
                let content = resolvedDirectionContent
                directionResolvedWhileCapturing = false
                resolvedDirectionTitle = nil
                resolvedDirectionContent = nil
                if let raw = pendingRawPhoto, let rawImage = UIImage(data: raw),
                   let redone = scannerController?.watermarked(rawImage, content: content, direction: title) {
                    pendingRawPhoto = nil
                    showPreviewPhoto(redone)
                } else {
                    pendingRawPhoto = nil
                    showPreviewPhoto(image)
                }
                return
            }
            // 还没选入库/出库：先弹出选择，选完再显示预览
            pendingPhoto = image
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            withAnimation {
                showSuccess = false
                showDirectionPicker = true
            }
        case .copyAutoSave:
            // 复制模式自动拍照：不弹方向选择/预览，水印照片直接存相册后解锁连扫。
            // EXIF 元数据先快照再解锁，免得下一单拍照把这张的拍摄信息顶掉
            scanThumb = image
            pendingRawPhoto = nil
            let metadata = scannerController?.lastPhotoMetadata ?? [:]
            let diagnostic = scannerController?.lastCaptureDiagnostic ?? ""
            // 照片回来时已切走模块：不自动存相册（记录与复制在扫到时已完成）
            guard ScannerModuleGate.shared.isActive else {
                resumeScanningIfSafe()
                return
            }
            savePhotoToLibrary(image: image, metadata: metadata, diagnostic: diagnostic) { success, message in
                if !success {
                    showCopyToast("已复制，照片保存失败\(message.map { "：\($0)" } ?? "")", unlockAfter: false)
                }
            }
            resumeScanningIfSafe()
        case .manual:
            scanThumb = image
            pendingRawPhoto = scannerController?.lastProcessedJPEG
            manualPhotoPreview = true
            showPreviewPhoto(image)
        }
    }

    /// 进入照片预览
    private func showPreviewPhoto(_ image: UIImage) {
        // 新预览新代次：上一单在途的保存回调从此作废，不关这一单、不改保存状态
        previewGeneration += 1
        isSavingPhoto = false
        showManualVINConfirm = false
        previewImage = image
        // 预览期间暂停取景，省电降温；关闭预览时通过 resetScan 恢复
        scannerController?.pauseCapture()
        withAnimation {
            showSuccess = false
            showPreview = true
        }
    }

    // MARK: - 拍照失败：恢复界面并允许重新扫描，避免死锁
    private func handlePhotoCaptureFailed(_ message: String) {
        let purpose = photoCapturePurpose
        photoCapturePurpose = .none
        switch purpose {
        case .none:
            return
        case .thumbOnly:
            // 只为展示拍的一张失败：静默忽略，不打断选方向；
            // 方向已选完/已取消则在这里解锁，方向没选等选完时解锁
            if directionResolvedWhileCapturing {
                directionResolvedWhileCapturing = false
                discardArrivingPhoto = false
                pendingRawPhoto = nil
                scannerController?.resetScan()
            }
        case .scanDirection:
            withAnimation {
                showSuccess = false
            }
            if discardArrivingPhoto {
                discardArrivingPhoto = false
                directionResolvedWhileCapturing = false
                resolvedDirectionTitle = nil
                resolvedDirectionContent = nil
                pendingRawPhoto = nil
                scannerController?.resetScan()
                return
            }
            if directionResolvedWhileCapturing {
                // 方向已选完但照片没拍成：记录已保存，解锁并告知
                directionResolvedWhileCapturing = false
                resolvedDirectionTitle = nil
                resolvedDirectionContent = nil
                pendingRawPhoto = nil
                scannerController?.resetScan()
                showError(message: message)
                return
            }
            // 拍照失败不能让入库/出库选择丢在路上；方向选完/取消时再解锁，
            // 不能在这里无条件解锁，否则选择弹层后面同一码会重复入库
            pendingPhoto = nil
            pendingRawPhoto = nil
            withAnimation { showDirectionPicker = true }
            showError(message: message)
        case .copyAutoSave:
            // 记录已保存、车架号已复制，只是照片没拍成：短暂提示后解锁连扫，不弹框打断
            directionResolvedWhileCapturing = false
            discardArrivingPhoto = false
            pendingRawPhoto = nil
            showCopyToast("已复制，照片未拍成", unlockAfter: false)
            resumeScanningIfSafe()
        case .manual:
            withAnimation {
                showSuccess = false
            }
            showError(message: message)
            scannerController?.resetScan()
        }
    }

    // MARK: - 保存预览照片前：手动拍照且开关开时，先确认剪贴板车架号再保存
    private func confirmSavePreviewPhoto(image: UIImage) {
        guard showPreview, !isSavingPhoto else { return }
        guard manualPhotoPreview, settings.manualPhotoVIN else {
            savePreviewPhoto(image: image)
            return
        }
        guard let vin = ScanRecord.vinInText(UIPasteboard.general.string ?? ""),
              ScanRecord.incompleteReason(vin) == nil else {
            // 剪贴板里没有可用的车架号：直接按原图保存
            savePreviewPhoto(image: image)
            return
        }
        manualVINToConfirm = vin
        showManualVINConfirm = true
    }

    /// 确认添加车架号：用拍照原图重绘水印（带车架号），与扫码自动拍照的水印样式一致
    private func addVINAndSavePreviewPhoto() {
        guard showPreview, !isSavingPhoto, let image = previewImage else { return }
        if let raw = pendingRawPhoto, let rawImage = UIImage(data: raw),
           let redone = scannerController?.watermarked(rawImage, content: manualVINToConfirm, direction: nil) {
            savePreviewPhoto(image: redone)
            return
        }
        // 原图丢失时退回直接保存
        savePreviewPhoto(image: image)
    }

    /// 生成带 EXIF 的 JPEG：保留相机原始元数据（ISO/快门/焦距/镜头），
    /// 像素尺寸按处理后图片更新，诊断串写进 EXIF UserComment。
    private func jpegDataWithEXIF(image: UIImage, quality: CGFloat, metadata: [String: Any], diagnostic: String) -> Data? {
        guard let cgImage = image.cgImage else {
            return image.jpegData(compressionQuality: quality)
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            return image.jpegData(compressionQuality: quality)
        }
        var properties = metadata
        properties[kCGImageDestinationLossyCompressionQuality as String] = quality
        properties[kCGImagePropertyOrientation as String] = 1
        var exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifPixelXDimension as String] = cgImage.width
        exif[kCGImagePropertyExifPixelYDimension as String] = cgImage.height
        if !diagnostic.isEmpty {
            exif[kCGImagePropertyExifUserComment as String] = diagnostic
        }
        properties[kCGImagePropertyExifDictionary as String] = exif
        // GPS 定位写进照片信息：相册上滑能看到位置/地图（Ws 2026-12-18 要求）
        // 坐标超过 10 分钟不用：宁可这张没定位，也不能把旧地点的坐标写进去；
        // 同时重新定位，下一张就有新鲜坐标
        let coordinateAge = LocationManager.shared.currentCoordinateDate.map { Date().timeIntervalSince($0) } ?? .infinity
        if coordinateAge > 600 {
            LocationManager.shared.startUpdating()
        }
        if let coordinate = LocationManager.shared.currentCoordinate, coordinateAge <= 600 {
            let timeFormatter = DateFormatter()
            timeFormatter.dateFormat = "HH:mm:ss"
            timeFormatter.timeZone = TimeZone(secondsFromGMT: 0)
            timeFormatter.locale = Locale(identifier: "en_US_POSIX")
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "yyyy:MM:dd"
            dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            // GPS 时间用坐标的定位时刻，不用保存时刻：坐标最多可旧 10 分钟，
            // 用保存时刻会让照片信息里的时间与坐标对不上
            let gpsDate = LocationManager.shared.currentCoordinateDate ?? Date()
            properties[kCGImagePropertyGPSDictionary as String] = [
                kCGImagePropertyGPSLatitude as String: abs(coordinate.latitude),
                kCGImagePropertyGPSLatitudeRef as String: coordinate.latitude >= 0 ? "N" : "S",
                kCGImagePropertyGPSLongitude as String: abs(coordinate.longitude),
                kCGImagePropertyGPSLongitudeRef as String: coordinate.longitude >= 0 ? "E" : "W",
                kCGImagePropertyGPSTimeStamp as String: timeFormatter.string(from: gpsDate),
                kCGImagePropertyGPSDateStamp as String: dateFormatter.string(from: gpsDate)
            ]
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return image.jpegData(compressionQuality: quality)
        }
        return data as Data
    }

    // MARK: - 保存预览照片
    private func savePreviewPhoto(image: UIImage) {
        // 保存中重复点保存/确认添加直接忽略，同一张不重复存进相册
        guard showPreview, !isSavingPhoto else { return }
        let generation = previewGeneration
        isSavingPhoto = true
        savePhotoToLibrary(image: image,
                           metadata: scannerController?.lastPhotoMetadata ?? [:],
                           diagnostic: scannerController?.lastCaptureDiagnostic ?? "") { success, message in
            // 迟到回调只认发起时的预览代次：已是下一单预览时不关它、
            // 不清它的保存状态、不在它上面弹上一单的保存失败
            guard previewGeneration == generation, showPreview else { return }
            isSavingPhoto = false
            if success {
                dismissPreview()
            } else {
                errorMessage = message ?? "保存失败"
                showError = true
            }
        }
    }

    /// 把带水印照片存进相册（预览手动保存与复制模式自动保存共用）。
    /// metadata/diagnostic 由调用方在拍照回来时快照传入：复制模式解锁连扫后
    /// 下一单拍照会覆盖控制器里的这两项，不能等异步保存时再读。
    private func savePhotoToLibrary(image: UIImage, metadata: [String: Any], diagnostic: String,
                                    completion: @escaping (Bool, String?) -> Void) {
        PHPhotoLibrary.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized || status == .limited else {
                    completion(false, "没有相册写入权限")
                    return
                }

                // 按“照片清晰度”档位对应的 JPEG 质量写文件后再入库，
                // 这样档位不仅影响分辨率，也真正控制了最终文件的体积（原先直接写 UIImage，质量参数被忽略）
                // 同时把拍摄 EXIF（ISO/快门/焦距等）写回文件，相册照片信息里能看到，不进水印
                let jpegData = jpegDataWithEXIF(image: image,
                                                quality: SettingsManager.shared.photoQuality.jpegQuality,
                                                metadata: metadata,
                                                diagnostic: diagnostic)
                var tempURL: URL?
                if let data = jpegData {
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("QRScanner-\(UUID().uuidString).jpg")
                    if (try? data.write(to: url)) != nil {
                        tempURL = url
                    }
                }

                PHPhotoLibrary.shared().performChanges({
                    if let url = tempURL {
                        _ = PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: url)
                    } else {
                        _ = PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }
                }) { success, error in
                    if let url = tempURL {
                        try? FileManager.default.removeItem(at: url)
                    }
                    DispatchQueue.main.async {
                        if success {
                            completion(true, nil)
                        } else {
                            completion(false, "保存失败: \(error?.localizedDescription ?? "未知错误")")
                        }
                    }
                }
            }
        }
    }

    // MARK: - 关闭预览，恢复扫描
    private func dismissPreview() {
        // 保存中不许重新扫描：先解锁连扫、保存回调再回来关预览，
        // 会关掉下一单的预览并在方向未选时解锁造成重复入库。等保存结束再关。
        guard !isSavingPhoto else { return }
        previewGeneration += 1
        manualPhotoPreview = false
        showManualVINConfirm = false
        withAnimation {
            showPreview = false
            previewImage = nil
        showFullPhoto = false
        fullPhotoImage = nil
        }
        // 预览关闭是流程真正结束：直接解锁（全屏关闭的 onChange 也会走安全解锁，不重复出问题）
        scannerController?.resetScan()
    }

    // MARK: - 手电筒
    private func toggleTorch() {
        guard let controller = scannerController else { return }
        let success = controller.toggleTorch()
        if !success {
            showError(message: "当前设备不支持手电筒")
        }
    }

    // MARK: - 手动拍照（无需扫码，直接拍摄水印照片）
    // 先直接拍照进预览；车架号不在拍照前确认，等预览里点「保存到相册」后再确认添加
    private func capturePhotoManually() {
        // 触感反馈
        let impact = UIImpactFeedbackGenerator(style: .medium)
        impact.impactOccurred()

        takeManualPhoto()
    }

    /// 直接拍照：暂停扫码识别（相机保持运行），预览关闭后由 resetScan 恢复
    private func takeManualPhoto() {
        guard let controller = scannerController else { return }
        // 已有照片在拍/方向未选/预览保存中时不叠加手动拍照，避免用途被顶掉
        guard photoCapturePurpose == .none, pendingDirectionRecordID == nil,
              !showPreview, !showDirectionPicker, !showManualVINConfirm,
              !isSavingPhoto else { return }
        // 手动拍照开始：在途的相册识别结果作废，迟到不能顶掉这次拍照预览
        albumRecognitionGeneration += 1
        photoCapturePurpose = .manual
        directionResolvedWhileCapturing = false
        discardArrivingPhoto = false
        controller.pauseScanning()
        controller.capturePhoto(watermarkContent: nil)
    }

    private func processImage(_ image: UIImage) {
        // 记下发起时的模块代次：识别在后台跑，回调时切走过模块就整条作废
        let generation = ScannerModuleGate.shared.generation
        // 相册代次：新选图作废上一次在途识别；相机扫码/手动拍照开始也会作废它。
        // 当前已有方向/拍照/预览流程时不启动识别，免得结果回来顶掉当前流程
        albumRecognitionGeneration += 1
        let albumGeneration = albumRecognitionGeneration
        guard isAlbumFlowIdle else { return }
        guard let cgImage = image.cgImage else {
            showError(message: "无法读取图片")
            return
        }

        let request = VNDetectBarcodesRequest()
        request.symbologies = [
            .qr, .ean8, .ean13, .upce, .code39, .code93, .code128,
            .pdf417, .aztec, .i2of5, .itf14, .dataMatrix
        ]
        // 与相机端的码制列表对齐：iOS 15+ 补充 GS1 DataBar 三种
        if #available(iOS 15.0, *) {
            request.symbologies.append(contentsOf: [.gs1DataBar, .gs1DataBarLimited, .gs1DataBarExpanded])
        }

        // 相册图方向传给 Vision：cgImage 是未旋转的原始像素，不传 orientation
        // 竖拍照片里的码在 Vision 眼里是横的，识别率大打折扣
        let orientation: CGImagePropertyOrientation
        switch image.imageOrientation {
        case .up: orientation = .up
        case .down: orientation = .down
        case .left: orientation = .left
        case .right: orientation = .right
        case .upMirrored: orientation = .upMirrored
        case .downMirrored: orientation = .downMirrored
        case .leftMirrored: orientation = .leftMirrored
        case .rightMirrored: orientation = .rightMirrored
        @unknown default: orientation = .up
        }
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation, options: [:])

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try handler.perform([request])
                DispatchQueue.main.async {
                    // 模块切走、已被新选图/相机新一单作废、或当前已有方向/拍照/预览
                    // 流程时，迟到的相册结果整条丢弃，不顶掉当前流程
                    guard ScannerModuleGate.shared.isCurrent(generation),
                          self.isCurrentAlbumRecognition(albumGeneration) else { return }
                    let observations = (request.results ?? [])
                        .filter { $0.payloadStringValue != nil }
                    // 一张图可能有多处码（货架、包装照常见）：优先取识别框面积最大的那个，
                    // 面积相同再看置信度。相比原先直接取 results.first，能避开角落的小码和误检
                    let best = observations.max { lhs, rhs in
                        let lhsArea = lhs.boundingBox.width * lhs.boundingBox.height
                        let rhsArea = rhs.boundingBox.width * rhs.boundingBox.height
                        if lhsArea == rhsArea { return lhs.confidence < rhs.confidence }
                        return lhsArea < rhsArea
                    }

                    if let result = best, let payload = result.payloadStringValue {
                        let symbology = CodeSymbologyName.vision(result.symbology)
                        self.handleScanResult(result: payload, symbology: symbology, source: .photoLibrary)
                    } else {
                        self.recognizeVIN(image: image, source: .photoLibrary,
                                          generation: generation, albumGeneration: albumGeneration)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard ScannerModuleGate.shared.isCurrent(generation),
                          self.isCurrentAlbumRecognition(albumGeneration) else { return }
                    self.showError(message: "识别失败：\(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - 车架号（钢印 / 铭牌）识别
    private func recognizeVIN(image: UIImage, source: ScanRecord.ScanSource,
                              generation: Int = ScannerModuleGate.shared.generation,
                              albumGeneration: Int? = nil) {
        VINOCR.recognizeVin(in: image) { vin in
            // OCR 回调时已切走模块：不入库、不复制、不弹提示。
            // 相册来源还要认相册代次 + 当前无方向/拍照/预览流程，迟到结果整条丢弃
            guard ScannerModuleGate.shared.isCurrent(generation) else { return }
            if let albumGeneration {
                guard self.isCurrentAlbumRecognition(albumGeneration) else { return }
            }
            guard let vin else {
                self.showError(message: source == .camera
                               ? "没识别到车架号，靠近一点、避开反光再试"
                               : "图片里没找到车架号，换一张正对钢印的照片")
                self.resumeScanningIfSafe()
                return
            }
            self.handleVINRecognized(vin: vin, image: image, source: source)
        }
    }

    private func handleVINRecognized(vin: String, image: UIImage?, source: ScanRecord.ScanSource) {
        if source == .camera {
            // 相机新一单作废在途相册结果；已有流程时不叠加
            albumRecognitionGeneration += 1
            guard pendingDirectionRecordID == nil, !showDirectionPicker,
                  !showPreview, !showManualVINConfirm, !isSavingPhoto,
                  photoCapturePurpose == .none else { return }
        } else {
            // 相册迟到结果不顶掉当前方向/拍照/预览流程
            guard isAlbumFlowIdle else { return }
        }
        let normalized = ScanRecord.vinInText(vin) ?? vin
        // 完整性校验：缺位 / 错字直接提示重扫，不入库
        if let reason = ScanRecord.incompleteReason(normalized) {
            showError(message: reason)
            resumeScanningIfSafe()
            return
        }
        // 扫描后复制车架号：先复制车架号，记录自动保存不记方向，不弹方向选择
        if settings.scanCopyOnly {
            UIPasteboard.general.string = normalized
        }
        scanThumb = image

        if HistoryManager.shared.hasRecentRecord(content: normalized, within: 5) {
            UIPasteboard.general.string = normalized
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            if settings.scanCopyOnly {
                showCopyToast("刚记录过，未重复添加（已复制）", unlockAfter: source == .camera)
                if source != .camera { resumeScanningIfSafe() }
            } else {
                showError(message: "刚记录过，未重复添加（已复制到剪贴板）")
                resumeScanningIfSafe()
            }
            return
        }

        let recordID = HistoryManager.shared.addRecord(
            content: normalized,
            source: source,
            symbology: "车架号·钢印OCR",
            direction: nil
        )
        UIPasteboard.general.string = normalized
        successMessage = normalized
        lastScanSource = source
        UINotificationFeedbackGenerator().notificationOccurred(.success)

        if settings.scanCopyOnly {
            // 复制模式：不弹方向选择/预览，短暂提示后解锁连扫（相册来源直接恢复）
            showCopyToast("已复制 \(normalized)", unlockAfter: source == .camera)
            if source != .camera { resumeScanningIfSafe() }
        } else if source == .camera {
            // 已经拍到照片，直接进出入库选择，不再另拍一张
            pendingDirectionRecordID = recordID
            pendingDirectionText = normalized
            withAnimation { showDirectionPicker = true }
        } else {
            withAnimation { showSuccess = true }
            // 延迟收提示只认本单代次，期间相机新一单不能被它关提示/提前解锁
            let generation = albumRecognitionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard self.albumRecognitionGeneration == generation else { return }
                withAnimation { self.showSuccess = false }
                self.resumeScanningIfSafe()
            }
        }
    }

    private func showError(message: String) {
        errorMessage = message
        showError = true
    }
}

// MARK: - 照片预览弹窗
struct PhotoPreviewView: View {
    let image: UIImage
    let content: String
    let isSaving: Bool
    let onSave: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶部标题栏
                HStack {
                    Text("照片预览")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 12)

                // 照片
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .cornerRadius(12)
                    .padding(.horizontal, 16)

                // 二维码内容
                Text(content)
                    .font(.system(size: 14))
                    .foregroundColor(.white.opacity(0.8))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)

                Spacer()

                // 底部按钮
                HStack(spacing: 20) {
                    Button(action: onCancel) {
                        Text("重新扫描")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(Color.gray.opacity(0.3))
                            .cornerRadius(12)
                    }
                    // 保存中禁用重新扫描：等保存回调关预览，避免回调关掉下一单
                    .disabled(isSaving)
                    .opacity(isSaving ? 0.5 : 1)

                    Button(action: onSave) {
                        HStack(spacing: 8) {
                            if isSaving {
                                ProgressView()
                                    .tint(.white)
                                    .scaleEffect(0.8)
                            }
                            Text(isSaving ? "保存中..." : "保存到相册")
                                .font(.system(size: 16, weight: .semibold))
                        }
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.blue)
                        .cornerRadius(12)
                    }
                    .disabled(isSaving)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 40)
            }
        }
    }
}

// MARK: - 设置页面（分栏导航：扫码 / 拍照 / 水印 / 数据）
struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var historyManager = HistoryManager.shared
    @ObservedObject private var locationManager = LocationManager.shared
    @State private var showHistory = false
    @State private var showLocationPicker = false
    @State private var selectedTab: SettingsTab = .scan

    /// 设置分栏
    enum SettingsTab: String, CaseIterable, Identifiable {
        case scan = "扫码"
        case photo = "拍照"
        case watermark = "水印"
        case data = "数据"
        case about = "关于"

        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("设置分类", selection: $selectedTab) {
                    ForEach(SettingsTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)

                List {
                    tabContent
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showHistory) {
                HistoryView()
            }
        }
    }

    /// 当前分栏的内容（if/else 链，避免在 List 里用 switch）
    @ViewBuilder
    private var tabContent: some View {
        if selectedTab == .scan {
            scanTab
        } else if selectedTab == .photo {
            photoTab
        } else if selectedTab == .watermark {
            watermarkTab
        } else if selectedTab == .data {
            dataTab
        } else {
            AboutSections()
        }
    }

    // MARK: - 扫码分栏

    @ViewBuilder
    private var scanTab: some View {
        Section {
            Toggle(isOn: $settings.recognizeAnyCode) {
                row("识别任意二维码",
                    settings.recognizeAnyCode ? "二维码、条形码都识别" : "仅识别 L 开头 17 位车架号")
            }
            Toggle(isOn: $settings.scanCopyOnly) {
                row("扫描后复制车架号", "识别成功复制车架号，不选方向直接连扫")
            }
        } header: {
            Text("识别规则")
        } footer: {
            Text("关闭「识别任意二维码」后只识别以 L 开头的 17 位车架号，其他码静默忽略，不弹结果、不自动拍照。打开「扫描后复制车架号」后，识别成功自动把车架号复制到剪贴板，记录自动保存（不记方向），不弹方向选择和照片预览，短暂提示后直接连扫下一辆；「扫描后拍照预览」开着时照片照常拍并自动保存到相册。")
        }

        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("框外玻璃透明度")
                    Spacer(minLength: 8)
                    Text("\(Int((settings.scanGlassTransparency * 100).rounded()))%")
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.scanGlassTransparency, in: 0...1, step: 0.05)
                HStack {
                    Text("浓（默认）")
                    Spacer()
                    Text("完全透明")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            .padding(.vertical, 2)
        } header: {
            Text("扫描界面")
        } footer: {
            Text("只影响取景框外那层玻璃的浓淡；取景框内始终清晰，识别范围不受影响。")
        }
    }

    // MARK: - 拍照分栏

    @ViewBuilder
    private var photoTab: some View {
        Section {
            Picker("照片清晰度", selection: $settings.photoQuality) {
                ForEach(SettingsManager.PhotoQuality.allCases) { quality in
                    Text(quality.rawValue).tag(quality)
                }
            }
            .pickerStyle(.segmented)
            Text(settings.photoQuality.description)
                .font(.footnote)
                .foregroundColor(.secondary)
        } header: {
            Text("照片清晰度")
        } footer: {
            Text("照片清晰度越高，单张体积越大；清晰度不影响扫码速度。")
        }

        Section {
            Picker("闪光灯", selection: $settings.flashMode) {
                ForEach(SettingsManager.FlashMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            Text(settings.flashMode.description)
                .font(.footnote)
                .foregroundColor(.secondary)
        } header: {
            Text("闪光灯")
        } footer: {
            Text("拍照时的闪光灯模式；没有闪光灯的机型上不生效。")
        }

        Section {
            Toggle(isOn: $settings.autoSavePhoto) {
                row("扫描后拍照预览", "识别成功即拍照，手动保存（复制模式下自动保存）")
            }
            Toggle(isOn: $settings.manualPhotoVIN) {
                row("拍照添加车架号", "从剪贴板取车架号，确认后加进水印")
            }
        } header: {
            Text("拍照设置")
        }
    }

    // MARK: - 水印分栏

    @ViewBuilder
    private var watermarkTab: some View {
        Section("效果预览") {
            WatermarkPreview()
        }

        Section {
            Picker("水印文字大小", selection: $settings.watermarkFontSize) {
                ForEach(SettingsManager.WatermarkFontSize.allCases) { size in
                    Text(size.rawValue).tag(size)
                }
            }
            .pickerStyle(.segmented)
            Text(settings.watermarkFontSize.description)
                .font(.footnote)
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("字号倍率")
                    Spacer(minLength: 8)
                    Text(String(format: "×%.2f", settings.watermarkFontScale))
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                Slider(value: $settings.watermarkFontScale, in: 0.6...2.0, step: 0.05)
                HStack {
                    Text("更小")
                    Spacer()
                    Text("默认 ×1.00")
                    Spacer()
                    Text("更大")
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }
            .padding(.vertical, 2)
            Button {
                settings.watermarkFontSize = .medium
                settings.watermarkFontScale = 1.0
            } label: {
                Text("恢复默认（中号 · ×1.00）")
                    .frame(maxWidth: .infinity)
            }
            .multilineTextAlignment(.center)
        } header: {
            Text("水印文字大小")
        } footer: {
            Text("在所选档位基础上整体缩放，水印背景框会跟着文字一起放大或缩小。")
        }

        Section {
            ForEach(SettingsManager.WatermarkColor.allCases) { color in
                Button {
                    settings.watermarkColor = color
                    settings.watermarkCustomColorHex = nil
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(Color(uiColor: color.uiColor))
                            .frame(width: 22, height: 22)
                            .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 1))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(color.rawValue)
                                .foregroundColor(.primary)
                            Text(color.description)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 8)
                        if settings.watermarkCustomColorHex == nil && settings.watermarkColor == color {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }
        } header: {
            Text("预设颜色")
        }

        Section {
            ColorPicker(selection: customColorBinding, supportsOpacity: false) {
                Text("选择水印颜色")
            }
            if settings.watermarkCustomColorHex != nil {
                Button("恢复为预设颜色") {
                    settings.watermarkCustomColorHex = nil
                }
            }
        } header: {
            Text("自定义颜色")
        } footer: {
            Text("选好任意颜色后水印立即生效；点按上方任一预设即可恢复。")
        }

        Section {
            TextField("签名文字（姓名）", text: $settings.watermarkSignatureText)
                .autocorrectionDisabled()
            ForEach(SignatureFont.availableOptions) { option in
                Button {
                    settings.watermarkSignatureFont = option.identifier
                } label: {
                    HStack(spacing: 12) {
                        Text(option.displayName)
                            .foregroundColor(.primary)
                        Spacer(minLength: 8)
                        Text(settings.watermarkSignatureText.isEmpty ? "签名示例" : settings.watermarkSignatureText)
                            .font(Font(SignatureFont.font(identifier: option.identifier, size: 20)))
                            .foregroundColor(.primary)
                        if settings.watermarkSignatureFont == option.identifier {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundColor(.accentColor)
                        }
                    }
                }
            }
            if !settings.watermarkSignatureText.isEmpty {
                Button("清除签名", role: .destructive) {
                    settings.watermarkSignatureText = ""
                }
            }
        } header: {
            Text("文字签名")
        } footer: {
            Text("签名与手机型号一起显示在照片右下角，颜色跟随水印文字颜色；清空签名文字即关闭。随备份文件一起导出。")
        }

        Section {
            Toggle(isOn: $settings.showLocationInWatermark) {
                row("水印显示位置信息", "在照片水印中附加当前位置，需定位权限")
            }
            HStack {
                Text("水印位置")
                Spacer(minLength: 8)
                Text(effectiveLocationSummary)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            Button("选择位置") {
                showLocationPicker = true
            }
            .sheet(isPresented: $showLocationPicker) {
                LocationPickerView()
            }
        } header: {
            Text("位置信息")
        } footer: {
            Text("水印在保存照片时绘制，不影响原始识别结果。")
        }
    }

    // MARK: - 数据分栏

    @ViewBuilder
    private var dataTab: some View {
        Section {
            Button {
                showHistory = true
            } label: {
                HStack {
                    Text("历史记录")
                        .foregroundColor(.primary)
                    Spacer(minLength: 8)
                    Text(historySummary)
                        .foregroundColor(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(Color(uiColor: .tertiaryLabel))
                }
            }
        } header: {
            Text("扫描记录")
        }

        // 数据页直接嵌在「数据」分栏下面，不再点进新页面
        DataExportView()
    }

    /// ColorPicker 需要 Color 绑定，这里与存储的 16 进制互相转换
    private var customColorBinding: Binding<Color> {
        Binding(
            get: { Color(uiColor: SettingsManager.shared.resolvedWatermarkColor) },
            set: { newValue in
                settings.watermarkCustomColorHex = UIColor(newValue).hexRGBString
            }
        )
    }

    /// 标题 + 灰色小字说明，和数据页的行文习惯一致
    private func row(_ title: String, _ subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(subtitle)
                .font(.footnote)
                .foregroundColor(.secondary)
        }
    }

    private var historySummary: String {
        let n = historyManager.records.count
        return n == 0 ? "暂无记录" : "共 \(n) 条"
    }

    /// 水印实际用的位置文字（手动选的优先，否则自动定位；还没定位到显示状态）
    private var effectiveLocationSummary: String {
        if let text = settings.watermarkLocationText, !text.isEmpty { return text }
        return locationManager.isAuthorized ? "定位中…" : "未获得定位权限"
    }
}

/// App 版本号（设置「关于」入口行与关于页共用）
fileprivate var appVersionText: String {
    let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
    return b.isEmpty ? v : "\(v)（\(b)）"
}

// MARK: - 关于分栏内容（版本 / 作者 / 邮箱 / 功能）
struct AboutSections: View {
    var body: some View {
        Section {
            Text("扫码识别：二维码、条形码、车架号钢印三通道识别")
            Text("出入台账：入库、出库、移库、电检、维护方向管理")
            Text("拍照水印：照片自动叠加时间、车架号与位置水印")
            Text("历史记录：搜索、筛选，导出 TXT / CSV / JSON")
            Text("备份恢复：整库 JSON 备份，换机可恢复")
            Text("品牌前缀：按车架号前缀对照品牌")
        } header: {
            Text("功能")
        }

        Section {
            LabeledContent("版本", value: appVersionText)
            LabeledContent("作者", value: "史冬亮")
            Button {
                if let url = URL(string: "mailto:36882323@qq.com") {
                    UIApplication.shared.open(url)
                }
            } label: {
                HStack {
                    Text("邮箱")
                        .foregroundColor(.primary)
                    Spacer(minLength: 8)
                    Text("36882323@qq.com")
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("关于")
        }
    }
}

// MARK: - 附近地点搜索（MapKit：推荐用 MKLocalPointsOfInterestRequest，关键字用 MKLocalSearch）
final class NearbyPlacePickerModel: ObservableObject {
    struct Place: Identifiable {
        let id: String          // 名字|纬度,经度，同一地点两次搜到能对应上
        let name: String
        let address: String     // 区 + 路 + 门牌，如“江宁区胜太西路66号”
        let distance: CLLocationDistance
    }

    @Published private(set) var places: [Place] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    /// 当前是推荐列表还是关键字搜索结果
    @Published private(set) var isSearchMode = false

    private var activeSearches: [MKLocalSearch] = []
    private var lastCenter: CLLocationCoordinate2D?
    /// 请求代次：新的请求开始就 +1，旧请求的回调直接丢弃，避免刷新后旧结果覆盖新结果
    private var requestGeneration = 0

    private func cancelActiveSearches() {
        activeSearches.forEach { $0.cancel() }
        activeSearches.removeAll()
    }

    /// 附近推荐地点：够准的坐标才搜；挪了 100 米以上、或还没结果时才重新搜
    func loadNearbyIfNeeded(center: CLLocationCoordinate2D?) {
        guard let center = center else { return }
        if let last = lastCenter {
            let moved = CLLocation(latitude: center.latitude, longitude: center.longitude)
                .distance(from: CLLocation(latitude: last.latitude, longitude: last.longitude))
            guard moved > 100 || places.isEmpty else { return }
        }
        loadNearby(center: center)
    }

    func loadNearby(center: CLLocationCoordinate2D) {
        cancelActiveSearches()
        requestGeneration += 1
        let generation = requestGeneration
        isSearchMode = false
        errorMessage = nil
        isLoading = true
        lastCenter = center
        let request = MKLocalPointsOfInterestRequest(center: center, radius: 2000)
        let search = MKLocalSearch(request: request)
        activeSearches.append(search)
        search.start { [weak self] response, error in
            guard let self = self, self.requestGeneration == generation else { return }
            if error != nil {
                // 附近兴趣点接口在国内常返回解析失败（MKErrorDomain error 5），
                // 改用关键字搜索兜底；转圈保持到兜底出结果
                self.loadNearbyFallback(center: center, generation: generation)
                return
            }
            DispatchQueue.main.async {
                self.isLoading = false
                self.places = (response?.mapItems ?? []).map { Self.place(from: $0, center: center) }
                    .sorted { $0.distance < $1.distance }
            }
        }
    }

    /// 兜底：兴趣点接口失败时，用“公司 / 工厂”两个关键字在附近各搜一遍再合并去重
    private func loadNearbyFallback(center: CLLocationCoordinate2D, generation: Int) {
        let group = DispatchGroup()
        var merged: [Place] = []
        for query in ["公司", "工厂"] {
            group.enter()
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.region = MKCoordinateRegion(center: center, latitudinalMeters: 2000, longitudinalMeters: 2000)
            request.resultTypes = [.pointOfInterest, .address]
            let search = MKLocalSearch(request: request)
            activeSearches.append(search)
            search.start { [weak self] response, error in
                guard let self = self else { group.leave(); return }
                let found = (response?.mapItems ?? []).map { Self.place(from: $0, center: center) }
                DispatchQueue.main.async {
                    if self.requestGeneration == generation {
                        merged.append(contentsOf: found)
                    }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            guard let self = self, self.requestGeneration == generation else { return }
            self.isLoading = false
            var seen = Set<String>()
            self.places = merged.filter { seen.insert($0.id).inserted }
                .sorted { $0.distance < $1.distance }
            if self.places.isEmpty {
                self.errorMessage = "附近地点暂时加载不出来，请点刷新重试，或直接手动输入位置"
            }
        }
    }

    /// 把地图搜索的英文错误转成中文提示
    static func friendlyErrorMessage(for error: Error) -> String {
        let nsError = error as NSError
        // MKError.Code 的 rawValue 是 UInt，NSError.code 是 Int，先保证非负再转
        if nsError.domain == MKErrorDomain, nsError.code >= 0,
           let code = MKError.Code(rawValue: UInt(nsError.code)) {
            switch code {
            case .decodingFailed: return "附近地点数据解析失败，地图服务可能暂时异常，请点刷新重试，或直接手动输入位置"
            case .loadingThrottled: return "请求太频繁，请稍后再试"
            case .serverFailure: return "地图服务器暂时不可用，请稍后重试"
            case .placemarkNotFound: return "附近没有找到地点"
            default: break
            }
        }
        return "查找失败，请检查网络后点刷新重试"
    }

    /// 关键字搜索附近地点（可搜到路名、门牌）；清空关键字回到推荐列表
    func search(query: String, center: CLLocationCoordinate2D) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { loadNearby(center: center); return }
        cancelActiveSearches()
        requestGeneration += 1
        let generation = requestGeneration
        isSearchMode = true
        errorMessage = nil
        isLoading = true
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        request.region = MKCoordinateRegion(center: center, latitudinalMeters: 2000, longitudinalMeters: 2000)
        request.resultTypes = [.pointOfInterest, .address]
        let search = MKLocalSearch(request: request)
        activeSearches.append(search)
        search.start { [weak self] response, error in
            guard let self = self, self.requestGeneration == generation else { return }
            DispatchQueue.main.async {
                self.isLoading = false
                if let error = error {
                    self.errorMessage = Self.friendlyErrorMessage(for: error)
                    return
                }
                self.places = (response?.mapItems ?? []).map { Self.place(from: $0, center: center) }
                    .sorted { $0.distance < $1.distance }
            }
        }
    }

    private static func place(from item: MKMapItem, center: CLLocationCoordinate2D) -> Place {
        let name = item.name ?? item.placemark.name ?? "未知地点"
        let coord = item.placemark.coordinate
        let distance = CLLocation(latitude: center.latitude, longitude: center.longitude)
            .distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
        let id = "\(name)|\(coord.latitude),\(coord.longitude)"
        return Place(id: id, name: name, address: addressLine(for: item.placemark), distance: distance)
    }

    /// 地址行：区 + 路 + 门牌，如“江宁区胜太西路66号”
    private static func addressLine(for placemark: CLPlacemark) -> String {
        var parts: [String] = []
        if let sub = placemark.subLocality, !parts.contains(sub) { parts.append(sub) }
        if let road = placemark.thoroughfare, !parts.contains(road) { parts.append(road) }
        if let number = placemark.subThoroughfare { parts.append(number) }
        if parts.isEmpty, let city = placemark.locality { parts.append(city) }
        return parts.joined()
    }
}

/// 距离显示：1000 米内写“258米”，以上写“1.2公里”
private func distanceText(_ distance: CLLocationDistance) -> String {
    if distance < 1000 { return "\(Int(distance))米" }
    return String(format: "%.1f公里", distance / 1000)
}

// MARK: - 选择地点（按截图样式：顶部搜索 + 附近推荐列表 + 底部锁定/刷新/常去地点）
struct LocationPickerView: View {
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var locationManager = LocationManager.shared
    @StateObject private var model = NearbyPlacePickerModel()
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var draft = ""
    @State private var showFavoritesOnly = false

    /// 是否已固定位置（手动选了地点/锁定了当前定位），固定后水印不再跟随自动定位
    private var isLocked: Bool {
        !settings.customLocationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var visiblePlaces: [NearbyPlacePickerModel.Place] {
        showFavoritesOnly ? model.places.filter { settings.isFavoritePlace($0.id) } : model.places
    }

    var body: some View {
        VStack(spacing: 0) {
            // 标题 + 关闭
            HStack {
                Text("选择地点")
                    .font(.headline)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundColor(.primary)
                        .padding(8)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal)
            .padding(.top, 8)

            // 当前市区 + 搜索
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(locationManager.currentArea ?? (locationManager.isAuthorized ? "定位中…" : "未定位"))
                        .font(.headline)
                    Text("当前定位区域")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("搜索附近地点", text: $query)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { searchNearby() }
                    if !query.isEmpty {
                        Button { query = ""; reloadNearby() } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(uiColor: .secondarySystemBackground))
                .cornerRadius(10)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            // 推荐 / 搜索结果 + 精度
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.isSearchMode ? "搜索结果" : "推荐")
                        .font(.headline)
                    Capsule()
                        .fill(Color.blue)
                        .frame(width: 28, height: 3)
                }
                Spacer()
                if let accuracy = locationManager.currentAccuracy {
                    Text("精度 ±\(Int(accuracy)) 米")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 4)

            Divider()

            // 地点列表
            if model.isLoading {
                Spacer()
                ProgressView("正在查找附近地点…")
                Spacer()
            } else if let error = model.errorMessage {
                Spacer()
                Text(error)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
                Spacer()
            } else if visiblePlaces.isEmpty {
                Spacer()
                Text(showFavoritesOnly ? "还没有常去地点，点右侧星标收藏" : (model.isSearchMode ? "没有搜到相关地点" : "附近没有找到地点"))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding()
                Spacer()
            } else {
                List {
                    ForEach(visiblePlaces) { place in
                        Button {
                            settings.customLocationText = place.name
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(place.name)
                                        .font(.headline)
                                        .foregroundColor(.primary)
                                        .lineLimit(1)
                                    HStack(spacing: 0) {
                                        if settings.isFavoritePlace(place.id) {
                                            Text("常去地点 · ")
                                                .foregroundColor(.blue)
                                        }
                                        Text(distanceText(place.distance) + (place.address.isEmpty ? "" : " · \(place.address)"))
                                            .foregroundColor(.secondary)
                                    }
                                    .font(.subheadline)
                                    .lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                if settings.customLocationText == place.name {
                                    Image(systemName: "checkmark")
                                        .foregroundColor(.blue)
                                        .font(.body.weight(.semibold))
                                }
                                Button {
                                    settings.toggleFavoritePlace(place.id)
                                } label: {
                                    Image(systemName: settings.isFavoritePlace(place.id) ? "star.fill" : "star")
                                        .foregroundColor(settings.isFavoritePlace(place.id) ? .yellow : .secondary)
                                }
                                .buttonStyle(.borderless)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.plain)
            }

            Divider()

            // 手动输入：地图上没有的名字直接写
            HStack(spacing: 8) {
                TextField("手动输入位置，如：一号库", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .cornerRadius(10)
                Button("使用") {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    settings.customLocationText = text
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            Divider()

            // 底部：锁定 / 刷新 / 常去地点
            HStack {
                Spacer()
                bottomButton(icon: isLocked ? "lock.fill" : "lock", title: isLocked ? "已锁定" : "锁定", disabled: !isLocked && locationManager.currentAddress == nil) {
                    if isLocked {
                        settings.customLocationText = ""
                    } else if let address = locationManager.currentAddress {
                        settings.customLocationText = address
                    }
                }
                Spacer()
                bottomButton(icon: "arrow.clockwise", title: "刷新", disabled: false) {
                    locationManager.requestRefresh()
                    if let center = locationManager.currentCoordinate {
                        model.loadNearby(center: center)
                    }
                }
                Spacer()
                bottomButton(icon: showFavoritesOnly ? "star.fill" : "star", title: "常去地点", disabled: false) {
                    showFavoritesOnly.toggle()
                }
                Spacer()
            }
            .padding(.vertical, 10)
            .background(Color(uiColor: .systemBackground))
        }
        .presentationDetents([.large, .medium])
        .presentationDragIndicator(.visible)
        .onAppear {
            draft = settings.customLocationText
            LocationManager.shared.startUpdating()
            model.loadNearbyIfNeeded(center: locationManager.currentCoordinate)
        }
        .onChange(of: locationManager.currentAddress) { _, _ in
            model.loadNearbyIfNeeded(center: locationManager.currentCoordinate)
        }
    }

    private func searchNearby() {
        guard let center = locationManager.currentCoordinate else { return }
        model.search(query: query, center: center)
    }

    private func reloadNearby() {
        guard let center = locationManager.currentCoordinate else { return }
        model.loadNearby(center: center)
    }

    private func bottomButton(icon: String, title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.title3)
                Text(title)
                    .font(.footnote)
            }
            .foregroundColor(.primary)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }
}

// MARK: - 水印效果预览（模拟照片上的水印条）
struct WatermarkPreview: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(
                colors: [Color(white: 0.42), Color(white: 0.16)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 4) {
                Text("2026-11-22 10:30:00")
                    .font(.system(size: 16 * CGFloat(settings.watermarkFontScale), weight: .semibold))
                Text("https://example.com/product/12345")
                    .font(.system(size: 13 * CGFloat(settings.watermarkFontScale), weight: .medium))
                    .opacity(0.9)
            }
            .foregroundColor(Color(uiColor: settings.resolvedWatermarkColor))
            .shadow(color: .black.opacity(0.8), radius: 1)
            .padding(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.55))
            )
            .padding(12)

            // 右下角：文字签名（上）+ 手机型号（下），框高紧贴两行实际文字，与照片实际排版一致
            VStack(alignment: .trailing, spacing: 2) {
                if !settings.watermarkSignatureText.isEmpty {
                    Text(settings.watermarkSignatureText)
                        .font(Font(settings.signatureFont(size: 18 * CGFloat(settings.watermarkFontScale))))
                }
                Text(DeviceModel.displayName)
                    .font(.system(size: 13 * CGFloat(settings.watermarkFontScale), weight: .medium))
                    .opacity(0.9)
            }
            .foregroundColor(Color(uiColor: settings.resolvedWatermarkColor))
            .shadow(color: .black.opacity(0.8), radius: 1)
            .padding(EdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10))
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.55))
            )
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .bottomTrailing)
        }
        .frame(height: settings.watermarkSignatureText.isEmpty ? 140 : 180)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.vertical, 4)
    }
}

// MARK: - 扫描器包装视图
struct ScannerWrapperView: UIViewControllerRepresentable {
    var onScan: (String, String) -> Void
    var onPhotoCaptured: ((UIImage) -> Void)?
    var onPhotoCaptureFailed: ((String) -> Void)?
    @Binding var controller: QRScannerViewController?
    /// 镜头列表（0.5x / 1x / 3x…）
    @Binding var lensTitles: [String]
    /// 取景框（视图坐标），相机层据此只在框内识别
    @Binding var scanRegion: CGRect
    var onZoomChanged: ((CGFloat) -> Void)?

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onScan = onScan
        vc.onPhotoCaptured = onPhotoCaptured
        vc.onPhotoCaptureFailed = onPhotoCaptureFailed
        vc.onLensesChanged = { titles, _ in
            lensTitles = titles
        }
        vc.onZoomChanged = { value in
            onZoomChanged?(value)
        }
        DispatchQueue.main.async {
            controller = vc
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        uiViewController.recognizeAnyCode = SettingsManager.shared.recognizeAnyCode
        if !scanRegion.isEmpty { uiViewController.setScanRegion(scanRegion) }
        uiViewController.onScan = onScan
        uiViewController.onPhotoCaptured = onPhotoCaptured
        uiViewController.onPhotoCaptureFailed = onPhotoCaptureFailed
        uiViewController.onZoomChanged = { value in
            onZoomChanged?(value)
        }
    }
}

// MARK: - 动态扫描线（上下往返移动）
struct ScanLineOverlay: View {
    /// 扫描线只在取景框内往返
    var region: CGRect
    var screenWidth: CGFloat

    var body: some View {
        // 原来用 .animation（跟屏幕刷新率走，60/120fps 全量重绘）。
        // 扫描线只是缓慢往返，30fps 完全看不出来，重绘次数直接砍半以上
        TimelineView(.periodic(from: .now, by: 1.0 / 30)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            // 0..1 往返，2 秒一轮；由时间驱动，避免 withAnimation 在部分系统上不启动
            let phase = (sin(t * Double.pi) + 1) / 2
            let top = region.minY + 10
            let bottom = region.maxY - 10
            // 扫描线长度与取景框同宽：两端不超出框边
            ScanLine(barWidth: region.width)
                .position(
                    x: region.midX,
                    y: top + (bottom - top) * phase
                )
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 取景框四角
// MARK: - 框外磨砂玻璃
struct ScanGlassScrim: View {
    var region: CGRect
    /// 0 = 最浓（默认），1 = 完全透明
    var transparency: Double = 0.4

    /// 把透明度换算成强度系数：默认 0.4 对应原来的观感
    private var strength: Double {
        min(max((1 - transparency) / 0.6, 0), 1.7)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // 毛玻璃材质：只保留框外的部分
            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(min(strength, 1))
                .mask(ScanHole(region: region).fill(style: FillStyle(eoFill: true)))

            // 再压一层暗色，让框内明显更亮，和系统相机的取景框观感一致
            LinearGradient(
                colors: [
                    Color.black.opacity(min(0.42 * strength, 0.9)),
                    Color.black.opacity(min(0.22 * strength, 0.9)),
                    Color.black.opacity(min(0.46 * strength, 0.9))
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .mask(ScanHole(region: region).fill(style: FillStyle(eoFill: true)))

            // 框边一圈柔光，玻璃与取景框的过渡
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.22), lineWidth: 1)
                .frame(width: region.width, height: region.height)
                .shadow(color: Color.black.opacity(0.35), radius: 10)
                .offset(x: region.minX, y: region.minY)
        }
        .allowsHitTesting(false)
    }
}

/// 全屏矩形挖掉取景框（偶奇填充）
struct ScanHole: Shape {
    var region: CGRect
    var cornerRadius: CGFloat = 16

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(rect)
        guard region.width > 2, region.height > 2 else { return path }
        path.addRoundedRect(in: region, cornerSize: CGSize(width: cornerRadius, height: cornerRadius))
        return path
    }
}

struct ScanFrameOverlay: View {
    var region: CGRect
    /// 扫到码时框角闪绿光
    var highlight: Bool = false

    var body: some View {
        Canvas { ctx, _ in
            guard region.width > 2, region.height > 2 else { return }
            // 四角加粗的 L 形角标
            let arm: CGFloat = min(28, min(region.width, region.height) * 0.12)
            var corners = Path()
            // 左上
            corners.move(to: CGPoint(x: region.minX, y: region.minY + arm))
            corners.addLine(to: CGPoint(x: region.minX, y: region.minY + 8))
            corners.addQuadCurve(to: CGPoint(x: region.minX + 8, y: region.minY),
                                 control: CGPoint(x: region.minX, y: region.minY))
            corners.addLine(to: CGPoint(x: region.minX + arm, y: region.minY))
            // 右上
            corners.move(to: CGPoint(x: region.maxX - arm, y: region.minY))
            corners.addLine(to: CGPoint(x: region.maxX - 8, y: region.minY))
            corners.addQuadCurve(to: CGPoint(x: region.maxX, y: region.minY + 8),
                                 control: CGPoint(x: region.maxX, y: region.minY))
            corners.addLine(to: CGPoint(x: region.maxX, y: region.minY + arm))
            // 左下
            corners.move(to: CGPoint(x: region.minX, y: region.maxY - arm))
            corners.addLine(to: CGPoint(x: region.minX, y: region.maxY - 8))
            corners.addQuadCurve(to: CGPoint(x: region.minX + 8, y: region.maxY),
                                 control: CGPoint(x: region.minX, y: region.maxY))
            corners.addLine(to: CGPoint(x: region.minX + arm, y: region.maxY))
            // 右下
            corners.move(to: CGPoint(x: region.maxX - arm, y: region.maxY))
            corners.addLine(to: CGPoint(x: region.maxX - 8, y: region.maxY))
            corners.addQuadCurve(to: CGPoint(x: region.maxX, y: region.maxY - 8),
                                 control: CGPoint(x: region.maxX, y: region.maxY))
            corners.addLine(to: CGPoint(x: region.maxX, y: region.maxY - arm))

            ctx.stroke(corners, with: .color(highlight ? .green : .white.opacity(0.92)),
                       style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
        }
        .shadow(color: highlight ? Color.green.opacity(0.9) : Color.clear, radius: highlight ? 12 : 0)
        .allowsHitTesting(false)
    }
}

// MARK: - 扫描线
struct ScanLine: View {
    let barWidth: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(
                LinearGradient(
                    colors: [
                        Color.green.opacity(0),
                        Color.green.opacity(0.9),
                        Color.green.opacity(0)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(width: barWidth, height: 2)
            .shadow(color: .green.opacity(0.8), radius: 6, x: 0, y: 0)
    }
}


// MARK: - 照片全屏查看
private struct FullPhotoView: View {
    let image: UIImage
    let onClose: () -> Void

    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.opacity(0.97).ignoresSafeArea()

            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .offset(offset)
                .gesture(MagnifyGesture()
                    .onChanged { value in
                        scale = min(max(lastScale * value.magnification, 1), 5)
                    }
                    .onEnded { _ in
                        lastScale = scale
                        if scale <= 1.01 {
                            withAnimation(.easeOut(duration: 0.15)) { offset = .zero }
                            lastOffset = .zero
                        }
                    }
                )
                .simultaneousGesture(DragGesture()
                    .onChanged { value in
                        guard scale > 1 else { return }
                        offset = CGSize(width: lastOffset.width + value.translation.width,
                                        height: lastOffset.height + value.translation.height)
                    }
                    .onEnded { _ in lastOffset = offset }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if scale > 1 {
                            scale = 1
                            offset = .zero
                            lastOffset = .zero
                        } else {
                            scale = 2.5
                        }
                        lastScale = scale
                    }
                }

            VStack {
                HStack {
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(Color.white.opacity(0.18)))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Spacer()

                Text("双指缩放 · 双击放大 · 上滑关闭")
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.45))
                    .padding(.bottom, 28)
            }
        }
        .gesture(DragGesture(minimumDistance: 24)
            .onEnded { value in
                if scale <= 1.01 && value.translation.height > 90 { onClose() }
            }
        )
    }
}

// MARK: - 变焦转盘（对齐系统相机：整块圆盘 + 跟随旋转的刻度与焦段标注）
struct ZoomDialView: View {
    /// 标注档位（升序）：物理镜头 + 2x + 最大数码倍率
    var stops: [CGFloat]
    /// 只给物理镜头准备焦段标注（0.5 → 13MM / 1 → 24MM / 5 → 120MM）
    var mmLabels: [CGFloat: String] = [:]
    var maxZoom: CGFloat
    @Binding var zoom: CGFloat
    var onLive: (CGFloat) -> Void
    var onEnd: (CGFloat) -> Void
    var onPick: (CGFloat) -> Void

    @State private var baseNorm: Double?

    private let low: CGFloat = 0.5
    /// 每个对数倍率对应的角度：按系统相机实测约 22°/log，0.5x→25x 约 86°
    private let degPerLog: Double = 22
    /// 细刻度角间距（度）
    private let tickStep: Double = 0.9

    private var spanDeg: Double {
        max(degPerLog * log(Double(max(maxZoom, high) / low)), 24)
    }
    private var high: CGFloat { max(maxZoom, 1) }

    private func norm(_ z: CGFloat) -> Double {
        let l = log(Double(low))
        let h = log(Double(high))
        guard h > l else { return 0.5 }
        let v = (log(Double(min(max(z, low), high))) - l) / (h - l)
        return min(max(v, 0), 1)
    }

    private func zoom(forNorm n: Double) -> CGFloat {
        let l = log(Double(low))
        let h = log(Double(high))
        return CGFloat(exp(l + min(max(n, 0), 1) * (h - l)))
    }

    private func stopLabel(_ z: CGFloat) -> String {
        abs(z - z.rounded()) < 0.05 ? "\(Int(z.rounded()))" : String(format: "%.1f", z)
    }

    var body: some View {
        GeometryReader { geo in
            let width = Double(max(geo.size.width, 1))
            let height = Double(max(geo.size.height, 1))
            // 系统相机：圆盘半径约为屏宽 0.58，弧段盖满整条底边
            let radius = width * 0.58
            let centerY = 8 + 12 + radius
            let center = CGPoint(x: width / 2, y: centerY)
            let half = spanDeg / 2
            let edgeDeg = 74.0

            Canvas { ctx, _ in
                let base = norm(zoom)

                // 圆盘：上半弧 + 铺到画面底部，边缘即刻度所在弧线
                var dome = Path()
                dome.addArc(center: center, radius: radius,
                            startAngle: .degrees(-90 - edgeDeg), endAngle: .degrees(-90 + edgeDeg),
                            clockwise: false)
                dome.addLine(to: CGPoint(x: width + 60, y: height + 60))
                dome.addLine(to: CGPoint(x: -60, y: height + 60))
                dome.closeSubpath()
                ctx.fill(dome, with: .linearGradient(
                    Gradient(colors: [Color(white: 0.16).opacity(0.55), Color(white: 0.09).opacity(0.42)]),
                    startPoint: CGPoint(x: 0, y: centerY - radius),
                    endPoint: CGPoint(x: 0, y: centerY + radius * 0.5)
                ))

                // 弧顶一条细高光，勾出圆盘边缘
                var rim = Path()
                rim.addArc(center: center, radius: radius,
                           startAngle: .degrees(-90 - edgeDeg), endAngle: .degrees(-90 + edgeDeg),
                           clockwise: false)
                ctx.stroke(rim, with: .color(.white.opacity(0.16)),
                           style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

                // 刻度：细刻度等角度分布，每 4 根一根主刻度
                let shift = (base * spanDeg).truncatingRemainder(dividingBy: tickStep)
                let count = Int(ceil((edgeDeg + 4) / tickStep))
                for i in -count...count {
                    let delta = Double(i) * tickStep - shift
                    guard abs(delta) <= edgeDeg else { continue }
                    let rad = (delta - 90) * Double.pi / 180
                    let dx = cos(rad)
                    let dy = sin(rad)
                    let isMajor = i % 4 == 0
                    let len = isMajor ? 11.0 : 5.5
                    let innerR = radius - len
                    var tick = Path()
                    tick.move(to: CGPoint(x: center.x + dx * innerR, y: center.y + dy * innerR))
                    tick.addLine(to: CGPoint(x: center.x + dx * (radius - 1.5), y: center.y + dy * (radius - 1.5)))
                    ctx.stroke(tick, with: .color(.white.opacity(isMajor ? 0.9 : 0.34)),
                               style: StrokeStyle(lineWidth: isMajor ? 1.9 : 0.85, lineCap: .round))
                }

                // 档位：数字 + 焦段，整体随弧旋转
                for stop in stops {
                    let delta = (norm(stop) - base) * spanDeg
                    guard abs(delta) <= half + 2 else { continue }
                    // 正落在该档位上时，数字让位给中间的黄色当前倍率（和系统相机一致）
                    guard abs(delta) > 2.2 else { continue }
                    let rad = (delta - 90) * Double.pi / 180
                    let r = radius - 46
                    let point = CGPoint(x: center.x + cos(rad) * r, y: center.y + sin(rad) * r)
                    ctx.drawLayer { layer in
                        layer.translateBy(x: point.x, y: point.y)
                        layer.rotate(by: .degrees(delta))
                        layer.draw(
                            Text(stopLabel(stop))
                                .font(.system(size: 16.5, weight: .semibold))
                                .foregroundColor(.white.opacity(0.95)),
                            at: CGPoint(x: 0, y: mmLabels[stop] == nil ? 0 : -8)
                        )
                        if let mm = mmLabels[stop] {
                            layer.draw(
                                Text(mm)
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundColor(.white.opacity(0.38)),
                                at: CGPoint(x: 0, y: 11)
                            )
                        }
                    }
                }

                // 顶端指针（系统相机那个小黄三角）
                var pointer = Path()
                pointer.move(to: CGPoint(x: center.x - 5.5, y: centerY - radius - 13))
                pointer.addLine(to: CGPoint(x: center.x + 5.5, y: centerY - radius - 13))
                pointer.addLine(to: CGPoint(x: center.x, y: centerY - radius + 1))
                pointer.closeSubpath()
                ctx.fill(pointer, with: .color(.yellow))

                // 当前倍率
                let isInt = abs(zoom - zoom.rounded()) < 0.06
                let current = isInt ? "\(Int(zoom.rounded()))x" : String(format: "%.1fx", zoom)
                ctx.draw(
                    Text(current)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.yellow),
                    at: CGPoint(x: center.x, y: centerY - radius + 40)
                )
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if baseNorm == nil { baseNorm = norm(zoom) }
                        guard let base = baseNorm else { return }
                        let moved = Double(value.translation.width)
                        guard abs(moved) > 0.5 else { return }
                        let n = min(max(base - moved / width * 0.9, 0), 1)
                        onLive(zoom(forNorm: n))
                    }
                    .onEnded { value in
                        let moved = abs(value.translation.width) + abs(value.translation.height)
                        baseNorm = nil
                        if moved < 8 {
                            // 点数字直接切档，和系统相机一致
                            let base = norm(zoom)
                            var best: (CGFloat, CGFloat)?
                            for stop in stops {
                                let delta = (norm(stop) - base) * spanDeg
                                let rad = (delta - 90) * Double.pi / 180
                                let r = radius - 46
                                let p = CGPoint(x: center.x + cos(rad) * r, y: center.y + sin(rad) * r)
                                let d = hypot(value.location.x - p.x, value.location.y - p.y)
                                if d < 46, best == nil || d < best!.1 { best = (stop, d) }
                            }
                            if let pick = best?.0 { onPick(pick) }
                        } else {
                            onEnd(zoom)
                        }
                    }
            )
        }
    }
}
