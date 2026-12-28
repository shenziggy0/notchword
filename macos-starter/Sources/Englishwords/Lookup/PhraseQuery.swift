import Foundation
import NaturalLanguage

/// 整段匹配才生成短语卡，避免从一句话里擅自截取一个搭配。
struct PhraseQuery {
    let text: String
    let key: String
    private let context: LookupContext
    private let selected: Substring

    /// 前缀和整条查询允许相同的字母、数字和连接符。末尾空格表示还要补全下一个词。
    static func searchKey(_ input: Substring, isPrefix: Bool) -> String? {
        guard input.count <= TextFilter.maxSentenceLength, !input.contains(where: \.isNewline),
              !TextFilter.containsUnsupportedScript(input) else { return nil }
        let parts = input.split(whereSeparator: \.isWhitespace)
        let trailingSpace = isPrefix && input.last?.isWhitespace == true
        guard !parts.isEmpty, parts.count >= 2 || trailingSpace,
              parts.allSatisfy({ $0.allSatisfy { $0.isLetter || $0.isNumber || "-’'".contains($0) } }) else { return nil }
        return TextFilter.dictionaryKey(parts.joined(separator: " ")) + (trailingSpace ? " " : "")
    }

    /// 外部词典的索引可能含混合语种、换行或长文章，只展示可按原文提交的短语。
    static func candidate(_ form: String) -> PhraseQuery? {
        guard !ArticleDocument.matches(form),
              case .sentence(let text) = TextFilter.classify(form) else { return nil }
        return PhraseQuery(text)
    }

    init?(_ text: String) {
        guard text.count <= TextFilter.maxSentenceLength, !text.contains(where: \.isNewline) else { return nil }
        let context = LookupContext(sentence: text, range: NSRange(text.startIndex..., in: text))
        // 直接查询按字符数分流。原句收藏的 800 UTF-16 单元限制不能决定是否允许联网。
        guard let range = Range(context.range, in: text),
              let key = Self.searchKey(text[range], isPrefix: false) else { return nil }
        self.text = text
        self.key = key
        self.selected = text[range]
        self.context = context
    }

    /// 没有词典证据时，保留带结束标点、主谓结构和较长文本原有的整句翻译行为。
    var canUseLocalCard: Bool {
        let parts = key.split(separator: " ")
        // 结束标点可能位于一层或多层引号、括号内。检查词组之后全部被剥离的字符。
        guard parts.count <= 6,
              !text[selected.endIndex...].contains(where: { ".!?。！？…".contains($0) }),
              !["i", "we", "you", "he", "she", "they", "it"].contains(parts[0]),
              parts.allSatisfy({ $0.contains(where: \.isLetter) }) else { return false }
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = key
        tagger.setLanguage(.english, range: key.startIndex..<key.endIndex)
        let tags: [NLTag?] = tagger.tags(in: key.startIndex..<key.endIndex, unit: .word, scheme: .lexicalClass,
                                         options: [.omitWhitespace, .omitPunctuation]).map(\.0).filter { $0 != .adverb }
        // 显式循环：CI 的 Swift 6.2 对 zip + 闭包的类型推导会超时。
        var previous: NLTag?
        for tag in tags {
            if (previous == .noun || previous == .pronoun), tag == .verb {
                return false
            }
            previous = tag
        }
        return true
    }

    func card(_ entry: Entry, notes: [String]) -> LookupResult {
        var result = LookupResult.word(input: text, entry: entry, morphology: nil,
                                       note: notes.isEmpty ? nil : notes.joined(separator: "\n"))
        result.phraseMatch = PhraseMatch(text: String(selected), canonical: entry.word,
                                         gloss: entry.translation, context: context)
        return result
    }
}
