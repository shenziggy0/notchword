import AppKit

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

    private var generation = 0
    private var task: Task<Void, Never>?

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

        onState?(.loading(request))

        task = Task { [weak self] in
            guard let self else { return }
            do {
                let state = try await self.resolve(request, classification: classification)
                guard !Task.isCancelled, currentGeneration == self.generation else { return }
                self.task = nil
                self.onState?(state)
            } catch {
                // 取消不显示为查询失败；其他错误必须落地，避免面板永久停在 loading。
                guard !Task.isCancelled, currentGeneration == self.generation else { return }
                self.task = nil
                self.onState?(.failure(request, error: error))
            }
        }
        return true
    }

    /// 关闭入口或重开面板时调用：丢弃在途任务，不展示错误。
    func cancel() {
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
            // 精确命中的短语使用本地词卡，翻译快捷键仍尊重用户的显式选择。
            if request.mode == .lookup, preferences.dictionarySources.contains(where: { $0.enabled && $0.kind == .builtin }),
               let phrase = await Task.detached(priority: .userInitiated, operation: { [store] in
                   store.lookupPhrase(text)
               }).value {
                let entry = Entry(word: phrase.canonical, translation: phrase.gloss, dictionary: "内置短语")
                var result = LookupResult.word(input: text, entry: entry, morphology: nil, note: request.note)
                result.phraseMatch = phrase
                return .result(request, result)
            }
            return try await translate(text: text, request: request, kind: .sentence, note: request.note)
        case .word(let word):
            return try await resolveWord(word, request: request)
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

        var notes = [request.note].compactMap { $0 }
        for source in preferences.dictionarySources where source.enabled {
            try Task.checkCancellation()
            do {
                let entry: Entry?
                switch source.kind {
                case .builtin: entry = try await store.lookupAsync(word).get()
                case .system: entry = systemDictionary.lookup(word)
                case .stardict: entry = try await starDictionaries.lookup(word, source: source)
                }
                if let entry {
                    let note = notes.isEmpty ? nil : notes.joined(separator: "\n")
                    var result = LookupResult.word(input: word, entry: entry, morphology: morphology, note: note)
                    result.readings = store.readingHints(for: word, excluding: entry.word)
                    if let context = request.context, preferences.dictionarySources.contains(where: { $0.enabled && $0.kind == .builtin }) {
                        result.phraseMatch = await Task.detached(priority: .userInitiated) { [store] in
                            store.phraseMatch(in: context)
                        }.value
                    }
                    if source.kind == .system,
                       let chinese = await translatedDefinition(entry.translation) {
                        result.originalText = entry.translation
                        result.body = chinese
                    }
                    return .result(request, result)
                }
            } catch {
                notes.append(error.localizedDescription)
            }
        }
        let note = notes.isEmpty ? nil : notes.joined(separator: "\n")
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
