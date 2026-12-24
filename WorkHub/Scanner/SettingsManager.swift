//
//  SettingsManager.swift
//  QRScanner
//
//  Created by 史冬亮 on 2026/8/15.
//

import Foundation
import CoreGraphics
import Combine
import AVFoundation
import UIKit
import CoreImage

class SettingsManager: ObservableObject {
    static let shared = SettingsManager()
    
    private let autoSavePhotoKey = "auto_save_photo_enabled"
    private let photoQualityKey = "photo_quality_preset"
    private let watermarkFontSizeKey = "watermark_font_size"
    private let showLocationInWatermarkKey = "show_location_in_watermark"
    private let customLocationTextKey = "custom_location_text"
    private let favoritePlaceIDsKey = "favorite_place_ids"
    private let watermarkColorKey = "watermark_color_key"
    private let watermarkFontScaleKey = "watermark_font_scale"
    private let watermarkCustomColorKey = "watermark_custom_color_hex"
    private let recognizeAnyCodeKey = "recognize_any_code"
    private let scanGlassTransparencyKey = "scan_glass_transparency"
    private let flashModeKey = "flash_mode"
    private let manualPhotoVINKey = "manual_photo_vin_enabled"
    private let watermarkSignatureTextKey = "watermark_signature_text"
    private let watermarkSignatureFontKey = "watermark_signature_font"
    private let scanCopyOnlyKey = "scan_copy_only"
    
    // MARK: 水印文字颜色选项
    enum WatermarkColor: String, CaseIterable, Identifiable {
        case white = "白色"
        case black = "黑色"
        case yellow = "黄色"
        case red = "红色"
        case green = "绿色"
        
        var id: String { rawValue }
        
        var uiColor: UIColor {
            switch self {
            case .white: return .white
            case .black: return .black
            case .yellow: return .systemYellow
            case .red: return .systemRed
            case .green: return .systemGreen
            }
        }
        
        var description: String {
            switch self {
            case .white: return "白色（照片默认，对比度高）"
            case .black: return "黑色，适合亮背景照片"
            case .yellow: return "黄色，醒目"
            case .red: return "红色"
            case .green: return "绿色"
            }
        }
    }
    
    enum PhotoQuality: String, CaseIterable, Identifiable {
        case low = "低"
        case medium = "中"
        case high = "高"
        case photo = "最高"
        
        var id: String { rawValue }
        
        /// AVCaptureSession 会话采集预设（相机预览流）
        /// 关键：一维码最窄的条只有 1–2 像素宽，采集流低于 720p 时条码基本解不出来，
        /// 所以低/中档不再使用 .low(192x144)/.medium(480x360)，统一抬到 720p / 1080p。
        /// 高档与最高档直接用 .photo（全传感器分辨率），兼顾文字细节与远距离条码。
        var sessionPreset: AVCaptureSession.Preset {
            switch self {
            case .low: return .hd1280x720
            case .medium: return .hd1920x1080
            case .high: return .photo
            case .photo: return .photo
            }
        }
        
        /// 输出图片最大像素边长（拍照后重采样缩放，真正控制文件分辨率）
        var maxOutputPixelSide: CGFloat {
            switch self {
            case .low:    return 1280
            case .medium: return 1920
            case .high:   return 3000
            case .photo:  return 0 // 0 = 不缩放，使用原始相机像素
            }
        }
        
        /// ✅ JPEG压缩质量 0~1，越大越清晰，文件越大
        var jpegQuality: CGFloat {
            switch self {
            case .low:    return 0.60
            case .medium: return 0.78
            case .high:   return 0.90
            case .photo:  return 0.98
            }
        }
        
        var description: String {
            switch self {
            case .low: return "低清晰度，最长边1280像素（采集仍保持720p，不影响扫码）"
            case .medium: return "中等清晰度，最长边1920像素，平衡画质与体积"
            case .high: return "高清晰度，最长边3000像素，开启锐化"
            case .photo: return "最高清晰度，原始相机像素，开启锐化"
            }
        }
    }

