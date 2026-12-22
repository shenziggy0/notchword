import Foundation

/// 每次只处理一篇文章。原文保留在窗口内，不写入历史、翻译缓存或联网服务。
@MainActor
final class ArticleDocument: ObservableObject {
    enum Phase: Equatable {
        case editing, translating, complete, cancelled, failed(String)
    }

    enum OpenResult {
        case loaded, unchanged, needsConfirmation
    }

    @Published var text = ""
    @Published private(set) var paragraphs: [String] = []
    @Published private(set) var translations: [String] = []
    @Published private(set) var phase = Phase.editing
    private let local: any TranslationProviding
    private var task: Task<Void, Never>?
    private var target = "zh-Hans"

    init(local: (any TranslationProviding)? = nil) {
        self.local = local ?? AppleTranslate()
    }

    nonisolated static func matches(_ raw: String) -> Bool {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.contains(where: \.isNewline) || text.count > TextFilter.maxSentenceLength else { return false }
        return TextFilter.containsLatinLetter(text)
    }

    /// 按换行保留段落。单段特别长时在句末或词间切分，所有分片均归回同一个原文段。
    nonisolated static func chunks(_ paragraph: String) -> [Substring] {
        var rest = paragraph[...]
        var result: [Substring] = []
        while let limit = rest.index(rest.startIndex, offsetBy: 800, limitedBy: rest.endIndex),
              limit < rest.endIndex {
            let prefix = rest[..<limit]
            // 小数点、版本号中的点不作为句末。实在没有词界时保留硬切位置，不补空格。
            let sentenceEnd = prefix.indices.last { i in
                ".!?。！？".contains(prefix[i]) && rest[rest.index(after: i)].isWhitespace
            }
            let boundary = sentenceEnd ?? prefix.lastIndex(where: \.isWhitespace)
            let end = boundary.map { rest.index(after: $0) } ?? limit
            result.append(rest[..<end])
            rest = rest[end...]
        }
        if !rest.isEmpty { result.append(rest) }
        return result
    }

    private func translateParagraph(_ paragraph: String) async throws -> String {
        var result = ""
        for chunk in Self.chunks(paragraph) {
            try Task.checkCancellation()
            guard TextFilter.containsLatinLetter(chunk),
                  let start = chunk.firstIndex(where: { !$0.isWhitespace }),
                  let last = chunk.lastIndex(where: { !$0.isWhitespace }) else {
                result += chunk
                continue
            }
            // 服务可能裁掉首尾空白。只翻译正文，拼接时原样保留边界字符。
            let end = chunk.index(after: last)
            let request = TranslationRequest(text: String(chunk[start..<end]), source: "en",
                                             target: target, localOnly: true)
            result += chunk[..<start]
            result += try await local.translate(request).text
            result += chunk[end...]
        }
        return result
    }

    /// 先判定能否替换，再取消任务或清空译文。仅唤回窗口和重复查询保留现状。
    @discardableResult
    func load(_ text: String, target: String, translate: Bool, replacingCurrent: Bool = false) -> OpenResult {
        if !self.text.isEmpty {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unchanged }
            if self.text != text {
                guard replacingCurrent else { return .needsConfirmation }
            } else if self.target == target {
                return .unchanged
            }
        }
        edit()
        self.text = text
        self.target = target
        if translate { start() }
        return .loaded
    }

    func close() {
        edit()
        text = ""
    }

    func edit() {
        cancel()
        phase = .editing
        translations = []
        paragraphs = []
    }

    func cancel() {
        task?.cancel()
        task = nil
        if phase == .translating { phase = .cancelled }
    }

    func start() {
        guard phase != .translating else { return }
        if phase == .editing {
            paragraphs = text.split(whereSeparator: \.isNewline).map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            translations = []
        }
        guard !paragraphs.isEmpty else { return }
        phase = .translating
        task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                for paragraph in paragraphs.dropFirst(translations.count) {
                    let translated = try await translateParagraph(paragraph)
                    try Task.checkCancellation()
                    translations.append(translated)
                }
                phase = .complete
            } catch {
                // 编辑、新文章和关闭会主动取消旧任务，迟到的结果不能改写新窗口。
                guard !Task.isCancelled else { return }
                phase = TranslationError.isCancellation(error) ? .cancelled : .failed(error.localizedDescription)
            }
            task = nil
        }
    }
}
