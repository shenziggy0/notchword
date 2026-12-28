import Foundation

/// 发布工作流只接受 v主.次.修订。逐段比较才能正确处理 0.6.10。
struct ReleaseVersion: Comparable {
    let text: String
    private let parts: [Int]

    init?(_ text: String) {
        let fields = text.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3,
              fields.allSatisfy({ !$0.isEmpty && ($0 == "0" || $0.first != "0") && $0.utf8.allSatisfy { (48...57).contains($0) } })
        else { return nil }
        let parts = fields.compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        self.parts = parts
        self.text = text
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.parts == rhs.parts }
}

struct MacRelease: Decodable {
    struct Asset: Decodable { let name: String }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    var packageVersion: ReleaseVersion? {
        guard !draft, !prerelease, tag_name.hasPrefix("v"),
              let version = ReleaseVersion(String(tag_name.dropFirst())) else { return nil }
        let base = "Englishwords-\(version.text)-universal"
        return assets.contains { $0.name == base + ".dmg" || $0.name == base + ".pkg" } ? version : nil
    }

    static func latestVersion() async throws -> ReleaseVersion {
        var latest: ReleaseVersion?
        var page = 1
        while true {
            let url = URL(string: "https://api.github.com/repos/shenziggy0/notchword/releases?per_page=100&page=\(page)")!
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Englishwords-UpdateCheck", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let releases = try JSONDecoder().decode([MacRelease].self, from: data)
            if let candidate = releases.compactMap(\.packageVersion).max(), latest.map({ $0 < candidate }) ?? true {
                latest = candidate
            }
            if releases.count < 100 { break }
            page += 1
        }
        guard let latest else { throw URLError(.resourceUnavailable) }
        return latest
    }
}
