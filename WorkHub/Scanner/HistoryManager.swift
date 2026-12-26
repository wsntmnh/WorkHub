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
    /// 删过记录的内容键（内容|方向|时间）：导入重试时过滤同内容不同 id 的副本，
    /// 不能把刚删掉的记录换个 id 又导回来
    private var deletedRecordKeys: Set<String> = []
    /// 启动合并是否已完成；完成前清空全部时，整份启动快照都作废
    private var loadMergeDone = false
    private var clearedBeforeLoadMerge = false
    /// 启动时刻的清空代次：迁移只认它，启动后清过全部就整批放弃迁移
    private let initialClearGeneration: Int
    /// 导入串行化：同时只跑一个导入合并，后来的排队，
    /// 避免两个导入按同一旧快照去重、互相重复入库
    private var importInFlight = false
    private var pendingImports: [([ScanRecord], (Int, Int) -> Void)] = []

    private lazy var store = RecordStore.shared

    private init() {
        initialClearGeneration = RecordStore.shared.generationSnapshot().clear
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
        var loaded = store.allRecordsWithGenerations().records

        // 首次升级：把 UserDefaults 里的老数据搬进 SQLite，只搬一次。
        // 不用整表替换：读库期间新扫/导入的记录会被整表删掉；
        // 改条件合并（OR IGNORE），新记录保留、已有行不被旧数据覆盖。
        // 也不再要求库为空：新记录先落库时旧数据照样合并，不会永久搁置。
        if let legacy = UserDefaults.standard.data(forKey: legacyKey),
           let decoded = try? JSONDecoder().decode([ScanRecord].self, from: legacy),
           !decoded.isEmpty {
            switch store.mergeLegacyRecords(decoded, ifClearGeneration: initialClearGeneration) {
            case .written:
                loaded = store.allRecords()
                UserDefaults.standard.removeObject(forKey: legacyKey)
            case .generationChanged:
                // 启动后已清空全部：旧数据不复活，清掉旧键防下次启动再迁移；
                // loaded 快照由主线程合并时的 clearedBeforeLoadMerge 整份作废
                UserDefaults.standard.removeObject(forKey: legacyKey)
            case .failed:
                // 真写库失败：保留旧键，下次启动再迁，不丢数据
                break
            }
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

    /// 导入去重/删除墓碑共用的内容键
    private static func recordKey(content: String, direction: ScanRecord.VINDirection?,
                                  timestamp: Date) -> String {
        "\(content)|\(direction?.rawValue ?? "")|\(timestamp.timeIntervalSince1970)"
    }

    func removeRecord(id: UUID) {
        deletedRecordIDs.insert(id)
        if let record = records.first(where: { $0.id == id }) {
            deletedRecordKeys.insert(Self.recordKey(content: record.content,
                                                    direction: record.direction,
                                                    timestamp: record.timestamp))
        }
        records.removeAll { $0.id == id }
        store.delete(id: id)
    }

    func deleteRecord(_ record: ScanRecord) {
        removeRecord(id: record.id)
    }

    func clearAllRecords() {
        deletedRecordIDs.formUnion(records.map { $0.id })
        deletedRecordKeys.formUnion(records.map {
            Self.recordKey(content: $0.content, direction: $0.direction, timestamp: $0.timestamp)
        })
        if !loadMergeDone { clearedBeforeLoadMerge = true }
        records.removeAll()
        // 旧数据键一并清掉：否则库清空后下次启动迁移会把已清空的旧记录搬回来
        UserDefaults.standard.removeObject(forKey: legacyKey)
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
    /// 并发口径：导入串行排队；写库认发起时的破坏性代次，期间单条删除
    /// 就按新快照重试（刚删的 id/内容键排除，不复活），期间清空全部
    /// 就整批放弃（清空优先，不复活已清空记录），写库后、合并前清过
    /// 也放弃内存合并。completion 在主线程回调。
    func importRecordsAsync(_ incoming: [ScanRecord],
                            completion: @escaping (_ added: Int, _ duplicates: Int) -> Void) {
        // 先回主线程排队/拿快照，避免后台读 @Published 与主线程写撞车
        DispatchQueue.main.async { [weak self] in
            guard let self else { completion(0, incoming.count); return }
            if self.importInFlight {
                self.pendingImports.append((incoming, completion))
                return
            }
            self.importInFlight = true
            self.performImport(incoming, completion: completion, attempt: 0,
                               excludedIDs: [], excludedKeys: [],
                               startClearGeneration: self.store.generationSnapshot().clear,
                               startDeletedIDs: self.deletedRecordIDs,
                               startDeletedKeys: self.deletedRecordKeys)
        }
    }

    /// 单次导入尝试（主线程发起）：快照 + 破坏性代次同刻记下，
    /// 后台去重后条件写库，回主线程校验清空代次再合并发布
    private func performImport(_ incoming: [ScanRecord],
                               completion: @escaping (Int, Int) -> Void,
                               attempt: Int,
                               excludedIDs: Set<UUID>,
                               excludedKeys: Set<String>,
                               startClearGeneration: Int,
                               startDeletedIDs: Set<UUID>,
                               startDeletedKeys: Set<String>) {
        let snapshot = records
        let destructiveGeneration = store.generationSnapshot().destructive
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
                seen.insert(HistoryManager.recordKey(content: item.content, direction: item.direction,
                                           timestamp: item.timestamp))
                seenIDs.insert(item.id)
            }
            for item in incoming {
                let key = HistoryManager.recordKey(content: item.content, direction: item.direction,
                                         timestamp: item.timestamp)
                // 导入期间刚删掉的记录（id 或同内容键）不许导回来复活
                if excludedIDs.contains(item.id) || excludedKeys.contains(key)
                    || seenIDs.contains(item.id) || !seen.insert(key).inserted {
                    duplicates += 1
                    continue
                }
                seenIDs.insert(item.id)
                addedRecords.append(item)
            }
            // 条件写库：期间删过/清过（破坏性代次已变）整批不写，
            // 校验与写库在 RecordStore 同一队列块里，与删除/清空串行
            let writeResult = self.store.insertBatch(
                addedRecords, ifDestructiveGeneration: destructiveGeneration)
            DispatchQueue.main.async {
                switch writeResult {
                case .written:
                    // 写库后、合并前清过全部：库里导入行已被清空删掉，
                    // 内存也不能再并回来复活
                    guard self.store.generationSnapshot().clear == startClearGeneration else {
                        self.finishImport(completion: completion, added: 0,
                                          duplicates: incoming.count)
                        return
                    }
                    // 合并时再过滤期间删掉的 id 与已存在的 id（新扫/先合并的）
                    let deletedSinceStart = self.deletedRecordIDs.subtracting(startDeletedIDs)
                    let existing = Set(self.records.map { $0.id })
                    let toMerge = addedRecords.filter {
                        !existing.contains($0.id) && !deletedSinceStart.contains($0.id)
                    }
                    if !toMerge.isEmpty {
                        var merged = self.records
                        merged.append(contentsOf: toMerge)
                        merged.sort { $0.timestamp > $1.timestamp }
                        self.records = merged
                    }
                    self.finishImport(completion: completion, added: toMerge.count,
                                      duplicates: duplicates + (addedRecords.count - toMerge.count))
                case .generationChanged:
                    // 期间清空全部：清空优先，整批放弃不复活；重试次数用尽也放弃
                    guard self.store.generationSnapshot().clear == startClearGeneration,
                          attempt < 3 else {
                        self.finishImport(completion: completion, added: 0,
                                          duplicates: incoming.count)
                        return
                    }
                    // 只是单条删除：排除刚删的 id/内容键，按新快照重试，
                    // 其余导入记录照常进来，不因删一条丢整批
                    self.performImport(
                        incoming, completion: completion, attempt: attempt + 1,
                        excludedIDs: excludedIDs.union(
                            self.deletedRecordIDs.subtracting(startDeletedIDs)),
                        excludedKeys: excludedKeys.union(
                            self.deletedRecordKeys.subtracting(startDeletedKeys)),
                        startClearGeneration: startClearGeneration,
                        startDeletedIDs: startDeletedIDs,
                        startDeletedKeys: startDeletedKeys)
                case .failed:
                    self.finishImport(completion: completion, added: 0,
                                      duplicates: incoming.count)
                }
            }
        }
    }

    /// 导入收尾（主线程）：先启动排队的下一个导入再回调，
    /// 回调里再发起导入只会排队，不会与下一个并发
    private func finishImport(completion: (Int, Int) -> Void, added: Int, duplicates: Int) {
        importInFlight = false
        if !pendingImports.isEmpty {
            let next = pendingImports.removeFirst()
            importInFlight = true
            performImport(next.0, completion: next.1, attempt: 0,
                          excludedIDs: [], excludedKeys: [],
                          startClearGeneration: store.generationSnapshot().clear,
                          startDeletedIDs: deletedRecordIDs,
                          startDeletedKeys: deletedRecordKeys)
        }
        completion(added, duplicates)
    }
}
