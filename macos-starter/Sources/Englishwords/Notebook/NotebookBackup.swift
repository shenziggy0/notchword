import Foundation
import SQLite3

// 两端只交换这四类数据。时间为 Unix 秒，例句位置以 UTF-16 为单位。
struct NotebookBackup: Codable, Sendable {
    struct Favorite: Codable { let word: String; let createdAt: Int64 }
    struct Lookup: Codable {
        let id: Int64
        let word, source, trigger: String
        let createdAt: Int64
    }
    struct Example: Codable {
        let word, sentence: String
        let start, length: Int
        let meaning: String
        let savedAt: Int64
        let videoRef: String?
        let videoSeconds: Double?
    }
    struct Review: Codable {
        let word: String
        let level, focused: Int
        let dueAt: Int64 // -1 表示已掌握
    }

    let format: String
    let version: Int
    let favorites: [Favorite]
    let lookups: [Lookup]
    let examples: [Example]
    let reviews: [Review]
    // 旧 JSON 没有这个字段，恢复后继续用内置词典回查。
    let definitions: [Entry]?

    var summary: String {
        "收藏 \(favorites.count) 项、原句 \(examples.count) 条、查词 \(lookups.count) 次、复习进度 \(reviews.count) 项"
    }

    fileprivate var isEmpty: Bool {
        favorites.isEmpty && lookups.isEmpty && examples.isEmpty && reviews.isEmpty
    }

    private static let maxSize = 64 * 1024 * 1024

    static func read(from url: URL) async throws -> NotebookBackup {
        try await Task.detached {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let data = try file.read(upToCount: maxSize + 1), data.count <= maxSize,
                  let snapshot = try? JSONDecoder().decode(NotebookBackup.self, from: data)
            else { throw BackupError.invalid }
            try snapshot.validate()
            return snapshot
        }.value
    }

