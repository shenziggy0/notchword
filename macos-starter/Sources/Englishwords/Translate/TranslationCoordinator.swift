import Foundation

/// 翻译编排：本地优先，联网可选降级；带内存缓存与并发上限。
@MainActor
final class TranslationCoordinator: Translating {

    enum OnlineAvailability {
        case disabled
        case missingCredentials
        case ready
    }

    private let preferences: Preferences
    private let apple: any TranslationProviding
    private let onlineProvider: (() -> (any TranslationProviding)?)?

    private var cache: [String: TranslationResult] = [:]
    private var insertionOrder: [String] = []
    private let cacheLimit = 200
    private var cacheGeneration = 0

    init(preferences: Preferences,
         apple: (any TranslationProviding)? = nil,
         onlineProvider: (() -> (any TranslationProviding)?)? = nil) {
        self.preferences = preferences
        self.apple = apple ?? AppleTranslate()
        self.onlineProvider = onlineProvider
    }

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try Task.checkCancellation()
        let generation = cacheGeneration
        let key = cacheKey(request)
        if let hit = cache[key] { return hit }

        let localFailure: Error
        do {
            let result = try await apple.translate(request)
            try Task.checkCancellation()
            if generation == cacheGeneration { remember(result, for: key) }
            return result
        } catch {
            if Task.isCancelled || TranslationError.isCancellation(error) { throw TranslationError.cancelled }
            // 空白输入不降级联网
            if case TranslationError.emptyText = error { throw error }
            localFailure = error
        }

        guard !request.localOnly, preferences.onlineEnabled else { throw localFailure }
        try Task.checkCancellation()
        guard let provider = makeOnlineProvider() else { throw TranslationError.configurationMissing }

        let onlineKey = cacheKey(request)
        let result = try await provider.translate(request)
        try Task.checkCancellation()
        if generation == cacheGeneration { remember(result, for: onlineKey) }
        return result
    }

    func explain(sentence: String, word: String) async throws -> TranslationResult {
        try Task.checkCancellation()
        guard preferences.onlineEnabled else { throw TranslationError.onlineDisabled }
        let message = try OnlineMessage.explanation(sentence: sentence, word: word)
        guard let provider = makeOnlineProvider() as? any OnlineTranslationProviding else {
            throw TranslationError.configurationMissing
        }
        let result = try await provider.send(message)
        try Task.checkCancellation()
        return result
    }

    func onlineAvailability() -> OnlineAvailability {
        guard preferences.onlineEnabled else { return .disabled }
        return makeOnlineProvider() == nil ? .missingCredentials : .ready
    }

    /// 密钥缺失或配置非法时，不构造联网服务。
    /// `requireModel` 为 false 时只校验地址与密钥（模型列表接口不需要模型名）。
    private func makeOnlineProvider(requireModel: Bool = true) -> (any TranslationProviding)? {
        if let onlineProvider { return onlineProvider() }
        let trimmed = preferences.onlineAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        let model = preferences.onlineModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if requireModel, model.isEmpty { return nil }
        guard let key = SecretStore.read(account: preferences.translationPreset.rawValue), !key.isEmpty else { return nil }
        return preferences.translationPreset.makeProvider(url: url, model: model, key: key)
    }

    func invalidateCache() {
        cacheGeneration &+= 1
        cache.removeAll()
        insertionOrder.removeAll()
    }

    func listModels() async throws -> [String] {
        guard let provider = makeOnlineProvider(requireModel: false) as? OpenAICompatProvider else {
            throw TranslationError.configurationMissing
        }
        return try await provider.fetchModels()
    }

    func testOnlineTranslation() async throws -> TranslationResult {
        guard preferences.onlineEnabled, let provider = makeOnlineProvider() else {
            throw TranslationError.configurationMissing
        }
        return try await provider.translate(TranslationRequest(text: "This is a test.", source: "en",
                                                               target: preferences.targetLanguage))
    }

    private func cacheKey(_ request: TranslationRequest) -> String {
        let signature = !request.localOnly && preferences.onlineEnabled
            ? "\(preferences.translationPreset.rawValue)|\(preferences.onlineAddress)|\(preferences.onlineModel)"
            : "offline"
        return "\(request.text)|\(request.source ?? "auto")|\(request.target)|\(signature)"
    }

    private func remember(_ result: TranslationResult, for key: String) {
        if cache[key] == nil { insertionOrder.append(key) }
        cache[key] = result
        while insertionOrder.count > cacheLimit {
            let oldest = insertionOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }
}
