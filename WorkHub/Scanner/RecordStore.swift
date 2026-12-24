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
    func insertSync(_ record: ScanRecord) -> Bool {
        guard let db else { return false }
        let sql = "INSERT OR REPLACE INTO records(id, content, ts, source, symbology, direction) VALUES(?,?,?,?,?,?);"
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
        queue.sync {
            guard self.db != nil else { return }
            guard self.execOK("BEGIN IMMEDIATE;") else { return }
            var ok = true
            for record in records where ok {
                ok = self.insertSync(record)
            }
            if ok {
                ok = self.execOK("COMMIT;")
            }
            if !ok {
                self.exec("ROLLBACK;")
            }
        }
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
            guard let db = self.db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM records WHERE id = ?;", -1, &stmt, nil) == SQLITE_OK else { return }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, SQLITE_TRANSIENT)
            sqlite3_step(stmt)
        }
    }

    func deleteAll() {
        queue.sync { self.exec("DELETE FROM records;") }
    }

    /// 整表替换（首次从 UserDefaults 迁移、或从备份恢复时用）
    /// 旧实现只 INSERT OR REPLACE、不删旧行，“替换”后旧记录仍在；且 BEGIN/COMMIT
    /// 不检查返回值，中途失败也不会回滚，可能留下半张表。
    func replaceAll(_ records: [ScanRecord]) {
        queue.sync {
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
