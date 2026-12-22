import AppKit
import NaturalLanguage

enum LookupTrigger: String, Sendable {
    case hotkey
    /// `⌥T`：跳过词典，直接把选中的内容送去翻译。
    case translate
    case menu
    case clipboard
    case hover
    case selection
    case region
    case notebook
    case subtitle
    case example
    case manualSearch

    var label: String {
        switch self {
        case .hotkey:    return "快捷键"
        case .translate: return "翻译快捷键"
        case .menu:      return "菜单栏"
        case .clipboard: return "剪贴板"
        case .hover:     return "悬停取词"
        case .selection: return "划词取词"
        case .region:    return "区域取词"
        case .notebook:  return "笔记本"
        case .example:   return "欢迎示例"
        case .subtitle:  return "字幕"
        case .manualSearch: return "手动搜索"
        }
    }

    /// 被动入口（悬停 / 划词）失败时不打扰用户。
    var isPassive: Bool {
        self == .hover || self == .selection
    }
}

enum LookupMode {
    /// 内置词库 → 系统词典 → 翻译
    case lookup
    /// 跳过词典，直接翻译（⌥T）
    case translate
}

struct LookupContext: Sendable {
    let sentence: String
    let range: NSRange
    let video: VideoBookmark?

    init(sentence: String, range: NSRange, video: VideoBookmark? = nil) {
        self.sentence = sentence
        self.video = video
        guard let slice = Range(range, in: sentence) else {
            self.range = NSRange(location: 0, length: 0)
            return
        }
        let trim = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        let selection = sentence[slice]
        var first = selection.startIndex
        var last = selection.endIndex
        while first < last && selection[first].unicodeScalars.allSatisfy(trim.contains) {
            first = selection.index(after: first)
        }
        while last > first {
            let previous = selection.index(before: last)
            guard selection[previous].unicodeScalars.allSatisfy(trim.contains) else { break }
            last = previous
        }
        self.range = NSRange(first..<last, in: sentence)
    }

    var selected: String? {
        guard sentence.utf16.count <= 800, range.length > 0,
              let slice = Range(range, in: sentence) else { return nil }
        return String(sentence[slice])
    }

    static func sentence(in text: String, selection: NSRange,
                         beginsAtBoundary: Bool = true, endsAtBoundary: Bool = true) -> LookupContext? {
        guard selection.length > 0, let slice = Range(selection, in: text) else { return nil }
        // 只在当前行分句。保留 Mr.、p.m. 和小数中的点，并沿用 AX 截取窗口的边界保护。
        let lineStart = text[..<slice.lowerBound].lastIndex(where: \.isNewline).map { text.index(after: $0) } ?? text.startIndex
        let lineEnd = text[slice.upperBound...].firstIndex(where: \.isNewline) ?? text.endIndex
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.setLanguage(.english)
        tokenizer.string = text
        let token = tokenizer.tokenRange(at: slice.lowerBound)
        var start = max(lineStart, token.lowerBound)
        var end = min(lineEnd, token.upperBound)
        while start < slice.lowerBound && text[start].isWhitespace { start = text.index(after: start) }
        while end > slice.upperBound && text[text.index(before: end)].isWhitespace { end = text.index(before: end) }
        guard start <= slice.lowerBound, end >= slice.upperBound,
              beginsAtBoundary || start > text.startIndex,
              endsAtBoundary || end < text.endIndex || ".!?。！？".contains(text[text.index(before: end)]) else { return nil }
        let sentence = String(text[start..<end])
        let offset = text[start..<slice.lowerBound].utf16.count
        let context = LookupContext(sentence: sentence, range: NSRange(location: offset, length: selection.length))
        return context.selected == nil ? nil : context
    }

    private static let word = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])[A-Za-z]+(?![A-Za-z0-9_])"#)

    /// 构建脚本限制词组最多六词。只检查覆盖整个选区的窗口，从长到短，最多 20 个。
    var phraseCandidates: [(key: String, range: NSRange)] {
        guard selected != nil else { return [] }
        let source = sentence as NSString
        let words = Self.word.matches(in: sentence, range: NSRange(location: 0, length: source.length))
        guard let anchor = words.firstIndex(where: { NSLocationInRange(range.location, $0.range) }) else { return [] }
        var candidates: [(String, NSRange)] = []
        for size in stride(from: min(6, words.count), through: 2, by: -1) {
            for start in max(0, anchor - size + 1)...min(anchor, words.count - size) {
                let span = NSUnionRange(words[start].range, words[start + size - 1].range)
                guard NSMaxRange(span) >= NSMaxRange(range) else { continue }
                let parts = source.substring(with: span).split(whereSeparator: \.isWhitespace)
                // 标点、数字等不能被跳过，例如 “give, up” 不能当作 “give up”。
                guard parts.count == size else { continue }
                candidates.append((parts.joined(separator: " ").lowercased(), span))
            }
        }
        return candidates
    }
}

