import AppKit
import Foundation
import Testing
@testable import Englishwords

/// 不连接系统语言包或网络。回显去除首尾空白的输入，便于逐字验证分片重组。
@MainActor
private final class RecordingTranslation: TranslationProviding {
    let id = "offline-fixture"
    let displayName = "模拟翻译"
    var fail = false
    private(set) var requests: [TranslationRequest] = []

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        requests.append(request)
        if fail { throw TranslationError.languageUnavailable }
        return TranslationResult(text: request.text.trimmingCharacters(in: .whitespacesAndNewlines),
                                 providerID: id, providerName: displayName)
    }
}

private func localStore() -> DictionaryStore {
    let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Englishwords/Resources")
    return DictionaryStore(dictionaryURL: resources.appendingPathComponent("dictionary.sqlite"),
                           wordpartsURL: resources.appendingPathComponent("wordparts.sqlite"))
}

@MainActor
private func lookup(_ query: String, using coordinator: LookupCoordinator) async throws -> LookupState {
    let (stream, feed) = AsyncStream<LookupState>.makeStream()
    defer { feed.finish(); coordinator.cancel() }
    coordinator.onState = { feed.yield($0) }
    coordinator.submit(LookupRequest(text: query, trigger: .manualSearch, screen: nil))
    return try await withTimeout(25) {
        for await state in stream {
            if case .loading = state { continue }
            return state
        }
        throw TranslationError.cancelled
    }
}

@Test("按位置断句，保留称谓、缩写、小数、时间和真实选区")
func sentenceRanges() throws {
    for (sentence, word) in [
        ("Mr. Lee ran out of time at 3.30 p.m.", "ran"),
        ("Dr. Chen paid 3.14 dollars.", "paid"),
        ("The meeting starts at 9 a.m. today.", "starts"),
        ("Ms. Lin recorded 12.75 points.", "points")
    ] {
        let text = "🌱 We were ready. \(sentence) We took a break."
        let context = try #require(LookupContext.sentence(in: text, selection: (text as NSString).range(of: word)))
        #expect(context.sentence == sentence)
        #expect(context.selected == word)
        if word == "ran" {
            let match = try #require(localStore().phraseMatch(in: context))
            let card = FavoriteExample(word: match.canonical, context: match.context, meaning: match.gloss)
            #expect(card.prompt == "Mr. Lee _____ time at 3.30 p.m.")
        }
    }
    let clipped = "Lee ran out of time"
    #expect(LookupContext.sentence(in: clipped, selection: NSRange(location: 4, length: 3),
                                   beginsAtBoundary: false, endsAtBoundary: false) == nil)
}

@Test("空格、前缀、变形和普通单词建议")
func phrasePrefixes() async throws {
    let store = localStore()
    #expect(try await store.suggestEnglish("LOOK  f").map(\.word).contains("look forward to"))
    #expect(try await store.suggestEnglish("ran out ").map(\.word).contains("ran out of"))
    let first = try await store.suggestEnglish("gave it up").first
    #expect(first?.word == "gave it up")
    #expect(first?.summary.contains("内置短语 · give up · 放弃") == true)
    #expect(try await store.suggestEnglish("aplpe").first?.word == "apple")
    #expect(DictionaryStore.englishSuggestionKey("two\nlines") == nil)
    #expect(PhraseQuery("I like tea")?.canUseLocalCard == false)
    #expect(PhraseQuery("We ran out of milk.")?.canUseLocalCard == false)
    #expect(PhraseQuery("silver garden lantern")?.canUseLocalCard == true)
}

