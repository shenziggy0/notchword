import Foundation
import Testing
@testable import Englishwords

@MainActor
private final class SearchService: TranslationProviding {
    let id = "synthetic"
    let displayName = "模拟翻译"
    var calls: [String] = []
    var fails = false
    var hold = false
    var gate: CheckedContinuation<Void, Never>?
    var completions = 0

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        calls.append(request.text)
        defer { completions += 1 }
        if hold { await withCheckedContinuation { gate = $0 } }
        if fails { throw TranslationError.languageUnavailable }
        return TranslationResult(text: "模拟译文", providerID: id, providerName: displayName)
    }
}

@MainActor
private func eventually(_ predicate: @escaping @MainActor () -> Bool) async throws {
    try await withTimeout(4) {
        while !predicate() { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private struct SearchSystemDictionary: SystemDictionaryLooking {
    func lookup(_ word: String) -> Entry? {
        guard word == "apple" else { return nil }
        return Entry(word: word, translation: "系统苹果", dictionary: "模拟系统")
    }
}

@MainActor
private final class SearchFixture {
    let suite = UUID().uuidString
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaults: UserDefaults
    let preferences: Preferences
    let coordinator: LookupCoordinator
    let local = SearchService()
    let online = SearchService()
    let builtin = DictionarySource.defaults[0]
    let library: StarDictLibrary
    let imported: DictionarySource
    let alternate: DictionarySource
    var queries: [String] = []
    var gate: CheckedContinuation<Void, Never>?
    var holdNext = false
    var failNext = false
    var cancelledReturns = 0
    var chineseQueries = 0

    init(wordsOnly: Bool = false) async throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        preferences = Preferences(defaults: defaults)
        preferences.onlineEnabled = true
        preferences.baseURL = ""
        local.fails = true
        let translator = TranslationCoordinator(preferences: preferences, apple: local) { [online] in online }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        library = StarDictLibrary(directory: folder.appendingPathComponent("imports"))
        let file = try writeStarDict([("apple", "导入苹果"), ("ran", "导入过去式"),
                                      ("give up", "导入放弃"), ("level 2", "等级二"), ("level 20", "等级二十"),
                                      ("quiet cafe\u{301}", "分解写法")], in: folder)
        imported = try await library.importDictionary(from: file)
        let other = folder.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let second = try writeStarDict([("apple", "第二本苹果"), ("quiet café", "预组合写法")], in: other)
        alternate = try await library.importDictionary(from: second)
        preferences.dictionarySources = [imported, builtin]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/Englishwords/Resources")
        var database = root.appendingPathComponent("dictionary.sqlite")
        if wordsOnly {
            database = folder.appendingPathComponent("words.sqlite")
            try writeSQLite(database, """
                CREATE TABLE words(word TEXT PRIMARY KEY, phonetic TEXT, translation TEXT, pos TEXT, tag TEXT, frq INTEGER);
                CREATE TABLE forms(form TEXT PRIMARY KEY, lemma TEXT);
                INSERT INTO words VALUES ('apple','','内置苹果','','',1), ('apply','','申请','','',3),
                    ('application','','应用','','',2), ('run','','跑','','',4);
                INSERT INTO forms VALUES ('ran','run');
                """)
        }
        let store = DictionaryStore(dictionaryURL: database,
                                    wordpartsURL: root.appendingPathComponent("wordparts.sqlite"))
        coordinator = LookupCoordinator(store: store, systemDictionary: SearchSystemDictionary(),
                                        translator: translator, preferences: preferences, starDictionaries: library)
    }

    func session() -> ManualSearchSession {
        ManualSearchSession(preferences: preferences, builtinEnabled: { [preferences] in
            preferences.dictionarySources.contains { $0.enabled && $0.kind == .builtin }
        }, english: { [self] key in
            queries.append(key)
            let fetched = try await coordinator.suggestions(key)
            if holdNext {
                holdNext = false
                await withCheckedContinuation { gate = $0 }
                if Task.isCancelled { cancelledReturns += 1 }
            }
            if failNext {
                failNext = false
                throw CocoaError(.fileReadUnknown)
            }
            return fetched
        }, chinese: { [self] _ in
            chineseQueries += 1
            return [ChineseWordMatch(word: "apple", gloss: "苹果", summary: "苹果")]
        })
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func close() {
        release()
        local.gate?.resume()
        local.gate = nil
        coordinator.cancel()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    func query(_ text: String) async throws -> LookupResult {
        let (stream, feed) = AsyncStream<LookupState>.makeStream()
        defer { feed.finish(); coordinator.cancel() }
        coordinator.onState = { feed.yield($0) }
        coordinator.submit(.init(text: text, trigger: .manualSearch, screen: nil))
        return try await withTimeout(4) {
            for await state in stream {
                if case .loading = state { continue }
                if case .result(_, let value) = state { return value }
                break
            }
            throw TranslationError.cancelled
        }
    }
}

@Test("手动搜索调序同步清除选区、重查当前前缀，重新选中才提交")
@MainActor
func searchSourceReorder() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    let s = f.session()
    let text = "gave it u"
    s.edit(text)
    try await eventually { !s.rows.isEmpty }
    s.select(0)
    #expect(s.rows[0].summary == "合成词典 · give up · 导入放弃")
    #expect(s.submission(for: text) == "gave it up")
    f.preferences.dictionarySources = [f.imported, f.builtin]
    f.preferences.hoverEnabled.toggle()
    #expect(!s.refreshIfNeeded() && s.selectedRow == 0 && f.queries.count == 1)

    f.preferences.dictionarySources.swapAt(0, 1)
    #expect(s.rows.isEmpty && s.selectedRow == -1)
    #expect(s.submission(for: text) == nil && s.submission(for: text, clickedRow: 0) == nil)
    try await eventually { !s.rows.isEmpty }
    #expect(s.selectedRow == -1 && s.submission(for: text) == nil)
    #expect(f.queries == [text, text])
    #expect(s.rows[0].summary == "内置短语 · give up · 放弃")
    s.select(0)
    let choice = try #require(s.submission(for: text))
    let result = try await f.query(choice)
    #expect(s.rows[0].summary == "\(result.source) · \(result.title) · \(result.body)")
    #expect(f.local.calls.isEmpty && f.online.calls.isEmpty)
}

@Test("禁用唯一词典后回车和点击均不能把旧行变成翻译，编辑后允许主动查原文")
@MainActor
func searchSourceDisable() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    let s = f.session()
    let text = "level 2"
    s.edit(text)
    try await eventually { s.rows.count == 2 }
    s.select(0)
    #expect(s.submission(for: text) == text)
    f.preferences.dictionarySources[0].enabled = false
    #expect(s.rows.isEmpty && s.selectedRow == -1)
    #expect(s.submission(for: text) == nil)
    try await eventually { f.queries.count == 2 && s.message.contains("没有匹配") }
    s.select(0)
    for _ in 0..<3 {
        #expect(s.submission(for: text) == nil)
        #expect(s.submission(for: text, clickedRow: 0) == nil)
    }
    #expect(f.local.calls.isEmpty && f.online.calls.isEmpty)
    f.preferences.dictionarySources[0].enabled = true
    try await eventually { s.rows.count == 2 }
    #expect(s.selectedRow == -1 && s.submission(for: text) == nil)
    #expect(s.submission(for: text, clickedRow: 1) == "level 20")
    f.preferences.dictionarySources.removeFirst()
    #expect(s.submission(for: text) == nil)
    s.edit("level ")
    s.edit(text)
    let raw = try #require(s.submission(for: text))
    s.reset()
    let control = try await f.query(raw)
    #expect(control.body == "模拟译文" && f.local.calls == [text] && f.online.calls == [text])
}

@Test("配置往返、在途旧请求忽略取消仍不能覆盖新候选")
@MainActor
func searchSourceLateReply() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    let s = f.session()
    let text = "quiet café"
    f.holdNext = true
    s.edit(text)
    try await eventually { f.gate != nil }
    f.preferences.dictionarySources = [f.alternate, f.imported]
    f.preferences.dictionarySources = [f.imported, f.alternate]
    f.preferences.dictionarySources = [f.alternate, f.imported]
    #expect(s.submission(for: text) == nil)
    try await eventually { s.rows.first?.summary == "合成词典 · 预组合写法" }
    #expect(f.queries.count == 2 && s.selectedRow == -1)
    f.release()
    try await eventually { f.cancelledReturns == 1 }
    #expect(s.rows.count == 1 && s.rows.first?.summary == "合成词典 · 预组合写法")
    #expect(s.submission(for: text) == nil)
    s.select(0)
    let choice = try #require(s.submission(for: text))
    let result = try await f.query(choice)
    #expect(result.body == "预组合写法")
    #expect(f.online.calls.isEmpty && f.local.calls.isEmpty)
}

@Test("回车后到查词开始之间切换来源，旧选择不得进入模拟翻译", arguments: ["level 2", "appl", "aplpe"])
@MainActor
func searchSourceReturnRace(input: String) async throws {
    let f = try await SearchFixture(wordsOnly: input != "level 2")
    defer { f.close() }
    let s = f.session()
    s.edit(input)
    try await eventually { !s.rows.isEmpty }
    s.select(0)
    let selected = try #require(s.submission(for: input))
    #expect(selected == (input == "level 2" ? input : "apple"))
    s.reset()
    var events: [String] = []
    f.coordinator.onState = { state in
        switch state {
        case .loading: events.append("loading")
        case .failure(_, let message): events.append(message)
        default: Issue.record("已经失效的查询不应交付结果")
        }
    }
    #expect(f.coordinator.submit(.init(text: selected, trigger: .manualSearch, screen: nil)))
    f.preferences.dictionarySources[0].enabled = false
    #expect(events == ["loading", "词典已变更，请重新查询。"])
    try await Task.sleep(for: .milliseconds(140))
    #expect(f.local.calls.isEmpty && f.online.calls.isEmpty && f.queries.count == 1)
    #expect(s.rows.isEmpty && s.selectedRow == -1)
}

@Test("已提交的手动查询等待期间切换词典，迟到失败不触发联网或覆盖新结果")
@MainActor
func searchSourceLookupCancellation() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    f.local.hold = true
    var events: [String] = []
    f.coordinator.onState = { state in
        switch state {
        case .loading(let r): events.append(r.text)
        case .failure: events.append("invalidated")
        case .result(_, let value): events.append(value.body)
        default: Issue.record("不应出现其他结果")
        }
    }
    f.coordinator.submit(.init(text: "A green lamp.", trigger: .manualSearch, screen: nil))
    try await eventually { f.local.gate != nil }
    f.preferences.dictionarySources.swapAt(0, 1)
    f.coordinator.submit(.init(text: "give up", trigger: .manualSearch, screen: nil))
    try await eventually { events.last == "放弃" }
    f.local.gate?.resume()
    f.local.gate = nil
    try await eventually { f.local.completions == 1 }
    f.preferences.dictionarySources.swapAt(0, 1)
    #expect(events == ["A green lamp.", "invalidated", "give up", "放弃"])
    #expect(f.online.calls.isEmpty)
}

