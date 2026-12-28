import Foundation
import SQLite3
import Testing
import zlib
@testable import Englishwords

private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: Range<Int>) -> Int {
        let span = UInt64(range.count)
        return range.lowerBound + Int(next() % span)
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(0..<items.count)]
    }
}

private func bundledResourcesURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Sources/Englishwords/Resources")
}

private func openReadOnly(_ url: URL) throws -> OpaquePointer {
    var handle: OpaquePointer?
    guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
        if let handle { sqlite3_close(handle) }
        throw DictionaryError.unavailable("无法打开 \(url.lastPathComponent)")
    }
    return handle
}

@Suite("属性测试与隐式不变量")
struct PropertyAndInvariantTests {

    // MARK: - TextFilter

    @Test("TextFilter 规范化幂等、NFC/NFD 等价且保留标点与单复数边界")
    func textFilterProperties() {
        var rng = SeededRNG(seed: 0x1A2B3C4D)
        let pieces = ["apple", "don't", "don’t", "café", "cafe\u{0301}", "well-being",
                      "Alice's", "「", "」", "《", "》", "\"", "'", "’", "(", ")", "!", "?", ".", ",", " "]
        for _ in 0..<200 {
            let count = rng.int(1..<6)
            let sample = (0..<count).map { _ in rng.pick(pieces) }.joined()
            let norm1 = TextFilter.normalizeWord(sample)
            let norm2 = TextFilter.normalizeWord(norm1)
            #expect(norm1 == norm2)

            let k1 = TextFilter.dictionaryKey(sample)
            let k2 = TextFilter.dictionaryKey(k1)
            #expect(k1 == k2)
            #expect(TextFilter.dictionaryKey(sample.decomposedStringWithCanonicalMapping) ==
                    TextFilter.dictionaryKey(sample.precomposedStringWithCanonicalMapping))
        }

