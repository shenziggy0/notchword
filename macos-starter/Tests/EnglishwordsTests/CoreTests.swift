import AppKit
import AVFoundation
import Foundation
import SQLite3
import Testing
@testable import Englishwords

// 只覆盖核心逻辑：文本分类、词素拼写、响应清洗。
// TCC、焦点、多屏和真实翻译属于实机验收，不做重复实现逻辑的测试。

private let repositoryResources = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Sources/Englishwords/Resources")

private func word(from text: String) -> String? {
    if case .word(let value) = TextFilter.classify(text) { return value }
    return nil
}

private func sentence(from text: String) -> String? {
    if case .sentence(let value) = TextFilter.classify(text) { return value }
    return nil
}

private func isRejected(_ text: String) -> Bool {
    if case .rejected = TextFilter.classify(text) { return true }
    return false
}

@Suite("文本分类")
struct TextFilterTests {

    @Test("单词会被规范化")
    func singleWordIsNormalized() {
        #expect(word(from: "  Unbelievable,  ") == "unbelievable")
    }

    @Test("所有格与标点")
    func possessiveAndPunctuation() {
        #expect(TextFilter.normalizeWord("dog's") == "dog")
        #expect(TextFilter.normalizeWord("“word”") == "word")
        #expect(TextFilter.normalizeWord("well-known") == "well-known")
        #expect(TextFilter.normalizeWord("don't") == "don't")
    }

    @Test("短句保留原文")
    func sentenceKeepsOriginal() {
        let original = "Hello, world. This is a test."
        #expect(sentence(from: original) == original)
    }

    @Test("网址、邮箱、域名被拒绝")
    func rejectsLinks() {
        #expect(isRejected("https://example.com/a?b=1"))
        #expect(isRejected("someone@example.com"))
        #expect(isRejected("example.com"))
    }

    @Test("数字与中文被拒绝")
    func rejectsNumbersAndChinese() {
        #expect(isRejected("12345"))
        #expect(isRejected("你好"))
    }

    @Test("手动搜索区分中文关键词和混合输入")
    func classifiesChineseSearchInput() {
        #expect(TextFilter.classifyChineseSearch("苹果") == .keyword)
        #expect(TextFilter.classifyChineseSearch("𠀀") == .keyword)
        #expect(TextFilter.classifyChineseSearch("苹果 apple") == .mixed)
        #expect(TextFilter.classifyChineseSearch("abandoning") == .other)
    }

    @Test("超长文本被拒绝")
    func rejectsTooLong() {
        #expect(isRejected(String(repeating: "word ", count: 100)))
    }
}

@Suite("词素解析")
struct SegmentTests {

    private let morphemes: [Int32: Morpheme] = [
        1: Morpheme(role: "prefix", label: "un-", zh: "不", en: "not", lemma: ""),
        2: Morpheme(role: "root", label: "believe", zh: "相信", en: "believe", lemma: "credere"),
        3: Morpheme(role: "suffix", label: "-able", zh: "能……的", en: "capable of", lemma: "")
    ]

    @Test("使用 segments 里的实际拼写，而不是 parts.label")
    func usesEncodedSpelling() {
        let segments = DictionaryStore.parseSegments("un:1 believ:2 able:3") { morphemes[$0] }
        #expect(segments.map(\.label) == ["un", "believ", "able"])
        #expect(segments.map(\.role) == ["prefix", "root", "suffix"])
        #expect(segments.map(\.gloss) == ["不", "相信", "能……的"])
    }

    @Test("无效引用会被丢弃")
    func dropsUnknownMorpheme() {
        let segments = DictionaryStore.parseSegments("un:9 xx:y") { _ in nil }
        #expect(segments.isEmpty)
    }
}

@Suite("热键规格")
struct HotKeySpecTests {

