import Foundation
import SQLite3
import Testing
@testable import Englishwords

@Test("搜索时导出最新的全部收藏，TXT 不含例句、释义或历史")
@MainActor
func exportFavoriteWordbook() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
    let model = NotebookModel(store: store)
    let url = folder.appendingPathComponent("收藏.txt")
    try await store.setFavorite(word: "believe", on: true)
    await model.refresh()
    model.search = "bel"
    try await store.recordLookup(word: "run", source: "内置词库", trigger: .hotkey)
    let context = LookupContext(sentence: "They foiled it.", range: NSRange(location: 5, length: 6))
    try await store.saveExample(word: "foil", context: context, meaning: "挫败")
    let book = try await model.favoriteWordbook()
    let favorites = try await store.favorites()
    #expect(Set(book.words) == ["believe", "foil"])
    try await book.write(to: url)
    #expect(try Data(contentsOf: url) == Data(favorites.joined(separator: "\n").utf8))
    #expect(try await store.favorites() == favorites)
}

@Test("词书保留撇号、连字符和重音，去重且不写入空文件")
func favoriteWordbookFormat() async throws {
    let book = FavoriteWordbook(favorites: ["  Apple ", "apple", "can’t", "can't", "well-being", "café",
                                            "", "apple\nrun", "中文", "run\t跑"])
    #expect(book.words == ["Apple", "can't", "well-being", "café"])
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).txt")
    defer { try? FileManager.default.removeItem(at: url) }
    try await book.write(to: url)
    await #expect(throws: CocoaError.self) { try await FavoriteWordbook(favorites: []).write(to: url) }
    #expect(try Data(contentsOf: url) == Data("Apple\ncan't\nwell-being\ncafé".utf8))
}

@Test("笔记本持久化收藏、历史与本地日期统计")
func notebookPersistsUserData() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("user.sqlite")
    let store = NotebookStore(url: url)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Asia/Taipei"))
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 10)))
    let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))

    try await store.recordLookup(word: "believe", source: "内置词库", trigger: .hotkey, date: yesterday)
    try await store.recordLookup(word: "run", source: "系统词典", trigger: .selection, date: now)
    try await store.recordLookup(word: "believe", source: "内置词库", trigger: .notebook, date: now)
    try await store.setFavorite(word: "believe", on: true)
    try await store.setFavorite(word: "believe", on: true)

    let reopened = NotebookStore(url: url)
    #expect(try await reopened.favorites() == ["believe"])
    #expect(try await reopened.history(limit: 2).map(\.word) == ["believe", "run"])
    let stats = try await reopened.stats(now: now, calendar: calendar)
    #expect(stats.total == 3)
    #expect(stats.daily.map(\.count) == [0, 0, 0, 0, 0, 1, 2])
    #expect(stats.frequent.first?.word == "believe")
    #expect(stats.frequent.first?.count == 2)
    try await reopened.setFavorite(word: "believe", on: false)
    #expect(try await store.favorites().isEmpty)
}

@Test("正式词库保留 foiled 的两个读法，词组按点击位置匹配")
func contextualLookup() async throws {
    let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Englishwords/Resources")
    let dictionary = DictionaryStore(dictionaryURL: resources.appendingPathComponent("dictionary.sqlite"),
                                     wordpartsURL: resources.appendingPathComponent("wordparts.sqlite"))
    #expect(try dictionary.lookup("foiled").get()?.translation.contains("有叶形装饰") == true)
    #expect(dictionary.readingHints(for: "foiled", excluding: "foiled") == ["foil 的过去式／过去分词 · 挫败、阻止"])
    let context = LookupContext(sentence: "Let me walk you through what actually happened.", range: NSRange(location: 16, length: 7))
    #expect(dictionary.phrase(in: context) == "walk you through · 带某人逐步了解")
    let punctuation = LookupContext(sentence: "I will walk you through.", range: NSRange(location: 16, length: 8))
    #expect(punctuation.selected == "through")
    #expect(dictionary.phrase(in: punctuation) == "walk you through · 带某人逐步了解")
    let ordinary = LookupContext(sentence: "I walk to school.", range: NSRange(location: 2, length: 4))
    #expect(dictionary.phrase(in: ordinary) == nil)
    let root = try #require(dictionary.morphology("abduct")?.segments.last?.partID)
    #expect(await dictionary.relatedWords(partID: root, excluding: "abduct").count == 3)
}

