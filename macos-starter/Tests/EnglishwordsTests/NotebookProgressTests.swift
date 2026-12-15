import Foundation
import Testing
@testable import Englishwords

@Test("提醒只计本次之前，重点与反馈排程跨重启，不提前被七天规则召回")
func notebookReviewSchedule() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("user.sqlite")
    let store = NotebookStore(url: url)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let calendar = Calendar.current
    let yesterday = try #require(calendar.date(byAdding: .day, value: -1, to: now))
    let first = try await store.recordLookup(word: "foil", source: "内置词库", trigger: .hotkey, date: yesterday)
    let second = try await store.recordLookup(word: "foil", source: "内置词库", trigger: .hotkey, date: now)
    #expect(first.count == 0 && first.lastDate == nil)
    #expect(second.count == 1 && second.lastDate == yesterday)
    try await store.review(word: "give up", action: .focus, now: now)
    #expect(try await store.reviewWords(now: now) == ["give up", "foil"])
    try await store.review(word: "give up", action: .forgotten, now: now)
    try await store.review(word: "foil", action: .mastered, now: now)
    let reopened = NotebookStore(url: url)
    #expect(try await reopened.lookupReminder(word: "foil").mastered)
    #expect(try await reopened.reviewWords(now: now.addingTimeInterval(599)).isEmpty)
    let due = now.addingTimeInterval(600)
    #expect(try await reopened.reviewWords(now: due) == ["give up"])
    var current = due
    for days in [3, 7, 14, 30, 30] {
        let date = try #require(calendar.date(byAdding: .day, value: days, to: current))
        let next = try await reopened.review(word: "give up", action: .known, now: current)
        #expect(next == date)
        current = date
    }
    let next = try await reopened.review(word: "give up", action: .fuzzy, now: current)
    #expect(next == calendar.date(byAdding: .day, value: 1, to: current))
    try await reopened.review(word: "foil", action: .focus, now: current)
    #expect(try await reopened.reviewWords(now: current) == ["foil"])
    #expect(try await reopened.stats().total == 2)
}

@Test("首次收藏短语就能复习，优先挖空实际用法，缺少原句时用规范词条释义")
@MainActor
func notebookPhraseReview() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
    let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Englishwords/Resources")
    let dictionary = DictionaryStore(dictionaryURL: resources.appendingPathComponent("dictionary.sqlite"))
    let model = NotebookModel(store: store)
    model.dictionary = dictionary
    let context = LookupContext(sentence: "I gave it up.", range: NSRange(location: 2, length: 4))
    let phrase = try #require(dictionary.phraseMatch(in: context))
    #expect(phrase.canonical == "give up" && phrase.context.selected == "gave it up")
    try await store.saveExample(word: phrase.canonical, context: phrase.context, meaning: phrase.gloss)
    try await store.setFavorite(word: "make a decision", on: true)
    await model.startReview()
    #expect(model.review.map(\.word).sorted() == ["give up", "make a decision"])
    #expect(model.review.first { $0.word == "give up" }?.prompt == "I _____.")
    #expect(model.review.first { $0.word == "give up" }?.answer == "gave it up · give up")
    #expect(model.review.first { $0.word == "make a decision" }?.prompt == "作出决定")
    await #expect(throws: (any Error).self) {
        try await store.saveExample(word: "give up", context: context, meaning: phrase.gloss)
    }
}

@Test("笔记本备份保留视频与进度，拒绝覆盖，非法范围和重复记录均不丢原数据")
@MainActor
func notebookBackupRoundtrip() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = NotebookStore(url: folder.appendingPathComponent("user.sqlite"))
    let context = LookupContext(sentence: "🌱 I gave it up.", range: NSRange(location: 5, length: 10),
                                video: VideoBookmark(reference: "youtube:abc123_DEFg", seconds: 42.5))
    try await store.saveExample(word: "give up", context: context, meaning: "放弃")
    try await store.recordLookup(word: "give up", source: "内置短语", trigger: .subtitle)
    try await store.review(word: "give up", action: .focus)
    try await store.review(word: "foil", action: .mastered)
    let file = folder.appendingPathComponent("backup.json")
    try await store.exportBackup(to: file)
    let before = try Data(contentsOf: file)
    try await store.setFavorite(word: "give up", on: false)
    try await store.setFavorite(word: "old", on: true)
    await #expect(throws: (any Error).self) { try await store.exportBackup(to: file) }
    #expect(try Data(contentsOf: file) == before)
    let model = NotebookModel(store: store)
    var notifications = 0
    model.onRestored = { notifications += 1 }
    await model.refresh()
    #expect(model.favorites == ["old"])
    let rollback = try await model.restore(NotebookBackup.read(from: file))
    #expect(notifications == 1 && model.favorites == ["give up"])
    #expect(try await store.favorites() == ["give up"])
    let example = try await store.examples(word: "give up").first
    #expect(example?.prompt == "🌱 I _____.")
    #expect(example?.context.video?.seconds == 42.5)
    #expect(try await store.lookupReminder(word: "give up").focused)
    #expect(try await store.lookupReminder(word: "foil").mastered)
    let original = try #require(rollback)
    try await store.restoreBackup(from: original)
    #expect(try await store.favorites() == ["old"])
    for key in ["version", "examples", "lookups"] {
        var data = try #require(JSONSerialization.jsonObject(with: before) as? [String: Any])
        if key == "version" { data[key] = 99 }
        else {
            var rows = try #require(data[key] as? [[String: Any]])
            if key == "examples" { rows[0]["length"] = Int.max }
            else { rows.append(rows[0]) }
            data[key] = rows
        }
        try JSONSerialization.data(withJSONObject: data).write(to: file)
        await #expect(throws: (any Error).self) { _ = try await store.restoreBackup(from: file) }
        #expect(try await store.favorites() == ["old"])
        #expect(try await store.history().count == 1)
    }
}
