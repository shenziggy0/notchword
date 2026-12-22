import Foundation
import Testing
@testable import Englishwords

@MainActor private final class PiTranslator: Translating {
    var calls: [TranslationRequest] = []
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        calls.append(request)
        return TranslationResult(text: "模拟译文", providerID: "pi-mock", providerName: "模拟翻译")
    }
}

private final class PiSystemDictionary: SystemDictionaryLooking {
    var entries: [String: Entry] = [:]
    var hook: ((String) -> Void)?
    var seen: [String] = []
    func lookup(_ word: String) -> Entry? {
        seen.append(word)
        hook?(word)
        return entries[word]
    }
}

@MainActor private final class PiFixture {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let suite = UUID().uuidString
    let defaults: UserDefaults
    let preferences: Preferences
    let library: StarDictLibrary
    let store: DictionaryStore
    let translator = PiTranslator()
    let system = PiSystemDictionary()
    let coordinator: LookupCoordinator

    init(sql: String, sources: [DictionarySource]? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defaults = try #require(UserDefaults(suiteName: suite))
        preferences = Preferences(defaults: defaults)
        preferences.onlineEnabled = false
        preferences.baseURL = ""
        let database = folder.appendingPathComponent("pi.sqlite")
        try writeSQLite(database, sql)
        store = DictionaryStore(dictionaryURL: database, wordpartsURL: nil)
        library = StarDictLibrary(directory: folder.appendingPathComponent("imports"))
        if let sources { preferences.dictionarySources = sources }
        coordinator = LookupCoordinator(store: store, systemDictionary: system,
                                        translator: translator, preferences: preferences,
                                        starDictionaries: library)
    }

