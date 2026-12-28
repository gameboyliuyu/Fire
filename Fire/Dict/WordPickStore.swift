//
//  WordPickStore.swift
//  Fire
//
//  词频学习：跨重启记录「从候选栏主动选中」的纯中文新词。
//

import Foundation
import SQLite3

/// 独立 SQLite，不随主词库重建而丢失。
/// 防垃圾词的核心信号是「跨天复现」：一次性临时短语只在单个会话内出现，
/// 真正常用的专名/行业词会在不同日期反复被选中。
final class WordPickStore {
    static let shared = WordPickStore()

    enum PickResult: Equatable {
        case none
        /// 达到提示阈值，可手动按 ⌃⌥= 入库
        case prompt(count: Int)
        /// 达到自动入库阈值（次数 + 跨天），可直接写入用户词库
        case autoAdd
    }

    private static let promptThreshold = 3
    private static let autoThreshold = 5
    private static let lastAutoKey = "com.qwertyyb.inputmethod.Fire.lastAutoAddedText"

    /// 最近自动收录的词，跨重启保留，供 ⌃⌥- 撤销
    var lastAutoAddedText: String? {
        get { UserDefaults.standard.string(forKey: Self.lastAutoKey) }
        set {
            if let value = newValue {
                UserDefaults.standard.set(value, forKey: Self.lastAutoKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.lastAutoKey)
            }
        }
    }

    private let queue = DispatchQueue(label: "com.qwertyyb.inputmethod.Fire.wordpicks")
    private var db: OpaquePointer?

    private init() {
        let dir: String = {
            let dirs = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)
            let bundleID = Bundle.main.bundleIdentifier ?? "com.qwertyyb.inputmethod.Fire"
            return (dirs.first ?? NSHomeDirectory() + "/Library/Application Support") + "/" + bundleID
        }()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let path = dir + "/word_picks.sqlite"
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) != SQLITE_OK {
            FireLog.statistics.error("open word_picks failed: \(path, privacy: .public)")
            db = nil
            return
        }
        let sql = """
            create table if not exists word_pick_stats (
                text text primary key,
                count integer not null,
                first_day integer not null,
                last_day integer not null,
                undo_count integer not null default 0
            );
            """
        if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
            FireLog.statistics.error("create word_pick_stats failed")
        }
    }

    /// 本地日期序号 YYYYMMDD，用于判定「跨 ≥2 个自然日」
    private static func today() -> Int {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return (c.year ?? 0) * 10000 + (c.month ?? 0) * 100 + (c.day ?? 0)
    }

    /// 记录一次候选栏选中，返回是否触发提示或自动入库
    func recordPick(_ text: String) -> PickResult {
        queue.sync {
            guard let db = db else { return .none }
            let day = Self.today()
            var count = 0
            var firstDay = day
            var lastDay = day
            var undoCount = 0
            var exists = false

            let selectSQL = "select count, first_day, last_day, undo_count from word_pick_stats where text = ?"
            if let stmt = prepare(selectSQL) {
                sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    exists = true
                    count = Int(sqlite3_column_int(stmt, 0))
                    firstDay = Int(sqlite3_column_int(stmt, 1))
                    lastDay = Int(sqlite3_column_int(stmt, 2))
                    undoCount = Int(sqlite3_column_int(stmt, 3))
                }
                sqlite3_finalize(stmt)
            }

            // 已经撤销过 2 次 → 已永久屏蔽，不再统计
            if exists && undoCount >= 2 { return .none }

            count += 1
            firstDay = min(firstDay, day)
            lastDay = max(lastDay, day)
            if exists {
                let updateSQL = "update word_pick_stats set count = ?, first_day = ?, last_day = ? where text = ?"
                if let stmt = prepare(updateSQL) {
                    sqlite3_bind_int(stmt, 1, Int32(count))
                    sqlite3_bind_int(stmt, 2, Int32(firstDay))
                    sqlite3_bind_int(stmt, 3, Int32(lastDay))
                    sqlite3_bind_text(stmt, 4, text, -1, SQLITE_TRANSIENT)
                    _ = sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
            } else {
                let insertSQL = "insert into word_pick_stats(text, count, first_day, last_day, undo_count) values(?, ?, ?, ?, 0)"
                if let stmt = prepare(insertSQL) {
                    sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int(stmt, 2, Int32(count))
                    sqlite3_bind_int(stmt, 3, Int32(firstDay))
                    sqlite3_bind_int(stmt, 4, Int32(lastDay))
                    _ = sqlite3_step(stmt)
                    sqlite3_finalize(stmt)
                }
            }

            // 未永久屏蔽（撤销 <2 次）、次数达标且跨 ≥2 个自然日 → 自动入库
            if undoCount < 2, count >= Self.autoThreshold, lastDay > firstDay {
                return .autoAdd
            }
            // 次数达标 → 提示可手动入库
            if undoCount < 2, count == Self.promptThreshold {
                return .prompt(count: count)
            }
            return .none
        }
    }

    /// 手动或自动入库成功后重置计数，保留 undo_count（撤销历史）
    func markUserAdded(_ text: String) {
        queue.sync {
            guard let db = db else { return }
            let day = Self.today()
            let sql = "update word_pick_stats set count = 0, first_day = ?, last_day = ? where text = ?"
            if let stmt = prepare(sql) {
                sqlite3_bind_int(stmt, 1, Int32(day))
                sqlite3_bind_int(stmt, 2, Int32(day))
                sqlite3_bind_text(stmt, 3, text, -1, SQLITE_TRANSIENT)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    /// 撤销自动收录：重置计数并累加撤销次数，返回累计撤销次数（第 2 次才永久屏蔽）
    @discardableResult
    func recordUndo(_ text: String) -> Int {
        queue.sync {
            guard let db = db else { return 1 }
            let day = Self.today()
            var undoCount = 0
            let selectSQL = "select undo_count from word_pick_stats where text = ?"
            if let stmt = prepare(selectSQL) {
                sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    undoCount = Int(sqlite3_column_int(stmt, 0))
                }
                sqlite3_finalize(stmt)
            }
            undoCount += 1
            let updateSQL = "update word_pick_stats set count = 0, first_day = ?, last_day = ?, undo_count = ? where text = ?"
            if let stmt = prepare(updateSQL) {
                sqlite3_bind_int(stmt, 1, Int32(day))
                sqlite3_bind_int(stmt, 2, Int32(day))
                sqlite3_bind_int(stmt, 3, Int32(undoCount))
                sqlite3_bind_text(stmt, 4, text, -1, SQLITE_TRANSIENT)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
            return undoCount
        }
    }

    /// 永久屏蔽后清除统计记录
    func clear(_ text: String) {
        queue.sync {
            guard let db = db else { return }
            let sql = "delete from word_pick_stats where text = ?"
            if let stmt = prepare(sql) {
                sqlite3_bind_text(stmt, 1, text, -1, SQLITE_TRANSIENT)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
    }

    private func prepare(_ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        return stmt
    }

    deinit {
        sqlite3_close(db)
    }
}