    fileprivate func validate() throws {
        func valid(_ text: String) -> Bool {
            !text.contains("\0") && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let dates: ClosedRange<Int64> = 0...253_402_300_799
        let saved = Set(favorites.map(\.word))
        let lookupIDs = Set(lookups.map(\.id))
        let reviewWords = Set(reviews.map(\.word))
        guard format == "Englishwords", version == 1, !isEmpty,
              saved.count == favorites.count,
              lookupIDs.count == lookups.count,
              reviewWords.count == reviews.count,
              favorites.allSatisfy({ valid($0.word) && dates.contains($0.createdAt) }),
              lookups.allSatisfy({ $0.id > 0 && $0.id < Int64.max && valid($0.word) && !$0.source.contains("\0")
                  && LookupTrigger(rawValue: $0.trigger) != nil && dates.contains($0.createdAt) }),
              reviews.allSatisfy({ valid($0.word) && (0...4).contains($0.level) && (0...1).contains($0.focused)
                  && (dates.contains($0.dueAt) || ($0.dueAt == -1 && $0.focused == 0)) })
        else { throw BackupError.invalid }
        if let definitions {
            let words = saved.union(reviewWords)
            guard Set(definitions.map(\.word)).count == definitions.count,
                  definitions.allSatisfy({ words.contains($0.word) && valid($0.translation)
                      && valid($0.dictionary) && !$0.phonetic.contains("\0") }) else { throw BackupError.invalid }
        }
        struct ExampleKey: Hashable { let word: String; let sentence: String; let start: Int }
        var seenExamples = Set<ExampleKey>()
        for item in examples {
            guard seenExamples.insert(ExampleKey(word: item.word, sentence: item.sentence, start: item.start)).inserted,
                  saved.contains(item.word), valid(item.sentence), valid(item.meaning), dates.contains(item.savedAt),
                  item.start >= 0, item.length > 0, item.length <= 800, item.start <= 800 - item.length
            else { throw BackupError.invalid }
            let range = NSRange(location: item.start, length: item.length)
            let context = LookupContext(sentence: item.sentence, range: range)
            guard context.range == range, let selection = context.selected,
                  NotebookStore.validSelection(selection, word: item.word) else { throw BackupError.invalid }
            if item.videoRef != nil || item.videoSeconds != nil {
                guard let ref = item.videoRef, ref.range(of: #"^youtube:[A-Za-z0-9_-]{11}\z"#, options: .regularExpression) != nil,
                      let seconds = item.videoSeconds, (0...1_000_000_000).contains(seconds) else { throw BackupError.invalid }
            }
        }
    }

    fileprivate func write(to url: URL) throws {
        try validate()
        let data = try JSONEncoder().encode(self)
        guard url.pathExtension.lowercased() == "json", data.count <= Self.maxSize else { throw BackupError.invalid }
        // 同目录写完后再移动，现有文件始终保留，包括用户选中的其他备份。
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID()).tmp")
        try data.write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.moveItem(at: temporary, to: url)
    }

    private enum BackupError: LocalizedError {
        case invalid
        var errorDescription: String? {
            "请选择非空的 Englishwords 备份（JSON，最大 64 MB），并检查版本及数据是否完整。"
        }
    }
}

extension NotebookStore {
    func exportBackup(to target: URL) async throws {
        try await perform { db in
            try Self.check(sqlite3_exec(db, "BEGIN", nil, nil, nil), db)
            let snapshot: NotebookBackup
            do {
                snapshot = try Self.snapshot(db)
                try Self.check(sqlite3_exec(db, "COMMIT", nil, nil, nil), db)
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
            try snapshot.write(to: target)
        }
    }

    @discardableResult
    func restoreBackup(from source: URL) async throws -> URL? {
        try await restoreBackup(NotebookBackup.read(from: source))
    }

    // 恢复确认框中展示的这份数据，避免确认后重新打开文件读到不同的内容。
    @discardableResult
    func restoreBackup(_ backup: NotebookBackup) async throws -> URL? {
        try await perform { db in
            try backup.validate()
            try Self.check(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil), db)
            do {
                let old = try Self.snapshot(db)
                let rollback = old.isEmpty ? nil : self.url.deletingLastPathComponent()
                    .appendingPathComponent("Englishwords-before-restore-\(UUID()).json")
                if let rollback { try old.write(to: rollback) }
                try Self.check(sqlite3_exec(db, "DELETE FROM study_entries; DELETE FROM favorites; DELETE FROM lookups; DELETE FROM reviews",
                                            nil, nil, nil), db)
                try Self.insert(db, backup)
                try Self.check(sqlite3_exec(db, "COMMIT", nil, nil, nil), db)
                return rollback
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    private static func snapshot(_ db: OpaquePointer) throws -> NotebookBackup {
        let favorites = try rows(db, "SELECT word, created_at FROM favorites") {
            NotebookBackup.Favorite(word: text($0, 0), createdAt: sqlite3_column_int64($0, 1))
        }
        let lookups = try rows(db, "SELECT id, word, source, trigger, created_at FROM lookups ORDER BY id") {
            NotebookBackup.Lookup(id: sqlite3_column_int64($0, 0), word: text($0, 1), source: text($0, 2),
                                  trigger: text($0, 3), createdAt: sqlite3_column_int64($0, 4))
        }
        let examples = try rows(db, """
            SELECT word, sentence, word_start, word_length, meaning, saved_at, video_ref, video_seconds FROM favorite_examples
            """) {
            NotebookBackup.Example(word: text($0, 0), sentence: text($0, 1), start: Int(sqlite3_column_int64($0, 2)),
                                   length: Int(sqlite3_column_int64($0, 3)), meaning: text($0, 4), savedAt: sqlite3_column_int64($0, 5),
                                   videoRef: sqlite3_column_type($0, 6) == SQLITE_NULL ? nil : text($0, 6),
                                   videoSeconds: sqlite3_column_type($0, 7) == SQLITE_NULL ? nil : sqlite3_column_double($0, 7))
        }
        let reviews = try rows(db, "SELECT word, level, focused, coalesce(due_at, -1) FROM reviews") {
            NotebookBackup.Review(word: text($0, 0), level: Int(sqlite3_column_int($0, 1)),
                                  focused: Int(sqlite3_column_int($0, 2)), dueAt: sqlite3_column_int64($0, 3))
        }
        let definitions = try rows(db, """
            SELECT word, meaning, source, phonetic FROM study_entries
            WHERE word IN (SELECT word FROM favorites UNION SELECT word FROM reviews)
            """, read: definitionRow)
        return NotebookBackup(format: "Englishwords", version: 1, favorites: favorites, lookups: lookups,
                              examples: examples, reviews: reviews, definitions: definitions)
    }

    private static func insert(_ db: OpaquePointer, _ backup: NotebookBackup) throws {
        for entry in backup.definitions ?? [] {
            try saveDefinition(db, word: entry.word, entry: entry)
        }
        for f in backup.favorites {
            try execute(db, "INSERT INTO favorites VALUES (?,?)") {
                try bind(f.word, at: 1, to: $0)
                try check(sqlite3_bind_int64($0, 2, f.createdAt), db)
            }
        }
        let stmt = try SQLite.prepare(db, "INSERT INTO lookups VALUES (?,?,?,?,?)")
        defer { sqlite3_finalize(stmt) }
        for row in backup.lookups {
            try check(sqlite3_reset(stmt), db)
            try check(sqlite3_bind_int64(stmt, 1, row.id), db)
            try bind(row.word, at: 2, to: stmt)
            try bind(row.source, at: 3, to: stmt)
            try bind(row.trigger, at: 4, to: stmt)
            try check(sqlite3_bind_int64(stmt, 5, row.createdAt), db)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileReadCorruptFile) }
        }
        for e in backup.examples {
            try execute(db, "INSERT INTO favorite_examples VALUES (?,?,?,?,?,?,?,?)") {
                try bind(e.word, at: 1, to: $0)
                try bind(e.sentence, at: 2, to: $0)
                try check(sqlite3_bind_int64($0, 3, Int64(e.start)), db)
                try check(sqlite3_bind_int64($0, 4, Int64(e.length)), db)
                try bind(e.meaning, at: 5, to: $0)
                try check(sqlite3_bind_int64($0, 6, e.savedAt), db)
                if let ref = e.videoRef, let seconds = e.videoSeconds {
                    try bind(ref, at: 7, to: $0)
                    try check(sqlite3_bind_double($0, 8, seconds), db)
                }
            }
        }
        for r in backup.reviews {
            try execute(db, "INSERT INTO reviews VALUES (?,?,?,?)") {
                try bind(r.word, at: 1, to: $0)
                try check(sqlite3_bind_int64($0, 2, Int64(r.level)), db)
                try check(sqlite3_bind_int64($0, 3, Int64(r.focused)), db)
                if r.dueAt != -1 { try check(sqlite3_bind_int64($0, 4, r.dueAt), db) }
            }
        }
    }
}
