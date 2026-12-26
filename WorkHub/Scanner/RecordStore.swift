//
//  RecordStore.swift
//  QRScanner
//
//  SQLite 本地库：扫描记录 + 品牌前缀映射
//  替代原来的 UserDefaults 整表读写，条数不限、写入只动一行，几千到几十万条都不卡
//

import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class RecordStore {
    static let shared = RecordStore()

    private var db: OpaquePointer?
    /// 写操作用串行队列，保证顺序（records 数组以内存为准）
    private let queue = DispatchQueue(label: "qrscanner.recordstore", qos: .utility)

    // 以下代次/墓碑只在 queue 内读写，条件写入在同一队列块里校验+落库，
    // 与删除/清空严格串行，不存在校验完又被删除插队的窗口。
    /// 破坏性代次：单条删除/清空/整表替换 +1。导入写库前校验，
    /// 期间删过/清过就不能按旧快照把记录写回来复活。
    private var destructiveGeneration = 0
    /// 清空代次：清空全部/整表替换 +1。旧数据迁移校验，
    /// 清空后迁移不能把已清空的旧记录写回来。
    private var clearGeneration = 0
    /// 本次运行删过的记录 id：迁移合并时过滤，不复活刚删掉的记录
    private var deletedRecordIDs: Set<UUID> = []

    /// 条件批量写入结果：代次已变（期间删除/清空）与真写库失败要分开，
    /// 前者可按新快照重试，后者重试也没用
    enum ConditionalWriteResult {
        case written
        case generationChanged
        case failed
    }

    private init() {
        openDatabase()
    }

    private func openDatabase() {
        let fm = FileManager.default
        guard let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("QRRecords.sqlite")

        // FULLMUTEX：库里会同时被主线程（写入 / 品牌表）和后台线程（启动读全表）访问，
        // 用串行化模式打开，避免多线程共用一个连接导致崩溃或库损坏
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            db = nil
            return
        }
        exec("PRAGMA journal_mode=WAL;")
        exec("""
        CREATE TABLE IF NOT EXISTS records(
            id TEXT PRIMARY KEY,
            content TEXT NOT NULL,
            ts REAL NOT NULL,
            source TEXT NOT NULL,
            symbology TEXT NOT NULL,
            direction TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_records_ts ON records(ts DESC);
        CREATE INDEX IF NOT EXISTS idx_records_content ON records(content);
        CREATE TABLE IF NOT EXISTS brands(
            prefix TEXT PRIMARY KEY,
            name TEXT NOT NULL
        );
        """)
    }

    private func exec(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    /// 返回 sqlite3_exec 是否成功，供事务提交/回滚判断用
    private func execOK(_ sql: String) -> Bool {
        guard let db else { return false }
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    // MARK: - 记录

    /// 读全表：与写入共用一条串行队列，保证同一时刻只有一个线程操作连接
    func allRecords() -> [ScanRecord] {
        queue.sync { self.allRecordsSync() }
    }

    /// 当前破坏性/清空代次快照（导入、迁移发起时记下，写库时校验）
    func generationSnapshot() -> (destructive: Int, clear: Int) {
        queue.sync { (self.destructiveGeneration, self.clearGeneration) }
    }

    /// 全表 + 代次原子快照：启动读库与代次必须同刻，否则代次校验对不上快照
    func allRecordsWithGenerations() -> (records: [ScanRecord], destructive: Int, clear: Int) {
        queue.sync {
            (self.allRecordsSync(), self.destructiveGeneration, self.clearGeneration)
        }
    }

    private func allRecordsSync() -> [ScanRecord] {
        guard let db else { return [] }
        var result: [ScanRecord] = []
        let sql = "SELECT id, content, ts, source, symbology, direction FROM records ORDER BY ts DESC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idText = sqlite3_column_text(stmt, 0),
                  let contentText = sqlite3_column_text(stmt, 1),
                  let sourceText = sqlite3_column_text(stmt, 3),
                  let symbologyText = sqlite3_column_text(stmt, 4) else { continue }
            let ts = sqlite3_column_double(stmt, 2)
            var direction: ScanRecord.VINDirection?
            if let raw = sqlite3_column_text(stmt, 5) {
                direction = ScanRecord.VINDirection(rawValue: String(cString: raw))
            }
            result.append(ScanRecord(
                id: UUID(uuidString: String(cString: idText)) ?? UUID(),
                content: String(cString: contentText),
                timestamp: Date(timeIntervalSince1970: ts),
                source: ScanRecord.ScanSource(rawValue: String(cString: sourceText)) ?? .camera,
                symbology: String(cString: symbologyText),
                direction: direction
            ))
        }
        return result
    }

    func insert(_ record: ScanRecord) {
        queue.sync { self.insertSync(record) }
    }

    @discardableResult
    func insertSync(_ record: ScanRecord, orIgnore: Bool = false) -> Bool {
        guard let db else { return false }
        let sql = orIgnore
            ? "INSERT OR IGNORE INTO records(id, content, ts, source, symbology, direction) VALUES(?,?,?,?,?,?);"
            : "INSERT OR REPLACE INTO records(id, content, ts, source, symbology, direction) VALUES(?,?,?,?,?,?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, record.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, record.content, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, record.timestamp.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 4, record.source.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 5, record.symbology, -1, SQLITE_TRANSIENT)
        if let direction = record.direction {
            sqlite3_bind_text(stmt, 6, direction.rawValue, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// 批量插入（备份导入用）：一个事务写完，避免逐条 queue.sync + 逐条提交，
    /// 几千条导入时主线程/写队列都不会被拖住
    func insertBatch(_ records: [ScanRecord]) {
        guard !records.isEmpty else { return }
        queue.sync { _ = self.insertBatchSync(records, orIgnore: false) }
    }

    /// 导入条件批量插入：破坏性代次与发起时一致才写（校验与写库同一队列块，
    /// 与删除/清空串行）。期间删过/清过返回 generationChanged，
    /// 调用方按新快照重试或放弃，绝不按旧快照复活已删/已清空记录。
    func insertBatch(_ records: [ScanRecord],
                     ifDestructiveGeneration expected: Int) -> ConditionalWriteResult {
        queue.sync {
            guard self.destructiveGeneration == expected else { return .generationChanged }
            if records.isEmpty { return .written }
            return self.insertBatchSync(records, orIgnore: false) ? .written : .failed
        }
    }

    /// 旧数据迁移合并：不用整表替换（会删掉迁移期间新扫/导入的记录），
    /// 改 OR IGNORE 合并进现有表，新记录原样保留、已有行不被旧数据覆盖；
    /// 清空代次已变（启动后清过全部）整批放弃，不复活已清空记录；
    /// 本次运行删过的 id 过滤掉。校验与写库同一队列块，与清空串行。
    func mergeLegacyRecords(_ records: [ScanRecord],
                            ifClearGeneration expected: Int) -> ConditionalWriteResult {
        queue.sync {
            guard self.clearGeneration == expected else { return .generationChanged }
            let filtered = records.filter { !self.deletedRecordIDs.contains($0.id) }
            if filtered.isEmpty { return .written }
            return self.insertBatchSync(filtered, orIgnore: true) ? .written : .failed
        }
    }

    /// 批量插入事务本体（须已在 queue 内）
    private func insertBatchSync(_ records: [ScanRecord], orIgnore: Bool) -> Bool {
        guard db != nil else { return false }
        guard execOK("BEGIN IMMEDIATE;") else { return false }
        var ok = true
        for record in records where ok {
            ok = insertSync(record, orIgnore: orIgnore)
        }
        if ok {
            ok = execOK("COMMIT;")
        }
        if !ok {
            exec("ROLLBACK;")
        }
        return ok
    }

    func updateDirection(id: UUID, direction: ScanRecord.VINDirection?) {
        queue.sync {
            guard let db = self.db else { return }
            let sql = "UPDATE records SET direction = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            if let direction {
                sqlite3_bind_text(stmt, 1, direction.rawValue, -1, SQLITE_TRANSIENT)
            } else {
                sqlite3_bind_null(stmt, 1)
            }
            sqlite3_bind_text(stmt, 2, id.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }

    func delete(id: UUID) {
        queue.sync {
            // 先记代次/墓碑再删行：在途导入/迁移的条件写入从此校验不过或被过滤
            self.destructiveGeneration += 1
            self.deletedRecordIDs.insert(id)
            guard let db = self.db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM records WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }

    func deleteAll() {
        queue.sync {
            // 清空代次 +1：在途迁移/导入的条件写入整批作废，不复活已清空记录
            self.destructiveGeneration += 1
            self.clearGeneration += 1
            self.exec("DELETE FROM records;")
        }
    }

    /// 整表替换（首次从 UserDefaults 迁移、或从备份恢复时用）
    /// 旧实现只 INSERT OR REPLACE、不删旧行，“替换”后旧记录仍在；且 BEGIN/COMMIT
    /// 不检查返回值，中途失败也不会回滚，可能留下半张表。
    func replaceAll(_ records: [ScanRecord]) {
        queue.sync {
            // 整表替换同样作废在途导入/迁移的条件写入
            self.destructiveGeneration += 1
            self.clearGeneration += 1
            guard self.db != nil else { return }
            guard self.execOK("BEGIN IMMEDIATE;") else { return }
            var ok = self.execOK("DELETE FROM records;")
            if ok {
                for record in records where ok {
                    ok = self.insertSync(record)
                }
            }
            if ok {
                ok = self.execOK("COMMIT;")
            }
            if !ok {
                self.exec("ROLLBACK;")
            }
        }
    }

    // MARK: - 品牌前缀

    func brandMap() -> [String: String] {
        queue.sync { self.brandMapSync() }
    }

    private func brandMapSync() -> [String: String] {
        guard let db else { return [:] }
        var result: [String: String] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT prefix, name FROM brands;", -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let p = sqlite3_column_text(stmt, 0), let n = sqlite3_column_text(stmt, 1) else { continue }
            result[String(cString: p)] = String(cString: n)
        }
        return result
    }

    func saveBrandMap(_ map: [String: String]) {
        queue.sync {
            guard let db = self.db else { return }
            // 先 DELETE 再逐条 INSERT：中途失败必须回滚，否则品牌表会被清空且无法恢复
            guard self.execOK("BEGIN IMMEDIATE;"), self.execOK("DELETE FROM brands;") else {
                self.exec("ROLLBACK;")
                return
            }
            var ok = true
            for (prefix, name) in map where ok {
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO brands(prefix, name) VALUES(?,?);", -1, &stmt, nil) == SQLITE_OK else { ok = false; continue }
                sqlite3_bind_text(stmt, 1, prefix, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, name, -1, SQLITE_TRANSIENT)
                ok = sqlite3_step(stmt) == SQLITE_DONE
                sqlite3_finalize(stmt)
            }
            if ok {
                ok = self.execOK("COMMIT;")
            }
            if !ok {
                self.exec("ROLLBACK;")
            }
        }
    }
}
