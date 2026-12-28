import Foundation
import zlib

struct DictionarySource: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case builtin, system, stardict }

    let id: String
    let kind: Kind
    let name: String
    var enabled: Bool

    static let defaults = [
        DictionarySource(id: "builtin", kind: .builtin, name: "内置词库", enabled: true),
        DictionarySource(id: "system", kind: .system, name: "系统词典", enabled: true)
    ]
}

enum StarDictError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return "StarDict：\(message)"
        }
    }
}

struct StarDictStore {
    private struct IndexEntry {
        let word: String
        let folded: String
        let bytes: Range<Int>
    }

    let name: String
    let files: [URL]
    private let types: [Character]
    private let data: Data
    private let index: [IndexEntry]

    init(ifo: URL) throws {
        let fields = try Self.metadata(ifo)
        guard let name = fields["bookname"], !name.isEmpty,
              let words = fields["wordcount"].flatMap(Int.init), words > 0,
              let size = fields["idxfilesize"].flatMap(Int.init), size > 0
        else { throw StarDictError.invalid("缺少词典名称、词条数或索引大小") }
        guard let version = fields["version"], ["2.4.2", "3.0.0"].contains(version) else {
            throw StarDictError.invalid("只支持 2.4.2 或 3.0.0")
        }
        let offsetBits = fields["idxoffsetbits"] ?? "32"
        guard offsetBits == "32" || (version == "3.0.0" && offsetBits == "64") else {
            throw StarDictError.invalid("不支持的索引偏移格式")
        }
        guard let sequence = fields["sametypesequence"], !sequence.isEmpty,
              sequence.allSatisfy({ "mthx".contains($0) })
        else { throw StarDictError.invalid("只支持声明了 m、t、h 或 x 文本类型的词典") }

        let base = ifo.deletingPathExtension()
        let idx = try Self.resource(base, extensions: ["idx", "idx.gz"])
        let dict = try Self.resource(base, extensions: ["dict", "dict.dz"])
        let indexData = try Self.read(idx, compressed: idx.pathExtension.lowercased() == "gz", limit: 32 * 1024 * 1024)
        guard indexData.count == size else { throw StarDictError.invalid("索引大小与 .ifo 不一致") }
        let data = try Self.read(dict, compressed: dict.pathExtension.lowercased() == "dz", limit: 128 * 1024 * 1024)

        var index: [IndexEntry] = []
        var position = 0
        let offsetBytes = offsetBits == "64" ? 8 : 4
        while position < indexData.count {
            guard let delimiter = indexData[position...].firstIndex(of: 0), delimiter > position,
                  let word = String(data: indexData[position..<delimiter], encoding: .utf8),
                  indexData.count - delimiter - 1 >= offsetBytes + 4
            else { throw StarDictError.invalid("词头或索引记录损坏") }
            position = delimiter + 1
            let offset = Self.number(indexData, from: &position, bytes: offsetBytes)
            let length = Self.number(indexData, from: &position, bytes: 4)
            guard offset <= UInt64(data.count), length <= UInt64(data.count) - offset else {
                throw StarDictError.invalid("释义偏移超出正文")
            }
            index.append(IndexEntry(word: word, folded: TextFilter.dictionaryKey(word),
                                    bytes: Int(offset)..<Int(offset + length)))
        }
        guard index.count == words else { throw StarDictError.invalid("词条数与 .ifo 不一致") }
        self.name = name
        self.files = [ifo, idx, dict]
        self.types = Array(sequence)
        self.data = data
        self.index = index.sorted { $0.folded != $1.folded ? $0.folded < $1.folded : $0.word < $1.word }
    }

    private func lowerBound(_ query: String) -> Int {
        var low = 0
        var high = index.count
        while low < high {
            let middle = (low + high) / 2
            if index[middle].folded < query { low = middle + 1 } else { high = middle }
        }
        return low
    }

    func suggestions(_ input: String) throws -> [Entry] {
        let prefix = TextFilter.dictionaryKey(input)
        var result: [Entry] = []
        for hit in index[lowerBound(prefix)...].prefix(while: { $0.folded.hasPrefix(prefix) }) {
            try Task.checkCancellation()
            // 提交时查的是规范键。多余空格或尾部标点可能使原索引命中而规范键未命中。
            // 只计入能按同一词头回查的项，避免别名重复占用名额。
            guard result.last.map({ TextFilter.dictionaryKey($0.word) }) != hit.folded,
                  let query = PhraseQuery.candidate(hit.word), query.key == hit.folded,
                  let entry = try lookup(query.key) else { continue }
            result.append(entry)
            if result.count == 8 { break }
        }
        return result
    }