@Test("外层引号、括号和主谓间副词不把完整句变成短语卡")
@MainActor
func sentenceOrPhraseFallback() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.dictionarySources = []
    prefs.onlineEnabled = false
    let local = RecordingTranslation()
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: TranslationCoordinator(preferences: prefs, apple: local),
                                        preferences: prefs)
    let sentences = ["Good morning!", "“Good morning!”", "\"Good morning!\"", "(Good morning!)",
                     "“Silver garden lantern?”", "（“Silver garden lantern。”）", "The team will win",
                     "The dog often sleeps", "The young dog very often sleeps", "Dogs sometimes bark"]
    for text in sentences {
        guard case .result(_, let result) = try await lookup(text, using: coordinator) else {
            Issue.record("句子查询失败 \(text)")
            continue
        }
        #expect(result.kind == .sentence && result.notebookWord == nil, "\(text)")
        #expect(result.originalText == text)
    }
    for text in ["silver garden lantern", "“silver garden lantern”", "(a very good idea)"] {
        guard case .result(_, let result) = try await lookup(text, using: coordinator) else {
            Issue.record("短语查询失败 \(text)")
            continue
        }
        #expect(result.kind == .word && result.phraseMatch != nil)
        #expect(local.requests.last?.localOnly == true)
    }
}

@Test("分片不改变连续数字、小数、空白及组合字符，模拟服务只收到本地正文")
@MainActor
func articleChunkReassembly() async throws {
    let local = RecordingTranslation()
    let document = ArticleDocument(local: local)
    var paragraphs = [800, 801, 1601].map { String(repeating: "7", count: $0) }
    paragraphs.append(Array(repeating: "3.14", count: 160).joined(separator: ",") + ",2.75")
    paragraphs.append("Price: " + String(repeating: "2", count: 790) + " 3.14 USD")
    paragraphs.append("  " + String(repeating: "a\u{301}", count: 1601) + "\t   more text  ")
    paragraphs.append(String(repeating: "x", count: 800) + "y")
    paragraphs.append("a\u{301}\u{332}")
    let text = paragraphs.joined(separator: "\r\n")
    document.load(text, target: "zh-Hans", translate: true)
    try await withTimeout(5) {
        while document.phase == .translating { try await Task.sleep(for: .milliseconds(10)) }
    }
    #expect(document.phase == .complete)
    #expect(document.paragraphs == paragraphs)
    #expect(document.translations.count == paragraphs.count)
    for (original, translated) in zip(paragraphs, document.translations) {
        #expect(original.utf8.elementsEqual(translated.utf8))
        #expect(ArticleDocument.chunks(original).allSatisfy { !$0.isEmpty && $0.count <= 800 })
    }
    #expect(local.requests.allSatisfy { $0.localOnly && TextFilter.containsLatinLetter($0.text) })
    #expect(local.requests.contains { $0.text.contains("3.14") })
    #expect(local.requests.last?.text == "a\u{301}\u{332}")
}

func writeStarDict(_ terms: [(String, String)], in dir: URL) throws -> URL {
    var index = Data(), data = Data()
    for (word, gloss) in terms {
        index.append(contentsOf: word.utf8)
        index.append(0)
        for n in [data.count, gloss.utf8.count] {
            var be = UInt32(n).bigEndian
            withUnsafeBytes(of: &be) { index.append(contentsOf: $0) }
        }
        data.append(contentsOf: gloss.utf8)
    }
    try index.write(to: dir.appendingPathComponent("demo.idx"))
    try data.write(to: dir.appendingPathComponent("demo.dict"))
    let file = dir.appendingPathComponent("demo.ifo")
    try """
    StarDict's dict ifo file
    version=2.4.2
    bookname=合成词典
    wordcount=\(terms.count)
    idxfilesize=\(index.count)
    sametypesequence=m
    """.write(to: file, atomically: true, encoding: .utf8)
    return file
}

private let boundaryPhrases = [0, 1, 2, 3, 31].map {
    "oak " + String(repeating: "ṩ", count: 265) + String(repeating: "a", count: $0)
}