    @Test("编码后解码与原值相等")
    func roundTrip() throws {
        let spec = HotKeySpec.lookup
        let data = try JSONEncoder().encode(spec)
        let decoded = try JSONDecoder().decode(HotKeySpec.self, from: data)
        #expect(decoded == spec)
    }
}

@Suite("屏幕文字聚行")
struct ScreenTextMergeTests {

    @Test("相近的 y 合成一行，行内按 x 排序")
    func mergesNearbyBoxes() {
        let lines = ScreenText.mergeLines([
            RecognizedFragment(text: "b", x: 0.40, y: 0.80),
            RecognizedFragment(text: "a", x: 0.10, y: 0.81),
            RecognizedFragment(text: "c", x: 0.20, y: 0.60)
        ])
        #expect(lines == ["a b", "c"])
    }
}

@Suite("翻译保留拆分")
struct MorphologyOnTranslationTests {

    @Test("词库和系统词典都未命中时，翻译结果仍带词素")
    @MainActor
    func translationKeepsMorphology() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("englishwords-morphology-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let dictionaryURL = folder.appendingPathComponent("dictionary.sqlite")
        let wordpartsURL = folder.appendingPathComponent("wordparts.sqlite")
        try writeSQLite(dictionaryURL, """
            CREATE TABLE words (
                word TEXT PRIMARY KEY, phonetic TEXT, translation TEXT,
                pos TEXT, tag TEXT, frq INTEGER
            );
            CREATE TABLE forms (form TEXT, lemma TEXT);
            """)
        try writeSQLite(wordpartsURL, """
            CREATE TABLE parts (
                id INTEGER PRIMARY KEY, role TEXT NOT NULL, label TEXT NOT NULL,
                zh TEXT NOT NULL, en TEXT NOT NULL, lemma TEXT
            );
            CREATE TABLE words (
                word TEXT PRIMARY KEY, segments TEXT NOT NULL, origin TEXT
            );
            INSERT INTO parts (id, role, label, zh, en, lemma)
                VALUES (1, 'prefix', 'zzqx-', '甲', 'a', NULL),
                       (2, 'root', 'morph', '乙', 'b', NULL);
            INSERT INTO words (word, segments, origin)
                VALUES ('zzqxmorph', 'zzqx:1 morph:2', '合成');
            """)

        let suite = "io.github.shenziggy0.notchword.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults)
        let coordinator = LookupCoordinator(
            store: DictionaryStore(dictionaryURL: dictionaryURL, wordpartsURL: wordpartsURL),
            systemDictionary: MissingSystemDictionary(),
            translator: FixedTranslator(),
            preferences: preferences
        )

        let state: LookupState = await withCheckedContinuation { continuation in
            var resumed = false
            coordinator.onState = { state in
                if case .loading = state { return }
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: state)
            }
            coordinator.submit(LookupRequest(text: "zzqxmorph", trigger: .hotkey, screen: nil))
        }

        guard case .result(_, let result) = state else {
            Issue.record("预期是翻译结果，实际 \(state)")
            return
        }
        #expect(result.source == "固定译文")
        #expect(result.segments.map(\.label) == ["zzqx", "morph"])
        #expect(result.origin == "合成")
    }
}

private struct MissingSystemDictionary: SystemDictionaryLooking {
    func lookup(_ word: String) -> Entry? { nil }
}

@MainActor
private struct FixedTranslator: Translating {
    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        TranslationResult(text: "固定译文", providerID: "fixed", providerName: "固定译文")
    }
}

func writeSQLite(_ url: URL, _ sql: String) throws {
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
        throw SQLiteTestError("无法创建 \(url.lastPathComponent)")
    }
    defer { sqlite3_close(db) }
    var error: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
        let message = error.map { String(cString: $0) } ?? "sqlite"
        sqlite3_free(error)
        throw SQLiteTestError(message)
    }
}

private struct SQLiteTestError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@Suite("词库大小写与屈折回归")
struct DictionaryLookupTests {