    /// 拍照闪光灯：自动 = 光线暗时闪光；开 = 每次都闪；关 = 不闪光
    enum FlashMode: String, CaseIterable, Identifiable {
        case auto = "自动"
        case on = "开"
        case off = "关"

        var id: String { rawValue }

        /// 点一下切下一个：自动 → 开 → 关 → 自动（和手机相机一样）
        var next: FlashMode {
            switch self {
            case .auto: return .on
            case .on: return .off
            case .off: return .auto
            }
        }

        var description: String {
            switch self {
            case .auto: return "光线暗时自动闪光"
            case .on: return "每次拍照都闪光"
            case .off: return "拍照不闪光"
            }
        }
    }

    /// 水印文字大小档位，绘制水印时映射为实际字体大小
    enum WatermarkFontSize: String, CaseIterable, Identifiable {
        case small = "小"
        case medium = "中"
        case large = "大"

        var id: String { rawValue }

        /// 时间水印字体大小
        var timeFontSize: CGFloat {
            switch self {
            case .small: return 13
            case .medium: return 20
            case .large: return 27
            }
        }

        /// 内容水印字体大小
        var contentFontSize: CGFloat {
            switch self {
            case .small: return 10
            case .medium: return 16
            case .large: return 22
            }
        }

        var description: String {
            switch self {
            case .small: return "小字号，水印更低调"
            case .medium: return "中等字号（默认）"
            case .large: return "大字号，远距离更清晰"
            }
        }
    }
    
    @Published var autoSavePhoto: Bool {
        didSet {
            UserDefaults.standard.set(autoSavePhoto, forKey: autoSavePhotoKey)
        }
    }
    
    /// 识别范围：开 = 任何二维码/条形码都识别；关 = 只识别 L 开头的 17 位车架号
    @Published var recognizeAnyCode: Bool {
        didSet {
            UserDefaults.standard.set(recognizeAnyCode, forKey: recognizeAnyCodeKey)
        }
    }

    /// 扫描界面取景框外玻璃的透明度：0 = 最浓（默认观感），1 = 完全透明
    @Published var scanGlassTransparency: Double {
        didSet {
            UserDefaults.standard.set(scanGlassTransparency, forKey: scanGlassTransparencyKey)
        }
    }

    /// 拍照闪光灯模式
    @Published var flashMode: FlashMode {
        didSet {
            UserDefaults.standard.set(flashMode.rawValue, forKey: flashModeKey)
        }
    }

    /// 扫描后复制车架号：开 = 识别成功自动把车架号复制到剪贴板，记录自动保存
    /// 不记方向，不弹方向选择/照片预览，短暂提示后连扫下一辆（自动拍照开着时
    /// 照片照常拍并自动存相册）；关 = 现有流程（选方向/预览）。默认关。
    @Published var scanCopyOnly: Bool {
        didSet {
            UserDefaults.standard.set(scanCopyOnly, forKey: scanCopyOnlyKey)
        }
    }

    /// 手动拍照：开 = 从剪贴板取车架号，确认后水印里带上；关 = 直接拍照，不读剪贴板
    @Published var manualPhotoVIN: Bool {
        didSet {
            UserDefaults.standard.set(manualPhotoVIN, forKey: manualPhotoVINKey)
        }
    }
    
    @Published var photoQuality: PhotoQuality {
        didSet {
            UserDefaults.standard.set(photoQuality.rawValue, forKey: photoQualityKey)
        }
    }

    @Published var watermarkFontSize: WatermarkFontSize {
        didSet {
            UserDefaults.standard.set(watermarkFontSize.rawValue, forKey: watermarkFontSizeKey)
        }
    }

    /// 是否在水印中附加当前位置信息
    @Published var showLocationInWatermark: Bool {
        didSet {
            UserDefaults.standard.set(showLocationInWatermark, forKey: showLocationInWatermarkKey)
        }
    }

    /// 手动选的位置文字（「选择位置」里定的）；非空时水印用它，不用自动定位
    @Published var customLocationText: String {
        didSet {
            UserDefaults.standard.set(customLocationText, forKey: customLocationTextKey)
        }
    }
    