@Test("单行短语的联网策略不受原句 UTF-16 限制影响")
@MainActor
func phraseLengthPolicy() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.dictionarySources = []
    prefs.onlineEnabled = true
    let local = RecordingTranslation(), online = RecordingTranslation()
    local.fail = true
    var factories = 0
    let translator = TranslationCoordinator(preferences: prefs, apple: local) {
        factories += 1
        return online
    }
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: translator, preferences: prefs)
    var originals: [String] = []
    for (word, units) in zip(boundaryPhrases, [799, 800, 801, 802, 830]) {
        let decomposed = word.decomposedStringWithCanonicalMapping
        #expect(decomposed.utf16.count == units && decomposed.count == word.count)
        for text in [word, decomposed] {
            let query = try #require(PhraseQuery(text))
            #expect(query.key.utf8.elementsEqual(word.utf8))
            let context = LookupContext(sentence: text, range: NSRange(text.startIndex..., in: text))
            #expect((context.selected != nil) == (text.utf16.count <= 800))
            originals.append(text)
            guard case .failure(_, let reason) = try await lookup(text, using: coordinator) else {
                Issue.record("未收录的短语必须保留本地失败状态")
                continue
            }
            #expect(reason.contains("词典未收录"))
        }
    }
    #expect(local.requests.map { Array($0.text.utf8) } == originals.map { Array($0.utf8) })
    #expect(local.requests.allSatisfy { $0.localOnly })
    #expect(factories == 0 && online.requests.isEmpty)
    let long = try #require(boundaryPhrases.last)
    #expect(long.count == 300)
    for text in [long + "a", long.decomposedStringWithCanonicalMapping + "a"] {
        #expect(ArticleDocument.matches(text))
        #expect(PhraseQuery(text) == nil && DictionaryStore.englishSuggestionKey(text) == nil)
    }
}

@Test("两种规范形式建库时，数字、重音和长短语的前缀及精确查询都一致", arguments: [false, true])
@MainActor
func canonicalStarDictPrefixes(decomposedIndex: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    let library = StarDictLibrary(directory: dir.appendingPathComponent("imports"))
    let words = boundaryPhrases + ["level 2", "quiet café", "étude 3", "model 3 car", "3 day trip"]
    let terms = words.enumerated().map { i, word in
        (decomposedIndex ? word.decomposedStringWithCanonicalMapping : word, "合成释义 \(i)")
    }
    let source = try await library.importDictionary(from: writeStarDict(terms, in: dir))
    prefs.dictionarySources = [source]
    prefs.onlineEnabled = false
    let local = RecordingTranslation()
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: TranslationCoordinator(preferences: prefs, apple: local),
                                        preferences: prefs, starDictionaries: library)
    for (headword, gloss) in terms {
        for text in [headword.precomposedStringWithCanonicalMapping, headword.decomposedStringWithCanonicalMapping] {
            #expect(try await library.lookup(text, source: source)?.translation == gloss)
            let matches = try await coordinator.suggestions(text)
            let first = try #require(matches.first)
            #expect(first.word.utf8.elementsEqual(headword.utf8))
            #expect(first.summary == "\(source.name) · \(gloss)")
            guard case .result(_, let result) = try await lookup(text, using: coordinator) else {
                Issue.record("候选提交失败")
                continue
            }
            #expect(result.source == source.name && result.body == gloss)
            #expect(result.phraseMatch?.text.utf8.elementsEqual(text.utf8) == true)
        }
    }
    for prefix in ["quiet caf", "QUIET\t  CAFÉ", "quiet cafe\u{301}", "level ", "level 2", "model 3 ", "3 d"] {
        #expect(try await coordinator.suggestions(prefix).count == 1)
    }
    for invalid in ["quiet 中", "level\n2", "level 2?", "model 3/car"] {
        #expect(try await coordinator.suggestions(invalid).isEmpty)
    }
    #expect(local.requests.isEmpty)
}

