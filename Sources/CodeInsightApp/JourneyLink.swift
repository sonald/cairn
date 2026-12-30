import CodeInsightAI
import CodeInsightCore
import CodeInsightGit
import Compression
import Foundation

/// Reading a shared journey back, from its page or from a link on the page.
/// Both come from strangers: everything is bounded and checked here, and the
/// text is only ever shown as text.
extension SharedJourney {
    enum Unreadable: Error {
        case notAJourney
        /// Written by a later Cairn.
        case newer
    }

    static let scheme = "cairn"
    static let maxPageBytes = 16 << 20
    private static let maxDataBytes = 4 << 20
    /// A page repeats the link at every step.
    private static let maxLinkBytes = 32 << 10

    static func isPage(_ url: URL) -> Bool {
        url.isFileURL && ["html", "htm"].contains(url.pathExtension.lowercased())
    }

    /// The route behind a `cairn:` link or a saved page, and the zero-based
    /// step to open it at.
    static func open(_ url: URL) throws -> (journey: Self, step: Int) {
        guard url.isFileURL else { return try read(link: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return (try read(page: handle.read(upToCount: maxPageBytes + 1) ?? Data()), 0)
    }

    static func read(page: Data) throws -> Self {
        let text = String(decoding: page, as: UTF8.self)
        guard page.count <= maxPageBytes,
              // Quoted code cannot hold this: its quotation marks are escaped.
              let start = text.range(of: "id=\"\(JourneyPage.dataID)\">", options: .backwards)?.upperBound,
              let end = text.range(of: "</script>", range: start..<text.endIndex)?.lowerBound
        else { throw Unreadable.notAJourney }
        return try read(json: Data(text[start..<end].utf8))
    }

    static func read(link: URL) throws -> (journey: Self, step: Int) {
        guard link.scheme?.lowercased() == scheme, link.host() == "journey",
              let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems,
              let payload = items.first(where: { $0.name == "data" })?.value,
              payload.utf8.count <= maxLinkBytes
        else { throw Unreadable.notAJourney }
        let base64 = payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let packed = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)),
              let json = unpacked(packed) else { throw Unreadable.notAJourney }
        let journey = try read(json: json)
        guard journey.revision != nil else { throw Unreadable.notAJourney }
        let step = items.first { $0.name == "step" }?.value.flatMap { Int($0) } ?? 1
        return (journey, min(max(step, 1), journey.steps.count) - 1)
    }

    /// What a link carries: the route without its code, which Cairn reads from
    /// the commit. nil when no commit holds the code, or it would not fit.
    var linkPayload: String? {
        guard revision != nil, let json = try? withoutCode.encoded(),
              let packed = try? (json as NSData).compressed(using: .zlib) as Data else { return nil }
        let text = packed.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return text.utf8.count <= Self.maxLinkBytes ? text : nil
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    /// The digest of every quoted file; nil when two steps disagree on one.
    var contentIDs: [String: ContentID]? {
        var ids: [String: ContentID] = [:]
        for step in steps {
            guard let id = ContentID(transferHex: step.contentID), ids[step.path] ?? id == id else { return nil }
            ids[step.path] = id
        }
        return ids
    }

    /// The route to keep with the reader's own. A page and its links give it
    /// the same id, so opening either again does not add another.
    func route(at step: Int, revision: String?) throws -> Journey {
        guard let contentIDs, steps.indices.contains(step) else { throw Unreadable.notAJourney }
        let digest = ContentID.sha256(of: Array(try withoutCode.encoded())).bytes
        let id = UUID(uuid: digest.withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) })
        return Journey(
            id: id, question: question, revision: revision, model: model, createdAt: createdAt,
            steps: steps.map {
                Journey.Step(title: $0.title, path: $0.path, startLine: $0.startLine, endLine: $0.endLine,
                             explanation: $0.explanation, connection: $0.connection, followUp: $0.followUp)
            },
            contentIDs: contentIDs, index: step,
            shared: .init(checked: steps.map(\.checked), answerChecked: answerChecked, note: note))
    }

    private var withoutCode: Self {
        var copy = self
        for index in copy.steps.indices { copy.steps[index].source = "" }
        return copy
    }

    private static func read(json: Data) throws -> Self {
        struct Version: Decodable { let version: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard json.count <= maxDataBytes, let version = try? decoder.decode(Version.self, from: json).version
        else { throw Unreadable.notAJourney }
        guard version <= 1 else { throw Unreadable.newer }
        guard let journey = try? decoder.decode(Self.self, from: json), journey.isSound
        else { throw Unreadable.notAJourney }
        return journey
    }

    private var isSound: Bool {
        guard version == 1, (1...24).contains(steps.count), question.utf8.count <= 16_384, note.utf8.count <= 60_000,
              model.utf8.count <= 1024, revision?.isObjectID ?? true, contentIDs != nil,
              repository.map({ revision != nil && PublishedSource.isGitHubRepository($0) }) ?? true
        else { return false }
        return steps.allSatisfy { step in
            step.path.utf8.count <= 4096 && !step.path.contains("\0") && !step.path.contains("\\")
                && step.path.isPlainRelativePath
                && step.startLine > 0 && step.startLine <= step.endLine && step.endLine <= Int(UInt32.max)
                && step.title.utf8.count <= 4000 && step.source.utf8.count <= 16_384
                && step.explanation.utf8.count + step.connection.utf8.count + (step.followUp?.utf8.count ?? 0) <= 60_000
        }
    }

    /// Never writes more than the bound, whatever the data claims to hold.
    private static func unpacked(_ packed: Data) -> Data? {
        guard !packed.isEmpty else { return nil }
        var output = [UInt8](repeating: 0, count: maxDataBytes)
        let count = packed.withUnsafeBytes { input in
            compression_decode_buffer(
                &output, maxDataBytes, input.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_ZLIB)
        }
        return count > 0 && count < maxDataBytes ? Data(output.prefix(count)) : nil
    }
}
