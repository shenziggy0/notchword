import AppKit
import Testing
import Translation
@testable import Englishwords

@Test("系统词典识别时剔除音标，已有中文无需补译")
func systemDefinitionLanguage() {
    let text = "caboclo ca·bo·clo | kəˈbôklo͞o, kəˈbôklō, kəˈbäklo͞o, kəˈbäklō | noun (plural caboclos) (in Brazil) an Indigenous person."
    #expect(SystemDictionaryBridge.englishDefinition(text) == "noun (plural caboclos) (in Brazil) an Indigenous person.")
    #expect(SystemDictionaryBridge.englishDefinition(text + "\n巴西原住民") == nil)
    #expect(SystemDictionaryBridge.englishDefinition("苹果") == nil)
}

@Test("快捷键查词使用真实词典和已安装语言包，缺包时保留原文")
@MainActor
func systemDefinitionLookup() async throws {
    let suite = "Englishwords.lookup.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = Preferences(defaults: defaults)
    let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Englishwords/Resources")
    let store = DictionaryStore(dictionaryURL: resources.appendingPathComponent("dictionary.sqlite"),
                                wordpartsURL: resources.appendingPathComponent("wordparts.sqlite"))
    let system = SystemDictionaryBridge()
    let coordinator = LookupCoordinator(store: store, systemDictionary: system,
                                        translator: TranslationCoordinator(preferences: preferences),
                                        preferences: preferences)
    func lookup(_ word: String) async throws -> LookupResult {
        let (stream, feed) = AsyncStream<LookupState>.makeStream()
        defer { feed.finish(); coordinator.cancel() }
        coordinator.onState = { feed.yield($0) }
        coordinator.submit(LookupRequest(text: word, trigger: .hotkey, screen: nil))
        return try await withTimeout(25) {
            for await state in stream {
                if case .loading = state { continue }
                if case .result(_, let result) = state { return result }
                break
            }
            throw TranslationError.service("没有返回词典释义")
        }
    }

    let apple = try await lookup("apple")
    #expect(apple.body == (try store.lookup("apple").get()?.translation))
    #expect(apple.originalText == nil)

    // 系统词典的内容取决于本机启用的词典。
    guard let entry = system.lookup("caboclos"),
          entry.translation.contains("Indigenous"),
          entry.translation.range(of: #"\p{sc=Han}"#, options: .regularExpression) == nil,
          try store.lookup("caboclos").get() == nil else { return }
    _ = NSApplication.shared
    for target in ["zh-Hans", "zh-Hant", "fr"] {
        preferences.targetLanguage = target
        let status = await LanguageAvailability().status(from: .init(identifier: "en"), to: .init(identifier: target))
        let result = try await lookup("caboclos")
        #expect(result.notebookWord == "caboclos")
        #expect(result.source == entry.dictionary)
        if target != "fr", status == .installed {
            #expect(result.body.range(of: #"\p{sc=Han}"#, options: .regularExpression) != nil)
            #expect(result.originalText == entry.translation)
        } else {
            #expect(result.body == entry.translation)
            #expect(result.originalText == nil)
        }
    }
}

@Test("系统释义的本地翻译失败时，即使允许联网也不会转用联网服务")
@MainActor
func systemDefinitionLocalOnly() async throws {
    let suite = "Englishwords.localOnly.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = Preferences(defaults: defaults)
    preferences.onlineEnabled = true
    preferences.baseURL = ""
    let translator = TranslationCoordinator(preferences: preferences)
    // 使用系统不支持的目标语言，真实触发本地失败。联网分支会报 configurationMissing。
    let request = TranslationRequest(text: "an Indigenous person", source: "en", target: "und", localOnly: true)
    do {
        _ = try await translator.translate(request)
        Issue.record("不支持的目标语言不应返回译文")
    } catch Englishwords.TranslationError.languageUnavailable {
        // 保留了本地错误。
    }
}