@Test("导入词典按优先级查原形及变形，移除后收藏和复习仍一致")
@MainActor
func importedPhraseStudy() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    let library = StarDictLibrary(directory: dir.appendingPathComponent("imports"))
    let longest = "red " + String(repeating: "x", count: 296)
    var terms = [("apple", "合成苹果"), ("climate change", "合成气候变化"),
                 ("gave up", "合成过去式"), ("give up", "合成放弃"),
                 ("alpha 中", "混合文字"), ("red a\nb", "换行"),
                 (longest, "恰好三百字符"), (longest + "x", "超长"), ("red zone", "正常短语")]
    // 前八条不可提交的词头不能挤掉排在后面的有效候选。
    terms += (0..<8).map { ("red b\($0)中", "不支持的词头") }
    terms += (0..<8).map { ("ice  a\($0)", "多余空格") }
    terms += "abcdefgh".map { ("dot \($0).", "末尾句点") }
    terms += [("ice cream", "冰淇淋"), ("ice shelf", "冰架"), ("dot matrix", "点阵")]
    terms += (0..<9).map { ("ice z\($0)", "可查询短语") }
    let file = try writeStarDict(terms, in: dir)
    let imported = try await library.importDictionary(from: file)
    prefs.dictionarySources = [imported, DictionarySource.defaults[0]]
    prefs.onlineEnabled = false
    let store = localStore()
    let local = RecordingTranslation()
    let coordinator = LookupCoordinator(store: store, systemDictionary: SystemDictionaryBridge(),
                                        translator: TranslationCoordinator(preferences: prefs, apple: local),
                                        preferences: prefs, starDictionaries: library)
    let matches = try await coordinator.suggestions("give u")
    #expect(matches.first?.summary == "合成词典 · 合成放弃")
    #expect(matches.filter { $0.word == "give up" }.count == 1)
    // 导入词典只有原形。前缀由内置索引补全，但解释应跟随查询时的词典顺序。
    let builtin = DictionarySource.defaults[0]
    prefs.dictionarySources = [imported, builtin]
    let direct = try await coordinator.suggestions("GAVE  U")
    #expect(direct.first?.word == "gave up" && direct.first?.summary == "合成词典 · 合成过去式")
    guard case .result(_, let exact) = try await lookup("gave up", using: coordinator) else {
        Issue.record("没有优先查到导入词典中的完整写法")
        return
    }
    #expect(exact.title == "gave up" && exact.body == "合成过去式" && exact.source == "合成词典")
    for prefix in ["gave it u", "gave it up"] {
        let candidates = try await coordinator.suggestions(prefix)
        let row = try #require(candidates.first { $0.word == "gave it up" })
        #expect(row.summary == "合成词典 · give up · 合成放弃")
        guard case .result(_, let result) = try await lookup(row.word, using: coordinator) else {
            Issue.record("选择变形候选后未命中")
            return
        }
        #expect(row.summary == "\(result.source) · \(result.title) · \(result.body)")
    }
    prefs.dictionarySources = [builtin, imported]
    #expect(try await coordinator.suggestions("gave it u").first?.summary == "内置短语 · give up · 放弃")
    var disabled = imported
    disabled.enabled = false
    prefs.dictionarySources = [disabled, builtin]
    #expect(try await coordinator.suggestions("gave it up").first?.summary == "内置短语 · give up · 放弃")
    prefs.dictionarySources = [imported, builtin]
    let url = dir.appendingPathComponent("test.sqlite")
    let notebook = NotebookStore(url: url)
    for (query, key, expected) in [("GAVE it UP!", "give up", "合成放弃"),
                                   ("climate  change", "climate change", "合成气候变化"),
                                   ("apple", "apple", "合成苹果")] {
        guard case .result(_, let card) = try await lookup(query, using: coordinator) else {
            Issue.record("没有返回 \(query) 词卡")
            return
        }
        #expect(card.body == expected && card.source == "合成词典")
        #expect(card.notebookWord == key)
        try await notebook.setFavorite(word: key, on: true, entry: card.notebookEntry)
        if key == "apple" { try await notebook.review(word: key, action: .focus, entry: card.notebookEntry) }
    }
    prefs.dictionarySources = [imported]
    #expect(try await coordinator.suggestions("climate c").first?.word == "climate change")
    #expect(try await coordinator.suggestions("alpha ").isEmpty)
    let valid = try await coordinator.suggestions("red ")
    #expect(valid.map(\.word) == [longest, "red zone"])
    let ice = try await coordinator.suggestions("ice ")
    let dot = try await coordinator.suggestions("dot ")
    #expect(ice.map(\.word) == ["ice cream", "ice shelf"] + (0..<6).map { "ice z\($0)" })
    #expect(dot.map(\.word) == ["dot matrix"])
    #expect(try await coordinator.suggestions("dot m").map(\.word) == dot.map(\.word))
    var articles = 0
    coordinator.onArticle = { _ in articles += 1 }
    for candidate in valid + ice + dot {
        guard case .result(_, let result) = try await lookup(candidate.word, using: coordinator) else {
            Issue.record("展示的候选无法按短语查询")
            continue
        }
        #expect(result.source == imported.name && result.notebookWord == candidate.word)
        #expect(candidate.summary == "\(result.source) · \(result.body)")
    }
    #expect(articles == 0 && local.requests.isEmpty)
    prefs.dictionarySources = DictionarySource.defaults
    try await library.remove(imported)
    guard case .result(_, let builtIn) = try await lookup("gave it up", using: coordinator) else {
        Issue.record("内置变形未命中")
        return
    }
    #expect(builtIn.source == "内置短语" && builtIn.notebookWord == "give up")
    let reopened = NotebookModel(store: NotebookStore(url: url))
    reopened.dictionary = store
    await reopened.startReview()
    #expect(Set(reopened.review.map(\.prompt)) == ["合成苹果", "合成气候变化", "合成放弃"])
    #expect(reopened.review.allSatisfy { $0.source == "合成词典" })
    let json = dir.appendingPathComponent("backup.json")
    try await notebook.exportBackup(to: json)
    try await notebook.setFavorite(word: "give up", on: false)
    #expect(try await notebook.definition(for: "give up") == nil)
    try await notebook.restoreBackup(from: json)
    #expect(try await reopened.entry(for: "give up", retry: false)?.translation == "合成放弃")
    var legacy = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
    legacy.removeValue(forKey: "definitions")
    try JSONSerialization.data(withJSONObject: legacy).write(to: json)
    try await notebook.restoreBackup(from: json)
    #expect(try await reopened.entry(for: "give up", retry: false)?.translation == "放弃")
}