@Test("主动保存例句可重开，跨日复习不计自动取词")
func contextualNotebook() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("user.sqlite")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var legacy: OpaquePointer?
    #expect(sqlite3_open(url.path, &legacy) == SQLITE_OK)
    #expect(sqlite3_exec(legacy, """
        CREATE TABLE lookups(id INTEGER PRIMARY KEY, word TEXT NOT NULL, source TEXT NOT NULL,
          trigger TEXT NOT NULL, created_at INTEGER NOT NULL);
        CREATE INDEX lookups_created_at ON lookups(created_at);
        CREATE INDEX lookups_word ON lookups(word);
        CREATE TABLE favorites(word TEXT PRIMARY KEY, created_at INTEGER NOT NULL) WITHOUT ROWID;
        INSERT INTO favorites VALUES ('abduct', 1);
        INSERT INTO lookups VALUES (1, 'abduct', '内置词库', 'hotkey', 1);
        PRAGMA user_version = 1;
        """, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(legacy)
    let store = NotebookStore(url: url)
    #expect(try await store.favorites() == ["abduct"])
    let snapshots = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasPrefix("user.before-v1-") }
    let snapshot = try #require(snapshots.first)
    var old: OpaquePointer?
    try #require(sqlite3_open_v2(root.appendingPathComponent(snapshot).path, &old, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
    defer { sqlite3_close(old) }
    let previous = try #require(old)
    #expect(try NotebookStore.rows(previous, "PRAGMA user_version") { sqlite3_column_int($0, 0) } == [1])
    #expect(try NotebookStore.rows(previous, "SELECT word FROM favorites") { NotebookStore.text($0, 0) } == ["abduct"])
    #expect(try await store.history().count == 1)
    let text = "They foiled it, then foiled it again."
    let context = LookupContext(sentence: text, range: NSRange(location: 21, length: 6))
    try await store.saveExample(word: "foil", context: context, meaning: "挫败")
    try await store.saveExample(word: "foil", context: context, meaning: "挫败")
    let reopened = NotebookStore(url: url)
    let examples = try await reopened.examples(word: "foil")
    #expect(examples.count == 1)
    #expect(examples.first?.context.selected == "foiled")
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: .now)
    let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
    for date in [today, yesterday] {
        try await store.recordLookup(word: "foil", source: "内置词库", trigger: .hotkey, date: date)
        try await store.recordLookup(word: "noise", source: "内置词库", trigger: .hover, date: date)
    }
    #expect(try await store.reviewWords() == ["foil"])
    #expect(try await store.stats().total == 5)
    try await store.setFavorite(word: "foil", on: false)
    #expect(try await reopened.examples(word: "foil").isEmpty)
}

@Test("手动搜索参与跨日复习，同日重复搜索不进入复习列表")
func manualSearchReview() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: .now)
    let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: today))
    let source = try #require(LookupTrigger(rawValue: "manualSearch"))
    try await store.recordLookup(word: "abandon", source: "内置词库", trigger: source, date: yesterday)
    try await store.recordLookup(word: "abandon", source: "内置词库", trigger: source, date: today)
    for _ in 0..<2 {
        try await store.recordLookup(word: "probe", source: "内置词库", trigger: source, date: today)
    }
    #expect(try await store.reviewWords(now: today, calendar: calendar) == ["abandon"])
}

@Test("历史搜索覆盖首屏以外的记录，同秒翻页不重复")
@MainActor
func notebookHistoryPaging() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
    let now = Date.now
    try await store.recordLookup(word: "believe", source: "100%_词库", trigger: .hotkey, date: now)
    for _ in 0..<201 {
        try await store.recordLookup(word: "run", source: "内置词库", trigger: .hotkey, date: now)
    }
    let model = NotebookModel(store: store)
    await model.loadHistory()
    #expect(model.history.count == 200 && model.moreHistory)
    try await store.recordLookup(word: "apple", source: "内置词库", trigger: .hotkey, date: now)
    await model.loadHistory(append: true)
    #expect(Set(model.history.map(\.id)).count == 202)
    #expect(model.history.last?.word == "believe")
    #expect(!model.moreHistory)
    for query in [" BeLie ", "%_"] {
        model.historySearch = query
        await model.loadHistory()
        #expect(model.history.map(\.word) == ["believe"])
    }
}

@Test("按本地午夜统计夏令时切换日，不把相邻日期算进去", arguments: ["2026-03-08", "2026-11-01"])
func notebookDST(day: String) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let noon = try #require(ISO8601DateFormatter().date(from: day + "T16:00:00Z"))
    let start = calendar.startOfDay(for: noon)
    let end = try #require(calendar.date(byAdding: .day, value: 1, to: start))
    #expect(end.timeIntervalSince(start) != 86400)
    for date in [start.addingTimeInterval(-1), start, end.addingTimeInterval(-1), end] {
        try await store.recordLookup(word: "believe", source: "内置词库", trigger: .hotkey, date: date)
    }
    let stats = try await store.stats(now: noon, calendar: calendar)
    #expect(stats.daily.map(\.count) == [0, 0, 0, 0, 0, 1, 2])
    #expect(stats.total == 4)
}

@Test("复习跳过缺少释义和例句的词，词库读取错误可重新加载")
@MainActor
func notebookReviewWithoutClues() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
    let model = NotebookModel(store: store)
    let now = Date.now
    let yesterday = try #require(Calendar.current.date(byAdding: .day, value: -1, to: now))
    for word in ["believe", "zzzznoenglishentryzzzz"] {
        for date in [now, yesterday] {
            try await store.recordLookup(word: word, source: "内置词库", trigger: .hotkey, date: date)
        }
    }
    let restored = folder.appendingPathComponent("missing.sqlite")
    let dictionary = DictionaryStore(dictionaryURL: restored)
    model.dictionary = dictionary
    await model.startReview()
    #expect(model.error != nil && !model.reviewStarted)
    let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Englishwords/Resources")
    try FileManager.default.copyItem(at: resources.appendingPathComponent("dictionary.sqlite"), to: restored)
    let entry = try await dictionary.lookupAsync("believe", retryOpening: true).get()
    #expect(entry?.translation.contains("相信") == true)
    #expect(try await dictionary.lookupAsync("zzzznoenglishentryzzzz").get() == nil)
    await model.startReview()
    #expect(model.error == nil && model.reviewStarted)
    #expect(model.review.map(\.word) == ["believe"])
    #expect(model.review.first?.prompt != "believe")
}