    /// ✅ 水印文字颜色
    @Published var watermarkColor: WatermarkColor {
        didSet {
            UserDefaults.standard.set(watermarkColor.rawValue, forKey: watermarkColorKey)
        }
    }

    /// 水印字号倍率：在所选档位基础上整体放大/缩小（0.6 ~ 2.0，1.0 为档位原始大小）
    @Published var watermarkFontScale: Double {
        didSet {
            UserDefaults.standard.set(watermarkFontScale, forKey: watermarkFontScaleKey)
        }
    }

    /// 自定义水印颜色（6 位 16 进制，如 "E53935"）；nil 表示使用预设颜色
    @Published var watermarkCustomColorHex: String? {
        didSet {
            if let hex = watermarkCustomColorHex {
                UserDefaults.standard.set(hex, forKey: watermarkCustomColorKey)
            } else {
                UserDefaults.standard.removeObject(forKey: watermarkCustomColorKey)
            }
        }
    }

    /// 文字签名（姓名）：空字符串表示不显示签名
    @Published var watermarkSignatureText: String {
        didSet {
            UserDefaults.standard.set(watermarkSignatureText, forKey: watermarkSignatureTextKey)
        }
    }

    /// 签名字体标识（见 SignatureFont）；存标识不存字体名，换机/系统升级靠运行时可用性过滤
    @Published var watermarkSignatureFont: String {
        didSet {
            UserDefaults.standard.set(watermarkSignatureFont, forKey: watermarkSignatureFontKey)
        }
    }

    /// 签名实际用的字体：所选字体不可用时回退系统半粗体
    func signatureFont(size: CGFloat) -> UIFont {
        SignatureFont.font(identifier: watermarkSignatureFont, size: size)
    }

    // MARK: - 设置项快照（供备份文件导出/导入）

    /// 参与备份文件的设置键
    var backupSettingKeys: [String] {
        [autoSavePhotoKey, photoQualityKey, watermarkFontSizeKey,
         showLocationInWatermarkKey, customLocationTextKey, watermarkColorKey, watermarkFontScaleKey,
         watermarkCustomColorKey, recognizeAnyCodeKey, scanGlassTransparencyKey, flashModeKey,
         manualPhotoVINKey, watermarkSignatureTextKey, watermarkSignatureFontKey, scanCopyOnlyKey]
    }

    /// 导出成「类型前缀 + 值」的字符串字典，方便塞进 JSON 快照
    func exportForBackup() -> [String: String] {
        var result: [String: String] = [:]
        for key in backupSettingKeys {
            guard let value = UserDefaults.standard.object(forKey: key) else { continue }
            switch value {
            case let flag as Bool:
                result[key] = "b:" + (flag ? "1" : "0")
            case let number as Double:
                result[key] = "d:\(number)"
            case let integer as Int:
                result[key] = "i:\(integer)"
            case let text as String:
                result[key] = "s:" + text
            default:
                break
            }
        }
        return result
    }

    /// 从备份快照写回本机，并把内存里的值刷新一遍（界面立刻生效）
    /// 旧实现不校验 key：任意备份文件都能往 UserDefaults 写任意键；数值也不校验范围。
    func applyFromBackup(_ values: [String: String]) {
        guard !values.isEmpty else { return }
        let defaults = UserDefaults.standard
        for (key, raw) in values {
            guard backupSettingKeys.contains(key) else { continue }
            guard raw.count >= 2, let kind = raw.first else { continue }
            let body = String(raw.dropFirst(2))
            switch kind {
            case "b":
                guard body == "0" || body == "1" else { continue }
                defaults.set(body == "1", forKey: key)
            case "d":
                guard let v = Double(body), v.isFinite else { continue }
                defaults.set(v, forKey: key)
            case "i": if let v = Int(body) { defaults.set(v, forKey: key) }
            case "s":
                if body.isEmpty {
                    defaults.removeObject(forKey: key)
                } else {
                    defaults.set(body, forKey: key)
                }
            default: break
            }
        }
        reloadFromDefaults()
    }

