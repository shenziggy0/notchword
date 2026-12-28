import Foundation
import SQLite3
import os

/// 词素元数据（`parts` 表一行）。
struct Morpheme {
    let role: String
    let label: String      // 词典形态，如 "believe" / "un-" / "-able"
    let zh: String
    let en: String
    let lemma: String
}

/// 内置词库。只读访问随包的两个 SQLite 文件。
///
/// 与旧实现的区别：
///   - 未命中返回 `nil`（真实未命中），不再伪造「翻译占位」词条
///   - 打开/查询失败用 `DictionaryError` 表达，可与未命中区分
///   - 词素按语素 ID 缓存，避免 N+1；`segments` 编码里的拼写优先于 `parts.label`
///   - 没有内置演示词；演示数据只在 `PreviewRenderer` 里显式构造
/// 所有 SQLite 访问都在串行队列上执行（同步方法只在单线程的诊断/预览路径使用），
/// 因此可以安全地跨队列传递。
final class DictionaryStore: @unchecked Sendable {

    private let dictionaryURL: URL?
    private var db: OpaquePointer?
    private var partsDB: OpaquePointer?

    private var openError: DictionaryError?
    private var partsError: DictionaryError?

    private var parts: [Int32: Morpheme] = [:]
    private var partsLoaded = false
    private var morphologyCache: [String: Morphology] = [:]
    private var corePrefixLoaded = false
    private var corePrefix1: [UInt8: [(word: String, rank: Int)]] = [:]
    private var corePrefix2: [UInt16: [(word: String, rank: Int)]] = [:]
    private var hasZhPrefixTop8: Bool?

    private let queue = DispatchQueue(label: "io.github.shenziggy0.notchword.dictionary")

    init(dictionaryURL: URL? = AppResources.dictionaryURL(),
         wordpartsURL: URL? = AppResources.wordpartsURL()) {

        self.dictionaryURL = dictionaryURL
        if let dictionaryURL {
            openError = open(dictionaryURL, into: &db, required: ["words", "forms"])
        } else {
            openError = .unavailable("未找到 dictionary.sqlite")
        }

        if let wordpartsURL {
            partsError = open(wordpartsURL, into: &partsDB, required: ["parts", "words"])
        } else {
            partsError = .unavailable("未找到 wordparts.sqlite")
            FileLog.write("词素库缺失，词根词缀将不可用")
        }

        if let openError { FileLog.write(openError.localizedDescription) }
    }

    deinit {
        if let db { sqlite3_close(db) }
        if let partsDB { sqlite3_close(partsDB) }
    }

    // MARK: - 查询

    /// 单词查询。`.success(nil)` 表示真实未命中，`.failure` 表示词库本身有问题。
    /// 入口统一小写 NFC，避免大写或组合字符绕过 `forms`/`words` 的精确匹配。
    func lookup(_ word: String) -> Result<Entry?, DictionaryError> {
        queue.sync { lookupSync(TextFilter.dictionaryKey(word)) }
    }

    /// 词素补充查询。与释义是否命中无关；缺失只返回 `nil`，不影响释义展示。
    func morphology(_ word: String) -> Morphology? {
        queue.sync { morphologySync(TextFilter.dictionaryKey(word)) }
    }

    /// 屈折还原：`abandoned` → `abandon`。查不到时返回 nil。
    func lemma(for form: String) -> String? {
        queue.sync { lemmaSync(TextFilter.dictionaryKey(form)) }
    }

    // MARK: - 异步包装（串行队列）

    func lookupAsync(_ word: String, retryOpening: Bool = false) async -> Result<Entry?, DictionaryError> {
        let key = TextFilter.dictionaryKey(word)
        return await withCheckedContinuation { continuation in
            queue.async {
                // 词库可能在程序启动后才恢复。重试时在原队列内重新验证并打开文件。
                if retryOpening, self.openError != nil, let url = self.dictionaryURL ?? AppResources.dictionaryURL() {
                    if let db = self.db { sqlite3_close(db) }
                    self.db = nil
                    self.corePrefixLoaded = false
                    self.corePrefix1.removeAll()
                    self.corePrefix2.removeAll()
                    self.hasZhPrefixTop8 = nil
                    self.openError = self.open(url, into: &self.db, required: ["words", "forms"])
                }
                continuation.resume(returning: self.lookupSync(key))
            }
        }
    }

