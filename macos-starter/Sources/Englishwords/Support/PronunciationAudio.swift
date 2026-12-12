import CryptoKit
import Foundation

/// Commons 音频只在点读时访问。缓存文件名不包含原字词。
@MainActor
final class PronunciationAudio {
    static let maxBytes = 256 * 1024
    private static let maxFiles = 512
    private static let maxStorage = 32 * 1024 * 1024
    private static let userAgent = "Englishwords/0.9.0 (https://github.com/shenziggy0/notchword)"
    private let directory: URL
    private var nextRequest = ContinuousClock.now
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 2
        config.timeoutIntervalForRequest = 2
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: DirectHTTPS(), delegateQueue: nil)
    }()

    init(directory: URL = .cachesDirectory.appendingPathComponent("Englishwords/Pronunciation-v1")) {
        self.directory = directory
    }

    nonisolated static func key(_ input: String) -> String? {
        let word = input.lowercased().replacingOccurrences(of: "’", with: "'")
        guard word.utf8.count <= 64,
              word.range(of: #"\A[a-z]+(?:['-][a-z]+)*\z"#, options: .regularExpression) != nil else { return nil }
        return word
    }

    nonisolated static func playbackKey(_ input: String) -> String? {
        let word = input.lowercased().replacingOccurrences(of: "’", with: "'")
        guard word.utf8.count <= 128,
              word.range(of: #"\A\p{Latin}[\p{Latin}\p{M}]*(?:['-]\p{Latin}[\p{Latin}\p{M}]*)*\z"#,
                         options: .regularExpression) != nil else { return nil }
        return word
    }

    nonisolated static func urls(for input: String) -> (audio: URL, credit: URL)? {
        guard let word = key(input) else { return nil }
        let file = "En-us-\(word).ogg"
        // MD5 仅用来计算 Commons 文件存储目录，与验证或安全无关。
        let hash = Insecure.MD5.hash(data: Data(file.utf8)).map { String(format: "%02x", $0) }.joined()
        let folder = "\(hash.prefix(1))/\(hash.prefix(2))"
        guard let audio = URL(string: "https://upload.wikimedia.org/wikipedia/commons/transcoded/\(folder)/\(file)/\(file).mp3"),
              let credit = URL(string: "https://commons.wikimedia.org/wiki/File:\(file)") else { return nil }
        return (audio, credit)
    }

    func cached(_ word: String) -> Data? {
        let url = cacheURL(word)
        guard let metadata = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              metadata.isRegularFile == true, metadata.isSymbolicLink != true, let size = metadata.fileSize,
              (1...Self.maxBytes).contains(size),
              let data = try? Data(contentsOf: url), data.count == size else {
            discard(word)
            return nil
        }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return data
    }

    func discard(_ word: String) {
        try? FileManager.default.removeItem(at: cacheURL(word))
    }

    func clear() -> Bool {
        do {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
            return true
        } catch { return false }
    }

    func save(_ data: Data, for word: String) {
        guard (1...Self.maxBytes).contains(data.count) else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: cacheURL(word), options: .atomic)
            let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
            let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
                .filter { $0.pathExtension == "mp3" }
                .compactMap { url -> (URL, Int, Date)? in
                    guard let meta = try? url.resourceValues(forKeys: keys) else { return nil }
                    return (url, meta.fileSize ?? 0, meta.contentModificationDate ?? .distantPast)
                }.sorted { $0.2 > $1.2 }
            var bytes = 0
            for (index, file) in files.enumerated() {
                bytes += file.1
                if index >= Self.maxFiles || bytes > Self.maxStorage { try? fm.removeItem(at: file.0) }
            }
        } catch { /* 缓存不可写不影响播放 */ }
    }

    func download(_ word: String) async throws -> Data? {
        guard let url = Self.urls(for: word)?.audio, ContinuousClock.now >= nextRequest else { return nil }
        nextRequest = .now.advanced(by: .seconds(1))
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { return nil }
        if [429, 503].contains(http.statusCode) {
            let delay = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 60
            nextRequest = max(nextRequest, .now.advanced(by: .seconds(min(86400, max(60, delay)))))
        }
        guard http.statusCode == 200, http.mimeType == "audio/mpeg",
              response.expectedContentLength <= Self.maxBytes else { return nil }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxBytes else { return nil }
            data.append(byte)
        }
        return data.isEmpty ? nil : data
    }

    private func cacheURL(_ word: String) -> URL {
        let hash = SHA256.hash(data: Data(word.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".mp3")
    }

    private final class DirectHTTPS: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