@Test("刷新失败、连续输入、输入法组字和关闭重开不会复用旧候选")
@MainActor
func searchSourceEditAndClose() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    let s = f.session()
    s.edit("level 2")
    try await eventually { !s.rows.isEmpty }
    s.select(0)
    f.failNext = true
    f.preferences.dictionarySources = [f.imported]
    try await eventually { s.message.contains("刷新失败") }
    #expect(s.submission(for: "level 2") == nil && s.submission(for: "level 2", clickedRow: 0) == nil)
    s.edit("level 2", composing: true)
    f.preferences.dictionarySources = [f.imported, f.builtin]
    try await Task.sleep(for: .milliseconds(130))
    #expect(f.queries.count == 2 && s.rows.isEmpty && s.submission(for: "level 2") == nil)

    f.holdNext = true
    s.edit("level 2")
    try await eventually { f.gate != nil }
    s.reset()
    f.preferences.dictionarySources = [f.builtin]
    s.edit("gave")
    s.edit("gave it u")
    try await eventually { s.rows.first?.word == "gave it up" }
    s.select(2)
    f.release()
    try await eventually { f.cancelledReturns == 1 }
    #expect(s.rows.count == 1 && s.selectedRow == 0)
    #expect(s.submission(for: "level 2") == nil && s.submission(for: "gave it u") == "gave it up")
    s.edit("gave it u!")
    #expect(s.rows.isEmpty && s.selectedRow == -1)
    #expect(s.submission(for: "gave it u!") == "gave it u!")
    #expect(f.queries == ["level 2", "level 2", "level 2", "gave it u"])
}