    @Test("英文候选按精确、词形、前缀和拼写容错排序")
    func bundledEnglishSuggestions() async throws {
        let store = DictionaryStore(dictionaryURL: repositoryResources.appendingPathComponent("dictionary.sqlite"),
                                    wordpartsURL: nil)
        #expect(try await store.suggestEnglish("APPLE").first?.word == "apple")
        #expect(try await store.suggestEnglish("abandoning").prefix(2).map(\.word) == ["abandon", "abandoning"])
        #expect(try await store.suggestEnglish("aplpe").first?.word == "apple")
        #expect(try await store.suggestEnglish("finbacks").prefix(2).map(\.word) == ["finback", "finbacks"])
        for input in ["appl", "aplpe", "aple", "appple", "applr"] {
            let matches = try await store.suggestEnglish(input)
            #expect(matches.contains { $0.word == "apple" && !$0.summary.isEmpty }, Comment(rawValue: input))
            #expect(matches.count <= 8)
            #expect(Set(matches.map(\.word)).count == matches.count)
        }
        #expect(try await store.suggestEnglish("xp").allSatisfy { $0.word.hasPrefix("xp") })
        #expect(try await store.suggestEnglish("apple pie").isEmpty)
    }

    @Test("完整词库保留英美拼写、专业词和单步屈折")
    func fullDictionary() async throws {
        let store = DictionaryStore(dictionaryURL: repositoryResources.appendingPathComponent("dictionary.sqlite"),
                                    wordpartsURL: repositoryResources.appendingPathComponent("wordparts.sqlite"))
        for (input, headword) in [("characterised", "characterise"), ("characterized", "characterize"),
                                  ("finbacks", "finback"), ("founded", "found"), ("roses", "rose"),
                                  ("foiled", "foiled"), ("walked", "walk"), ("finback", "finback"),
                                  ("characterises", "characterise"), ("characterising", "characterise"), ("cas", "cas")] {
            #expect(try store.lookup(input).get()?.word == headword, Comment(rawValue: input))
        }
        #expect(try store.lookup("finback").get()?.translation.contains("长须鲸") == true)
        #expect(try await store.searchChineseAsync("长须鲸").contains { $0.word == "finback" })
        #expect(store.readingHints(for: "foiled", excluding: "foiled").contains { $0.contains("挫败、阻止") })
        #expect(store.readingHints(for: "glasses", excluding: "glass").contains { $0.contains("眼镜") })
        #expect(store.readingHints(for: "flies", excluding: "fly").contains { $0.contains("裤子前面的开口") })
        #expect(store.morphology("walked")?.segments.map(\.label) == store.morphology("walk")?.segments.map(\.label))
    }

    @Test("随包词库按完整释义和义项顺序反查")
    func bundledChineseSearch() async throws {
        let dictionaryURL = repositoryResources.appendingPathComponent("dictionary.sqlite")
        let store = DictionaryStore(dictionaryURL: dictionaryURL, wordpartsURL: nil)
        let apples = try await store.searchChineseAsync("苹果")
        #expect(apples.first?.word == "apple")
        #expect(apples.first?.gloss == "苹果")
        #expect(apples.first?.summary == "n. 苹果, 家伙")
        #expect(apples.filter { $0.word == "apple" }.count == 1)
        #expect(apples.contains { $0.word == "applejack" })

        let alternatives = try await store.searchChineseAsync("放弃")
        #expect(alternatives.first?.word == "abandon")
        #expect(alternatives.count == 8)
        #expect(Set(alternatives.map(\.word)).count == alternatives.count)
        let missing = try await store.searchChineseAsync("这是一条未收录的测试关键词")
        #expect(missing.isEmpty)
    }

