import Foundation

struct AnthropicProvider: OnlineTranslationProviding {
    let id = "anthropic"
    let displayName = "Anthropic"
    let baseURL: URL
    let model: String
    let apiKey: String

    func translate(_ request: TranslationRequest) async throws -> TranslationResult {
        try await send(.translation(request))
    }

    func send(_ message: OnlineMessage) async throws -> TranslationResult {
        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("messages"))
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        urlRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "max_tokens": 1024,
            "system": message.system,
            "messages": [["role": "user", "content": message.text]]
        ])
        let data = try await OpenAICompatProvider.responseData(for: urlRequest, isExplanation: message.isExplanation)
        let translation = try Self.translationText(from: data)
        return TranslationResult(text: try message.render(translation), providerID: id, providerName: displayName)
    }

    nonisolated static func translationText(from data: Data) throws -> String {
        struct Response: Decodable {
            struct Block: Decodable { let type: String; let text: String? }
            let content: [Block]
            let stop_reason: String?
        }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw TranslationError.service("Anthropic 响应格式无法解析")
        }
        let translation = OpenAICompatProvider.clean(response.content
            .filter { $0.type == "text" }
            .compactMap(\.text)
            .joined(separator: "\n"))
        guard !translation.isEmpty else {
            // 截断时也尽量把已有译文交回，不因长度上限报错。
            if response.stop_reason == "max_tokens" {
                throw TranslationError.service("Anthropic 译文被截断且为空")
            }
            throw TranslationError.service("Anthropic 返回空译文")
        }
        return translation
    }
}