    func close() {
        coordinator.cancel()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    func result(_ text: String) async throws -> LookupResult {
        let (stream, feed) = AsyncStream<LookupState>.makeStream()
        defer { feed.finish(); coordinator.cancel() }
        coordinator.onState = { feed.yield($0) }
        coordinator.submit(.init(text: text, trigger: .manualSearch, screen: nil))
        return try await withTimeout(4) {
            for await state in stream {
                if case .loading = state { continue }
                if case .result(_, let result) = state { return result }
                break
            }
            throw TranslationError.service("未返回词卡")
        }
    }

    func summaryMatchesResult(_ rows: [DictionaryStore.EnglishSuggestion], input: String) async throws {
        #expect(!rows.isEmpty)
        for row in rows {
            let card = try await result(row.word)
            let first = String(card.body.split(whereSeparator: \.isNewline).first ?? "")
            let expected = card.source == "内置词库" ? first : "\(card.source) · \(first)"
            #expect(row.summary == expected, "\(input) -> \(row.word): \(row.summary) != \(expected)")
        }
    }
}

private let piWordSchema = """
    CREATE TABLE words(word TEXT PRIMARY KEY, phonetic TEXT, translation TEXT, pos TEXT, tag TEXT, frq INTEGER);
    CREATE TABLE forms(form TEXT PRIMARY KEY, lemma TEXT);
    CREATE TABLE phrases(pattern TEXT PRIMARY KEY, canonical TEXT, gloss TEXT);
    CREATE TABLE phrase_forms(form TEXT, pattern TEXT);
    """

@Test("piCandidate 直弯撇号缩写、所有格、don't 与连字符的候选和提交一致")
@MainActor
func piCandidateApostropheConsistency() async throws {
    let f = try PiFixture(sql: piWordSchema + """
        INSERT INTO words VALUES
            ('it','','IT 原词','','',1),
            ('it''s','','IT-IS 直撇号缩写','','',2),
            ('it’s','','IT-IS 弯撇号缩写','','',3),
            ('let','','LET 原词','','',4),
            ('let''s','','LET-US 直撇号缩写','','',5),
            ('let’s','','LET-US 弯撇号缩写','','',6),
            ('dog','','DOG 普通所有格','','',7),
            ('don''t','','DONT 直撇号否定','','',8),
            ('don’t','','DONT 弯撇号否定','','',9),
            ('well-known','','WELL-KNOWN 连字符','','',10);
        """, sources: [DictionarySource.defaults[0]])
    defer { f.close() }

    for prefix in ["it", "let", "don", "well"] {
        let rows = try await f.coordinator.suggestions(prefix)
        try await f.summaryMatchesResult(rows, input: prefix)
    }

    for (input, expected) in [
        ("it's", "IT-IS 直撇号缩写"), ("it’s", "IT-IS 弯撇号缩写"),
        ("let's", "LET-US 直撇号缩写"), ("let’s", "LET-US 弯撇号缩写"),
        ("dog's", "DOG 普通所有格"), ("dog’s", "DOG 普通所有格"),
        ("don't", "DONT 直撇号否定"), ("don’t", "DONT 弯撇号否定"),
        ("well-known", "WELL-KNOWN 连字符")
    ] {
        let card = try await f.result(input)
        #expect(card.body == expected, "\(input): \(card.title) / \(card.body)")
    }
    #expect(TextFilter.normalizeWord("dog's") == "dog")
    #expect(TextFilter.normalizeWord("dog’s") == "dog")
    #expect(f.translator.calls.isEmpty)
}

@Test("piCandidate 撇号词头在系统词典和导入词典前保持同一优先级")
@MainActor
func piCandidateApostrophePriority() async throws {
    let f = try PiFixture(sql: piWordSchema + """
        INSERT INTO words VALUES
            ('it','','内置 it','','',1),
            ('it''s','','内置 it''s','','',2),
            ('it’s','','内置 it’s','','',3);
        """)
    defer { f.close() }
    let builtin = DictionarySource.defaults[0]
    let system = DictionarySource.defaults[1]
    f.system.entries["it"] = Entry(word: "it", translation: "系统 it", dictionary: "模拟系统")
    f.system.entries["it's"] = Entry(word: "it's", translation: "系统 it's", dictionary: "模拟系统")

    let file = try writeStarDict([("it", "导入 it"), ("it's", "导入 it's")], in: f.folder)
    let imported = try await f.library.importDictionary(from: file)

    for sources in [[system, builtin], [imported, builtin], [system, imported, builtin]] {
        f.preferences.dictionarySources = sources
        let rows = try await f.coordinator.suggestions("it")
        #expect(rows.contains { $0.word == "it's" })
        try await f.summaryMatchesResult(rows, input: "it")
        let straight = try await f.result("it's")
        let curly = try await f.result("it’s")
        let winner = sources[0].kind == .system ? "模拟系统" : "合成词典"
        #expect(straight.source == winner && straight.body.contains("it's"), "\(sources.map(\.name))")
        #expect(curly.source == winner && curly.body.contains("it's"), "\(sources.map(\.name))")
    }
    #expect(f.translator.calls.isEmpty)
}

private func piPhraseSQL() -> String {
    piWordSchema + """
        INSERT INTO words VALUES ('red','','红色','','',1);
        INSERT INTO phrases VALUES ('red hat','red hat','内置红帽');
        INSERT INTO phrase_forms VALUES ('red hat','red hat');
        """
}

@Test("piCandidate 短语候选收集期间切换词典必须识别过期")
@MainActor
func piCandidatePhraseStaleDuringCollection() async throws {
    let f = try PiFixture(sql: piPhraseSQL(), sources: [DictionarySource.defaults[1], DictionarySource.defaults[0]])
    defer { f.close() }
    let builtin = DictionarySource.defaults[0]
    let systemEntry = Entry(word: "red hat", translation: "系统旧释义", dictionary: "模拟系统")
    f.system.hook = { _ in
        f.system.entries["red hat"] = systemEntry
        f.preferences.dictionarySources = [builtin]
    }

    do {
        let rows = try await f.coordinator.suggestions("red h")
        Issue.record("配置已变化却返回了旧候选：\(rows.map { "\($0.word)=\($0.summary)" })")
    } catch is CancellationError {
        // 预期
    }
    #expect(f.preferences.dictionarySources == [builtin])
    #expect(f.translator.calls.isEmpty)
}

@Test("piCandidate 短语候选匹配期间切换词典必须识别过期")
@MainActor
func piCandidatePhraseStaleDuringMatch() async throws {
    let f = try PiFixture(sql: piPhraseSQL(), sources: [DictionarySource.defaults[1], DictionarySource.defaults[0]])
    defer { f.close() }
    let builtin = DictionarySource.defaults[0]
    f.system.entries["red hat"] = Entry(word: "red hat", translation: "系统旧释义", dictionary: "模拟系统")
    // 收集阶段系统词典先返回候选，匹配阶段切换来源后仍不能返回旧源。
    var calls = 0
    f.system.hook = { _ in
        calls += 1
        if calls >= 2 {
            f.preferences.dictionarySources = [builtin]
        }
    }

    do {
        let rows = try await f.coordinator.suggestions("red h")
        Issue.record("匹配期间配置变化却返回旧候选：\(rows.map { "\($0.word)=\($0.summary)" })")
    } catch is CancellationError {
        // 预期
    }
    #expect(calls == 2)
    #expect(f.translator.calls.isEmpty)
}

@Test("piCandidate 短语候选在匹配阶段被取消时必须抛出取消")
@MainActor
func piCandidatePhraseCancellationDuringMatch() async throws {
    let f = try PiFixture(sql: piPhraseSQL(), sources: [DictionarySource.defaults[1], DictionarySource.defaults[0]])
    defer { f.close() }
    f.system.entries["red hat"] = Entry(word: "red hat", translation: "系统旧释义", dictionary: "模拟系统")
    let holder = PiTaskHolder()
    var lookups = 0
    f.system.hook = { _ in
        lookups += 1
        if lookups >= 2 { holder.task?.cancel() }
    }
    let task = Task { try await f.coordinator.suggestions("red h") }
    holder.task = task
    let outcome = await task.result
    switch outcome {
    case .success(let rows):
        Issue.record("取消后仍返回候选：\(rows.map { "\($0.word)=\($0.summary)" })")
    case .failure(let error):
        #expect(error is CancellationError, "unexpected \(error)")
    }
    #expect(lookups == 2)
    #expect(f.translator.calls.isEmpty)
}

@Test("piCandidate 命中撇号词头后收藏与历史使用实际词典词头")
@MainActor
func piCandidateApostropheNotebookHeadword() async throws {
    let f = try PiFixture(sql: piWordSchema + """
        INSERT INTO words VALUES
            ('it','','IT 原词','','',1),
            ('it''s','','IT-IS 直撇号缩写','','',2),
            ('let','','LET 原词','','',3),
            ('let''s','','LET-US 直撇号缩写','','',4),
            ('apple','','APPLE 苹果','','',5),
            ('don''t','','DONT 不要','','',6),
            ('well-known','','WELL 连字符','','',7),
            ('run','','RUN 跑','','',8);
        INSERT INTO forms VALUES ('ran','run');
        INSERT INTO phrases VALUES ('give up','give up','放弃');
        INSERT INTO phrase_forms VALUES ('give up','give up'), ('gave it up','give up');
        """, sources: [DictionarySource.defaults[0]])
    defer { f.close() }

    for (input, headword, body) in [
        ("it's", "it's", "IT-IS 直撇号缩写"),
        ("it’s", "it's", "IT-IS 直撇号缩写"),
        ("let's", "let's", "LET-US 直撇号缩写"),
        ("let’s", "let's", "LET-US 直撇号缩写"),
        ("apple's", "apple", "APPLE 苹果"),
        ("don't", "don't", "DONT 不要"),
        ("well-known", "well-known", "WELL 连字符")
    ] {
        let card = try await f.result(input)
        #expect(card.title == headword && card.body == body, "\(input)")
        #expect(card.notebookWord == headword, "\(input): \(card.notebookWord ?? "nil")")
        #expect(card.notebookEntry?.word == headword, "\(input): \(card.notebookEntry?.word ?? "nil")")
    }

    let capitalized = LookupResult.word(input: "apple",
        entry: Entry(word: "Apple", translation: "模拟苹果", dictionary: "模拟导入"),
        morphology: nil, note: nil)
    #expect(capitalized.notebookWord == "apple")

    let phrase = try await f.result("gave it up")
    #expect(phrase.title == "give up" && phrase.notebookWord == "give up")
    #expect(phrase.notebookEntry?.word == "give up")
    let inflected = try await f.result("ran")
    #expect(inflected.title == "run" && inflected.notebookWord == "run")
    #expect(inflected.notebookEntry?.word == "run")

    let it = try await f.result("it's")
    let notebook = NotebookStore(url: f.folder.appendingPathComponent("pi-notebook.sqlite"))
    let word = try #require(it.notebookWord)
    try await notebook.setFavorite(word: word, on: true, entry: it.notebookEntry)
    try await notebook.recordLookup(word: word, source: it.source, trigger: .manualSearch)
    #expect(try await notebook.favorites() == ["it's"])
    #expect(try await notebook.history().map(\.word) == ["it's"])
    #expect(f.translator.calls.isEmpty)

    // 完全未命中时，普通所有格仍按原规则回退到 apple。
    let miss = try PiFixture(sql: piWordSchema + """
        INSERT INTO words VALUES ('it''s','','IT-IS','','',1);
        """, sources: [DictionarySource.defaults[0]])
    defer { miss.close() }
    let translated = try await miss.result("apple's")
    #expect(translated.title == "apple" && translated.body == "模拟译文")
    #expect(translated.notebookWord == "apple" && translated.notebookEntry?.word == "apple")
    #expect(miss.translator.calls.map(\.text) == ["apple"])
}

@MainActor private final class PiTaskHolder {
    var task: Task<[DictionaryStore.EnglishSuggestion], Error>?
}