struct PhraseMatch: Sendable {
    let text: String
    let canonical: String
    let gloss: String
    let context: LookupContext

    var display: String { "\(text) · \(gloss)" }
}

struct VideoBookmark: Sendable {
    let reference: String
    let seconds: Double
}

struct LookupRequest {
    let text: String
    let trigger: LookupTrigger
    let screen: NSScreen?
    var mode: LookupMode = .lookup
    /// 入口处的说明，例如「未授权辅助功能，已改用剪贴板」。
    var note: String?
    var context: LookupContext?
    var previous: String?
}

/// 面板要展示的一次查询结果，与词典内部模型解耦。
struct LookupResult {
    let input: String              // 规范化后的输入词，或短句原文
    let kind: TextKind
    let title: String              // 词头；短句为空
    let phonetic: String
    let pos: String
    let tags: [String]
    var body: String               // 释义或译文
    var originalText: String?      // 短句原文或本地补译前的系统词典释义
    let segments: [Segment]
    let origin: String
    let source: String             // 内置词库 / 系统词典 / Apple 本地翻译 / 联网翻译
    var note: String?              // 降级说明，例如内置库读取失败

    var readings: [String] = []
    // 直接查短语已有独立词卡。仅在查单词时额外展示命中的搭配。
    var phrase: String? { title == phraseMatch?.canonical ? nil : phraseMatch?.display }
    var phraseMatch: PhraseMatch? = nil

    var notebookEntry: Entry? {
        guard let word = notebookWord else { return nil }
        return Entry(word: word, phonetic: phonetic, translation: body, dictionary: source)
    }

    var notebookWord: String? {
        guard kind == .word else { return nil }
        if let phraseMatch, title == phraseMatch.canonical { return title }
        // 已命中的缩写不能再当所有格剥去 's。其他词仍沿用原来的大小写和撇号规范。
        let headword = title.lowercased()
        if headword.hasSuffix("'s") || headword.hasSuffix("’s") { return headword }
        let word = TextFilter.normalizeWord(title.isEmpty ? input : title)
        return word.isEmpty ? nil : word
    }

    static func word(input: String, entry: Entry, morphology: Morphology?, note: String?) -> LookupResult {
        LookupResult(
            input: input,
            kind: .word,
            title: entry.word,
            phonetic: entry.phonetic,
            pos: entry.pos,
            tags: entry.tags,
            body: entry.translation,
            originalText: nil,
            segments: morphology?.segments ?? [],
            origin: morphology?.origin ?? "",
            source: entry.dictionary,
            note: note
        )
    }

    static func translated(text: String,
                           kind: TextKind,
                           translation: String,
                           provider: String,
                           morphology: Morphology? = nil) -> LookupResult {
        LookupResult(
            input: text,
            kind: kind,
            title: kind == .word ? text : "",
            phonetic: "",
            pos: "",
            tags: [],
            body: translation,
            originalText: kind == .sentence ? text : nil,
            segments: morphology?.segments ?? [],
            origin: morphology?.origin ?? "",
            source: provider,
            note: nil
        )
    }
}

enum LookupState {
    case loading(LookupRequest)
    case result(LookupRequest, LookupResult)
    case miss(LookupRequest)
    case failure(LookupRequest, String)
    case languagePackRequired(LookupRequest, String)

    static func failure(_ request: LookupRequest, error: Error, note: String? = nil) -> LookupState {
        let needsLanguagePack = (error as? TranslationError).map {
            if case .languagePackRequired = $0 { return true }
            return false
        } ?? false
        let message = needsLanguagePack
            ? "本地翻译需要先下载语言包。"
            : error.localizedDescription
        let detail = [message, note].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        return needsLanguagePack ? .languagePackRequired(request, detail) : .failure(request, detail)
    }

    var request: LookupRequest {
        switch self {
        case .loading(let request), .result(let request, _), .miss(let request), .failure(let request, _),
             .languagePackRequired(let request, _):
            return request
        }
    }
}
