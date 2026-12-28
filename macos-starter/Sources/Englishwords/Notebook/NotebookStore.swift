import Foundation
import SQLite3

struct NotebookLookup: Identifiable, Sendable {
    let id: Int64
    let word: String
    let source: String
    let date: Date
}

struct FavoriteExample: Sendable {
    let word: String
    let context: LookupContext
    let meaning: String

    var prompt: String {
        guard let range = Range(context.range, in: context.sentence) else { return context.sentence }
        return context.sentence.replacingCharacters(in: range, with: "_____")
    }
}

struct NotebookStats: Sendable {
    let total: Int
    let daily: [(date: Date, count: Int)]
    let frequent: [(word: String, count: Int)]
}

final class NotebookStore: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "io.github.shenziggy0.notchword.notebook")
    private var database: OpaquePointer?

    init(url: URL = URL.applicationSupportDirectory
        .appendingPathComponent("Englishwords/user.sqlite")) {
        self.url = url
    }

    deinit {
        if let database { sqlite3_close(database) }
    }

    static func isValidWord(_ word: String) -> Bool {
        !word.contains("\0") && !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    func recordLookup(word: String, source: String, trigger: LookupTrigger, date: Date = .now) async throws -> LookupReminder {
        guard Self.isValidWord(word), !source.contains("\0") else { throw NotebookStoreError.invalidWord }
        return try await perform { db in
            let previous = try Self.reminder(db, word: word)
            try Self.execute(db, "INSERT INTO lookups(word, source, trigger, created_at) VALUES (?, ?, ?, ?)") { stmt in
                try Self.bind(word, at: 1, to: stmt)
                try Self.bind(source, at: 2, to: stmt)
                try Self.bind(trigger.rawValue, at: 3, to: stmt)
                try Self.check(sqlite3_bind_int64(stmt, 4, Int64(date.timeIntervalSince1970)), db)
            }
            return previous
        }
    }

    func setFavorite(word: String, on: Bool, entry: Entry? = nil) async throws {
        if on {
            guard Self.isValidWord(word) else { throw NotebookStoreError.invalidWord }
        }
        try await write { db in
            let sql = on
                ? "INSERT OR IGNORE INTO favorites(word, created_at) VALUES (?, unixepoch())"
                : "DELETE FROM favorites WHERE word = ?"
            try Self.execute(db, sql) { stmt in try Self.bind(word, at: 1, to: stmt) }
            if on, let entry { try Self.saveDefinition(db, word: word, entry: entry) }
            if !on {
                try Self.execute(db, "DELETE FROM study_entries WHERE word = ?1 AND NOT EXISTS (SELECT 1 FROM reviews WHERE word = ?1)") {
                    try Self.bind(word, at: 1, to: $0)
                }
            }
        }
    }

    func favorites() async throws -> [String] {
        try await perform { db in
            try Self.rows(db, "SELECT word FROM favorites ORDER BY created_at DESC, word") {
                Self.text($0, 0)
            }
        }
    }

    func history(limit: Int = 200, search: String = "", before: NotebookLookup? = nil) async throws -> [NotebookLookup] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await perform { db in
            // The row ID breaks ties when several lookups occur in one second.
            let cursor = before == nil ? "" : "AND (created_at, id) < (?3, ?4)"
            return try Self.rows(db, """
                SELECT id, word, source, created_at FROM lookups
                WHERE (?1 = '' OR instr(lower(word), lower(?1)) OR instr(lower(source), lower(?1)))
                \(cursor) ORDER BY created_at DESC, id DESC LIMIT ?2
                """, bind: { stmt in
                    try Self.bind(query, at: 1, to: stmt)
                    try Self.check(sqlite3_bind_int(stmt, 2, Int32(clamping: max(0, limit))), db)
                    if let before {
                        try Self.check(sqlite3_bind_int64(stmt, 3, Int64(before.date.timeIntervalSince1970)), db)
                        try Self.check(sqlite3_bind_int64(stmt, 4, before.id), db)
                    }
                }) {
                NotebookLookup(id: sqlite3_column_int64($0, 0), word: Self.text($0, 1), source: Self.text($0, 2),
                               date: Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64($0, 3))))
            }
        }
    }

    func saveExample(word: String, context: LookupContext, meaning: String) async throws {
        guard let selected = context.selected, Self.validSelection(selected, word: word),
              !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !meaning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NotebookStoreError.invalidExample }
        try await perform { db in
            try Self.check(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), db)
            do {
                try Self.execute(db, "INSERT OR IGNORE INTO favorites VALUES (?, unixepoch())") {
                    try Self.bind(word, at: 1, to: $0)
                }
                try Self.execute(db, """
                    INSERT INTO favorite_examples VALUES (?, ?, ?, ?, ?, unixepoch(), ?, ?)
                    ON CONFLICT(word, sentence, word_start) DO UPDATE SET
                      word_length=excluded.word_length, meaning=excluded.meaning, saved_at=excluded.saved_at,
                      video_ref=coalesce(excluded.video_ref, favorite_examples.video_ref),
                      video_seconds=coalesce(excluded.video_seconds, favorite_examples.video_seconds)
                    """) { stmt in
                    try Self.bind(word, at: 1, to: stmt)
                    try Self.bind(context.sentence, at: 2, to: stmt)
                    try Self.check(sqlite3_bind_int64(stmt, 3, Int64(context.range.location)), db)
                    try Self.check(sqlite3_bind_int64(stmt, 4, Int64(context.range.length)), db)
                    try Self.bind(meaning, at: 5, to: stmt)
                    if let video = context.video, video.seconds.isFinite, video.seconds >= 0 {
                        try Self.bind(video.reference, at: 6, to: stmt)
                        try Self.check(sqlite3_bind_double(stmt, 7, video.seconds), db)
                    }
                }
                try Self.check(sqlite3_exec(db, "COMMIT", nil, nil, nil), db)
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    func examples(word: String) async throws -> [FavoriteExample] {
        try await perform { db in
            try Self.rows(db, """
                SELECT sentence, word_start, word_length, meaning, video_ref, video_seconds
                FROM favorite_examples WHERE word = ? ORDER BY saved_at DESC, sentence, word_start
                """, bind: { try Self.bind(word, at: 1, to: $0) }) { stmt in
                let reference = Self.text(stmt, 4)
                let video = reference.isEmpty ? nil : VideoBookmark(reference: reference, seconds: sqlite3_column_double(stmt, 5))
                let range = NSRange(location: Int(sqlite3_column_int64(stmt, 1)),
                                    length: Int(sqlite3_column_int64(stmt, 2)))
                let context = LookupContext(sentence: Self.text(stmt, 0), range: range, video: video)
                return FavoriteExample(word: word, context: context, meaning: Self.text(stmt, 3))
            }
        }
    }

    func reviewWords(now: Date = .now, calendar: Calendar = .current, limit: Int = 3) async throws -> [String] {
        let start = calendar.startOfDay(for: now)
        guard let from = calendar.date(byAdding: .day, value: -6, to: start),
              let until = calendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        return try await perform { db in
            guard limit > 0 else { return [] }
            let scheduled = try Self.rows(db, """
                SELECT word FROM reviews WHERE due_at <= ?
                ORDER BY focused DESC, due_at, word LIMIT ?
                """, bind: { stmt in
                    try Self.check(sqlite3_bind_int64(stmt, 1, Int64(now.timeIntervalSince1970)), db)
                    try Self.check(sqlite3_bind_int64(stmt, 2, Int64(limit)), db)
                }) { Self.text($0, 0) }
            guard scheduled.count < limit else { return scheduled }
            // 排程中的词（含已掌握）不能被旧七天规则提前召回。
            let records = try Self.rows(db, """
                SELECT word, created_at FROM lookups WHERE created_at >= ? AND created_at < ?
                AND NOT EXISTS (SELECT 1 FROM reviews WHERE reviews.word = lookups.word)
                AND trigger IN ('hotkey', 'translate', 'menu', 'clipboard', 'region', 'subtitle', 'manualSearch')
                """, bind: { stmt in
                    try Self.check(sqlite3_bind_int64(stmt, 1, Int64(from.timeIntervalSince1970)), db)
                    try Self.check(sqlite3_bind_int64(stmt, 2, Int64(until.timeIntervalSince1970)), db)
                }) { stmt in
                    (Self.text(stmt, 0), Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, 1))))
                }
            let ranks = Dictionary(grouping: records, by: \.0).compactMap { word, hits in
                let days = Set(hits.map { calendar.startOfDay(for: $0.1) }).count
                let latest = hits.map(\.1).max() ?? .distantPast
                return days > 1 ? (word, days, hits.count, latest) : nil
            }
            let ranked = scheduled + ranks.sorted {
                if $0.1 != $1.1 { return $0.1 > $1.1 }
                if $0.2 != $1.2 { return $0.2 > $1.2 }
                if $0.3 != $1.3 { return $0.3 > $1.3 }
                return $0.0 < $1.0
            }.prefix(limit - scheduled.count).map(\.0)
            guard ranked.count < limit else { return ranked }
            let seen = Set(ranked)
            let phrases = try Self.rows(db, """
                SELECT word FROM favorites WHERE instr(word, ' ') > 0
                AND NOT EXISTS (SELECT 1 FROM reviews WHERE reviews.word = favorites.word)
                ORDER BY created_at DESC, word
                """) { Self.text($0, 0) }
            return ranked + phrases.lazy.filter { !seen.contains($0) }.prefix(limit - ranked.count)
        }
    }

    func stats(now: Date = .now, calendar: Calendar = .current) async throws -> NotebookStats {
        let today = calendar.startOfDay(for: now)
        let days = (0...7).compactMap { calendar.date(byAdding: .day, value: $0 - 6, to: today) }
            .map { calendar.startOfDay(for: $0) }
        return try await perform { db in
            let total = try Self.rows(db, "SELECT count(*) FROM lookups") {
                Int(sqlite3_column_int64($0, 0))
            }.first ?? 0
            let frequent = try Self.rows(db, "SELECT word, count(*) FROM lookups GROUP BY word ORDER BY count(*) DESC, word LIMIT 20") {
                (word: Self.text($0, 0), count: Int(sqlite3_column_int64($0, 1)))
            }
            // Bind all eight local day boundaries, including 23/25-hour days.
            let columns = (1...7).map {
                "count(*) FILTER (WHERE created_at >= ?\($0) AND created_at < ?\($0 + 1))"
            }.joined(separator: ", ")
            let daily = try Self.rows(db, """
                SELECT \(columns) FROM lookups WHERE created_at >= ?1 AND created_at < ?8
                """, bind: { stmt in
                    for (index, date) in days.enumerated() {
                        try Self.check(sqlite3_bind_int64(stmt, Int32(index + 1), Int64(date.timeIntervalSince1970)), db)
                    }
                }) { stmt in
                    days.dropLast().enumerated().map { index, day in
                        (date: day, count: Int(sqlite3_column_int64(stmt, Int32(index))))
                    }
                }.first ?? []
            return NotebookStats(total: total, daily: daily, frequent: frequent)
        }
    }

    func perform<T: Sendable>(_ operation: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try operation(self.open()) })
            }
        }
    }

    func write<T: Sendable>(_ operation: @escaping @Sendable (OpaquePointer) throws -> T) async throws -> T {
        try await perform { db in
            try Self.check(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), db)
            do {
                let value = try operation(db)
                try Self.check(sqlite3_exec(db, "COMMIT", nil, nil, nil), db)
                return value
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    /// 只在主动收藏或加入复习时固定释义。切换词典或移除导入文件不改变已保存的卡片。
    static func saveDefinition(_ db: OpaquePointer, word: String, entry: Entry, replace: Bool = true) throws {
        let sql = replace ? "INSERT OR REPLACE" : "INSERT OR IGNORE"
        try execute(db, sql + " INTO study_entries(word, meaning, source, phonetic) VALUES (?, ?, ?, ?)") {
            try bind(word, at: 1, to: $0)
            try bind(entry.translation, at: 2, to: $0)
            try bind(entry.dictionary, at: 3, to: $0)
            try bind(entry.phonetic, at: 4, to: $0)
        }
    }

    static func definitionRow(_ stmt: OpaquePointer) -> Entry {
        Entry(word: text(stmt, 0), phonetic: text(stmt, 3), translation: text(stmt, 1), dictionary: text(stmt, 2))
    }

    func definition(for word: String) async throws -> Entry? {
        try await perform { db in
            try Self.rows(db, "SELECT word, meaning, source, phonetic FROM study_entries WHERE word = ?",
                          bind: { try Self.bind(word, at: 1, to: $0) }, read: Self.definitionRow).first
        }
    }

    private func open() throws -> OpaquePointer {
        if let database { return database }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard let handle else { throw NotebookStoreError.sqlite("无法打开笔记本") }
        do {
            try Self.check(result, handle)
            try Self.check(sqlite3_busy_timeout(handle, 1_000), handle)
            // 旧应用打不开版本 3。升级前用 SQLite 一致快照保留旧格式，包含尚未合并的 WAL。
            let initial = try Self.rows(handle, "PRAGMA user_version") { sqlite3_column_int($0, 0) }.first
            if initial == 1 || initial == 2 {
                let copy = url.deletingPathExtension().appendingPathExtension("before-v1-\(UUID()).sqlite")
                try Self.execute(handle, "VACUUM INTO ?") { try Self.bind(copy.path, at: 1, to: $0) }
            }
            try Self.check(sqlite3_exec(handle, "PRAGMA foreign_keys = ON; BEGIN IMMEDIATE", nil, nil, nil), handle)
            let version = try Self.rows(handle, "PRAGMA user_version") { sqlite3_column_int($0, 0) }.first ?? 0
            switch version {
            case 0:
                let migration = """
                CREATE TABLE lookups (id INTEGER PRIMARY KEY, word TEXT NOT NULL,
                    source TEXT NOT NULL, trigger TEXT NOT NULL, created_at INTEGER NOT NULL);
                CREATE INDEX lookups_created_at ON lookups(created_at);
                CREATE INDEX lookups_word ON lookups(word);
                CREATE TABLE favorites (word TEXT PRIMARY KEY, created_at INTEGER NOT NULL) WITHOUT ROWID;
                """
                try Self.check(sqlite3_exec(handle, migration, nil, nil, nil), handle)
            case 1, 2, 3:
                break
            default:
                throw NotebookStoreError.sqlite("此版本无法读取较新的笔记本格式")
            }
            if version < 2 {
                let migration = """
                CREATE TABLE favorite_examples (
                    word          TEXT NOT NULL REFERENCES favorites(word) ON DELETE CASCADE,
                    sentence      TEXT NOT NULL,
                    word_start    INTEGER NOT NULL CHECK (word_start >= 0),
                    word_length   INTEGER NOT NULL CHECK (word_length > 0),
                    meaning       TEXT NOT NULL,
                    saved_at      INTEGER NOT NULL,
                    video_ref     TEXT,
                    video_seconds REAL,
                    PRIMARY KEY (word, sentence, word_start),
                    CHECK ((video_ref IS NULL AND video_seconds IS NULL) OR
                           (video_ref IS NOT NULL AND video_seconds IS NOT NULL AND video_seconds >= 0))
                ) WITHOUT ROWID;
                PRAGMA user_version = 2;
                """
                try Self.check(sqlite3_exec(handle, migration, nil, nil, nil), handle)
            }
            if version < 3 {
                let migration = """
                CREATE TABLE reviews (
                    word TEXT PRIMARY KEY,
                    level INTEGER NOT NULL CHECK(level BETWEEN 0 AND 4),
                    focused INTEGER NOT NULL CHECK(focused IN (0,1)),
                    due_at INTEGER,
                    CHECK(due_at IS NOT NULL OR focused = 0)
                ) WITHOUT ROWID;
                CREATE INDEX reviews_due ON reviews(focused DESC, due_at);
                PRAGMA user_version = 3;
                """
                try Self.check(sqlite3_exec(handle, migration, nil, nil, nil), handle)
            }
            // 独立表不改变旧版 3 的表结构，兼容原笔记本。
            try Self.check(sqlite3_exec(handle, """
                CREATE TABLE IF NOT EXISTS study_entries (
                    word TEXT PRIMARY KEY, meaning TEXT NOT NULL, source TEXT NOT NULL, phonetic TEXT NOT NULL
                ) WITHOUT ROWID
                """, nil, nil, nil), handle)
            try Self.check(sqlite3_exec(handle, "COMMIT", nil, nil, nil), handle)
            database = handle
            return handle
        } catch {
            sqlite3_close(handle)
            throw error
        }
    }

    static func execute(_ db: OpaquePointer, _ sql: String,
                                bind: (OpaquePointer) throws -> Void) throws {
        let stmt = try SQLite.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        try bind(stmt)
        let result = sqlite3_step(stmt)
        guard result == SQLITE_DONE else { throw error(db) }
    }

    static func rows<T>(_ db: OpaquePointer, _ sql: String,
                                bind: ((OpaquePointer) throws -> Void)? = nil,
                                read: (OpaquePointer) -> T) throws -> [T] {
        let stmt = try SQLite.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        try bind?(stmt)
        var values: [T] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: values.append(read(stmt))
            case SQLITE_DONE: return values
            default: throw error(db)
            }
        }
    }

    static func text(_ stmt: OpaquePointer, _ index: Int32) -> String {
        sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
    }

    static func bind(_ value: String, at index: Int32, to stmt: OpaquePointer) throws {
        try check(sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT), sqlite3_db_handle(stmt))
    }

    static func check(_ status: Int32, _ db: OpaquePointer?) throws {
        guard status == SQLITE_OK else { throw error(db) }
    }

    private static func error(_ db: OpaquePointer?) -> NotebookStoreError {
        .sqlite(String(cString: sqlite3_errmsg(db)))
    }
}

private enum NotebookStoreError: LocalizedError {
    case sqlite(String)
    case invalidExample
    case invalidWord

    var errorDescription: String? {
        switch self {
        case .invalidExample: return "无法保存此原句"
        case .invalidWord: return "无法保存空词条或包含非法字符的词条"
        case .sqlite(let detail): return "无法访问笔记本：\(detail)"
        }
    }
}
