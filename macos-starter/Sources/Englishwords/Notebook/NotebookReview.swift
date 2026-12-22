import Foundation
import SQLite3

struct LookupReminder: Sendable {
    let count: Int
    let lastDate: Date?
    let mastered: Bool
    let focused: Bool
    let due: Date?
    fileprivate let level: Int
}

enum ReviewAction: Sendable {
    case focus, mastered, known, fuzzy, forgotten
}

extension NotebookStore {
    func lookupReminder(word: String) async throws -> LookupReminder {
        try await perform { try Self.reminder($0, word: word) }
    }

    static func reminder(_ db: OpaquePointer, word: String) throws -> LookupReminder {
        // 未排程和已掌握都没有到期时间，只有后者有进度行。
        let rows = try rows(db, """
            SELECT history.n, history.latest, r.level, r.focused, r.due_at
            FROM (SELECT count(*) n, max(created_at) latest FROM lookups WHERE word = ?1) history
            LEFT JOIN reviews r ON r.word = ?1
            """, bind: { try bind(word, at: 1, to: $0) }) { stmt in
            func date(_ column: Int32) -> Date? {
                sqlite3_column_type(stmt, column) == SQLITE_NULL ? nil :
                    Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, column)))
            }
            let due = date(4)
            return LookupReminder(count: Int(sqlite3_column_int64(stmt, 0)), lastDate: date(1),
                                  mastered: sqlite3_column_type(stmt, 2) != SQLITE_NULL && due == nil,
                                  focused: sqlite3_column_int(stmt, 3) == 1,
                                  due: due, level: Int(sqlite3_column_int(stmt, 2)))
        }
        return rows[0]
    }

    @discardableResult
    func review(word: String, action: ReviewAction, now: Date = .now,
                calendar: Calendar = .current, entry: Entry? = nil) async throws -> Date? {
        guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CocoaError(.validationMissingMandatoryProperty)
        }
        return try await write { db in
            if let entry, action == .focus {
                try Self.saveDefinition(db, word: word, entry: entry, replace: false)
            }
            let previous = try Self.reminder(db, word: word)
            var focused = previous.focused
            var level = 0
            let due: Date?
            switch action {
            case .focus:
                focused = true
                due = now
            case .mastered:
                focused = false
                due = nil
            case .forgotten:
                due = now.addingTimeInterval(600)
            case .fuzzy:
                due = calendar.date(byAdding: .day, value: 1, to: now)
            case .known:
                let days = [3, 7, 14, 30]
                level = min(previous.level + 1, days.count)
                due = calendar.date(byAdding: .day, value: days[level - 1], to: now)
            }
            try Self.execute(db, """
                INSERT INTO reviews(word, level, focused, due_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(word) DO UPDATE SET level=excluded.level, focused=excluded.focused, due_at=excluded.due_at
                """) { stmt in
                try Self.bind(word, at: 1, to: stmt)
                try Self.check(sqlite3_bind_int(stmt, 2, Int32(level)), db)
                try Self.check(sqlite3_bind_int(stmt, 3, focused ? 1 : 0), db)
                if let due { try Self.check(sqlite3_bind_int64(stmt, 4, Int64(due.timeIntervalSince1970)), db) }
            }
            return due
        }
    }

    static func validSelection(_ selected: String, word: String) -> Bool {
        let tokens = selected.split(whereSeparator: { $0.isWhitespace })
        let parts = word.split(whereSeparator: { $0.isWhitespace })
        if parts.count == 1 { return tokens.count == 1 && TextFilter.isSingleWord(selected) }
        // give it up → give up；made decisions → make a decision。按整段短语存，不按词数对齐。
        return (2...6).contains(parts.count) && (2...6).contains(tokens.count)
            && tokens.allSatisfy { $0.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) } }
    }
}
