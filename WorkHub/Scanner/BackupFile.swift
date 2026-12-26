//
//  BackupFile.swift
//  QRScanner
//
//  备份文件：把扫描记录 + 品牌前缀 + 全部设置打成一份 JSON。
//  纯本地文件导入导出，不依赖任何账号或系统同步能力，任何签名方式都能用。
//

import Foundation

final class BackupFileManager {
    static let shared = BackupFileManager()

    struct Snapshot: Codable {
        var records: [ScanRecord]
        var brands: [String: String]
        var savedAt: Date?
        var settings: [String: String]? = nil
    }

    private init() {}

    // MARK: - 导出

    private func makeBackupData(records: [ScanRecord]) -> Data? {
        let snapshot = Snapshot(records: records,
                                brands: RecordStore.shared.brandMap(),
                                savedAt: Date(),
                                settings: SettingsManager.shared.exportForBackup())
        return try? JSONEncoder().encode(snapshot)
    }

    /// 生成可直接分享 / 存进「文件」App 的加密备份文件（后台执行）：
    /// JSON 编码 + PBKDF2 加密都很吃 CPU，放主线程会卡住界面。
    /// 没设备份密码或加密失败一律回调 nil 报错，绝不降级成明文 .json
    /// 落到临时目录（界面层导出前也会先拦住让用户设密码）。
    /// completion 在主线程回调。
    func makeBackupFileAsync(completion: @escaping (URL?) -> Void) {
        // records 快照在主线程拿，避免后台读 @Published 与主线程写撞车
        DispatchQueue.main.async { [weak self] in
            guard let self else { completion(nil); return }
            let records = HistoryManager.shared.records
            DispatchQueue.global(qos: .userInitiated).async {
                let url = self.makeBackupFile(records: records)
                DispatchQueue.main.async { completion(url) }
            }
        }
    }

    private func makeBackupFile(records: [ScanRecord]) -> URL? {
        guard let password = BackupPasswordStore.password,
              let jsonData = makeBackupData(records: records),
              let encrypted = BackupCrypto.encrypt(jsonData, password: password) else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let stamp = formatter.string(from: Date())
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("QRScanner-备份-\(stamp).qrbackup")
        // 写新文件前清掉临时目录里旧的备份残留（含历史版本留下的明文 .json）
        Self.cleanupTempBackups(except: url)
        do {
            try encrypted.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// 删除临时目录里的备份文件残留（导出完成/下次导出前调用）。
    /// 备份含全部记录与设置，明文残留尤其不能留在临时目录里。
    static func cleanupTempBackups(except keep: URL? = nil) {
        let dir = FileManager.default.temporaryDirectory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in names
        where name.hasPrefix("QRScanner-备份-")
            && (name.hasSuffix(".qrbackup") || name.hasSuffix(".json")) {
            let url = dir.appendingPathComponent(name)
            if let keep, url.path == keep.path { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - 导入

    typealias ImportOutcome = (added: Int, brands: Int, settings: Int, total: Int)

    /// 导入备份（大文件不卡主线程）：解密（PBKDF2 很吃 CPU）+ JSON 解析 + 品牌合并
    /// 在后台做，记录合并写库走 HistoryManager 的后台批量导入，
    /// 设置恢复和结果回调回主线程。password 为 nil 时按明文 JSON 处理；
    /// 密码不对/文件损坏回调 nil。
    func importBackupDataAsync(_ data: Data, password: String?,
                               completion: @escaping (ImportOutcome?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let jsonData: Data?
            if let password {
                jsonData = BackupCrypto.decrypt(data, password: password)
            } else {
                jsonData = data
            }
            guard let jsonData, let snapshot = self.decode(jsonData) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let brands = self.mergeBrands(snapshot.brands)
            HistoryManager.shared.importRecordsAsync(snapshot.records) { added, _ in
                let settings = self.restoreSettings(snapshot.settings)
                completion((added, brands, settings, snapshot.records.count))
            }
        }
    }

    // MARK: - 内部

    private func decode(_ data: Data) -> Snapshot? {
        if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            return snapshot
        }
        // 兼容早期只存记录数组的备份
        if let records = try? JSONDecoder().decode([ScanRecord].self, from: data) {
            return Snapshot(records: records, brands: [:], savedAt: nil)
        }
        return nil
    }

    /// 品牌前缀只补本机缺的，不覆盖本机已有的
    private func mergeBrands(_ cloud: [String: String]) -> Int {
        guard !cloud.isEmpty else { return 0 }
        var local = RecordStore.shared.brandMap()
        var added = 0
        for (prefix, name) in cloud where local[prefix] == nil {
            local[prefix] = name
            added += 1
        }
        if added > 0 {
            RecordStore.shared.saveBrandMap(local)
        }
        return added
    }

    private func restoreSettings(_ settings: [String: String]?) -> Int {
        guard let settings, !settings.isEmpty else { return 0 }
        SettingsManager.shared.applyFromBackup(settings)
        return settings.count
    }
}