    @Test("地域标记不参与匹配，带标记的原义仍可反查")
    func chineseSearchIgnoresDialectLabels() async throws {
        let dictionaryURL = repositoryResources.appendingPathComponent("dictionary.sqlite")
        let store = DictionaryStore(dictionaryURL: dictionaryURL, wordpartsURL: nil)
        let firefighters = try await store.searchChineseAsync("消防队员")
        #expect(firefighters.contains { $0.word == "firefighter" && $0.gloss == "消防队员" })
        let dudes = try await store.searchChineseAsync("纨绔子弟")
        #expect(dudes.contains { $0.word == "dude" && $0.summary.contains("<美国、加拿大>") })
        let country = try await store.searchChineseAsync("加拿大")
        #expect(!country.contains { $0.word == "dude" })
    }

    @Test("旧词库可继续用英文查词")
    func legacyDictionaryAllowsEnglish() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let legacy = folder.appendingPathComponent("dictionary.sqlite")
        try FileManager.default.copyItem(at: repositoryResources.appendingPathComponent("dictionary.sqlite"), to: legacy)
        try writeSQLite(legacy, "DROP TABLE IF EXISTS zh_glosses")
        let store = DictionaryStore(dictionaryURL: legacy, wordpartsURL: nil)
        await #expect(throws: DictionaryError.schema("当前词库缺少中文索引")) {
            try await store.searchChineseAsync("苹果")
        }
        #expect(try store.lookup("abandoning").get()?.word == "abandon")
    }

    @Test("大写输入与错映射库都能查到正确词头")
    func uppercaseAndInflection() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("englishwords-lookup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let url = folder.appendingPathComponent("dictionary.sqlite")
        try writeSQLite(url, """
            CREATE TABLE words (
                word TEXT PRIMARY KEY, phonetic TEXT, translation TEXT,
                pos TEXT, tag TEXT
            );
            CREATE TABLE forms (form TEXT PRIMARY KEY, lemma TEXT);
            INSERT INTO words VALUES ('unbelievable', '', '难以置信的', 'adj.', '');
            INSERT INTO words VALUES ('found', '', '建立', 'v.', '');
            INSERT INTO forms VALUES ('founded', 'found');
            """)

        let store = DictionaryStore(dictionaryURL: url, wordpartsURL: nil)
        #expect(try store.lookup("UNBELIEVABLE").get()?.word == "unbelievable")
        #expect(try store.lookup("FOUNDED").get()?.word == "found")
        #expect(store.lemma(for: "Founded") == "found")
    }
}

@Test("随包真人录音全部可解码，多音词有成对的读法")
@MainActor
func bundledPronunciationDecodes() throws {
    let manifest = repositoryResources.appendingPathComponent("Pronunciations/manifest.json")
    let catalog = try AppResources.PronunciationCatalog(manifestURL: manifest)
    let index = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
    let recordings = try #require(index["recordings"] as? [String: Any])
    #expect(recordings.count == 1101)
    for word in recordings.keys {
        let url = try #require(catalog.url(for: word))
        do {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 256))
            try file.read(into: buffer)
            #expect(buffer.frameLength > 0, Comment(rawValue: word))
        } catch {
            Issue.record("无法解码 \(word): \(error)")
        }
    }

    let ambiguous = try #require(index["ambiguousWords"] as? [String])
    #expect(Set(ambiguous) == Set(catalog.readings.keys))
    for word in ambiguous {
        #expect(catalog.url(for: word) == nil)
        #expect(Set(catalog.readings[word, default: []].map(\.ipa)).count == 2)
    }
}

@Test("Wikimedia 只请求合法英语单词并保留署名地址")
func commonsPronunciationURLs() {
    let urls = PronunciationAudio.urls(for: "HELLO")
    #expect(urls?.audio.absoluteString == "https://upload.wikimedia.org/wikipedia/commons/transcoded/5/52/En-us-hello.ogg/En-us-hello.ogg.mp3")
    #expect(urls?.credit.absoluteString == "https://commons.wikimedia.org/wiki/File:En-us-hello.ogg")
    #expect(PronunciationAudio.urls(for: "don’t")?.audio == PronunciationAudio.urls(for: "don't")?.audio)
    #expect(PronunciationAudio.urls(for: "naïve") == nil)
    #expect(PronunciationAudio.playbackKey("naïve") == "naïve")
    for input in ["walk here", "apple/../../private", "foo@example.com", "a?key=secret", "长须鲸"] {
        #expect(PronunciationAudio.urls(for: input) == nil)
    }
}