@Test("短语未收录只发起本地翻译，缺少支持时返回原因")
@MainActor
func phraseLocalOnly() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.targetLanguage = "und"
    prefs.onlineEnabled = true
    prefs.baseURL = ""
    prefs.dictionarySources = [DictionarySource.defaults[0]]
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: TranslationCoordinator(preferences: prefs), preferences: prefs)
    guard case .failure(_, let reason) = try await lookup("silver garden lantern", using: coordinator) else {
        Issue.record("不支持的语言应当显示本地错误")
        return
    }
    #expect(reason.contains("词典未收录"))
    #expect(reason.contains("不支持当前语言组合"))
}

@Test("多行文本只交给主动文章入口，不进入普通查词或翻译")
@MainActor
func multilineLookupRouting() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.onlineEnabled = true
    prefs.baseURL = ""
    let local = RecordingTranslation()
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: TranslationCoordinator(preferences: prefs, apple: local), preferences: prefs)
    defer { coordinator.cancel() }
    var states = 0
    var received: [String] = []
    coordinator.onState = { _ in states += 1 }
    let samples = ["First.\nSecond.", "First.\r\n\r\nSecond.", "One\u{2028}Two",
                   "a\u{301}\ne\u{301}", "A\u{332}\r\nB\u{332}",
                   String(repeating: "a", count: 298) + "\nb"]
    for text in samples {
        coordinator.onArticle = { received.append($0) }
        for trigger in [LookupTrigger.selection, .hover] {
            #expect(!coordinator.submit(LookupRequest(text: text, trigger: trigger, screen: nil)))
        }
        #expect(coordinator.submit(LookupRequest(text: text, trigger: .hotkey, screen: nil)))
        coordinator.onArticle = nil
        #expect(!coordinator.submit(LookupRequest(text: text, trigger: .manualSearch, screen: nil)))
    }
    #expect(received == samples)
    #expect(states == 0)
    #expect(local.requests.isEmpty)
}