    /// 把 UserDefaults 里的值重新读进 @Published 属性
    func reloadFromDefaults() {
        let defaults = UserDefaults.standard
        autoSavePhoto = defaults.bool(forKey: autoSavePhotoKey)
        manualPhotoVIN = defaults.object(forKey: manualPhotoVINKey) as? Bool ?? true
        scanCopyOnly = defaults.object(forKey: scanCopyOnlyKey) as? Bool ?? false
        recognizeAnyCode = defaults.object(forKey: recognizeAnyCodeKey) as? Bool ?? true
        scanGlassTransparency = min(max(defaults.object(forKey: scanGlassTransparencyKey) as? Double ?? 0.4, 0), 1)
        showLocationInWatermark = defaults.object(forKey: showLocationInWatermarkKey) as? Bool ?? false
        customLocationText = defaults.string(forKey: customLocationTextKey) ?? ""
        if let value = defaults.string(forKey: photoQualityKey),
           let quality = PhotoQuality.allCases.first(where: { $0.rawValue == value }) {
            photoQuality = quality
        }
        if let value = defaults.string(forKey: watermarkFontSizeKey),
           let size = WatermarkFontSize.allCases.first(where: { $0.rawValue == value }) {
            watermarkFontSize = size
        }
        if let value = defaults.string(forKey: watermarkColorKey),
           let color = WatermarkColor.allCases.first(where: { $0.rawValue == value }) {
            watermarkColor = color
        }
        if let value = defaults.string(forKey: flashModeKey),
           let mode = FlashMode.allCases.first(where: { $0.rawValue == value }) {
            flashMode = mode
        }
        if defaults.object(forKey: watermarkFontScaleKey) != nil {
            watermarkFontScale = min(max(defaults.double(forKey: watermarkFontScaleKey), 0.6), 2.0)
        }
        watermarkCustomColorHex = defaults.string(forKey: watermarkCustomColorKey)
        watermarkSignatureText = defaults.string(forKey: watermarkSignatureTextKey) ?? ""
        watermarkSignatureFont = defaults.string(forKey: watermarkSignatureFontKey) ?? SignatureFont.defaultIdentifier
    }


    /// 水印真正用的位置文字：手动选的位置优先，否则用自动定位的地址
    var watermarkLocationText: String? {
        let custom = customLocationText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        return LocationManager.shared.currentAddress
    }

    /// 收藏的地点 id（常去地点），存“名字|纬度,经度”；不进备份文件
    @Published private(set) var favoritePlaceIDs: [String] = []

    func isFavoritePlace(_ id: String) -> Bool { favoritePlaceIDs.contains(id) }

    func toggleFavoritePlace(_ id: String) {
        if let index = favoritePlaceIDs.firstIndex(of: id) {
            favoritePlaceIDs.remove(at: index)
        } else {
            favoritePlaceIDs.insert(id, at: 0)
        }
        UserDefaults.standard.set(favoritePlaceIDs, forKey: favoritePlaceIDsKey)
    }

    /// 绘制水印时真正使用的颜色：自定义色优先，否则用预设色
    var resolvedWatermarkColor: UIColor {
        if let hex = watermarkCustomColorHex, let color = UIColor(hexString: hex) {
            return color
        }
        return watermarkColor.uiColor
    }