@Test("损坏录音和缺音均可回退系统英语，切换或同词再点可停止")
@MainActor
func pronunciationFallback() throws {
    guard ProcessInfo.processInfo.environment["EW_TEST_AUDIO_OUTPUT"] == "1" else { return }
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let defaultsName = "Englishwords.Tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: defaultsName))
    defaults.set(false, forKey: "pronunciation.online")
    defer {
        defaults.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: folder)
    }
    let catalogURL = repositoryResources.appendingPathComponent("Pronunciations/manifest.json")
    let speaker = Speaker(catalog: try AppResources.PronunciationCatalog(manifestURL: catalogURL), defaults: defaults,
                          audio: PronunciationAudio(directory: folder.appendingPathComponent("cache")))
    defer { speaker.stop() }
    speaker.speak("apple")
    #expect(speaker.source == .bundled)
    speaker.speak("walked")
    #expect(speaker.source == .system)
    #expect(speaker.playingWord == "walked")
    speaker.speak("walked")
    #expect(speaker.playingWord == nil)
    speaker.speak("finback")
    #expect(speaker.source == .system)
    let panelOwner = UUID()
    speaker.stop(owner: panelOwner)
    #expect(speaker.isPlaying("finback"))
    speaker.speak("finback", owner: panelOwner)
    #expect(speaker.isPlaying("finback", owner: panelOwner))
    speaker.stop(owner: panelOwner)
    #expect(speaker.playingWord == nil)
    let read = speaker.readings(for: "read")
    try #require(read.count == 2)
    speaker.speak("read", reading: read[0])
    #expect(speaker.activeIPA == "ɹiːd")
    speaker.speak("read", reading: read[1])
    #expect(speaker.activeIPA == "ɹɛd")
    speaker.speak("read", reading: read[1])
    #expect(speaker.playingWord == nil)

    if let remoteFile = ProcessInfo.processInfo.environment["EW_TEST_COMMONS_MP3"] {
        let remote = try Data(contentsOf: URL(fileURLWithPath: remoteFile))
        let audio = PronunciationAudio(directory: folder.appendingPathComponent("cache"))
        audio.save(remote, for: "walked")
        speaker.speak("walked")
        #expect(speaker.source == .commons)
        #expect(speaker.status(for: "walked")?.credit?.host == "commons.wikimedia.org")
        #expect(speaker.clearCache())
        #expect(audio.cached("walked") == nil)
    }

    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let brokenManifest = folder.appendingPathComponent("manifest.json")
    try FileManager.default.copyItem(at: catalogURL, to: brokenManifest)
    try Data("invalid recording".utf8).write(to: folder.appendingPathComponent("apple.m4a"))
    let brokenSpeaker = Speaker(catalog: try AppResources.PronunciationCatalog(manifestURL: brokenManifest),
                               defaults: defaults, audio: PronunciationAudio(directory: folder))
    brokenSpeaker.speak("apple")
    #expect(brokenSpeaker.source == .system)
    brokenSpeaker.stop()
}

