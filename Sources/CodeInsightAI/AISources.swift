import CodeInsightCore
import CodeInsightExact
import Foundation

/// A place outside the project that a tool showed the model. The model
/// writes its number to read or cite it (`@1`), never a path.
public struct AISource: Codable, Equatable, Sendable {
    public let number: Int
    /// The path from the package directory on, for display.
    public let label: String
    /// The absolute path the language server gave.
    public let path: String
    public let line: Int
    public let lineCount: Int
    /// SHA-256 of the file.
    let contentHash: String
    let isLocal: Bool

    /// Whether the file is not what it was. Files on another host are not judged.
    var hasChanged: Bool {
        isLocal && (try? Data(contentsOf: URL(fileURLWithPath: path))).map { matches(Array($0)) } != true
    }

    /// Whether `bytes` are what the model was shown; its line numbers mean
    /// nothing in any other text.
    public func matches(_ bytes: [UInt8]) -> Bool { Self.hash(bytes) == contentHash }

    static func hash(_ bytes: [UInt8]) -> String {
        ContentID.sha256(of: bytes).bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// The numbers given out in one conversation or guide run. Only tools add to
/// it, so a number the model makes up leads nowhere.
public final class AISources: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(source: AISource, reader: DependencyReader)] = []

    public subscript(number: Int) -> AISource? { entry(number)?.source }

    private func entry(_ number: Int) -> (source: AISource, reader: DependencyReader)? {
        lock.withLock { entries.indices.contains(number - 1) ? entries[number - 1] : nil }
    }

    /// Numbers a definition the language server gave, if `reader` can read
    /// it. The same place in the same text keeps its number.
    func add(_ path: String, line: Int, label: String, reader: DependencyReader) throws -> AISource {
        let bytes = try Self.read(path, reader)
        let hash = AISource.hash(bytes)
        return lock.withLock {
            if let known = entries.first(where: {
                $0.source.path == path && $0.source.line == line && $0.source.contentHash == hash
            }) { return known.source }
            let source = AISource(
                number: entries.count + 1, label: label, path: path, line: line,
                lineCount: AITools.lineCount(bytes, LineTable(bytes: bytes)),
                contentHash: hash, isLocal: reader.isLocal)
            entries.append((source, reader))
            return source
        }
    }

    func bytes(of source: AISource) throws -> [UInt8] {
        guard let entry = entry(source.number) else { throw AIToolError("no source @\(source.number)") }
        let bytes = try Self.read(entry.source.path, entry.reader)
        guard entry.source.matches(bytes) else {
            throw AIToolError("the file of @\(source.number) has changed; symbol gives a new number for it")
        }
        return bytes
    }

    /// Withheld names are checked before and after links are followed. The
    /// model reads the errors, so a system error, which names the full path,
    /// is not passed on.
    private static func read(_ path: String, _ reader: DependencyReader) throws -> [UInt8] {
        let name = (path as NSString).lastPathComponent
        if AISnapshot.mayHoldSecrets(path) { throw AIToolError.withheld(name) }
        let file: (path: String, bytes: [UInt8])
        do { file = try reader.read(path) } catch {
            throw AIToolError((error as? DependencyReader.Refused)?.description ?? "the file cannot be read")
        }
        if AISnapshot.mayHoldSecrets(file.path) { throw AIToolError.withheld(name) }
        return file.bytes
    }

    /// For the system prompt of the features that offer sources.
    static let rules = """
        A definition in a third-party package comes back from symbol with a number such as @1. read accepts \
        that number in place of a path ("@1", with start_line and end_line) and shows the version this project \
        uses; other files of the package cannot be listed or searched. Use it when the answer depends on what a \
        library does, instead of recalling it. Cite it as `@1`, or `@1:120-130` for lines you read; never write \
        a number no tool gave you.
        """
}

/// `@1`, `@1:120` or `@1:120-130` in the model's text.
public struct AISourceCitation: Equatable {
    public let range: NSRange
    public let number: Int
    public let start: Int?
    public let end: Int?

    // Not `user@1`, `pkg@1.2` or `@2x`.
    private static let pattern = try! NSRegularExpression(
        pattern: #"(?<![\w@/.\-])@(\d{1,4})(?::(\d{1,7})(?:\s*[-–]\s*(\d{1,7}))?)?(?![\w@]|\.\d)"#)

    public static func all(in text: String) -> [Self] {
        let string = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: string.length)).compactMap { match in
            func int(_ group: Int) -> Int? {
                let range = match.range(at: group)
                return range.location == NSNotFound ? nil : Int(string.substring(with: range))
            }
            guard let number = int(1) else { return nil }
            return Self(range: match.range, number: number, start: int(2), end: int(3))
        }
    }

    /// The citation `text` consists of, nil when there is more to it.
    public static func exactly(_ text: String) -> Self? {
        all(in: text).first { $0.range == NSRange(location: 0, length: (text as NSString).length) }
    }

    /// The cited lines of `source`, nil when it does not have them.
    public func lines(in source: AISource) -> ClosedRange<Int>? {
        let first = start ?? source.line, last = end ?? first
        return first >= 1 && first <= last && last <= source.lineCount ? first...last : nil
    }
}