    /// 设置页副标题：当前颜色描述
    private init() {
        self.autoSavePhoto = UserDefaults.standard.bool(forKey: autoSavePhotoKey)
        self.manualPhotoVIN = UserDefaults.standard.object(forKey: manualPhotoVINKey) as? Bool ?? true
        self.scanCopyOnly = UserDefaults.standard.object(forKey: scanCopyOnlyKey) as? Bool ?? false
        self.recognizeAnyCode = UserDefaults.standard.object(forKey: recognizeAnyCodeKey) as? Bool ?? true
        self.scanGlassTransparency = UserDefaults.standard.object(forKey: scanGlassTransparencyKey) as? Double ?? 0.4
        
        let savedQuality = UserDefaults.standard.string(forKey: photoQualityKey)
        self.photoQuality = PhotoQuality.allCases.first { $0.rawValue == savedQuality } ?? .photo

        let savedWatermarkSize = UserDefaults.standard.string(forKey: watermarkFontSizeKey)
        self.watermarkFontSize = WatermarkFontSize.allCases.first { $0.rawValue == savedWatermarkSize } ?? .medium

        self.showLocationInWatermark = UserDefaults.standard.object(forKey: showLocationInWatermarkKey) as? Bool ?? false
        self.customLocationText = UserDefaults.standard.string(forKey: customLocationTextKey) ?? ""
        self.favoritePlaceIDs = UserDefaults.standard.stringArray(forKey: favoritePlaceIDsKey) ?? []
        
        // ✅ 读取保存的水印颜色，默认白色
        let savedColor = UserDefaults.standard.string(forKey: watermarkColorKey)
        self.watermarkColor = WatermarkColor.allCases.first { $0.rawValue == savedColor } ?? .white

        let savedFontScale = UserDefaults.standard.object(forKey: watermarkFontScaleKey) as? Double
        self.watermarkFontScale = savedFontScale ?? 1.0
        self.watermarkCustomColorHex = UserDefaults.standard.string(forKey: watermarkCustomColorKey)
        self.watermarkSignatureText = UserDefaults.standard.string(forKey: watermarkSignatureTextKey) ?? ""
        self.watermarkSignatureFont = UserDefaults.standard.string(forKey: watermarkSignatureFontKey) ?? SignatureFont.defaultIdentifier

        let savedFlashMode = UserDefaults.standard.string(forKey: flashModeKey)
        self.flashMode = FlashMode.allCases.first { $0.rawValue == savedFlashMode } ?? .auto
    }
    
    /// 水印排版的设计基准宽度（像素）。
    /// 字号、内边距、边距、圆角等都按「图片实际宽度 / 该基准」等比缩放，
    /// 保证低清晰度与最高清晰度下拍到的大图，水印观感一致。
    static let watermarkDesignWidth: CGFloat = 1280

    // MARK: 图片处理入口：缩放 + 锐化
    func processPhoto(_ image: UIImage) -> UIImage {
        let quality = photoQuality
        var resultImg = scaleImage(image, maxSide: quality.maxOutputPixelSide)
        
        // 全部档位都锐化：缩放会把字磨虚，低/中档缩得最多，最需要锐化补回来
        resultImg = sharpenImage(resultImg, radius: 0.8, sharpness: 0.35)
        return resultImg
    }
    
    // MARK: 图片缩放工具：按最长边限制像素，保持宽高比
    /// 将UIImage按最大边长缩放，maxSide=0返回原图不缩放
    func scaleImage(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        guard maxSide > 0 else { return image }

        let originalSize = image.size
        guard originalSize.width > 0, originalSize.height > 0 else { return image }
        let scale: CGFloat
        if originalSize.width > originalSize.height {
            scale = maxSide / originalSize.width
        } else {
            scale = maxSide / originalSize.height
        }
        if scale >= 1.0 { return image }
        
        let newSize = CGSize(width: originalSize.width * scale, height: originalSize.height * scale)
        UIGraphicsBeginImageContextWithOptions(newSize, true, image.scale)
        // 高质量插值：默认的线性插值把 4032px 缩到 1280/1920 时字会发虚，
        // .high 用更好的重采样，缩下来的字更锐
        if let context = UIGraphicsGetCurrentContext() {
            context.interpolationQuality = .high
        }
        image.draw(in: CGRect(origin: .zero, size: newSize))
        let scaled = UIGraphicsGetImageFromCurrentImageContext()
        UIGraphicsEndImageContext()
        return scaled ?? image
    }
    