@Test("中文候选和英文单词在内置词典开关变化时重新验证")
@MainActor
func searchSourceBuiltinToggle() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    let s = f.session()
    s.edit("苹果")
    #expect(s.submission(for: "苹果") == nil)
    try await eventually { s.selectedRow == 0 }
    #expect(s.submission(for: "苹果") == "apple")
    f.preferences.dictionarySources[1].enabled = false
    #expect(s.rows.isEmpty && s.selectedRow == -1 && s.message.contains("请启用"))
    #expect(s.submission(for: "苹果") == nil)
    f.preferences.dictionarySources[1].enabled = true
    try await eventually { s.rows.first?.word == "apple" }
    #expect(s.selectedRow == -1 && f.chineseQueries == 2)
    s.select(0)
    #expect(s.submission(for: "苹果") == "apple")
    s.edit("appl")
    try await eventually { !s.rows.isEmpty }
    #expect(s.selectedRow == -1 && s.submission(for: "appl") == "appl")
    s.select(0)
    f.preferences.dictionarySources[1].enabled = false
    #expect(s.rows.isEmpty && s.submission(for: "appl") == nil)
    s.edit("level 2")
    try await eventually { !s.rows.isEmpty }
    #expect(s.rows[0].word == "level 2")
    let count = f.queries.count
    s.reset()
    f.preferences.dictionarySources = []
    try await Task.sleep(for: .milliseconds(120))
    #expect(f.queries.count == count && s.rows.isEmpty)
}

