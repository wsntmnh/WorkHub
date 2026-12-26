//
//  LocationManager.swift
//  QRScanner
//
//  功能: 获取当前位置并反解析为地址文字，供拍照水印使用。
//  说明: 首次使用会请求"使用期间"定位权限；只收新鲜、误差小的 fix，
//  准了 10 米以上才重新反解析。
//

import Foundation
import CoreLocation
import UIKit
import Combine

class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LocationManager()

    /// 最近一次反解析得到的地址文字（如水印开关关闭或未定位则为 nil）
    @Published private(set) var currentAddress: String?

    private let manager: CLLocationManager

    /// 定位授权状态（供界面显示“定位中”还是“未获得权限”）
    @Published private(set) var isAuthorized = false
    /// 最近一次 fix 的误差半径（米），界面显示“精度 ±X 米”用
    @Published private(set) var currentAccuracy: CLLocationAccuracy?
    /// 最近一次够准的 fix 的坐标（误差 ≤100 米才更新），地点搜索以它为中心
    @Published private(set) var currentCoordinate: CLLocationCoordinate2D?
    /// currentCoordinate 是什么时候定位到的；写照片 GPS 前查新鲜度，太旧宁可不写也不能写错地点
    private(set) var currentCoordinateDate: Date?
    /// 当前市区，如“南京市江宁区”（取自最近一次反解析的地标）
    @Published private(set) var currentArea: String?

    /// 目前收到的最准的一次 fix；只保留更准的，旧的、粗的直接丢掉
    private var bestLocation: CLLocation?
    /// 上次成功反解析时那次 fix 的误差；新的 fix 必须比它准 10 米以上才重新解析
    private var bestGeocodedAccuracy: CLLocationAccuracy?
    /// 上次发起反解析的时间（5 秒内不重复发起，除非准了 10 米以上）
    private var lastGeocodeAttempt: Date?

    private override init() {
        self.manager = CLLocationManager()
        
        super.init()
        
        manager.delegate = self
        // 水印位置要准：最高精度 + 不按距离筛选（精度是慢慢收敛的，静止时也要持续收 fix）；
        // 但拿到好 fix（≤10 米）或 30 秒超时就自动停，不让 GPS 一直开着耗电。
        // 定位只在扫码界面打开且位置水印开关打开时工作，退出即停
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .other
        manager.pausesLocationUpdatesAutomatically = false
        isAuthorized = manager.authorizationStatus == .authorizedWhenInUse
            || manager.authorizationStatus == .authorizedAlways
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
        // 先碰模块闸让它注册监听，再注册自己的（切换时闸先更新）
        _ = ScannerModuleGate.shared
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(workHubTabChanged(_:)),
            name: Notification.Name("WorkHub.tabChanged"),
            object: nil
        )
    }

    /// 离开扫码模块停定位（不占着 GPS），切回时若离开前在定位就恢复
    @objc private func workHubTabChanged(_ notification: Notification) {
        let active = (notification.userInfo?["index"] as? Int) == 1
        if active {
            if resumeOnModuleReturn {
                resumeOnModuleReturn = false
                startUpdating()
            }
        } else {
            if wantsUpdates { resumeOnModuleReturn = true }
            stopUpdating()
        }
    }

    private var wantsUpdates = false
    /// 离开扫码模块时正在定位：切回模块自动恢复
    private var resumeOnModuleReturn = false
    /// 本轮定位会话是否已开始：新会话开始时清掉上一轮的最优 fix 与旧地址，
    /// 免得换了地点还拿旧地址打水印；会话内暂停/恢复不清
    private var sessionActive = false
    /// 反解析代次：会话结束/刷新后，迟到的反解析回调不能把旧地址写回来
    private var geocodeGeneration = 0
    /// 定位超时保护：30 秒还没拿到好 fix 就停，拿当时最准的 fix 用，不让 GPS 一直空转
    private var updateStopTimer: Timer?

    @objc private func appDidEnterBackground() {
        updateStopTimer?.invalidate()
        updateStopTimer = nil
        manager.stopUpdatingLocation()
        // 回前台算新会话：旧 fix/旧地址到时清掉重定位，在途反解析作废
        sessionActive = false
        geocodeGeneration += 1
    }

    @objc private func appWillEnterForeground() {
        guard wantsUpdates else { return }
        guard ScannerModuleGate.shared.isActive else {
            resumeOnModuleReturn = true
            return
        }
        beginUpdates()
    }

    /// 新会话清场：忘掉上一轮最优 fix 与旧地址，等新 fix 重新解析
    private func clearSessionState() {
        bestLocation = nil
        bestGeocodedAccuracy = nil
        lastGeocodeAttempt = nil
        currentAddress = nil
        currentArea = nil
        currentAccuracy = nil
        geocodeGeneration += 1
    }

    /// 真正开定位的唯一入口：开硬件更新 + 挂 30 秒超时保护
    private func beginUpdates() {
        if !sessionActive {
            clearSessionState()
            sessionActive = true
        }
        wantsUpdates = true
        manager.startUpdatingLocation()
        updateStopTimer?.invalidate()
        updateStopTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            self?.stopUpdating()
        }
    }

    /// 开始定位（已授权则直接更新，未授权则弹出系统授权请求）
    func startUpdating() {
        // 不在扫码模块时不启动、不弹授权框；记下意图，切回模块再开始
        guard ScannerModuleGate.shared.isActive else {
            wantsUpdates = true
            resumeOnModuleReturn = true
            return
        }
        resumeOnModuleReturn = false
        if manager.authorizationStatus == .notDetermined {
            // 先记下意图：授权回调只在用户确实请求过时才启动
            wantsUpdates = true
            manager.requestWhenInUseAuthorization()
        } else if manager.authorizationStatus == .authorizedWhenInUse
                    || manager.authorizationStatus == .authorizedAlways {
            beginUpdates()
        } else {
            wantsUpdates = false
        }
    }

    /// 拿到好 fix 后暂停硬件省电，但保留 wantsUpdates：切回前台时自动重新定位，
    /// 免得隔了很久在另一个地点拍照还用旧坐标
    private func pauseUpdates() {
        updateStopTimer?.invalidate()
        updateStopTimer = nil
        manager.stopUpdatingLocation()
    }

    func stopUpdating() {
        wantsUpdates = false
        sessionActive = false
        geocodeGeneration += 1
        updateStopTimer?.invalidate()
        updateStopTimer = nil
        manager.stopUpdatingLocation()
    }

    /// 强制重新定位：忘掉之前的最优 fix 与旧地址，下一次好 fix 立即重新解析（「选择位置」里的刷新用）
    func requestRefresh() {
        clearSessionState()
        sessionActive = false
        startUpdating()
    }

    // MARK: - CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        isAuthorized = status == .authorizedWhenInUse || status == .authorizedAlways
        // 不无条件启动：只有用户确实请求过定位（wantsUpdates）才开；
        // 在其它模块里授权状态变化更不能把 GPS 拉起来
        if isAuthorized {
            if wantsUpdates {
                if ScannerModuleGate.shared.isActive {
                    beginUpdates()
                } else {
                    resumeOnModuleReturn = true
                }
            }
        } else if status == .denied || status == .restricted {
            wantsUpdates = false
            resumeOnModuleReturn = false
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        // 只要新鲜、有效的 fix：缓存的旧位置（10 秒以上）和无效误差直接丢掉
        let age = -location.timestamp.timeIntervalSinceNow
        guard age <= 10, location.horizontalAccuracy >= 0 else { return }
        // 照片 GPS 要的是“现在在哪”：只要新鲜且误差 ≤100 米就更新坐标，
        // 不能只认历史最准的一次——换了地点后新 fix 精度差不多会被旧坐标挡住，照片会写错位置
        if location.horizontalAccuracy <= 100 {
            currentCoordinate = location.coordinate
            currentCoordinateDate = location.timestamp
        }
        // 反解析地址仍只保留最准的一次；更差的 fix 不重复解析
        if let best = bestLocation, location.horizontalAccuracy >= best.horizontalAccuracy {
            if location.horizontalAccuracy <= 10 { pauseUpdates() }
            return
        }
        bestLocation = location
        currentAccuracy = location.horizontalAccuracy

        // 够准（≤10 米）就停：水印只要一个好 fix，没必要让 GPS 一直开着耗电；
        // 下面这行 fix 仍会正常反解析（反解析和定位硬件无关）。
        // 再定位的触发：回到扫码界面、点「刷新」、重开水印开关，都会调 startUpdating() 重开
        if location.horizontalAccuracy <= 10 {
            pauseUpdates()
        }

        // 误差大于 100 米的 fix 不值得反解析（基站/粗定位），等更准的
        guard location.horizontalAccuracy <= 100 else { return }
        // 首个可用 fix 立即解析；之后要么准了 10 米以上立即解析，要么 5 秒后有更准的再解析
        let improved: Bool
        if let last = bestGeocodedAccuracy {
            improved = location.horizontalAccuracy <= last - 10
        } else {
            improved = true
        }
        let sinceAttempt = lastGeocodeAttempt.map { Date().timeIntervalSince($0) } ?? .infinity
        guard improved || sinceAttempt >= 5 else { return }
        lastGeocodeAttempt = Date()
        geocode(location)
    }

    /// 反解析一次：成功才更新地址和“已解析的最准误差”，失败只记日志，下次好 fix 再试
    private func geocode(_ location: CLLocation) {
        // 统一使用 CLGeocoder（iOS 17 起就支持，且在 iOS 26 上依然可用）。
        // 原先的 MKReverseGeocodingRequest 是 iOS 26 新增 API，用 iOS 18 SDK（Xcode 16.x）编译时
        // 该符号根本不存在，#available 也无法兜底，会导致真机构建直接失败。
        let geocoder = CLGeocoder()
        let generation = geocodeGeneration
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, error in
            guard let self = self, generation == self.geocodeGeneration else { return }
            if let error = error {
                dlog("逆地理失败: \(error.localizedDescription)")
                return
            }
            guard let placemark = placemarks?.first else { return }
            let address = self.formatAddress(placemark)
            self.bestGeocodedAccuracy = location.horizontalAccuracy
            DispatchQueue.main.async {
                guard generation == self.geocodeGeneration else { return }
                self.currentAddress = address
                self.currentArea = Self.areaText(placemark)
            }
        }
    }

    /// 市区文字：市 + 区，如“南京市江宁区”
    private static func areaText(_ placemark: CLPlacemark) -> String? {
        let city = placemark.locality ?? placemark.administrativeArea ?? ""
        let district = placemark.subLocality ?? ""
        let text = city + district
        return text.isEmpty ? nil : text
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        dlog("定位失败: \(error.localizedDescription)")
    }

    // MARK: CLPlacemark 地址格式化
    private func formatAddress(_ placemark: CLPlacemark) -> String {
        var parts: [String] = []
        if let name = placemark.name {
            parts.append(name)
        }
        if let thoroughfare = placemark.thoroughfare, placemark.name != thoroughfare {
            parts.append(thoroughfare)
        }
        if let locality = placemark.locality, !parts.contains(locality) {
            parts.append(locality)
        }
        return parts.joined(separator: " ")
    }
}