    /// 锐化共用的 CIContext：每次新建都会重新编译内核，又慢又费电
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    // MARK: CoreImage 锐化（提升观感清晰度）
    /// 锐化，radius范围0~2，sharpness建议0.2~0.5，不要过高
    private func sharpenImage(_ image: UIImage, radius: Float, sharpness: Float) -> UIImage {
        guard let cgImg = image.cgImage else { return image }
        let ciInput = CIImage(cgImage: cgImg)
        guard let filter = CIFilter(name: "CISharpenLuminance") else { return image }
        filter.setValue(ciInput, forKey: kCIInputImageKey)
        filter.setValue(radius, forKey: kCIInputRadiusKey)
        filter.setValue(sharpness, forKey: kCIInputSharpnessKey)
        
        guard let ciOutput = filter.outputImage else { return image }
        guard let outCGImage = Self.sharedCIContext.createCGImage(ciOutput, from: ciOutput.extent) else {
            return image
        }
        return UIImage(cgImage: outCGImage, scale: image.scale, orientation: image.imageOrientation)
    }
}

// MARK: - UIColor 与 16 进制互转（自定义水印颜色持久化用）
extension UIColor {
    /// 从 6 位 16 进制字符串创建颜色，支持 "#RRGGBB" 或 "RRGGBB"
    convenience init?(hexString: String) {
        var value = hexString.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6, let rgb = UInt32(value, radix: 16) else { return nil }
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1.0
        )
    }

    /// 转成 6 位 16 进制字符串（不含 #），转换失败返回 nil
    var hexRGBString: String? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return String(
            format: "%02X%02X%02X",
            UInt32(round(max(0, min(1, r)) * 255)),
            UInt32(round(max(0, min(1, g)) * 255)),
            UInt32(round(max(0, min(1, b)) * 255))
        )
    }
}


// MARK: - 签名字体（iOS 系统自带中文字体）
/// 候选字体运行时逐个校验 UIFont(name:) 是否可用，只把设备上实际有的列出来选；
/// 绘制时同样校验，不可用回退苹方/系统字体，不会出现空白签名。
enum SignatureFont {
    struct Option: Identifiable {
        let identifier: String
        let displayName: String
        let fontName: String
        var id: String { identifier }
    }

    static let defaultIdentifier = "pingfang"

    static let candidates: [Option] = [
        Option(identifier: "pingfang", displayName: "苹方", fontName: "PingFangSC-Semibold"),
        Option(identifier: "songti", displayName: "宋体", fontName: "STSongti-SC-Bold"),
        Option(identifier: "kaiti", displayName: "楷体", fontName: "STKaiti-SC-Bold"),
        Option(identifier: "yuanti", displayName: "圆体", fontName: "STYuanti-SC-Bold"),
        Option(identifier: "hannotate", displayName: "手写体", fontName: "HannotateSC-W7"),
        Option(identifier: "xingkai", displayName: "行楷", fontName: "STXingkai-SC-Bold"),
        Option(identifier: "libian", displayName: "隶变", fontName: "STLibianSC-Regular"),
        Option(identifier: "baoli", displayName: "报隶", fontName: "STBaoliSC-Regular"),
        Option(identifier: "weibei", displayName: "魏碑", fontName: "STWeibeiSC-Bold"),
        Option(identifier: "wawati", displayName: "娃娃体", fontName: "DFWaWaSC-W5"),
    ]

    /// 本机实际可用的字体选项
    static var availableOptions: [Option] {
        candidates.filter { UIFont(name: $0.fontName, size: 17) != nil }
    }

    static func font(identifier: String, size: CGFloat) -> UIFont {
        if let option = candidates.first(where: { $0.identifier == identifier }),
           let font = UIFont(name: option.fontName, size: size) {
            return font
        }
        return UIFont.systemFont(ofSize: size, weight: .semibold)
    }
}

// MARK: - 外观
/// 主题只保留「跟随系统」：启动时把窗口外观恢复为跟随系统，
/// 顺带清掉旧版本可能存下的强制浅色/深色。
enum AppearanceController {
    static func apply(_ style: UIUserInterfaceStyle) {
        let work = {
            for scene in UIApplication.shared.connectedScenes {
                guard let windowScene = scene as? UIWindowScene else { continue }
                for window in windowScene.windows {
                    window.overrideUserInterfaceStyle = style
                }
            }
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