    func searchChineseAsync(_ keyword: String) async throws -> [ChineseWordMatch] {
        try Task.checkCancellation()
        let matches = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.searchChinese(keyword) })
            }
        }
        try Task.checkCancellation()
        return matches
    }

    struct EnglishSuggestion: Sendable {
        let word: String
        let summary: String
    }

    /// 单词保留拼写纠错，含空格时按词组前缀查询（包括刚输入的空格）。
    static func englishSuggestionKey(_ text: String) -> String? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains(where: \.isNewline) { return nil }
        if text.drop(while: \.isWhitespace).contains(where: \.isWhitespace) {
            return PhraseQuery.searchKey(text[...], isPrefix: true)
        }
        guard (1...32).contains(input.utf8.count),
              input.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        return input.lowercased()
    }

    func suggestEnglish(_ input: String) async throws -> [EnglishSuggestion] {
        guard let word = Self.englishSuggestionKey(input) else { return [] }
        try Task.checkCancellation()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let suggestions = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result { try self.englishSuggestions(for: word, cancelled: cancelled) })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        return suggestions
    }

    func morphologyAsync(_ word: String) async -> Morphology? {
        let key = TextFilter.dictionaryKey(word)
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.morphologySync(key)) }
        }
    }

    // MARK: - 同步核心（只在串行队列上执行）

    private func lookupSync(_ word: String) -> Result<Entry?, DictionaryError> {
        do {
            return .success(try findEntry(word))
        } catch let error as DictionaryError {
            return .failure(error)
        } catch {
            return .failure(.query(error.localizedDescription))
        }
    }

    private func morphologySync(_ word: String) -> Morphology? {
        if let cached = morphologyCache[word] { return cached }
        let resolved = resolveMorphology(word)
        if let resolved { morphologyCache[word] = resolved }
        return resolved
    }

    private func lemmaSync(_ form: String) -> String? {
        guard let db, openError == nil else { return nil }
        return try? SQLite.querySingle(db, "SELECT lemma FROM forms WHERE form = ? LIMIT 1", form)
    }

    // MARK: - 实现

    private func searchChinese(_ keyword: String) throws -> [ChineseWordMatch] {
        guard TextFilter.classifyChineseSearch(keyword) == .keyword else { return [] }
        if let openError { throw openError }
        guard let db else { throw DictionaryError.unavailable("词库未打开") }
        guard tableExists(db, "zh_glosses") else {
            throw DictionaryError.schema("当前词库缺少中文索引")
        }
        // 单汉字优先走构建期预计算的 zh_prefix_top8（覆盖全部单字前缀，无回退误差）。
        if keyword.unicodeScalars.count == 1 {
            let hasTop8 = hasZhPrefixTop8 ?? tableExists(db, "zh_prefix_top8")
            hasZhPrefixTop8 = hasTop8
            if hasTop8 {
                let stmt = try SQLite.prepare(db, """
                    SELECT p.word, p.gloss, p.line_no, w.translation
                    FROM zh_prefix_top8 p JOIN words w ON w.word = p.word
                    WHERE p.prefix = ?1
                    ORDER BY p.rank_order
                    """)
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, keyword, -1, SQLITE_TRANSIENT)
                return try readChineseMatches(db, stmt)
            }
        }
        // 精确命中走主键；若核心词已凑满 8 个，则数学上没有前缀词或非核心词能排到前面。
        if let exact = try searchChineseExactCore(db, keyword: keyword), exact.count == 8 {
            return exact
        }
        // 先为每个词头选出最佳义项，再对不同词头取前八项。
        let stmt = try SQLite.prepare(db, """
            WITH matches AS (
                SELECT word, gloss, sense_order, line_no, gloss <> ?1 AS prefix_match,
                       ROW_NUMBER() OVER (PARTITION BY word ORDER BY gloss <> ?1, sense_order, gloss) AS rank
                FROM zh_glosses WHERE gloss GLOB ?2
            )
            SELECT m.word, m.gloss, m.line_no, w.translation
            FROM matches m JOIN words w ON w.word = m.word
            WHERE m.rank = 1
            ORDER BY CASE WHEN (w.frq BETWEEN 1 AND 60000 OR w.tag <> '') THEN 0 ELSE 1 END,
                     m.prefix_match, m.sense_order,
                     CASE WHEN w.frq > 0 THEN w.frq ELSE 2147483647 END, m.word
            LIMIT 8
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, keyword, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, keyword + "*", -1, SQLITE_TRANSIENT)
        return try readChineseMatches(db, stmt)
    }

    private func searchChineseExactCore(_ db: OpaquePointer, keyword: String) throws -> [ChineseWordMatch]? {
        let stmt = try SQLite.prepare(db, """
            SELECT g.word, g.gloss, g.line_no, w.translation
            FROM zh_glosses g JOIN words w ON w.word = g.word
            WHERE g.gloss = ?1 AND (w.frq BETWEEN 1 AND 60000 OR w.tag <> '')
            ORDER BY g.sense_order,
                     CASE WHEN w.frq > 0 THEN w.frq ELSE 2147483647 END, g.word
            LIMIT 8
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, keyword, -1, SQLITE_TRANSIENT)
        let rows = try readChineseMatches(db, stmt)
        return rows.count == 8 ? rows : nil
    }

    private func readChineseMatches(_ db: OpaquePointer, _ stmt: OpaquePointer) throws -> [ChineseWordMatch] {
        var matches: [ChineseWordMatch] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                let word = String(cString: sqlite3_column_text(stmt, 0))
                let gloss = String(cString: sqlite3_column_text(stmt, 1))
                let line = Int(sqlite3_column_int(stmt, 2))
                let translation = String(cString: sqlite3_column_text(stmt, 3)).components(separatedBy: "\n")
                let summary = translation.indices.contains(line) ? translation[line] : gloss
                matches.append(ChineseWordMatch(word: word, gloss: gloss, summary: summary))
            case SQLITE_DONE:
                return matches
            default:
                throw DictionaryError.query(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func phraseSuggestions(_ prefix: String, db: OpaquePointer) throws -> [EnglishSuggestion] {
        let stmt = try SQLite.prepare(db, """
            SELECT f.form, p.canonical, p.gloss FROM phrase_forms f JOIN phrases p ON p.pattern = f.pattern
            WHERE f.form >= ?1 AND f.form < ?2
            ORDER BY f.form LIMIT 8
            """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, prefix, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, prefix + "\u{10FFFF}", -1, SQLITE_TRANSIENT)
        var rows: [EnglishSuggestion] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let form = String(cString: sqlite3_column_text(stmt, 0))
            let base = String(cString: sqlite3_column_text(stmt, 1))
            let gloss = String(cString: sqlite3_column_text(stmt, 2))
            let original = form == base ? "" : "\(base) · "
            rows.append(EnglishSuggestion(word: form, summary: "内置短语 · \(original)\(gloss)"))
        }
        return rows
    }

    private func englishSuggestions(for word: String, cancelled: OSAllocatedUnfairLock<Bool>)
        throws -> [EnglishSuggestion] {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
        if let openError { throw openError }
        guard let db else { throw DictionaryError.unavailable("词库未打开") }
        if word.contains(" ") { return try phraseSuggestions(word, db: db) }
        let limit = 8
        let bytes = Array(word.utf8)
        // 最后一个 ASCII 字节加一，得到所有以该输入开头的词头的查询上界。
        let upperBound = String(decoding: bytes.dropLast() + [bytes[bytes.count - 1] + 1], as: UTF8.self)
        let rank = """
            (CASE WHEN (frq BETWEEN 1 AND 60000 OR tag <> '') THEN 0 ELSE 2147483648 END)
            + (CASE WHEN frq > 0 THEN frq ELSE 2147483647 END)
            """
        var suggestions: [EnglishSuggestion] = []
        let resolved = try findEntry(word)
        if let resolved {
            suggestions.append(Self.suggestion(resolved.word, resolved))
            if resolved.word != word { suggestions.append(Self.suggestion(word, resolved)) }
        }
        let prefixes: [(word: String, rank: Int)]
        if let cached = corePrefixMatches(db, for: word) {
            prefixes = cached
        } else {
            prefixes = try readSuggestionWords(db, """
                SELECT word, \(rank) FROM words
                WHERE word >= ?1 AND word < ?2 AND word <> ?1
                  AND NOT EXISTS (SELECT 1 FROM forms WHERE form = words.word)
                ORDER BY 2, word LIMIT 8
                """, arguments: [word, upperBound])
        }
        var matches = prefixes.map { ($0.word, $0.rank, false) }
        if word.count >= 3, suggestions.count + prefixes.filter({ $0.rank < 2147483648 }).count < limit {
            let excluded = suggestions.map(\.word) + prefixes.map(\.word) + [word]
            let variants = Self.singleEditVariants(of: word).subtracting(excluded).sorted()
            for start in stride(from: 0, to: variants.count, by: 200) {
                if cancelled.withLock({ $0 }) { throw CancellationError() }
                let batch = Array(variants[start..<min(start + 200, variants.count)])
                let bindings = Array(repeating: "?", count: batch.count).joined(separator: ",")
                matches += try readSuggestionWords(db, """
                    SELECT word, \(rank) FROM words WHERE word IN (\(bindings))
                    AND NOT EXISTS (SELECT 1 FROM forms WHERE form = words.word)
                    ORDER BY 2, word LIMIT 8
                    """, arguments: batch).map { ($0.word, $0.rank, true) }
            }
        }
        let excluded = Set(suggestions.map(\.word))
        let sorted = matches.filter { !excluded.contains($0.0) }.sorted { left, right in
            let leftTier = (left.1 >= 2147483648 ? 2 : 0) + (left.2 ? 1 : 0)
            let rightTier = (right.1 >= 2147483648 ? 2 : 0) + (right.2 ? 1 : 0)
            return (leftTier, left.1, left.0) < (rightTier, right.1, right.0)
        }
        for (candidate, _, _) in sorted.prefix(limit - suggestions.count) {
            if let entry = try queryWord(db, candidate) { suggestions.append(Self.suggestion(candidate, entry)) }
        }
        return suggestions
    }

    private static func suggestion(_ word: String, _ entry: Entry) -> EnglishSuggestion {
        EnglishSuggestion(word: word, summary: entry.translation.split(separator: "\n").first.map(String.init) ?? "")
    }

    private func readSuggestionWords(_ db: OpaquePointer, _ sql: String, arguments: [String]) throws
        -> [(word: String, rank: Int)] {
        let stmt = try SQLite.prepare(db, sql)
        defer { sqlite3_finalize(stmt) }
        for (index, argument) in arguments.enumerated() {
            sqlite3_bind_text(stmt, Int32(index + 1), argument, -1, SQLITE_TRANSIENT)
        }
        var rows: [(word: String, rank: Int)] = []
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                rows.append((String(cString: sqlite3_column_text(stmt, 0)), Int(sqlite3_column_int64(stmt, 1))))
            case SQLITE_DONE:
                return rows
            default:
                throw DictionaryError.query(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private static func singleEditVariants(of word: String) -> Set<String> {
        let letters = Array(word.utf8)
        let alphabet = UInt8(97)...UInt8(122)
        var variants: Set<String> = []
        for index in 0...letters.count {
            let tail = letters[index...]
            let prefix = letters[..<index]
            for letter in alphabet {
                variants.insert(String(decoding: prefix + [letter] + tail, as: UTF8.self))
            }
            guard index < letters.count else { continue }
            let rest = letters[(index + 1)...]
            variants.insert(String(decoding: prefix + rest, as: UTF8.self))
            for letter in alphabet where letter != letters[index] {
                variants.insert(String(decoding: prefix + [letter] + rest, as: UTF8.self))
            }
            if index + 1 < letters.count, letters[index] != letters[index + 1] {
                var swapped = letters
                swapped.swapAt(index, index + 1)
                variants.insert(String(decoding: swapped, as: UTF8.self))
            }
        }
        return variants
    }

    private func findEntry(_ word: String) throws -> Entry? {
        if let openError { throw openError }
        guard let db else { throw DictionaryError.unavailable("词库未打开") }

        let headword = try SQLite.querySingle(db, "SELECT lemma FROM forms WHERE form = ? LIMIT 1", word) ?? word
        return try queryWord(db, headword)
    }

    private func queryWord(_ db: OpaquePointer, _ headword: String) throws -> Entry? {
        let stmt = try SQLite.prepare(db, "SELECT word, phonetic, translation, pos, tag FROM words WHERE word = ? LIMIT 1")
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, headword, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:  break
        case SQLITE_DONE: return nil
        default:          throw DictionaryError.query(String(cString: sqlite3_errmsg(db)))
        }

        func column(_ index: Int32) -> String {
            guard let text = sqlite3_column_text(stmt, index) else { return "" }
            return String(cString: text)
        }

        var entry = Entry(word: column(0), dictionary: "内置词库")
        entry.phonetic = column(1)
        entry.translation = column(2)
        entry.pos = column(3)
        entry.tags = column(4).split(separator: " ").map { Self.prettyTag(String($0)) }
        return entry
    }

    /// 短前缀（1–2 个小写 ASCII 字母）直接走内存 top-9 核心词分桶，避免全区间扫描。
    /// 凑不满 8 条核心词时返回 nil，交回 SQLite 补充非核心词，保证结果完全一致。
    private func corePrefixMatches(_ db: OpaquePointer, for prefix: String) -> [(word: String, rank: Int)]? {
        let bytes = Array(prefix.utf8)
        guard bytes.count == 1 || bytes.count == 2,
              bytes.allSatisfy({ (97...122).contains($0) }) else { return nil }
        loadCorePrefixIndex(db)
        let bucket: [(word: String, rank: Int)]
        if bytes.count == 1 {
            bucket = corePrefix1[bytes[0]] ?? []
        } else {
            bucket = corePrefix2[UInt16(bytes[0]) << 8 | UInt16(bytes[1])] ?? []
        }
        let filtered = bucket.filter { $0.word != prefix }
        return filtered.count >= 8 ? Array(filtered.prefix(8)) : nil
    }

    private func loadCorePrefixIndex(_ db: OpaquePointer) {
        guard !corePrefixLoaded else { return }
        corePrefixLoaded = true
        let sql = """
            SELECT word, (CASE WHEN frq > 0 THEN frq ELSE 2147483647 END) AS r
            FROM words
            WHERE (frq BETWEEN 1 AND 60000 OR tag <> '')
              AND NOT EXISTS (SELECT 1 FROM forms WHERE form = words.word)
            ORDER BY r, word
            """
        guard let stmt = try? SQLite.prepare(db, sql) else { return }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let ptr = sqlite3_column_text(stmt, 0) else { continue }
            let word = String(cString: ptr)
            let rank = Int(sqlite3_column_int64(stmt, 1))
            let utf8 = word.utf8
            guard let b0 = utf8.first, (97...122).contains(b0) else { continue }
            if (corePrefix1[b0]?.count ?? 0) < 9 {
                corePrefix1[b0, default: []].append((word, rank))
            }
            let secondIndex = utf8.index(after: utf8.startIndex)
            if secondIndex < utf8.endIndex {
                let b1 = utf8[secondIndex]
                if (97...122).contains(b1) {
                    let key = UInt16(b0) << 8 | UInt16(b1)
                    if (corePrefix2[key]?.count ?? 0) < 9 {
                        corePrefix2[key, default: []].append((word, rank))
                    }
                }
            }
        }
    }

    private func resolveMorphology(_ word: String) -> Morphology? {
        guard partsDB != nil, partsError == nil else { return nil }
        var current = word
        var visited: Set<String> = [current]
        for _ in 0..<4 {
            if let morphology = morphologyExact(current) { return morphology }
            guard let lemma = lemmaSync(current), visited.insert(lemma).inserted else { break }
            current = lemma
        }
        return nil
    }

    private func morphologyExact(_ word: String) -> Morphology? {
        guard let partsDB else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT segments, origin FROM words WHERE word = ? LIMIT 1"
        guard sqlite3_prepare_v2(partsDB, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, word, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let rawText = sqlite3_column_text(stmt, 0) else { return nil }

        let raw = String(cString: rawText)
        let origin = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
        guard loadParts() else { return nil }

        let segments = Self.parseSegments(raw) { self.parts[$0] }
        guard !segments.isEmpty else { return nil }
        return Morphology(segments: segments, origin: origin)
    }

    @discardableResult
    private func loadParts() -> Bool {
        if partsLoaded { return !parts.isEmpty }
        guard let partsDB else { return false }

        var stmt: OpaquePointer?
        let sql = "SELECT id, role, label, zh, en, lemma FROM parts"
        guard sqlite3_prepare_v2(partsDB, sql, -1, &stmt, nil) == SQLITE_OK else {
            FileLog.write("词素表读取失败")
            return false
        }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            func column(_ index: Int32) -> String {
                guard let text = sqlite3_column_text(stmt, index) else { return "" }
                return String(cString: text)
            }
            parts[Int32(sqlite3_column_int(stmt, 0))] = Morpheme(
                role: column(1), label: column(2), zh: column(3), en: column(4), lemma: column(5)
            )
        }
        partsLoaded = true
        return !parts.isEmpty
    }

    // MARK: - SQLite 辅助

    private func open(_ url: URL, into handle: inout OpaquePointer?, required: [String]) -> DictionaryError? {
        var pointer: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &pointer, SQLITE_OPEN_READONLY, nil)
        guard status == SQLITE_OK, let pointer else {
            let message = pointer.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开 \(url.lastPathComponent)"
            if let pointer { sqlite3_close(pointer) }
            return .unavailable(message)
        }
        handle = pointer

        for table in required where !tableExists(pointer, table) {
            return .schema("缺少表 \(table)")
        }
        return nil
    }

    private func tableExists(_ db: OpaquePointer, _ name: String) -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, name, -1, SQLITE_TRANSIENT)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func readingHints(for form: String, excluding headword: String) -> [String] {
        queue.sync {
            guard let db, tableExists(db, "form_readings"),
                  let stmt = try? SQLite.prepare(db, """
                    SELECT r.lemma, group_concat(r.kind), coalesce(max(r.short_gloss), w.translation)
                    FROM form_readings r JOIN words w ON w.word = r.lemma
                    WHERE r.form = ? AND r.lemma <> ?
                    GROUP BY r.lemma ORDER BY max(r.short_gloss IS NOT NULL) DESC,
                    coalesce(nullif(w.frq, 0), 9999999), r.lemma LIMIT 3
                    """) else { return [] }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, form, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, headword, -1, SQLITE_TRANSIENT)
            var hints: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let lemma = String(cString: sqlite3_column_text(stmt, 0))
                let kinds = Set(String(cString: sqlite3_column_text(stmt, 1)).split(separator: ","))
                let gloss = String(cString: sqlite3_column_text(stmt, 2))
                if kinds.contains("x") {
                    hints.append("\(lemma) 的独立义项 · \(gloss)")
                    continue
                }
                let type = kinds.contains("d") && kinds.contains("p") ? "过去式／过去分词" :
                    kinds == ["d"] ? "过去式" : kinds == ["p"] ? "过去分词" : "词形"
                hints.append("\(lemma) 的\(type) · \(gloss)")
            }
            return hints
        }
    }

    func relatedWords(partID: Int32, excluding word: String) async -> [Entry] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.relatedWordsSync(partID: partID, excluding: word)) }
        }
    }

    private func relatedWordsSync(partID: Int32, excluding word: String) -> [Entry] {
        guard let partsDB, let db, tableExists(partsDB, "part_words"),
              let stmt = try? SQLite.prepare(partsDB, "SELECT word FROM part_words WHERE part_id = ? AND word <> ?")
        else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, partID)
        sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT)
        var candidates: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            candidates.append(String(cString: sqlite3_column_text(stmt, 0)))
        }
        guard !candidates.isEmpty else { return [] }
        var entries: [(Int, Entry)] = []
        // 分批 IN 查询（每批 <= 500），把 1 + 2N 次 SQLite 往返压成极少数批量查询。
        for start in stride(from: 0, to: candidates.count, by: 500) {
            let batch = candidates[start..<min(start + 500, candidates.count)]
            let placeholders = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let sql = """
                SELECT word, phonetic, translation, pos, tag,
                       coalesce(nullif(frq, 0), 9223372036854775807) AS rank
                FROM words WHERE word IN (\(placeholders))
                ORDER BY rank, word LIMIT 3
                """
            guard let wordStmt = try? SQLite.prepare(db, sql) else { continue }
            defer { sqlite3_finalize(wordStmt) }
            for (index, candidate) in batch.enumerated() {
                sqlite3_bind_text(wordStmt, Int32(index + 1), candidate, -1, SQLITE_TRANSIENT)
            }
            while sqlite3_step(wordStmt) == SQLITE_ROW {
                func column(_ index: Int32) -> String {
                    guard let text = sqlite3_column_text(wordStmt, index) else { return "" }
                    return String(cString: text)
                }
                var entry = Entry(word: column(0), dictionary: "内置词库")
                entry.phonetic = column(1)
                entry.translation = column(2)
                entry.pos = column(3)
                entry.tags = column(4).split(separator: " ").map { Self.prettyTag(String($0)) }
                let rank = Int(sqlite3_column_int64(wordStmt, 5))
                entries.append((rank, entry))
            }
        }
        return entries.sorted { ($0.0, $0.1.word) < ($1.0, $1.1.word) }.prefix(3).map(\.1)
    }

    func phrase(in context: LookupContext) -> String? {
        phraseMatch(in: context)?.display
    }

    /// 将整段输入作为选区，不会把包含短语的长句截成局部查询。
    func lookupPhrase(_ text: String) -> PhraseMatch? {
        guard text.utf16.count <= 800 else { return nil }
        return phraseMatch(in: LookupContext(sentence: text, range: NSRange(text.startIndex..., in: text)))
    }

    func phraseMatch(in context: LookupContext) -> PhraseMatch? {
        let candidates = context.phraseCandidates
        guard !candidates.isEmpty else { return nil }
        return queue.sync {
            guard let db, let stmt = try? SQLite.prepare(db, """
                SELECT p.canonical, p.gloss FROM phrase_forms f JOIN phrases p ON p.pattern = f.pattern
                WHERE f.form = ?
                """) else { return nil }
            defer { sqlite3_finalize(stmt) }
            for candidate in candidates {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, candidate.key, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_ROW else { continue }
                let match = LookupContext(sentence: context.sentence, range: candidate.range, video: context.video)
                guard let text = match.selected else { return nil }
                return PhraseMatch(text: text, canonical: String(cString: sqlite3_column_text(stmt, 0)),
                                   gloss: String(cString: sqlite3_column_text(stmt, 1)), context: match)
            }
            return nil
        }
    }

    // MARK: - 解析

    /// 解析 `"un:12 believ:34 able:56"`。
    ///
    /// 展示用拼写来自编码本身，`parts.label` 只作为兜底。
    static func parseSegments(_ raw: String, resolve: (Int32) -> Morpheme?) -> [Segment] {
        raw.split(separator: " ").compactMap { piece in
            let parts = piece.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let id = Int32(parts[1]), let morpheme = resolve(id) else { return nil }
            let spelling = String(parts[0]).trimmingCharacters(in: .whitespaces)
            return Segment(role: morpheme.role,
                           label: spelling.isEmpty ? morpheme.label : spelling,
                           partID: id, gloss: morpheme.zh)
        }
    }

    static func prettyTag(_ tag: String) -> String {
        switch tag {
        case "zk":    return "中考"
        case "gk":    return "高考"
        case "cet4":  return "四级"
        case "cet6":  return "六级"
        case "ky":    return "考研"
        case "toefl": return "托福"
        case "ielts": return "雅思"
        case "gre":   return "GRE"
        default:      return tag.uppercased()
        }
    }
}