@Test("被动多段取词不会打断已经提交的离线查词")
@MainActor
func passiveArticleKeepsWordLookup() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.onlineEnabled = true
    let local = RecordingTranslation()
    local.fail = true
    let online = RecordingTranslation()
    let translator = TranslationCoordinator(preferences: prefs, apple: local) { online }
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: translator, preferences: prefs)
    let (stream, feed) = AsyncStream<LookupState>.makeStream()
    defer { feed.finish(); coordinator.cancel() }
    coordinator.onState = { feed.yield($0) }
    coordinator.onArticle = { _ in Issue.record("被动取词不应打开文章") }
    #expect(coordinator.submit(LookupRequest(text: "apple", trigger: .example, screen: nil)))
    let separators = ["\n", "\r\n", "\r", "\u{85}", "\u{b}", "\u{c}", "\u{2028}", "\u{2029}"]
    for sep in separators {
        for value in ["\(sep)First.", "Last.\(sep)", " \t\(sep)A\u{332}.\(sep)  ",
                      "One.\(sep)Two.", "a\u{301}\(sep)e\u{301}", "A\u{332}\(sep)B\u{332}",
                      "á\(sep)é", "_\(sep)_", "123\(sep)456"] {
            for trigger in [LookupTrigger.selection, .hover] {
                try #require(!coordinator.submit(LookupRequest(text: value, trigger: trigger, screen: nil)))
            }
        }
    }
    try await withTimeout(5) {
        var iterator = stream.makeAsyncIterator()
        guard case .loading? = await iterator.next(), case .result(_, let entry)? = await iterator.next() else {
            Issue.record("原查词被取消或覆盖")
            return
        }
        #expect(entry.title == "apple" && entry.source == "内置词库")
    }
    #expect(local.requests.isEmpty && online.requests.isEmpty)
}

@Test("选区采集和提交都在裁剪前拦截首尾换行，普通单行仍能模拟降级")
@MainActor
func passiveSelectionMargins() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    prefs.onlineEnabled = true
    prefs.dictionarySources = []
    let local = RecordingTranslation(), online = RecordingTranslation()
    local.fail = true
    var factories = 0
    let translator = TranslationCoordinator(preferences: prefs, apple: local) {
        factories += 1
        return online
    }
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: translator, preferences: prefs)
    let (stream, feed) = AsyncStream<LookupState>.makeStream()
    defer { feed.finish(); coordinator.cancel() }
    var loads = 0
    coordinator.onState = { state in
        if case .loading = state { loads += 1 } else { feed.yield(state) }
    }
    coordinator.onArticle = { _ in Issue.record("被动选区不得打开文章") }
    for separator in ["\n", "\r\n", "\r", "\u{b}", "\u{c}", "\u{85}", "\u{2028}", "\u{2029}"] {
        for raw in ["The train left." + separator, separator + "The light faded.",
                    "Snow fell.\(separator)\t \(separator)", "\t\(separator)A\u{332}.\(separator)  ", separator] {
            #expect(AXPicker.selectionValue(raw, passive: true) == nil)
            for trigger in [LookupTrigger.selection, .hover] {
                #expect(!coordinator.submit(.init(text: raw, trigger: trigger, screen: nil)))
            }
        }
        #expect(AXPicker.selectionValue("First." + separator, passive: false) == "First.")
    }
    #expect(loads == 0 && local.requests.isEmpty && factories == 0 && online.requests.isEmpty)
    let single = try #require(AXPicker.selectionValue(" \tBirds can fly.\u{a0}", passive: true))
    #expect(single == "Birds can fly.")
    #expect(coordinator.submit(.init(text: single, trigger: .selection, screen: nil)))
    try await withTimeout(5) {
        var iterator = stream.makeAsyncIterator()
        guard case .result(_, let result)? = await iterator.next() else {
            Issue.record("正常单行应进入模拟降级路径")
            return
        }
        #expect(result.body == single)
    }
    #expect(loads == 1 && factories == 1)
    #expect(local.requests.map(\.text) == [single] && online.requests.map(\.text) == [single])
}