@Test("手动搜索保留原文，方向键确认候选")
@MainActor
func manualSearchKeyboardSubmission() async throws {
    _ = NSApplication.shared
    let store = DictionaryStore(dictionaryURL: repositoryResources.appendingPathComponent("dictionary.sqlite"),
                                wordpartsURL: nil)
    var submitted: [String] = []
    let controller = ManualSearchWindow(builtinSearchEnabled: { true },
                                        suggestEnglish: { try await store.suggestEnglish($0) },
                                        searchChinese: { try await store.searchChineseAsync($0) },
                                        submit: { word, _ in submitted.append(word) })
    let content = try #require(controller.window?.contentView)
    let input = try #require(controller.window?.initialFirstResponder as? NSTextField)
    let scroll = try #require(content.subviews.compactMap { $0 as? NSScrollView }.first)
    let table = try #require(scroll.documentView as? NSTableView)
    let editor = NSTextView()

    func type(_ text: String) {
        editor.string = text
        input.stringValue = text
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: input))
    }

    func waitForSuggestions() async throws {
        for _ in 0..<100 where table.numberOfRows == 0 {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(table.numberOfRows > 0)
    }

    type("appl")
    type("aplpe")
    try await waitForSuggestions()
    #expect(table.selectedRow == -1)
    #expect(controller.control(input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    #expect(submitted == ["aplpe"])

    type("aplpe")
    try await waitForSuggestions()
    #expect(controller.control(input, textView: editor, doCommandBy: #selector(NSResponder.moveDown(_:))))
    #expect(controller.control(input, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
    #expect(submitted == ["aplpe", "apple"])

    type("appl")
    #expect(controller.control(input, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
    #expect(submitted.count == 2)
}

@Suite("文本分类边界")
struct TextFilterEdgeTests {

    @Test("带数字或空格的文本按短句处理")
    func numbersStayInSentence() {
        #expect(sentence(from: "50% off") == "50% off")
        #expect(sentence(from: "Chapter 3") == "Chapter 3")
    }

    @Test("中文标点包裹、单复数括号与 NFD 组合音标仍算单词")
    func punctuationAndPluralNotation() {
        #expect(word(from: "「serendipity」") == "serendipity")
        #expect(word(from: "item(s)") == "item")
        #expect(word(from: "nai\u{0308}ve") == "nai\u{0308}ve")
    }
}

@Suite("响应清洗")
struct ProviderCleanTests {

    @Test("剥离 think 段与引号")
    func removesThinkBlock() {
        #expect(OpenAICompatProvider.clean("<think>internal</think>\n“难以置信的”") == "难以置信的")
    }

    @Test("普通文本原样返回")
    func keepsPlainText() {
        #expect(OpenAICompatProvider.clean("  hello  ") == "hello")
    }

    @Test("译文内部引号不被当作外包装删掉")
    func keepsInnerQuotes() {
        #expect(OpenAICompatProvider.clean("“苹果”和“橘子”") == "“苹果”和“橘子”")
    }

    @Test("系统词典去掉重复词头")
    func removesSystemDictionaryHeadword() {
        let raw = "hello\nBrE həˈləʊ\nA. noun 问候"
        #expect(SystemDictionaryBridge.clean(raw, headword: "hello") == "BrE həˈləʊ\nA. noun 问候")
    }
}

@Suite("查词与翻译回归")
@MainActor
struct LookupRegressionTests {
    private let request = TranslationRequest(text: "hello", source: "en", target: "zh-Hans")

    @Test("代码候选不进入查词，但普通英文保留",
          arguments: ["const token = \"example\";", "foo(bar)", "print(123)"])
    func filtersCode(_ code: String) {
        guard case .rejected(.code) = TextFilter.classify(code) else {
            Issue.record("代码候选未被过滤")
            return
        }
        #expect(sentence(from: "Try again (if needed).") != nil)
        #expect(word(from: "don't") == "don't")
        #expect(word(from: "well-known") == "well-known")
    }

