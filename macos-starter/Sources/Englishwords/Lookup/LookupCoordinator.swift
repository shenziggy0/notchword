import AppKit
import Combine

/// 查询编排。所有入口（热键、菜单、剪贴板、悬停、划词）都提交到这里。
///
/// 单词按启用的词典顺序查找，系统英文释义可本地补译。全部未命中时翻译单词。
/// 每次提交带递增标识，只有最新请求可以更新 UI。
@MainActor
final class LookupCoordinator {

    private let store: DictionaryStore
    private let systemDictionary: any SystemDictionaryLooking
    private let translator: any Translating
    private let preferences: Preferences
    private let starDictionaries: StarDictLibrary

    var onState: ((LookupState) -> Void)?
    var onArticle: ((String) -> Void)?

    private var generation = 0
    private var task: Task<Void, Never>?
    private var manualSourceObservation: AnyCancellable?

    init(store: DictionaryStore,
         systemDictionary: any SystemDictionaryLooking,
         translator: any Translating,
         preferences: Preferences,
         starDictionaries: StarDictLibrary = .shared) {
        self.store = store
        self.systemDictionary = systemDictionary
        self.translator = translator
        self.preferences = preferences
        self.starDictionaries = starDictionaries
    }

    @discardableResult
    func submit(_ request: LookupRequest) -> Bool {
        // 被动入口先按换行判定，不依赖语种或组合字符。必须早于 cancel 和 loading。
        if request.trigger.isPassive, request.text.contains(where: \.isNewline) {
            return false
        }
        // 主动文章也不能落入可能联网的普通翻译。
        if ArticleDocument.matches(request.text) {
            guard !request.trigger.isPassive, let onArticle else { return false }
            cancel()
            onArticle(request.text)
            return true
        }
        let classification = TextFilter.classify(request.text)
        if case .rejected = classification, request.trigger.isPassive { return false }

        cancel()
        let currentGeneration = generation

        if case .rejected(let reason) = classification {
            if request.trigger == .region, case .empty = reason {
                onState?(.failure(request, "未识别到文字"))
                return true
            }
            let message = request.note.map { reason.message + "\n" + $0 } ?? reason.message
            onState?(.failure(request, message))
            return true
        }

        // 回车关闭搜索窗后，异步查词仍可能遇到词典切换。旧选择不能按新配置翻译。
        if request.trigger == .manualSearch, request.mode == .lookup {
            manualSourceObservation = preferences.dictionaryChanges.sink { [weak self] in
                guard let self, currentGeneration == self.generation else { return }
                self.cancel()
                self.onState?(.failure(request, "词典已变更，请重新查询。"))
            }
        }
        onState?(.loading(request))
        guard currentGeneration == generation else { return true }

        task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                let state = try await self.resolve(request, classification: classification)
                guard !Task.isCancelled, currentGeneration == self.generation else { return }
                self.task = nil
                self.manualSourceObservation = nil
                self.onState?(state)
            } catch {
                // 取消不显示为查询失败；其他错误必须落地，避免面板永久停在 loading。
                guard !Task.isCancelled, currentGeneration == self.generation else { return }
                self.task = nil
                self.manualSourceObservation = nil
                self.onState?(.failure(request, error: error))
            }
        }
        return true
    }

    /// 关闭入口或重开面板时调用：丢弃在途任务，不展示错误。
    func cancel() {
        manualSourceObservation = nil
        task?.cancel()
        task = nil
        generation &+= 1
    }

    // MARK: - 流程

    private func resolve(_ request: LookupRequest, classification: TextClassification) async throws -> LookupState {
        switch classification {
        case .rejected(let reason):
            return .failure(request, reason.message)
        case .sentence(let text):
            if request.mode == .lookup, let query = PhraseQuery(text) {
                return try await resolvePhrase(query, request: request)
            }
            return try await translate(text: text, request: request, kind: .sentence, note: request.note)
        case .word(let word):
            return try await resolveWord(word, request: request)
        }
    }

    private func validate(_ revision: UInt64? = nil) throws {
        try Task.checkCancellation()
        if let revision, revision != preferences.dictionaryRevision { throw CancellationError() }
    }

    /// 先按前缀收集写法。候选保留用户输入的变形，来源和释义按提交时的规则查。
    func suggestions(_ input: String) async throws -> [DictionaryStore.EnglishSuggestion] {
        try validate()
        guard let prefix = DictionaryStore.englishSuggestionKey(input) else { return [] }
        let revision = preferences.dictionaryRevision
        let sources = preferences.dictionarySources.filter(\.enabled)
        guard prefix.contains(" ") else {
            return try await wordSuggestions(prefix, sources: sources, revision: revision)
        }
        var forms: [String] = []
        var seen = Set<String>()
        var failure: Error?
        for source in sources {
            try validate(revision)
            do {
                let candidates: [String]
                switch source.kind {
                case .builtin:
                    candidates = try await store.suggestEnglish(prefix).map(\.word)
                case .stardict:
                    candidates = try await starDictionaries.suggestions(prefix, source: source).map(\.word)
                case .system:
                    // 系统词典不能枚举前缀，只能补充完整词头。
                    if !prefix.hasSuffix(" "), let entry = systemDictionary.lookup(prefix) {
                        candidates = [entry.word]
                    } else {
                        candidates = []
                    }
                }
                try validate(revision)
                for word in candidates where seen.insert(TextFilter.dictionaryKey(word)).inserted { forms.append(word) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try validate(revision)
                failure = error
            }
        }
        try validate(revision)
        if forms.isEmpty, let failure { throw failure }
        if let i = forms.firstIndex(where: { TextFilter.dictionaryKey($0) == prefix }) {
            let exact = forms.remove(at: i)
            forms.insert(exact, at: 0)
        }

        var rows: [DictionaryStore.EnglishSuggestion] = []
        for form in forms {
            try validate(revision)
            guard let query = PhraseQuery.candidate(form) else { continue }
            var notes: [String] = []
            let hit = try await phraseHit(query, sources: sources, revision: revision, notes: &notes)
            try validate(revision)
            guard let hit else { continue }
            let entry = hit.entry
            let base = TextFilter.dictionaryKey(entry.word) == query.key ? "" : "\(entry.word) · "
            let first = entry.translation.split(whereSeparator: \.isNewline).first ?? ""
            rows.append(.init(word: form, summary: "\(entry.dictionary) · \(base)\(first)"))
            if rows.count == 8 { break }
        }
        try validate(revision)
        return rows
    }

    /// 内置索引决定词头、词形、拼写纠错和顺序。只需检查排在内置词库前面的来源。
    private func wordSuggestions(_ prefix: String, sources: [DictionarySource], revision: UInt64) async throws
        -> [DictionaryStore.EnglishSuggestion] {
        guard let builtin = sources.firstIndex(where: { $0.kind == .builtin }) else { return [] }
        try validate(revision)
        var ranked = try await store.suggestEnglish(prefix)
        try validate(revision)
        let higherPriority = sources[..<builtin]
        guard !higherPriority.isEmpty else { return ranked }

        for index in ranked.indices {
            try validate(revision)
            let candidate = ranked[index].word
            guard case .word = TextFilter.classify(candidate) else { continue }
            let keys = TextFilter.wordLookupKeys(candidate)
            var notes: [String] = []
            let hit = try await wordHit(keys, sources: higherPriority, revision: revision, notes: &notes)
            try validate(revision)
            guard let entry = hit?.entry else { continue }
            let first = entry.translation.split(whereSeparator: \.isNewline).first ?? ""
            ranked[index] = .init(word: candidate, summary: "\(entry.dictionary) · \(first)")
        }
        try validate(revision)
        return ranked
    }

    /// 候选与提交共用同一命中规则。仅查询词典，补译、翻译降级和历史记录留给正式提交。
    private func wordHit(_ keys: [String], sources: ArraySlice<DictionarySource>,
                         revision: UInt64? = nil, notes: inout [String])
        async throws -> (entry: Entry, kind: DictionarySource.Kind)? {
        for source in sources {
            for key in keys {
                try validate(revision)
                do {
                    let entry: Entry?
                    switch source.kind {
                    case .builtin: entry = try await store.lookupAsync(key).get()
                    case .system: entry = systemDictionary.lookup(key)
                    case .stardict: entry = try await starDictionaries.lookup(key, source: source)
                    }
                    try validate(revision)
                    if let entry { return (entry, source.kind) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try validate(revision)
                    notes.append(error.localizedDescription)
                }
            }
        }
        return nil
    }

    /// 同一词典中先查输入写法再查原形，然后才换下一本。这里不触发释义补译或翻译回退。
    private func phraseHit(_ query: PhraseQuery, sources: [DictionarySource],
                           revision: UInt64? = nil, notes: inout [String])
        async throws -> (entry: Entry, kind: DictionarySource.Kind)? {
        try validate(revision)
        let builtin: PhraseMatch?
        if sources.contains(where: { $0.kind == .builtin }) {
            builtin = await Task.detached { [store] in
                store.lookupPhrase(query.key)
            }.value
            try validate(revision)
        } else {
            builtin = nil
        }
        for source in sources {
            try validate(revision)
            do {
                let entry: Entry?
                switch source.kind {
                case .builtin:
                    entry = builtin.map { Entry(word: $0.canonical, translation: $0.gloss, dictionary: "内置短语") }
                case .stardict:
                    var hit = try await starDictionaries.lookup(query.key, source: source)
                    try validate(revision)
                    if hit == nil, let base = builtin?.canonical, base != query.key {
                        hit = try await starDictionaries.lookup(base, source: source)
                        try validate(revision)
                    }
                    entry = hit
                case .system:
                    entry = systemDictionary.lookup(query.key)
                    try validate(revision)
                }
                if let entry { return (entry, source.kind) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try validate(revision)
                notes.append(error.localizedDescription)
            }
        }
        return nil
    }

    private func resolvePhrase(_ query: PhraseQuery, request: LookupRequest) async throws -> LookupState {
        let sources = preferences.dictionarySources.filter(\.enabled)
        var notes = [request.note].compactMap { $0 }
        if let hit = try await phraseHit(query, sources: sources, notes: &notes) {
            var result = query.card(hit.entry, notes: notes)
            if hit.kind == .system, let translated = await translatedDefinition(hit.entry.translation) {
                result.originalText = hit.entry.translation
                result.body = translated
            }
            return .result(request, result)
        }
        if !query.canUseLocalCard {
            return try await translate(text: query.text, request: request, kind: .sentence, note: request.note)
        }
        notes.append("词典未收录此短语，使用本地翻译。")
        do {
            try Task.checkCancellation()
            let translation = try await translator.translate(
                TranslationRequest(text: query.text, source: "en", target: preferences.targetLanguage, localOnly: true)
            )
            let entry = Entry(word: query.key, translation: translation.text, dictionary: translation.providerName)
            return .result(request, query.card(entry, notes: notes))
        } catch {
            return .failure(request, error: error, note: notes.joined(separator: "\n"))
        }
    }

    private func resolveWord(_ word: String, request: LookupRequest) async throws -> LookupState {
        let morphology = await store.morphologyAsync(word)
        try Task.checkCancellation()

        // 翻译快捷键：跳过词典，单词仍带上已查到的拆分。短句不走这里。
        if request.mode == .translate {
            return try await translate(text: word, request: request, kind: .word,
                                   note: request.note, morphology: morphology)
        }

        if request.trigger == .example {
            guard let entry = try await store.lookupAsync(word).get() else { return .miss(request) }
            return .result(request, .word(input: word, entry: entry, morphology: morphology, note: nil))
        }

        let sources = preferences.dictionarySources.filter(\.enabled)
        var notes = [request.note].compactMap { $0 }
        let keys = TextFilter.wordLookupKeys(request.text)
        let hit = try await wordHit(keys, sources: sources[...], notes: &notes)
        let note = notes.isEmpty ? nil : notes.joined(separator: "\n")
        if let hit {
            var result = LookupResult.word(input: word, entry: hit.entry, morphology: morphology, note: note)
            result.readings = store.readingHints(for: word, excluding: hit.entry.word)
            if let context = request.context, sources.contains(where: { $0.kind == .builtin }) {
                result.phraseMatch = await Task.detached(priority: .userInitiated) { [store] in
                    store.phraseMatch(in: context)
                }.value
            }
            if hit.kind == .system, let chinese = await translatedDefinition(hit.entry.translation) {
                result.originalText = hit.entry.translation
                result.body = chinese
            }
            return .result(request, result)
        }
        return try await translate(text: word, request: request, kind: .word, note: note, morphology: morphology)
    }

    private func translatedDefinition(_ text: String) async -> String? {
        let target = preferences.targetLanguage
        guard Locale.Language(identifier: target).languageCode == .chinese,
              let definition = SystemDictionaryBridge.englishDefinition(text) else { return nil }

        // 释义已经命中，缺语言包、超时或没有得到中文时都继续显示原文。
        let request = TranslationRequest(text: definition, source: "en", target: target, localOnly: true)
        guard let translation = try? await translator.translate(request),
              translation.text.range(of: #"\p{sc=Han}"#, options: .regularExpression) != nil else { return nil }
        return translation.text
    }

    private func translate(text: String,
                           request: LookupRequest,
                           kind: TextKind,
                           note: String?,
                           morphology: Morphology? = nil) async throws -> LookupState {
        do {
            try Task.checkCancellation()
            let result = try await translator.translate(
                TranslationRequest(text: text, source: "en", target: preferences.targetLanguage)
            )
            var mapped = LookupResult.translated(text: text, kind: kind,
                                                 translation: result.text, provider: result.providerName,
                                                 morphology: kind == .word ? morphology : nil)
            mapped.note = note
            return .result(request, mapped)
        } catch {
            if Task.isCancelled || TranslationError.isCancellation(error) { throw error }
            return .failure(request, error: error, note: note)
        }
    }
}