    func lookup(_ word: String) throws -> Entry? {
        let query = TextFilter.dictionaryKey(word)
        let low = lowerBound(query)
        guard low < index.count, index[low].folded == query else { return nil }

        let first = index[low]
        var translations: [String] = []
        var phonetic = ""
        for hit in index[low...].prefix(while: { $0.folded == query }) {
            var start = hit.bytes.lowerBound
            for (index, type) in types.enumerated() {
                let end: Int
                if index == types.count - 1 {
                    end = hit.bytes.upperBound
                } else if let delimiter = data[start..<hit.bytes.upperBound].firstIndex(of: 0) {
                    end = delimiter
                } else {
                    throw StarDictError.invalid("释义字段缺少分隔符")
                }
                let raw = data[start..<end]
                guard let text = String(data: raw.last == 0 ? raw.dropLast() : raw, encoding: .utf8) else {
                    throw StarDictError.invalid("释义不是 UTF-8")
                }
                start = end + 1
                if type == "t" {
                    if phonetic.isEmpty { phonetic = text }
                } else {
                    let value = type == "m" ? text : Self.stripMarkup(text)
                    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !translations.contains(trimmed) { translations.append(trimmed) }
                }
            }
        }
        guard !translations.isEmpty else { return nil }
        return Entry(word: first.word, phonetic: phonetic, translation: translations.joined(separator: "\n"),
                     dictionary: name)
    }