    @Test("超时先于不响应取消的底层任务返回")
    func timesOutBeforeUnderlyingTaskFinishes() async {
        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        // detached 模拟无需等待调用方取消的框架请求。
        let underlying = Task.detached {
            var iterator = release.makeAsyncIterator()
            _ = await iterator.next()
            return "late"
        }
        // 安全阀使旧实现也能结束，随后下方断言会抓到回归。
        var releasedBySafetyTimer = false
        let safetyTimer = Task {
            guard (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            releasedBySafetyTimer = true
            continuation.finish()
        }
        defer { safetyTimer.cancel() }

        do {
            _ = try await withTimeout(0.05) { await underlying.value }
            Issue.record("预期超时")
        } catch TranslationError.timedOut {
            #expect(!releasedBySafetyTimer)
        } catch {
            Issue.record("意外错误：\(error)")
        }
    }

    @Test("本地失败按配置降级，取消不发联网请求",
          arguments: ["fallback", "disabled", "missing", "cancelled"])
    func fallbackUsesCurrentConfiguration(_ scenario: String) async {
        let name = "io.github.shenziggy0.notchword.tests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = Preferences(defaults: defaults)
        preferences.onlineEnabled = scenario != "disabled"

        let local = StubProvider {
            if scenario == "cancelled" { throw URLError(.cancelled) }
            throw CocoaError(.fileReadUnknown)
        }
        var onlineCalls = 0
        let online = StubProvider {
            onlineCalls += 1
            return TranslationResult(text: "你好", providerID: "stub", providerName: "测试服务")
        }
        let translator = TranslationCoordinator(preferences: preferences, apple: local) {
            scenario == "missing" ? nil : online
        }

        do {
            let result = try await translator.translate(request)
            #expect(scenario == "fallback")
            #expect(result.text == "你好")
        } catch TranslationError.configurationMissing {
            #expect(scenario == "missing")
        } catch TranslationError.cancelled {
            #expect(scenario == "cancelled")
        } catch is CocoaError {
            #expect(scenario == "disabled")
        } catch {
            Issue.record("意外错误：\(error)")
        }
        #expect(onlineCalls == (scenario == "fallback" ? 1 : 0))
    }

    @Test("被动拒绝不会中止译文，缺语言包显示真实原因")
    func passiveRejectionKeepsCurrentLookup() async throws {
        let (finish, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { continuation.finish() }
        let (states, stateFeed) = AsyncStream<LookupState>.makeStream()
        defer { stateFeed.finish() }
        let coordinator = LookupCoordinator(
            store: DictionaryStore(dictionaryURL: nil, wordpartsURL: nil),
            systemDictionary: MissingSystemDictionary(),
            translator: StubProvider {
                var input = finish.makeAsyncIterator()
                _ = await input.next()
                throw TranslationError.languagePackRequired
            },
            preferences: .shared
        )
        coordinator.onState = { stateFeed.yield($0) }
        defer { coordinator.cancel() }

        #expect(coordinator.submit(LookupRequest(text: "hello", trigger: .translate, screen: nil, mode: .translate)))
        #expect(!coordinator.submit(LookupRequest(text: "https://example.com", trigger: .selection, screen: nil)))
        continuation.yield(())
        try await withTimeout(1) {
            var output = states.makeAsyncIterator()
            guard case .loading? = await output.next(),
                  case .languagePackRequired(_, let message)? = await output.next() else {
                Issue.record("预期加载后进入可打开翻译设置的缺语言包状态")
                return
            }
            #expect(message.contains("下载语言包"))
        }
    }

    @Test("空白保存保留既有密钥")
    func emptySavePreservesKey() throws {
        let account = "test-\(UUID())"
        defer { SecretStore.delete(account: account) }
        try SecretStore.save("isolated-test-key", account: account).get()

        for value in ["", "  \n"] {
            guard case .failure(.emptyValue) = SecretStore.save(value, account: account) else {
                Issue.record("空白保存应失败")
                return
            }
            #expect(SecretStore.read(account: account) == "isolated-test-key")
        }

        try SecretStore.delete(account: account).get()
        #expect(SecretStore.read(account: account) == nil)
    }
}

@MainActor
private struct StubProvider: TranslationProviding, Translating {
    let id = "stub"
    let displayName = "测试服务"
    let operation: () async throws -> TranslationResult

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await operation()
    }
}
