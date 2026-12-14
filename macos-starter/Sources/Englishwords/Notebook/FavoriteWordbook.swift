import Foundation

struct FavoriteWordbook: Sendable {
    let words: [String]

    init(favorites: [String]) {
        var seen = Set<String>()
        // 只接受完整词条，避免将旧数据中的多行文本拆成额外的单词。
        let pattern = #"^[A-Za-zÀ-ÖØ-öø-ž]+(?:['-][A-Za-zÀ-ÖØ-öø-ž]+)*$"#
        words = favorites.compactMap { raw in
            let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .precomposedStringWithCanonicalMapping.replacingOccurrences(of: "’", with: "'")
            guard word.range(of: pattern, options: .regularExpression) != nil,
                  seen.insert(word.lowercased()).inserted else { return nil }
            return word
        }
    }

    func write(to url: URL) async throws {
        guard !words.isEmpty, url.pathExtension.lowercased() == "txt" else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try words.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