    static func stripMarkup(_ text: String) -> String {
        var result = removeBlockTags(text)
        result = result.replacingOccurrences(of: #"(?i)<br\b[^>]*>|</(?:p|div|li|k|tr|dtrn|def|ex)\s*>"#,
                                             with: "\n", options: .regularExpression)
        result = result.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        for (entity, replacement) in [("&nbsp;", " "), ("&gt;", ">"), ("&lt;", "<"),
                                      ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"), ("&amp;", "&")] {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return decodeNumericEntities(result)
    }

    /// 线性扫描移除 `<script>...</script>` 和 `<style>...</style>`，避免未闭合标签触发正则二次回溯。
    private static func removeBlockTags(_ text: String) -> String {
        let bytes = Array(text.utf8)
        let n = bytes.count
        guard n > 0 else { return text }

        func asciiLower(_ b: UInt8) -> UInt8 {
            (65...90).contains(b) ? b + 32 : b
        }
        func isASCIIWord(_ b: UInt8) -> Bool {
            (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || b == 95
        }
        func isASCIIWhitespace(_ b: UInt8) -> Bool {
            b == 32 || b == 9 || b == 10 || b == 13 || b == 12 || b == 11
        }
        func matches(_ pos: Int, _ lower: [UInt8]) -> Bool {
            guard pos + lower.count <= n else { return false }
            for k in 0..<lower.count where asciiLower(bytes[pos + k]) != lower[k] { return false }
            return true
        }

        let script: [UInt8] = Array("script".utf8)
        let style: [UInt8] = Array("style".utf8)
        var unclosed = Set<Int>() // 0 = script, 1 = style
        var output: [UInt8] = []
        output.reserveCapacity(n)
        var cursor = 0
        var i = 0
        var mutated = false

        while i < n {
            if bytes[i] == 60 /* '<' */ {
                let tagIndex: Int?
                let tagBytes: [UInt8]
                if matches(i + 1, script), i + 1 + script.count < n, !isASCIIWord(bytes[i + 1 + script.count]) {
                    tagIndex = 0; tagBytes = script
                } else if matches(i + 1, style), i + 1 + style.count < n, !isASCIIWord(bytes[i + 1 + style.count]) {
                    tagIndex = 1; tagBytes = style
                } else {
                    tagIndex = nil; tagBytes = []
                }
                if let tagIndex, !unclosed.contains(tagIndex) {
                    var openEnd = i + 1 + tagBytes.count
                    while openEnd < n && bytes[openEnd] != 62 /* '>' */ { openEnd += 1 }
                    guard openEnd < n else { break }
                    var search = openEnd + 1
                    var closeEnd: Int?
                    while search < n {
                        if bytes[search] == 60 && search + 2 + tagBytes.count <= n && bytes[search + 1] == 47 /* '/' */
                            && matches(search + 2, tagBytes) {
                            var after = search + 2 + tagBytes.count
                            while after < n && isASCIIWhitespace(bytes[after]) { after += 1 }
                            if after < n && bytes[after] == 62 {
                                closeEnd = after + 1
                                break
                            }
                        }
                        search += 1
                    }
                    if let closeEnd {
                        output.append(contentsOf: bytes[cursor..<i])
                        cursor = closeEnd
                        i = closeEnd
                        mutated = true
                        continue
                    } else {
                        unclosed.insert(tagIndex)
                    }
                }
            }
            i += 1
        }
        guard mutated else { return text }
        output.append(contentsOf: bytes[cursor..<n])
        return String(decoding: output, as: UTF8.self)
    }

    /// 解析 `&#233;` / `&#xE9;` 这类数字字符实体。
    private static func decodeNumericEntities(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"&#(?:x([0-9A-Fa-f]+)|([0-9]+));"#) else { return text }
        let source = text as NSString
        var output = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let hex = match.range(at: 1).location != NSNotFound ? source.substring(with: match.range(at: 1)) : nil
            let decimal = match.range(at: 2).location != NSNotFound ? source.substring(with: match.range(at: 2)) : nil
            let value = hex.flatMap { UInt32($0, radix: 16) } ?? decimal.flatMap { UInt32($0, radix: 10) }
            if let value, let scalar = Unicode.Scalar(value) {
                output.append(Character(scalar))
            } else {
                output += source.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        output += source.substring(from: cursor)
        return output
    }

    private static func metadata(_ url: URL) throws -> [String: String] {
        let data = try read(url, compressed: false, limit: 1024 * 1024)
        var text = String(decoding: data, as: UTF8.self)
        // Windows 工具导出的 .ifo 常带 UTF-8 BOM，先剥掉再校验文件头
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.first == "StarDict's dict ifo file" else { throw StarDictError.invalid(".ifo 文件头无效") }
        var result: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 {
                result[String(parts[0])] = parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return result
    }

    private static func resource(_ base: URL, extensions: [String]) throws -> URL {
        for suffix in extensions {
            let url = base.appendingPathExtension(suffix)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        throw StarDictError.invalid("缺少 \(extensions.joined(separator: " / ")) 文件")
    }

    private static func number(_ data: Data, from position: inout Int, bytes: Int) -> UInt64 {
        let result = data[position..<position + bytes].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        position += bytes
        return result
    }

    private static func read(_ url: URL, compressed: Bool, limit: Int) throws -> Data {
        if !compressed {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size <= limit else {
                throw StarDictError.invalid("\(url.lastPathComponent) 无法读取或超出大小限制")
            }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
            throw StarDictError.invalid("压缩文件必须为普通文件")
        }
        guard let handle = gzopen(url.path, "rb") else { throw StarDictError.invalid("无法打开压缩文件") }
        defer { gzclose(handle) }
        guard gzdirect(handle) == 0 else { throw StarDictError.invalid("压缩文件头无效") }
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        var result = Data()
        while true {
            let length = bytes.withUnsafeMutableBytes { gzread(handle, $0.baseAddress, UInt32($0.count)) }
            guard length >= 0 else { throw StarDictError.invalid("压缩文件已损坏") }
            if length == 0 {
                var code: Int32 = Z_OK
                gzerror(handle, &code)
                guard code == Z_OK || code == Z_STREAM_END else { throw StarDictError.invalid("压缩文件不完整") }
                return result
            }
            guard result.count + Int(length) <= limit else { throw StarDictError.invalid("解压后超出大小限制") }
            result.append(contentsOf: bytes.prefix(Int(length)))
        }
    }
}

actor StarDictLibrary {
    static let shared = StarDictLibrary()

    private let directory: URL
    private var loaded: [String: StarDictStore] = [:]

    init(directory: URL = URL.applicationSupportDirectory
        .appendingPathComponent("Englishwords/Dictionaries", isDirectory: true)) {
        self.directory = directory
    }

    func importDictionary(from selection: URL) throws -> DictionarySource {
        let ifo = try infoFile(selection)
        let store = try StarDictStore(ifo: ifo)
        let id = UUID().uuidString
        let destination = directory.appendingPathComponent(id, isDirectory: true)
        let staging = directory.appendingPathComponent(".\(id)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        for source in store.files {
            try fm.copyItem(at: source, to: staging.appendingPathComponent(source.lastPathComponent))
        }
        // Re-open the copied files after publishing, so only one large store stays resident.
        try fm.moveItem(at: staging, to: destination)
        loaded[id] = try StarDictStore(ifo: destination.appendingPathComponent(ifo.lastPathComponent))
        return DictionarySource(id: id, kind: .stardict, name: store.name, enabled: true)
    }

    func lookup(_ word: String, source: DictionarySource) throws -> Entry? {
        try dictionary(source).lookup(word)
    }

    func suggestions(_ prefix: String, source: DictionarySource) throws -> [Entry] {
        try dictionary(source).suggestions(prefix)
    }

    private func dictionary(_ source: DictionarySource) throws -> StarDictStore {
        if let cached = loaded[source.id] { return cached }
        let url = try sourceDirectory(source)
        let store = try StarDictStore(ifo: infoFile(url))
        loaded[source.id] = store
        return store
    }

    func remove(_ source: DictionarySource) throws {
        let url = try sourceDirectory(source)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        loaded.removeValue(forKey: source.id)
    }

    private func sourceDirectory(_ source: DictionarySource) throws -> URL {
        guard source.kind == .stardict, UUID(uuidString: source.id) != nil else {
            throw StarDictError.invalid("导入词典编号无效")
        }
        return directory.appendingPathComponent(source.id, isDirectory: true)
    }

    private func infoFile(_ selection: URL) throws -> URL {
        let attributes = try selection.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        if attributes.isRegularFile == true, selection.pathExtension.lowercased() == "ifo" { return selection }
        if attributes.isDirectory == true {
            let files = try FileManager.default.contentsOfDirectory(at: selection, includingPropertiesForKeys: nil,
                                                                    options: [.skipsHiddenFiles])
            let matches = files.filter { $0.pathExtension.lowercased() == "ifo" }
            if matches.count == 1, let only = matches.first { return only }
        }
        throw StarDictError.invalid("请选择 .ifo 文件或仅包含一套字典的目录")
    }
}
