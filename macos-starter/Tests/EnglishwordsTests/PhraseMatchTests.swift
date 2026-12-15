import Foundation
import Testing
@testable import Englishwords

private func phraseDictionary() -> DictionaryStore {
    let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Englishwords/Resources")
    return DictionaryStore(dictionaryURL: resources.appendingPathComponent("dictionary.sqlite"),
                           wordpartsURL: resources.appendingPathComponent("wordparts.sqlite"))
}

@Test("短语按点击位置取最长命中，原句、空白和视频时间保持不变")
func phraseMatchContext() throws {
    let store = phraseDictionary()
    let sentence = "🪙 We ran out of time, then ran  out of money."
    let original = sentence as NSString
    let selection = original.range(of: "out", options: .backwards)
    let video = VideoBookmark(reference: "video", seconds: 35)
    let context = LookupContext(sentence: sentence, range: selection, video: video)
    let match = try #require(store.phraseMatch(in: context))
    #expect(match.canonical == "run out of")
    #expect(match.text == "ran  out of")
    #expect(match.context.selected == match.text)
    #expect(match.context.range == original.range(of: "ran  out of"))
    #expect(match.context.sentence == sentence)
    #expect(match.context.video?.seconds == 35)
    #expect(store.phrase(in: context) == "ran  out of · 用完")
    let money = LookupContext(sentence: sentence, range: original.range(of: "money"))
    #expect(store.phraseMatch(in: money) == nil)
}

@Test("短语直接查原形、变形、可分代词和复数，收藏保留规范词组")
func phraseMatchForms() throws {
    let store = phraseDictionary()
    for (input, key) in [
        ("Ran out of", "run out of"), ("running out of", "run out of"),
        ("give it up", "give up"), ("GAVE IT UP!", "give up"), ("given up", "give up"),
        ("walked them through", "walk someone through"), ("looking forward to", "look forward to"),
        ("took care of", "take care of"), ("made mistakes", "make a mistake"),
        ("made decisions", "make a decision"), ("are interested in", "be interested in"),
        ("looked it up", "look up"), ("took it off", "take off"),
        ("credit cards", "credit card"), ("traffic lights", "traffic light")
    ] {
        let match = try #require(store.lookupPhrase(input), "\(input)")
        #expect(match.canonical == key)
        #expect(store.lookupPhrase(key)?.gloss == match.gloss)
        let entry = Entry(word: match.canonical, translation: match.gloss)
        var result = LookupResult.word(input: input, entry: entry, morphology: nil, note: nil)
        result.phraseMatch = match
        #expect(result.notebookWord == key)
    }
    for input in ["I ran out of time.", "give, up", "give up2", "walk it through", "turn an up", "takeoff"] {
        #expect(store.lookupPhrase(input) == nil, "\(input)")
    }
    let sentence = "They gave it up."
    let context = LookupContext(sentence: sentence, range: (sentence as NSString).range(of: "it"))
    #expect(store.phraseMatch(in: context)?.text == "gave it up")
    #expect(store.phraseMatch(in: LookupContext(sentence: sentence, range: NSRange(location: 40, length: 1))) == nil)
}

@Test("离线手动短语与句中查词各自保留正确的收藏对象")
@MainActor
func phraseLookupRouting() async throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = Preferences(defaults: defaults)
    preferences.onlineEnabled = false
    let lookup = LookupCoordinator(store: phraseDictionary(), systemDictionary: SystemDictionaryBridge(),
                                   translator: TranslationCoordinator(preferences: preferences), preferences: preferences)
    func query(_ text: String, context: LookupContext? = nil) async throws -> LookupResult {
        let (stream, feed) = AsyncStream<LookupState>.makeStream()
        defer { feed.finish(); lookup.cancel() }
        lookup.onState = { feed.yield($0) }
        lookup.submit(LookupRequest(text: text, trigger: .manualSearch, screen: nil, context: context))
        return try await withTimeout(5) {
            for await state in stream {
                if case .loading = state { continue }
                if case .result(_, let result) = state { return result }
                break
            }
            throw TranslationError.service("未返回离线词卡")
        }
    }
    let direct = try await query("ran out of")
    #expect(direct.notebookWord == "run out of")
    #expect(direct.body == "用完" && direct.phrase == nil)
    let context = LookupContext(sentence: "I ran out of money.", range: NSRange(location: 2, length: 3))
    let individual = try await query("ran", context: context)
    #expect(individual.notebookWord == "run")
    #expect(individual.phrase == "ran out of · 用完")
}