@Test("规范等价的拉丁字母走相同的单词、文章和分段路径，原文字节不变")
@MainActor
func canonicalLatinRouting() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let prefs = Preferences(defaults: defaults)
    let local = RecordingTranslation()
    let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                        translator: TranslationCoordinator(preferences: prefs, apple: local),
                                        preferences: prefs)
    defer { coordinator.cancel() }
    var received: [String] = []
    coordinator.onArticle = { received.append($0) }
    coordinator.onState = { _ in Issue.record("文章不应进入普通查询") }
    let letters = ["á", "a\u{301}", "é", "e\u{301}", "Å", "A\u{30a}", "ṩ", "s\u{323}\u{307}"]
    for letter in letters {
        guard case .word = TextFilter.classify(letter) else {
            Issue.record("带重音的单词未识别")
            continue
        }
        for text in [letter + "\n" + letter, String(repeating: letter, count: 301)] {
            #expect(coordinator.submit(.init(text: text, trigger: .hotkey, screen: nil)))
            #expect(received.last?.utf8.elementsEqual(text.utf8) == true)
        }
    }
    #expect(received.count == letters.count * 2 && local.requests.isEmpty)
    let input = (letters + ["123", "中文", "ά", "α\u{301}"]).joined(separator: "\n")
    let document = ArticleDocument(local: local)
    document.load(input, target: "zh-Hans", translate: true)
    try await withTimeout(5) {
        while document.phase == .translating { try await Task.sleep(for: .milliseconds(10)) }
    }
    #expect(document.phase == .complete && document.text.utf8.elementsEqual(input.utf8))
    #expect(document.translations.joined(separator: "\n").utf8.elementsEqual(input.utf8))
    #expect(local.requests.map { Array($0.text.utf8) } == letters.map { Array($0.utf8) })
    #expect(local.requests.allSatisfy { $0.localOnly })
}

@Test("单行边界、主动入口、被动上限和无损长段切分", arguments: [299, 300, 301, 346, 1026])
@MainActor
func articleBoundary(length: Int) throws {
    let text = String(String(repeating: "The garden is green. ", count: 55).prefix(length - 1)) + "."
    #expect(text.count == length)
    #expect(ArticleDocument.chunks(text).joined() == text)
    #expect(ArticleDocument.matches(text) == (length > 300))
    if length <= 300 {
        guard case .sentence(let original) = TextFilter.classify(text) else {
            Issue.record("短句应沿用翻译逻辑")
            return
        }
        #expect(original == text)
    } else {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                            translator: TranslationCoordinator(preferences: prefs), preferences: prefs)
        var received: [String] = []
        coordinator.onArticle = { received.append($0) }
        for trigger in [LookupTrigger.manualSearch, .translate, .hotkey, .region, .clipboard] {
            #expect(coordinator.submit(LookupRequest(text: text, trigger: trigger, screen: nil)))
        }
        #expect(!coordinator.submit(LookupRequest(text: text, trigger: .selection, screen: nil)))
        #expect(received == Array(repeating: text, count: 5))
    }
}

@Test("重新打开、取消替换及确认替换都保护用户正在编辑的全文")
@MainActor
func articleReplacement() {
    let document = ArticleDocument()
    let first = "First paragraph.\n\nLast paragraph."
    let next = "A different article.\nSecond line."
    #expect(document.load(first, target: "zh-Hans", translate: false) == .loaded)
    document.text += " Edited."
    let edited = document.text
    for incoming in ["", "  \n", edited] {
        #expect(document.load(incoming, target: "zh-Hans", translate: false) == .unchanged)
    }
    for translate in [true, false] {
        #expect(document.load(next, target: "zh-Hans", translate: translate) == .needsConfirmation)
        #expect(document.text == edited && document.phase == .editing)
    }
    #expect(document.load(next, target: "zh-Hans", translate: false, replacingCurrent: true) == .loaded)
    #expect(document.text == next && document.phase == .editing)
    document.close()
    #expect(document.text.isEmpty && document.paragraphs.isEmpty && document.translations.isEmpty)
    #expect(document.load(first, target: "zh-Hans", translate: false) == .loaded)
}

@Test("请求替换不清空已取消的文章和已完成段落")
@MainActor
func articleReplacementKeepsProgress() async throws {
    let document = ArticleDocument()
    // 纯数字段按原样保留，可覆盖真实完成状态且无需语言包。
    let original = "123\n456"
    document.load(original, target: "zh-Hans", translate: true)
    #expect(document.load("New article.", target: "zh-Hans", translate: false) == .needsConfirmation)
    #expect(document.phase == .translating)
    document.cancel()
    #expect(document.load("New article.", target: "zh-Hans", translate: true) == .needsConfirmation)
    #expect(document.phase == .cancelled && document.paragraphs == ["123", "456"])
    document.start()
    try await withTimeout(5) {
        while document.phase == .translating { try await Task.sleep(for: .milliseconds(10)) }
    }
    #expect(document.phase == .complete && document.translations == ["123", "456"])
    #expect(document.load("New article.", target: "zh-Hans", translate: true) == .needsConfirmation)
    #expect(document.text == original && document.translations == ["123", "456"])
    #expect(document.load("New article.", target: "zh-Hans", translate: false, replacingCurrent: true) == .loaded)
    #expect(document.paragraphs.isEmpty && document.translations.isEmpty && document.phase == .editing)
}