        // 历史缺陷回归：CJK 标点不拦截、单复数不误判代码、数字/符号不被裁切
        if case .word(let w) = TextFilter.classify("「serendipity」") { #expect(w == "serendipity") }
        else { Issue.record("Expected .word(serendipity)") }
        if case .word(let w) = TextFilter.classify("item(s)") { #expect(w == "item") }
        else { Issue.record("Expected .word(item)") }
        if case .word(let w) = TextFilter.classify("box(es)") { #expect(w == "box") }
        else { Issue.record("Expected .word(box)") }
        if case .sentence(let s) = TextFilter.classify("50% off") { #expect(s == "50% off") }
        else { Issue.record("Expected .sentence(50% off)") }
        #expect(!TextFilter.containsUnsupportedScript("「hello」《world》"))
    }

    // MARK: - ArticleDocument.chunks

    @Test("ArticleDocument.chunks 满足无损拼接、非空及长度上界不变量")
    func articleChunkingProperties() {
        var rng = SeededRNG(seed: 0x2F3E4D5C)
        let atoms = ["hello", "world", "3.14", "v1.2.3", "Mr.", "p.m.", "end.", "wait!", "why?",
                     " ", "  ", "\t", "超长无空格单词abcdefghijklmnopqrstuvwxyz", "中文。"]
        for _ in 0..<120 {
            let len = rng.int(1..<160)
            let paragraph = (0..<len).map { _ in rng.pick(atoms) }.joined()
            let chunks = ArticleDocument.chunks(paragraph)
            #expect(chunks.map(String.init).joined() == paragraph)
            for chunk in chunks {
                #expect(!chunk.isEmpty)
                #expect(chunk.count <= 800)
            }
        }
        // 超长单 token（> 800 字符）无边界时仍无损切分
        let giant = String(repeating: "a", count: 2500)
        let giantChunks = ArticleDocument.chunks(giant)
        #expect(giantChunks.map(String.init).joined() == giant)
        #expect(giantChunks.allSatisfy { $0.count <= 800 && !$0.isEmpty })
    }

    // MARK: - LookupContext & PhraseQuery

    @Test("LookupContext 选区裁剪幂等、不劈裂代理对且短语候选均覆盖选区")
    func lookupContextProperties() {
        var rng = SeededRNG(seed: 0x33445566)
        let emojiSamples = ["😀", "🚀", "🎉", ""]
        let words = ["give", "it", "up", "look", "forward", "to", "walk", "you", "through", "now"]
        for _ in 0..<150 {
            let prefix = rng.pick(emojiSamples) + " "
            let sentenceWords = (0..<rng.int(2..<8)).map { _ in rng.pick(words) }
            let sentence = prefix + sentenceWords.joined(separator: " ") + "."
            let ns = sentence as NSString
            let loc = rng.int(0..<ns.length)
            let maxLen = max(1, ns.length - loc)
            let range = NSRange(location: loc, length: rng.int(1..<min(maxLen + 1, 25)))

            let ctx = LookupContext(sentence: sentence, range: range)
            // 再次用已裁剪 range 构造必须幂等
            let ctx2 = LookupContext(sentence: sentence, range: ctx.range)
            #expect(ctx.range == ctx2.range)
            if ctx.range.length > 0 {
                #expect(Range(ctx.range, in: sentence) != nil)
            }
            for candidate in ctx.phraseCandidates {
                #expect(candidate.range.location <= ctx.range.location)
                #expect(NSMaxRange(candidate.range) >= NSMaxRange(ctx.range))
                let count = candidate.key.split(separator: " ").count
                #expect((2...6).contains(count))
            }
        }
        #expect(PhraseQuery.searchKey("look "[...], isPrefix: true) == "look ")
        #expect(PhraseQuery.searchKey("look "[...], isPrefix: false) == nil)
    }

    // MARK: - ManualSearchSession 状态机

    @Test("ManualSearchSession 随机事件序列下词典变更后绝不提交过期候选或误送原文")
    @MainActor
    func manualSearchStateMachineProperty() async throws {
        let suite = "notchword.prop.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        preferences.dictionarySources = DictionarySource.defaults

        var currentRev: UInt64 = 0
        let session = ManualSearchSession(
            preferences: preferences,
            builtinEnabled: { preferences.dictionarySources.contains { $0.kind == .builtin && $0.enabled } },
            english: { key in
                let rev = currentRev
                return [DictionaryStore.EnglishSuggestion(word: "\(key)-r\(rev)", summary: "s")]
            },
            chinese: { key in [ChineseWordMatch(word: "ok", gloss: key, summary: key)] }
        )

        var rng = SeededRNG(seed: 0x44556677)
        let inputs = ["look", "look f", "app", "test"]
        var text = ""
        for _ in 0..<80 {
            switch rng.int(0..<5) {
            case 0:
                text = rng.pick(inputs)
                session.edit(text)
            case 1:
                currentRev &+= 1
                var flipped = preferences.dictionarySources
                flipped.reverse()
                preferences.dictionarySources = flipped
            case 2:
                session.select(rng.int(-2..<5))
            case 3:
                _ = session.submission(for: text)
            default:
                await Task.yield()
                try await Task.sleep(for: .milliseconds(5))
            }
            // 任何时刻若存在旧行且版本变化，refreshIfNeeded 必须立即清空
            if session.refreshIfNeeded() {
                #expect(session.rows.isEmpty)
                #expect(session.selectedRow == -1)
            }
        }
    }

    // MARK: - NotebookStore / Backup / Review

    @Test("NotebookStore 拒绝脏词并保证备份导出-校验-恢复往返一致与重复主键拦截")
    func notebookBackupAndGuardProperties() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
        for bad in ["", "   ", "\n\t", "foo\0bar"] {
            await #expect(throws: Error.self) { try await store.setFavorite(word: bad, on: true) }
            await #expect(throws: Error.self) {
                try await store.recordLookup(word: bad, source: "内置词库", trigger: .hotkey)
            }
        }
        await #expect(throws: Error.self) {
            try await store.recordLookup(word: "apple", source: "bad\0src", trigger: .hotkey)
        }
        // 允许清理历史可能遗留的脏收藏
        try await store.setFavorite(word: "   ", on: false)

        // 同秒插入 25 条记录，验证分页无重复无遗漏
        let sameSecond = Date(timeIntervalSince1970: 1_760_000_000)
        for i in 0..<25 {
            try await store.recordLookup(word: "w\(i)", source: "内置词库", trigger: .hotkey, date: sameSecond)
        }
        try await store.setFavorite(word: "apple", on: true,
                                    entry: Entry(word: "apple", phonetic: "æpl", translation: "苹果", dictionary: "内置词库"))

        var collected: [Int64] = []
        var cursor: NotebookLookup?
        while true {
            let page = try await store.history(limit: 7, before: cursor)
            if page.isEmpty { break }
            collected.append(contentsOf: page.map(\.id))
            cursor = page.last
        }
        #expect(collected.count == 25)
        #expect(Set(collected).count == 25)

        // 导出 -> 恢复往返一致
        let backupURL = folder.appendingPathComponent("backup.json")
        try await store.exportBackup(to: backupURL)
        let restored = NotebookStore(url: folder.appendingPathComponent("restored.sqlite"))
        try await restored.restoreBackup(from: backupURL)
        #expect(try await restored.favorites() == ["apple"])
        #expect(try await restored.history(limit: 100).count == 25)

        // 构造重复 lookups.id / reviews.word / examples PK，read() 必须在确认前就拒绝
        let rawObj = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: backupURL)) as? [String: Any])
        var dupLookup = rawObj
        if var lookups = dupLookup["lookups"] as? [[String: Any]], let first = lookups.first {
            lookups.append(first)
            dupLookup["lookups"] = lookups
        }
        let dupLookupURL = folder.appendingPathComponent("dup-lookup.json")
        try JSONSerialization.data(withJSONObject: dupLookup).write(to: dupLookupURL)
        await #expect(throws: Error.self) { _ = try await NotebookBackup.read(from: dupLookupURL) }

        var dupReview = rawObj
        dupReview["reviews"] = [
            ["word": "apple", "level": 1, "focused": 1, "dueAt": 1_760_000_000],
            ["word": "apple", "level": 2, "focused": 0, "dueAt": 1_760_000_100]
        ]
        let dupReviewURL = folder.appendingPathComponent("dup-review.json")
        try JSONSerialization.data(withJSONObject: dupReview).write(to: dupReviewURL)
        await #expect(throws: Error.self) { _ = try await NotebookBackup.read(from: dupReviewURL) }

        var dupExample = rawObj
        dupExample["examples"] = [
            ["word": "apple", "sentence": "I ate an apple.", "start": 9, "length": 5, "meaning": "苹果", "savedAt": 1_760_000_000],
            ["word": "apple", "sentence": "I ate an apple.", "start": 9, "length": 5, "meaning": "红苹果", "savedAt": 1_760_000_001]
        ]
        let dupExampleURL = folder.appendingPathComponent("dup-example.json")
        try JSONSerialization.data(withJSONObject: dupExample).write(to: dupExampleURL)
        await #expect(throws: Error.self) { _ = try await NotebookBackup.read(from: dupExampleURL) }
    }

    @Test("NotebookReview 随机动作序列保持状态机不变量")
    func notebookReviewStateMachineProperty() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = NotebookStore(url: folder.appendingPathComponent("review.sqlite"))
        var rng = SeededRNG(seed: 0x55667788)
        let actions: [ReviewAction] = [.focus, .mastered, .known, .fuzzy, .forgotten]
        var now = Date(timeIntervalSince1970: 1_760_000_000)

        for _ in 0..<60 {
            let action = rng.pick(actions)
            now = now.addingTimeInterval(Double(rng.int(60..<7200)))
            let due = try await store.review(word: "apple", action: action, now: now)
            let reminder = try await store.lookupReminder(word: "apple")
            if action == .mastered {
                #expect(due == nil)
                #expect(reminder.mastered)
                #expect(!reminder.focused)
            } else {
                #expect(due != nil)
                #expect(!reminder.mastered)
                if action == .focus { #expect(reminder.focused) }
            }
        }
    }

    // MARK: - StarDictStore

    @Test("StarDict stripMarkup 线性处理大量未闭合 script/style 标签且不二次解码")
    func starDictStripMarkupProperties() {
        let adversarial = String(repeating: "<script>", count: 2000) + "safe"
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            let cleaned = StarDictStore.stripMarkup(adversarial)
            #expect(cleaned == "safe")
        }
        #expect(elapsed < .milliseconds(250))

        #expect(StarDictStore.stripMarkup("<SCRIPT type='x'>bad()</SCRIPT >ok<scripting>keep</scripting>") == "okkeep")
        #expect(StarDictStore.stripMarkup("<style>a{color:red}</style>hello") == "hello")
        #expect(StarDictStore.stripMarkup("&amp;lt;tag&amp;gt; &#xE9;") == "&lt;tag&gt; é")
    }

    @Test("StarDict 在大小写不敏感扩展名 .GZ/.DZ 下正确解压")
    func starDictUppercaseCompressedExtensions() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        var index = Data()
        let body = Data("大写扩展名释义".utf8)
        index.append(contentsOf: "alpha".utf8)
        index.append(0)
        for value in [0, body.count] {
            var be = UInt32(value).bigEndian
            withUnsafeBytes(of: &be) { index.append(contentsOf: $0) }
        }
        func writeGz(_ data: Data, to url: URL) throws {
            let h = try #require(gzopen(url.path, "wb"))
            let written = data.withUnsafeBytes { gzwrite(h, $0.baseAddress, UInt32($0.count)) }
            #expect(Int(written) == data.count)
            #expect(gzclose(h) == Z_OK)
        }
        try writeGz(index, to: folder.appendingPathComponent("upper.idx.GZ"))
        try writeGz(body, to: folder.appendingPathComponent("upper.dict.DZ"))
        try """
        StarDict's dict ifo file
        version=2.4.2
        bookname=大写测试
        wordcount=1
        idxfilesize=\(index.count)
        sametypesequence=m
        """.write(to: folder.appendingPathComponent("upper.ifo"), atomically: true, encoding: .utf8)

        let store = try StarDictStore(ifo: folder.appendingPathComponent("upper.ifo"))
        #expect(try store.lookup("alpha")?.translation == "大写扩展名释义")
    }

    // MARK: - ReleaseVersion

    @Test("ReleaseVersion 严格拒绝前导零并满足全序公理")
    func releaseVersionProperties() throws {
        #expect(ReleaseVersion("01.02.03") == nil)
        #expect(ReleaseVersion("1.02.3") == nil)
        #expect(ReleaseVersion("1.2.03") == nil)
        #expect(ReleaseVersion("0.0.0") != nil)
        #expect(ReleaseVersion("1.10.0") != nil)

        var rng = SeededRNG(seed: 0x66778899)
        let versions = try (0..<40).map { _ in
            try #require(ReleaseVersion("\(rng.int(0..<5)).\(rng.int(0..<12)).\(rng.int(0..<20))"))
        }
        for a in versions {
            #expect(!(a < a))
            for b in versions {
                if a < b { #expect(!(b < a)) }
                if !(a < b) && !(b < a) { #expect(a == b) }
            }
        }
        for _ in 0..<100 {
            let a = rng.pick(versions), b = rng.pick(versions), c = rng.pick(versions)
            if a < b && b < c { #expect(a < c) }
        }
    }

    // MARK: - 随包词库：等价性证明、2-hop 词素修复与性能实测

    @Test("优化后的英语前缀、中文搜索与同族词查询与原 SQL 结果完全一致")
    func bundledDictionaryOptimizationEquivalence() async throws {
        let resources = bundledResourcesURL()
        let dictURL = resources.appendingPathComponent("dictionary.sqlite")
        let wpURL = resources.appendingPathComponent("wordparts.sqlite")
        let store = DictionaryStore(dictionaryURL: dictURL, wordpartsURL: wpURL)
        let db = try openReadOnly(dictURL)
        defer { sqlite3_close(db) }
        let wp = try openReadOnly(wpURL)
        defer { sqlite3_close(wp) }

        // 1. 英语前缀等价性（全部 26 单字母 + 代表性双字母 + 长前缀 + 拼写纠错）
        let rankSQL = """
            (CASE WHEN (frq BETWEEN 1 AND 60000 OR tag <> '') THEN 0 ELSE 2147483648 END)
            + (CASE WHEN frq > 0 THEN frq ELSE 2147483647 END)
            """
        func refPrefix(_ p: String) throws -> [String] {
            let bytes = Array(p.utf8)
            let ub = String(decoding: bytes.dropLast() + [bytes.last! + 1], as: UTF8.self)
            var out: [String] = []
            if case .success(let exact?) = store.lookup(p) {
                out.append(exact.word)
                if exact.word != p { out.append(p) }
            }
            let stmt = try SQLite.prepare(db, """
                SELECT word, \(rankSQL) FROM words
                WHERE word >= ?1 AND word < ?2 AND word <> ?1
                  AND NOT EXISTS (SELECT 1 FROM forms WHERE form = words.word)
                ORDER BY 2, word LIMIT 8
                """)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, p, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, ub, -1, SQLITE_TRANSIENT)
            while sqlite3_step(stmt) == SQLITE_ROW {
                let w = String(cString: sqlite3_column_text(stmt, 0))
                if !out.contains(w) { out.append(w) }
                if out.count == 8 { break }
            }
            return Array(out.prefix(8))
        }

        let singleLetters = (97...122).map { String(UnicodeScalar($0)) }
        let clock = ContinuousClock()
        let buildStart = clock.now
        _ = try await store.suggestEnglish("a")
        let buildDt = clock.now - buildStart
        let buildMs = Double(buildDt.components.seconds) * 1000 + Double(buildDt.components.attoseconds) / 1e15

        var totalPrefixMs: Double = 0
        for p in singleLetters + ["ap", "th", "qu", "zx", "zz"] {
            let t0 = clock.now
            let got = try await store.suggestEnglish(p).map(\.word)
            let dt = clock.now - t0
            if p.count == 1 {
                totalPrefixMs += Double(dt.components.seconds) * 1000 + Double(dt.components.attoseconds) / 1e15
            }
            let expected = try refPrefix(p)
            // 当精确+核心词>=8 时不会触发 singleEditVariants，必须与纯前缀 SQL 完全一致
            if expected.count == 8 && p.count <= 2 {
                #expect(got == expected, "prefix=\(p) got=\(got) expected=\(expected)")
            }
        }
        // "apple" 会触发拼写纠错：核心纠错词 (tier 1) 排在非核心前缀词 (tier 2) 之前
        let appleGot = try await store.suggestEnglish("apple").map(\.word)
        #expect(appleGot.prefix(5).elementsEqual(["apple", "applesauce", "applet", "applejack", "applewood"]))
        #expect(appleGot.count == 8)
        print(String(format: "[BENCH] cold first suggestEnglish('a') (incl. index build): %.3f ms", buildMs))
        print(String(format: "[BENCH] warm 26 single-letter suggestEnglish total: %.3f ms (avg %.3f ms)", totalPrefixMs, totalPrefixMs / 26))

        // 2. 中文搜索等价性
        func refChinese(_ kw: String) throws -> [String] {
            let stmt = try SQLite.prepare(db, """
                WITH matches AS (
                    SELECT word, gloss, sense_order, line_no, gloss <> ?1 AS prefix_match,
                           ROW_NUMBER() OVER (PARTITION BY word ORDER BY gloss <> ?1, sense_order, gloss) AS rank
                    FROM zh_glosses WHERE gloss GLOB ?2
                )
                SELECT m.word FROM matches m JOIN words w ON w.word = m.word
                WHERE m.rank = 1
                ORDER BY CASE WHEN (w.frq BETWEEN 1 AND 60000 OR w.tag <> '') THEN 0 ELSE 1 END,
                         m.prefix_match, m.sense_order,
                         CASE WHEN w.frq > 0 THEN w.frq ELSE 2147483647 END, m.word
                LIMIT 8
                """)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, kw, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, kw + "*", -1, SQLITE_TRANSIENT)
            var out: [String] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                out.append(String(cString: sqlite3_column_text(stmt, 0)))
            }
            return out
        }

        for kw in ["一", "不", "的", "大", "人", "苹果", "放弃", "计算机"] {
            let t0 = clock.now
            let got = try await store.searchChineseAsync(kw).map(\.word)
            let dt = clock.now - t0
            let ms = Double(dt.components.seconds) * 1000 + Double(dt.components.attoseconds) / 1e15
            let expected = try refChinese(kw)
            #expect(got == expected, "kw=\(kw)")
            if kw == "不" || kw == "一" || kw == "人" {
                print(String(format: "[BENCH] searchChinese('%@'): %.3f ms", kw, ms))
            }
        }

        // 3. relatedWords 批量查询与 N+1 参考结果一致
        let topParts: [Int32] = [1754, 80, 1735, 1182, 834]
        for pid in topParts {
            let t0 = clock.now
            let got = await store.relatedWords(partID: pid, excluding: "unbelievable").map(\.word)
            let dt = clock.now - t0
            let ms = Double(dt.components.seconds) * 1000 + Double(dt.components.attoseconds) / 1e15

            let stmt = try SQLite.prepare(wp, "SELECT word FROM part_words WHERE part_id = ? AND word <> 'unbelievable'")
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, pid)
            var ranked: [(Int, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let w = String(cString: sqlite3_column_text(stmt, 0))
                if let r = try SQLite.querySingle(db, "SELECT cast(nullif(frq, 0) as text) FROM words WHERE word = ?", w) {
                    ranked.append((Int(r) ?? Int.max, w))
                } else if (try SQLite.querySingle(db, "SELECT word FROM words WHERE word = ?", w)) != nil {
                    ranked.append((Int.max, w))
                }
            }
            let expected = ranked.sorted { $0 < $1 }.prefix(3).map(\.1)
            #expect(got == expected, "partID=\(pid)")
            if pid == 1754 {
                print(String(format: "[BENCH] relatedWords(1754, n=579): %.3f ms", ms))
            }
        }

        // 4. 2-hop 词素恢复验证（此前 21 个词全返回 nil）
        for w in ["begans", "addressings", "besiegings", "gentlemens", "inhalings"] {
            #expect(store.morphology(w) != nil, "2-hop morphology missing for \(w)")
        }
    }

    @Test("随包词库结构不变量：无自环、无悬空、无环、词素拼接还原原词")
    func bundledDatabaseStructuralInvariants() throws {
        let resources = bundledResourcesURL()
        let db = try openReadOnly(resources.appendingPathComponent("dictionary.sqlite"))
        defer { sqlite3_close(db) }
        let wp = try openReadOnly(resources.appendingPathComponent("wordparts.sqlite"))
        defer { sqlite3_close(wp) }

        func count(_ handle: OpaquePointer, _ sql: String) throws -> Int {
            let stmt = try SQLite.prepare(handle, sql)
            defer { sqlite3_finalize(stmt) }
            #expect(sqlite3_step(stmt) == SQLITE_ROW)
            return Int(sqlite3_column_int64(stmt, 0))
        }

        #expect(try count(db, "SELECT count(*) FROM forms WHERE form = lemma") == 0)
        #expect(try count(db, "SELECT count(*) FROM forms WHERE lemma NOT IN (SELECT word FROM words)") == 0)
        #expect(try count(db, "SELECT count(*) FROM forms f1 JOIN forms f2 ON f1.lemma = f2.form AND f2.lemma = f1.form") == 0)
        #expect(try count(db, "SELECT count(*) FROM forms f1 JOIN forms f2 ON f1.lemma = f2.form JOIN forms f3 ON f2.lemma = f3.form") == 0)
        #expect(try count(db, "SELECT count(*) FROM phrase_forms WHERE pattern NOT IN (SELECT pattern FROM phrases)") == 0)
        #expect(try count(db, "SELECT count(*) FROM zh_glosses WHERE word NOT IN (SELECT word FROM words)") == 0)
        #expect(try count(db, "SELECT count(*) FROM zh_prefix_top8 WHERE word NOT IN (SELECT word FROM words)") == 0)
        #expect(try count(db, "SELECT count(*) FROM zh_prefix_top8") > 30000)
        #expect(try count(wp, "SELECT count(*) FROM part_words WHERE part_id NOT IN (SELECT id FROM parts)") == 0)
        #expect(try count(wp, "SELECT count(*) FROM part_words WHERE word NOT IN (SELECT word FROM words)") == 0)

        let stmt = try SQLite.prepare(wp, "SELECT word, segments FROM words")
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let word = String(cString: sqlite3_column_text(stmt, 0))
            let segs = String(cString: sqlite3_column_text(stmt, 1))
            let joined = segs.split(separator: " ").map { $0.split(separator: ":", maxSplits: 1)[0] }.joined()
            #expect(joined == word)
        }
    }
}