@Test("独立词典配置之间不互相重置选中项")
@MainActor
func searchSourceSeparateWindows() async throws {
    let a = try await SearchFixture()
    defer { a.close() }
    let b = try await SearchFixture()
    defer { b.close() }
    let session = a.session()
    session.edit("level 2")
    try await eventually { !session.rows.isEmpty }
    session.select(0)
    b.preferences.dictionarySources = []
    #expect(session.selectedRow == 0 && session.submission(for: "level 2") == "level 2")
    #expect(a.queries.count == 1)
}

@Test("防抖期间禁用唯一来源，首次请求只读新配置，不能按回车误送原文")
@MainActor
func searchSourceDuringDebounce() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    let s = f.session()
    s.edit("level 2")
    f.preferences.dictionarySources = [f.builtin]
    #expect(s.submission(for: "level 2") == nil)
    try await eventually { s.message.contains("没有匹配") }
    #expect(f.queries == ["level 2"] && s.rows.isEmpty)
    #expect(s.submission(for: "level 2") == nil)
    f.preferences.dictionarySources.insert(f.imported, at: 0)
    try await eventually { s.rows.first?.word == "level 2" }
    #expect(s.selectedRow == -1 && s.submission(for: "level 2") == nil)
    s.select(-1)
    #expect(s.submission(for: "level 2") == "level 2")
    #expect(f.local.calls.isEmpty && f.online.calls.isEmpty)
}

@Test("关闭搜索后返回的旧任务即使报错也不能覆盖重新打开的同文查询")
@MainActor
func searchSourceReopenSameText() async throws {
    let f = try await SearchFixture()
    defer { f.close() }
    let s = f.session()
    let text = "level 2"
    f.holdNext = true
    s.edit(text)
    try await eventually { f.gate != nil }
    s.reset()
    f.preferences.dictionarySources = [f.imported]
    s.edit(text)
    try await eventually { s.rows.count == 2 }
    s.select(1)
    f.failNext = true
    f.release()
    try await eventually { f.cancelledReturns == 1 }
    #expect(s.message.isEmpty && s.selectedRow == 1)
    #expect(s.submission(for: text) == "level 20")
    #expect(f.queries == [text, text])
}