@Test("多段换行、末尾编辑、取消及真实语言错误")
@MainActor
func articleEdits() async throws {
    let document = ArticleDocument()
    let first = "The first test began.\n\nThe final test was a success."
    document.load(first, target: "zh-Hans", translate: false)
    for value in [first + " Done.", first, first + "\n\nThe lamp is green."] {
        #expect(ArticleDocument.matches(value))
        document.text = value
        document.start()
        #expect(document.text == value)
        #expect(document.paragraphs.joined(separator: "\n\n") == value)
        document.cancel()
        #expect(document.phase == .cancelled)
        document.edit()
    }
    document.load("One.\r\nTwo.\r\n\r\nThree.", target: "und", translate: true, replacingCurrent: true)
    #expect(document.paragraphs == ["One.", "Two.", "Three."])
    for _ in 0..<200 where document.phase == .translating { try await Task.sleep(for: .milliseconds(20)) }
    guard case .failed(let message) = document.phase else {
        Issue.record("不支持的语言应当明确报错")
        return
    }
    #expect(message.contains("不支持当前语言组合"))
    #expect(document.translations.isEmpty)
    #expect(document.text.hasSuffix("Three."))
}

@Suite("已安装 Apple 语言包的本机回归", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["EW_TEST_LOCAL_TRANSLATION"] == "1"))
@MainActor
struct LocalTranslationTests {
    @Test("本地回退、系统短语和普通句子")
    func localPhraseCards() async throws {
        _ = NSApplication.shared
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        prefs.onlineEnabled = false
        let coordinator = LookupCoordinator(store: localStore(), systemDictionary: SystemDictionaryBridge(),
                                            translator: TranslationCoordinator(preferences: prefs), preferences: prefs)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let notebook = NotebookModel(store: NotebookStore(url: dir.appendingPathComponent("sample.sqlite")))
        guard case .result(_, let phrase) = try await lookup("silver garden lantern", using: coordinator) else {
            Issue.record("未返回本地词卡")
            return
        }
        #expect(phrase.source == "Apple 本地翻译" && phrase.note?.contains("未收录") == true)
        #expect(phrase.notebookWord == "silver garden lantern")
        await notebook.setFavorite("silver garden lantern", on: true, entry: phrase.notebookEntry)
        await notebook.startReview()
        #expect(notebook.review.first?.prompt == phrase.body)
        #expect(notebook.review.first?.source == phrase.source)
        if SystemDictionaryBridge().lookup("climate change") != nil {
            guard case .result(_, let system) = try await lookup("climate change", using: coordinator) else {
                Issue.record("系统词典查询失败")
                return
            }
            #expect(system.source == "系统词典" && system.notebookWord == "climate change")
        }
        guard case .result(_, let sentence) = try await lookup("We ran out of milk.", using: coordinator) else {
            Issue.record("整句翻译失败")
            return
        }
        #expect(sentence.kind == .sentence && sentence.notebookWord == nil)
    }

    @Test("真实本地翻译完整原文及末尾", arguments: [299, 300, 301, 346, 1026])
    func localArticle(length: Int) async throws {
        _ = NSApplication.shared
        let end = " The lamp is green."
        let text = String(String(repeating: "The city opened a park. ", count: 50).prefix(length - end.count)) + end
        let document = ArticleDocument()
        document.load(text, target: "zh-Hans", translate: true)
        for _ in 0..<1000 where document.phase == .translating { try await Task.sleep(for: .milliseconds(50)) }
        #expect(document.phase == .complete)
        #expect(document.text.count == length)
        #expect(document.paragraphs == [text])
        #expect(document.translations.first?.contains("绿") == true)
    }
}
