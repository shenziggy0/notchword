import Combine
import Foundation

/// 搜索框的一次输入及其候选。所有刷新和提交都在主线程串行处理。
@MainActor
final class ManualSearchSession {
    typealias Candidate = DictionaryStore.EnglishSuggestion
    private let preferences: Preferences?
    private let builtinEnabled: () -> Bool
    private let english: (String) async throws -> [Candidate]
    private let chinese: (String) async throws -> [ChineseWordMatch]
    private var observation: AnyCancellable?
    private var revision: UInt64
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?
    private var input = ""
    private var chineseKeyword: String?
    private var requiresReselection = false

    private(set) var rows: [Candidate] = []
    private(set) var selectedRow = -1
    private(set) var prefix: String?
    private(set) var message = ""
    var onUpdate: (() -> Void)?

    init(preferences: Preferences?, builtinEnabled: @escaping () -> Bool,
         english: @escaping (String) async throws -> [Candidate],
         chinese: @escaping (String) async throws -> [ChineseWordMatch]) {
        self.preferences = preferences
        self.builtinEnabled = builtinEnabled
        self.english = english
        self.chinese = chinese
        revision = preferences?.dictionaryRevision ?? 0
        let changes = preferences?.dictionaryChanges ?? Preferences.standardDictionaryChanges
        observation = changes.sink { [weak self] in
            self?.refreshSources()
        }
    }

    deinit { task?.cancel() }

    private func invalidate() {
        generation &+= 1
        task?.cancel()
        task = nil
        rows = []
        selectedRow = -1
        prefix = nil
        message = ""
    }

    func reset() {
        invalidate()
        input = ""
        chineseKeyword = nil
        requiresReselection = false
        revision = preferences?.dictionaryRevision ?? 0
    }

    func edit(_ text: String, composing: Bool = false) {
        reset()
        guard !composing else { onUpdate?(); return }
        input = text
        refresh()
    }

    /// 设置变更时立即丢弃行和选区。恢复焦点、回车和异步完成时也检查同一版本。
    @discardableResult
    func refreshIfNeeded() -> Bool {
        guard let preferences, revision != preferences.dictionaryRevision else { return false }
        refreshSources()
        return true
    }

    private func refreshSources() {
        if let preferences {
            guard preferences.dictionaryRevision != revision else { return }
            revision = preferences.dictionaryRevision
        }
        guard !input.isEmpty else { return }
        // 不能让对已失效候选的回车变成对输入原文的翻译请求。
        requiresReselection = requiresReselection || !rows.isEmpty || task != nil
        invalidate()
        refresh()
    }

    private func refresh() {
        let keyword = chineseKeyword
        let key = DictionaryStore.englishSuggestionKey(input)
        if keyword != nil {
            guard builtinEnabled() else {
                message = "请启用内置词库以使用中文搜词"
                onUpdate?()
                return
            }
        } else if key == nil || (key?.contains(" ") == false && !builtinEnabled()) {
            message = requiresReselection ? "词典已变更，请编辑后重新查询。" : ""
            onUpdate?()
            return
        }
        message = requiresReselection ? "词典已变更，正在刷新候选…" : (keyword == nil ? "" : "搜索中…")
        let token = generation
        task = Task { [weak self, english, chinese] in
            do {
                let matches: [Candidate]
                try Task.checkCancellation()
                if let keyword {
                    matches = try await chinese(keyword).map { Candidate(word: $0.word, summary: $0.summary) }
                } else if let key {
                    try await Task.sleep(for: .milliseconds(100))
                    matches = try await english(key)
                } else { return }
                guard let self, !Task.isCancelled, self.generation == token, !self.refreshIfNeeded() else { return }
                self.task = nil
                self.rows = matches
                self.prefix = key
                if self.requiresReselection {
                    self.message = matches.isEmpty ? "词典已变更，没有匹配项。请编辑后重新查询。" : "词典已变更，请重新选择候选或编辑原文。"
                } else {
                    self.message = keyword != nil && matches.isEmpty ? "未找到匹配词" : ""
                    if keyword != nil && !matches.isEmpty { self.selectedRow = 0 }
                }
                self.onUpdate?()
            } catch {
                guard let self, !Task.isCancelled, self.generation == token, !self.refreshIfNeeded() else { return }
                self.task = nil
                self.message = self.requiresReselection ? "刷新失败，请编辑后重新查询。" :
                    (keyword == nil ? "英文建议暂不可用，仍可查询原文。" : error.localizedDescription)
                self.onUpdate?()
            }
        }
        onUpdate?()
    }

    func select(_ index: Int) {
        guard !refreshIfNeeded(), !rows.isEmpty else { return }
        selectedRow = min(max(index, 0), rows.count - 1)
    }

    /// 只有明确的新选择或正常的原文查询才交给查词器。点击过期行不得回退到原文。
    func submission(for text: String, clickedRow: Int? = nil) -> String? {
        guard !refreshIfNeeded(), input == text else { return nil }
        let index = clickedRow ?? selectedRow
        if rows.indices.contains(index) {
            guard prefix?.contains(" ") == true || builtinEnabled() else { return nil }
            return rows[index].word
        }
        guard clickedRow == nil, !requiresReselection else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if ArticleDocument.matches(trimmed) { return trimmed }
        switch TextFilter.classifyChineseSearch(trimmed) {
        case .other:
            return trimmed
        case .mixed:
            message = "请输入连续的中文关键词"
        case .keyword:
            guard task == nil else { return nil }
            if trimmed.count <= TextFilter.maxSentenceLength {
                chineseKeyword = trimmed
                refresh()
                return nil
            }
            message = RejectReason.tooLong.message
        }
        onUpdate?()
        return nil
    }
}
