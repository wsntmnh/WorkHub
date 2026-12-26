//
//  HistoryManager.swift
//  QRScanner
//
//  Created by 史冬亮 on 2026/8/14.
//

import Foundation
import UIKit
import Combine

class HistoryManager: ObservableObject {
    static let shared = HistoryManager()

    /// 旧版存在 UserDefaults 里的键，仅用于首次迁移
    private let legacyKey = "qr_scan_history"

    @Published var records: [ScanRecord] = []

    /// 删除墓碑：启动读库在后台跑，读到的快照可能包含用户刚删掉的记录
    /// （先扫码写入、快照读到、随后删除，合并时又把快照里的那条加回来）。
    /// 删过的 id 记在这里，启动合并时过滤掉，不复活。
    private var deletedRecordIDs: Set<UUID> = []
    /// 启动合并是否已完成；完成前清空全部时，整份启动快照都作废
    private var loadMergeDone = false
    private var clearedBeforeLoadMerge = false

    private lazy var store = RecordStore.shared

    private init() {
        // 首屏不等数据库：读库 + 旧数据迁移全部放后台，读完一次性刷新
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let loaded = self.loadRecordsFromStore()
            DispatchQueue.main.async {
                self.mergeLoadedRecords(loaded)
            }
        }
    }

    // MARK: - 读取与迁移

    /// 后台线程执行：读取全部记录，必要时完成一次性迁移
    private func loadRecordsFromStore() -> [ScanRecord] {
        var loaded = store.allRecords()

        // 首次升级：把 UserDefaults 里的老数据搬进 SQLite，只搬一次
        if loaded.isEmpty,
           let legacy = UserDefaults.standard.data(forKey: legacyKey),
           let decoded = try? JSONDecoder().decode([ScanRecord].self, from: legacy),
           !decoded.isEmpty {
            store.replaceAll(decoded)
            loaded = store.allRecords()
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }

        return loaded
    }

    /// 合并后台读到的记录：加载期间用户可能已经扫码写入，按 id 去重后按时间排序；
    /// 加载期间删掉的（墓碑）/清空过的记录不许被快照复活
    private func mergeLoadedRecords(_ loaded: [ScanRecord]) {
        loadMergeDone = true
        guard !loaded.isEmpty, !clearedBeforeLoadMerge else { return }
        let existing = Set(records.map { $0.id })
        var merged = records
        merged.append(contentsOf: loaded.filter {
            !existing.contains($0.id) && !deletedRecordIDs.contains($0.id)
        })
        merged.sort { $0.timestamp > $1.timestamp }
        records = merged
    }

    // MARK: - 写入

    @discardableResult
    func addRecord(content: String, source: ScanRecord.ScanSource, symbology: String = "未知", direction: ScanRecord.VINDirection? = nil) -> UUID {
        let record = ScanRecord(content: content, source: source, symbology: symbology, direction: direction)
        records.insert(record, at: 0)
        store.insert(record)
        return record.id
    }

    /// 拍照拍完后再选择方向：回填到已保存的记录
    func updateDirection(recordID: UUID, direction: ScanRecord.VINDirection) {
        guard let index = records.firstIndex(where: { $0.id == recordID }) else { return }
        let old = records[index]
        records[index] = ScanRecord(id: old.id, content: old.content, timestamp: old.timestamp,
                                    source: old.source, symbology: old.symbology, direction: direction)
        store.updateDirection(id: recordID, direction: direction)
    }

    func removeRecord(id: UUID) {
        deletedRecordIDs.insert(id)
        records.removeAll { $0.id == id }
        store.delete(id: id)
    }

    func deleteRecord(_ record: ScanRecord) {
        removeRecord(id: record.id)
    }

    func clearAllRecords() {
        deletedRecordIDs.formUnion(records.map { $0.id })
        if !loadMergeDone { clearedBeforeLoadMerge = true }
        records.removeAll()
        store.deleteAll()
    }

    // MARK: - 去重判定

    /// 刚扫过的相同内容（连拍抖动 / 相机同一码反复上报）
    func hasRecentRecord(content: String, within seconds: TimeInterval = 5) -> Bool {
        let now = Date()
        return records.contains { $0.content == content && now.timeIntervalSince($0.timestamp) < seconds }
    }

    /// 相同内容 + 相同方向是否刚记过（默认 5 分钟内算重复；超过 5 分钟允许再录入）
    func hasRecord(content: String, direction: ScanRecord.VINDirection,
                   excluding recordID: UUID?, within seconds: TimeInterval = 300) -> Bool {
        let now = Date()
        return records.contains {
            $0.content == content && $0.direction == direction && $0.id != recordID
                && now.timeIntervalSince($0.timestamp) < seconds
        }
    }

    /// 相同内容是否刚记过（相册导入去重用，5 分钟内算重复）
    func hasAnyRecord(content: String, within seconds: TimeInterval = 300) -> Bool {
        let now = Date()
        return records.contains { $0.content == content && now.timeIntervalSince($0.timestamp) < seconds }
    }

    // MARK: - 其它

    func copyToClipboard(_ content: String) {
        UIPasteboard.general.string = content
    }

    func searchRecords(query: String) -> [ScanRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return records }
        let lowerQuery = trimmed.lowercased()
        // 关键词里没有数字/日期符号时不必比对时间，省掉逐条格式化
        let needsTimeMatch = lowerQuery.contains { $0.isNumber || $0 == "-" || $0 == ":" || $0 == " " }
        return records.filter {
            $0.content.lowercased().contains(lowerQuery) ||
            $0.symbology.lowercased().contains(lowerQuery) ||
            $0.typeName.lowercased().contains(lowerQuery) ||
            (needsTimeMatch && $0.formattedTime.contains(lowerQuery))
        }
    }

    /// 批量导入（来自备份文件恢复），大备份不卡主线程：
    /// 去重合并 + 写库在后台做，records 只在主线程一次性发布；
    /// 导入期间新扫的记录按 id 并回来，不会被覆盖。
    /// 去重口径：id 相同，或内容 + 方向 + 时间都相同，才视为重复；
    /// 同一车架号不同时间扫的记录是两条真实记录，不能被导入合并吞掉。
    func importRecordsAsync(_ incoming: [ScanRecord],
                            completion: @escaping (_ added: Int, _ duplicates: Int) -> Void) {
        // 先回主线程拿 records 快照，再去后台合并，避免后台读 @Published 与主线程写撞车
        DispatchQueue.main.async { [weak self] in
            guard let self else { completion(0, incoming.count); return }
            let snapshot = self.records
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    DispatchQueue.main.async { completion(0, incoming.count) }
                    return
                }
                var duplicates = 0
                var addedRecords: [ScanRecord] = []
                // 用集合判重：逐条线性扫描导入几千条会明显卡住
                var seen = Set<String>()
                var seenIDs = Set<UUID>()
                for item in snapshot {
                    seen.insert("\(item.content)|\(item.direction?.rawValue ?? "")|\(item.timestamp.timeIntervalSince1970)")
                    seenIDs.insert(item.id)
                }
                for item in incoming {
                    let key = "\(item.content)|\(item.direction?.rawValue ?? "")|\(item.timestamp.timeIntervalSince1970)"
                    if seenIDs.contains(item.id) || !seen.insert(key).inserted {
                        duplicates += 1
                        continue
                    }
                    seenIDs.insert(item.id)
                    addedRecords.append(item)
                }
                if !addedRecords.isEmpty {
                    self.store.insertBatch(addedRecords)
                }
                DispatchQueue.main.async {
                    if !addedRecords.isEmpty {
                        let existing = Set(self.records.map { $0.id })
                        var merged = self.records
                        merged.append(contentsOf: addedRecords.filter { !existing.contains($0.id) })
                        merged.sort { $0.timestamp > $1.timestamp }
                        self.records = merged
                    }
                    completion(addedRecords.count, duplicates)
                }
            }
        }
    }
}