@Test("单词排名、纠错与词形保持内置顺序，释义按启用词典顺序命中")
@MainActor
func searchSourceWordRanking() async throws {
    let f = try await SearchFixture(wordsOnly: true)
    defer { f.close() }
    let system = DictionarySource.defaults[1]
    var disabled = f.imported
    disabled.enabled = false

    for (sources, apple) in [
        ([f.builtin, f.imported], "内置苹果"),
        ([f.imported, f.builtin], "导入苹果"),
        ([disabled, f.alternate, f.builtin], "第二本苹果"),
        ([system, f.imported, f.builtin], "系统苹果"),
        ([f.imported, system, f.builtin], "导入苹果"),
        ([disabled, f.builtin], "内置苹果")
    ] {
        f.preferences.dictionarySources = sources
        for (input, order) in [("appl", ["apple", "application", "apply"]),
                               ("APLPE", ["apple"]), ("apple", ["apple", "apply"]),
                               ("ran", ["run", "ran"])] {
            let rows = try await f.coordinator.suggestions(input)
            #expect(rows.map(\.word) == order, "\(input)")
            for row in rows {
                let result = try await f.query(row.word)
                if row.word == "apple" { #expect(result.body == apple) }
                let expected = result.source == "内置词库" ? result.body : "\(result.source) · \(result.body)"
                #expect(row.summary == expected)
            }
        }
    }
    f.preferences.dictionarySources = [f.imported]
    #expect(try await f.coordinator.suggestions("appl").isEmpty)
    #expect(try await f.query("apple").body == "导入苹果")
    #expect(f.local.calls.isEmpty && f.online.calls.isEmpty)
}

@Test("普通候选在调序、启停和移除后重新选择，迟到响应不会改写新释义", arguments: ["appl", "aplpe"])
@MainActor
func searchSourceWordRefresh(input: String) async throws {
    let f = try await SearchFixture(wordsOnly: true)
    defer { f.close() }
    let s = f.session()
    f.preferences.dictionarySources = [f.builtin, f.imported]
    s.edit(input)
    try await eventually { s.rows.first?.summary == "内置苹果" }
    let order = s.rows.map(\.word)
    #expect(s.submission(for: input) == input)
    s.select(0)
    f.preferences.dictionarySources.swapAt(0, 1)
    #expect(s.rows.isEmpty && s.selectedRow == -1 && s.submission(for: input) == nil)

    func checkFresh(_ gloss: String) async throws {
        try await eventually { s.rows.first?.summary.hasSuffix(gloss) == true }
        #expect(s.rows.map(\.word) == order && s.selectedRow == -1)
        #expect(s.submission(for: input) == nil)
        s.select(0)
        let chosen = try #require(s.submission(for: input))
        let result = try await f.query(chosen)
        #expect(chosen == "apple" && result.body == gloss)
        #expect(s.rows.first?.summary == (result.source == "内置词库" ? gloss : "\(result.source) · \(gloss)"))
    }
    try await checkFresh("导入苹果")
    f.preferences.dictionarySources[0].enabled = false
    try await checkFresh("内置苹果")
    f.holdNext = true
    f.preferences.dictionarySources[0].enabled = true
    try await eventually { f.gate != nil }
    #expect(s.submission(for: input) == nil)
    f.preferences.dictionarySources.removeFirst()
    try await f.library.remove(f.imported)
    try await checkFresh("内置苹果")
    f.release()
    try await eventually { f.cancelledReturns == 1 }
    #expect(s.selectedRow == 0 && s.rows.first?.summary == "内置苹果")
    let reimported = try await f.library.importDictionary(from: f.folder.appendingPathComponent("demo.ifo"))
    #expect(reimported.id != f.imported.id)
    f.preferences.dictionarySources.insert(reimported, at: 0)
    #expect(s.submission(for: input, clickedRow: 0) == nil)
    try await checkFresh("导入苹果")
    #expect(f.local.calls.isEmpty && f.online.calls.isEmpty)
}
