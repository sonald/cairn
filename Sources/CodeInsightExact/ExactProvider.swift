import CodeInsightCore
import CodeInsightGit
import CryptoKit
import Foundation

public struct ExactCapabilities: OptionSet, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let definition = ExactCapabilities(rawValue: 1 << 0)
    public static let implementations = ExactCapabilities(rawValue: 1 << 1)
    public static let callHierarchy = ExactCapabilities(rawValue: 1 << 2)
    public static let references = ExactCapabilities(rawValue: 1 << 3)
    public static let hover = ExactCapabilities(rawValue: 1 << 4)
    public static let typeDefinition = ExactCapabilities(rawValue: 1 << 5)
}

public enum ExactReadiness: Equatable, Sendable {
    case preparing
    case ready
    case unavailable(String)
    case closed
}

public struct ExactLocation: Equatable, Sendable {
    public let file: String
    public let byteOffset: Int
    public let line: Int
    public let column: Int

    public init(file: String, byteOffset: Int, line: Int, column: Int) {
        self.file = file
        self.byteOffset = byteOffset
        self.line = line
        self.column = column
    }
}

public struct ExactTarget: Sendable {
    public let location: ExactLocation

    public init(location: ExactLocation) {
        self.location = location
    }
}

public enum ExactDefinitionQueryResult: Sendable {
    case completed([ExactTarget])
    case cancelled
    case unavailable(String)
}

public enum ExactHoverQueryResult: Equatable, Sendable {
    /// Markdown hover contents, or `nil` when the server has nothing to show.
    case completed(String?)
    case cancelled
}

public enum ExactAnalysisLimitation: String, Hashable, Sendable {
    case buildScriptsDisabled
    case procMacrosDisabled
    case dependenciesUnavailableOffline
    /// A commit's dependencies come from the user's current workspace
    /// (`node_modules`, the virtual environment) and may not match it.
    case dependenciesBorrowedFromWorkspace

    public var displayName: String {
        switch self {
        case .buildScriptsDisabled: "build scripts disabled"
        case .procMacrosDisabled: "proc macros disabled"
        case .dependenciesUnavailableOffline: "dependencies unavailable offline"
        case .dependenciesBorrowedFromWorkspace: "dependencies borrowed from the workspace"
        }
    }
}

public struct ExactAnalysisEnvironment: Sendable {
    public let trustMode: TrustMode
    public let limitations: Set<ExactAnalysisLimitation>

    public init(
        trustMode: TrustMode,
        limitations: Set<ExactAnalysisLimitation> = []
    ) {
        self.trustMode = trustMode
        self.limitations = limitations
    }
}

public enum QueryExhaustiveness: Sendable {
    case guaranteed
    case bestEffort
    case unknown
}

public struct ExactCallHierarchyItem: Sendable {
    public let name: String
    public let kind: Int
    public let uri: String
    public let range: ExactLocation
    public let selectionRange: ExactLocation
    public let data: Data?

    public init(
        name: String,
        kind: Int,
        uri: String,
        range: ExactLocation,
        selectionRange: ExactLocation,
        data: Data?
    ) {
        self.name = name
        self.kind = kind
        self.uri = uri
        self.range = range
        self.selectionRange = selectionRange
        self.data = data
    }
}

public struct ExactCallRelation: Sendable {
    /// The caller for incoming calls and the callee for outgoing calls.
    public let item: ExactCallHierarchyItem
    /// Call sites with their file identities already materialized.
    public let callSites: [ExactLocation]

    public init(
        item: ExactCallHierarchyItem,
        callSites: [ExactLocation]
    ) {
        self.item = item
        self.callSites = callSites
    }
}

public struct ExactProfileKey: Hashable, Sendable {
    public let language: LanguageID
    public let configFingerprint: String
    public let environmentFingerprint: String
    public let featureSelection: FeatureSelection

    public init(
        projectURL: URL,
        featureSelection: FeatureSelection = .defaultFeatures
    ) throws {
        try self.init(
            projectURL: projectURL,
            language: .rust,
            featureSelection: featureSelection
        )
    }

    public init(
        projectURL: URL,
        language: LanguageID,
        featureSelection: FeatureSelection = .defaultFeatures
    ) throws {
        try Self.requireSupportedFingerprint(language)
        self.language = language
        let root = projectURL.standardizedFileURL
        switch language {
        case .rust:
            let cargo = root.appendingPathComponent("Cargo.toml")
            guard FileManager.default.isReadableFile(atPath: cargo.path) else {
                throw ExactError.missingConfiguration(cargo.path)
            }
            configFingerprint = try Self.sha256(contentsOf: cargo)
            let lock = root.appendingPathComponent("Cargo.lock")
            environmentFingerprint = FileManager.default.isReadableFile(
                atPath: lock.path
            ) ? try Self.sha256(contentsOf: lock) : ""
            self.featureSelection = featureSelection
        case .python:
            let fingerprints = pythonConfigIdentity { path in
                try? [UInt8](Data(
                    contentsOf: root.appendingPathComponent(path),
                    options: .mappedIfSafe
                ))
            }
            configFingerprint = fingerprints.config
            environmentFingerprint = fingerprints.environment
            try Self.requireDefaultFeatures(featureSelection)
            self.featureSelection = .defaultFeatures
        case .typescript:
            let fingerprints = typescriptConfigIdentity { path in
                try? [UInt8](Data(
                    contentsOf: root.appendingPathComponent(path),
                    options: .mappedIfSafe
                ))
            }
            configFingerprint = fingerprints.config
            environmentFingerprint = fingerprints.environment
            try Self.requireDefaultFeatures(featureSelection)
            self.featureSelection = .defaultFeatures
        case .go:
            let fingerprints = goConfigIdentity { path in
                try? [UInt8](Data(
                    contentsOf: root.appendingPathComponent(path),
                    options: .mappedIfSafe
                ))
            }
            configFingerprint = fingerprints.config
            environmentFingerprint = fingerprints.environment
            try Self.requireDefaultFeatures(featureSelection)
            self.featureSelection = .defaultFeatures
        case .javascript, .swift:
            throw Self.unsupportedFingerprint(language)
        }
    }

    public init(
        snapshot: any Snapshot,
        featureSelection: FeatureSelection = .defaultFeatures,
        pathPrefix: String = ""
    ) throws {
        try self.init(
            snapshot: snapshot,
            language: .rust,
            featureSelection: featureSelection,
            pathPrefix: pathPrefix
        )
    }

    public init(
        snapshot: any Snapshot,
        language: LanguageID,
        featureSelection: FeatureSelection = .defaultFeatures,
        pathPrefix: String = ""
    ) throws {
        let resolvedPrefix = try Self.resolvePrefix(pathPrefix)
        func prefixed(_ path: String) -> String {
            resolvedPrefix.isEmpty ? path : "\(resolvedPrefix)/\(path)"
        }
        try Self.requireSupportedFingerprint(language)
        self.language = language
        switch language {
        case .rust:
            let cargo: [UInt8]
            do {
                cargo = try snapshot.readBytes(path: prefixed("Cargo.toml"))
            } catch {
                throw ExactError.missingConfiguration(prefixed("Cargo.toml"))
            }
            configFingerprint = Self.sha256(bytes: cargo)
            environmentFingerprint = (try? snapshot.readBytes(
                path: prefixed("Cargo.lock")
            )).map(Self.sha256(bytes:)) ?? ""
            self.featureSelection = featureSelection
        case .python:
            let fingerprints = pythonConfigIdentity { path in
                try? snapshot.readBytes(path: prefixed(path))
            }
            configFingerprint = fingerprints.config
            environmentFingerprint = fingerprints.environment
            try Self.requireDefaultFeatures(featureSelection)
            self.featureSelection = .defaultFeatures
        case .typescript:
            let fingerprints = typescriptConfigIdentity { path in
                try? snapshot.readBytes(path: prefixed(path))
            }
            configFingerprint = fingerprints.config
            environmentFingerprint = fingerprints.environment
            try Self.requireDefaultFeatures(featureSelection)
            self.featureSelection = .defaultFeatures
        case .go:
            let fingerprints = goConfigIdentity { path in
                try? snapshot.readBytes(path: prefixed(path))
            }
            configFingerprint = fingerprints.config
            environmentFingerprint = fingerprints.environment
            try Self.requireDefaultFeatures(featureSelection)
            self.featureSelection = .defaultFeatures
        case .javascript, .swift:
            throw Self.unsupportedFingerprint(language)
        }
    }

    public init(
        configFingerprint: String,
        environmentFingerprint: String,
        featureSelection: FeatureSelection = .defaultFeatures
    ) {
        self.init(
            language: .rust,
            configFingerprint: configFingerprint,
            environmentFingerprint: environmentFingerprint,
            featureSelection: featureSelection
        )
    }

    public init(
        language: LanguageID,
        configFingerprint: String,
        environmentFingerprint: String,
        featureSelection: FeatureSelection = .defaultFeatures
    ) {
        self.language = language
        self.configFingerprint = configFingerprint
        self.environmentFingerprint = environmentFingerprint
        self.featureSelection = featureSelection
    }

    private static func requireSupportedFingerprint(
        _ language: LanguageID
    ) throws {
        switch language {
        case .rust, .python, .typescript, .go:
            return
        case .javascript, .swift:
            throw Self.unsupportedFingerprint(language)
        }
    }

    private static func requireDefaultFeatures(
        _ featureSelection: FeatureSelection
    ) throws {
        guard featureSelection == .defaultFeatures else {
            throw ExactError.unavailable(
                "Exact non-Rust feature selection must be .defaultFeatures"
            )
        }
    }

    private static func resolvePrefix(_ pathPrefix: String) throws -> String {
        guard !pathPrefix.isEmpty, pathPrefix != "." else { return "" }
        let components = pathPrefix.split(
            separator: "/",
            omittingEmptySubsequences: false
        )
        guard !pathPrefix.hasPrefix("/"),
              !components.isEmpty,
              components.allSatisfy({
                  $0 != "." && $0 != ".." && !$0.isEmpty
              })
        else { throw ExactError.invalidPath(pathPrefix) }
        return components.joined(separator: "/")
    }

    private static func unsupportedFingerprint(
        _ language: LanguageID
    ) -> CocoaError {
        CocoaError(.featureUnsupported, userInfo: [
            NSLocalizedFailureReasonErrorKey:
                "Exact fingerprint does not support "
                    + String(describing: language),
        ])
    }

    private static func sha256(contentsOf url: URL) throws -> String {
        sha256(bytes: try Data(contentsOf: url, options: .mappedIfSafe))
    }

    private static func sha256<D: DataProtocol>(bytes: D) -> String {
        SHA256.hash(data: Data(bytes))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

public struct ExactAttribution: Sendable {
    public internal(set) var provider: String
    public internal(set) var toolVersion: String
    public internal(set) var configFingerprint: String
    public internal(set) var environmentFingerprint: String
    public internal(set) var featureSelection: FeatureSelection
    public internal(set) var environment: ExactAnalysisEnvironment
    public internal(set) var generatedAt: Date

    public init(
        provider: String,
        toolVersion: String,
        configFingerprint: String,
        environmentFingerprint: String,
        featureSelection: FeatureSelection = .defaultFeatures,
        environment: ExactAnalysisEnvironment,
        generatedAt: Date
    ) {
        self.provider = provider
        self.toolVersion = toolVersion
        self.configFingerprint = configFingerprint
        self.environmentFingerprint = environmentFingerprint
        self.featureSelection = featureSelection
        self.environment = environment
        self.generatedAt = generatedAt
    }
}

public protocol ExactProvider: Sendable {
    var language: LanguageID { get }
    var capabilities: ExactCapabilities { get }
    var toolVersion: String { get }
    /// Where the user's tools keep the dependency source this server names:
    /// always outside the project. Empty when unknown.
    var dependencyRoots: [URL] { get }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession
}

extension ExactProvider {
    public var dependencyRoots: [URL] { [] }

    func requireLanguage(of profile: ExactProfileKey) throws {
        guard profile.language == language else {
            throw ExactError.unavailable(
                "provider language \(language) does not match profile language \(profile.language)"
            )
        }
    }
}

public final class ExactRequestBatch: @unchecked Sendable {
    public static let maximumConcurrentRequests = 4

    private let condition = NSCondition()
    private var current = true
    private var activeRequests = 0

    public init() {}

    public var isCurrent: Bool {
        condition.lock()
        defer { condition.unlock() }
        return current
    }

    public func cancel() {
        condition.lock()
        current = false
        condition.broadcast()
        condition.unlock()
    }

    func acquire() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while current,
              activeRequests >= Self.maximumConcurrentRequests
        {
            _ = condition.wait(
                until: Date().addingTimeInterval(0.01)
            )
        }
        guard current else { return false }
        activeRequests += 1
        return true
    }

    func release() {
        condition.lock()
        activeRequests -= 1
        condition.broadcast()
        condition.unlock()
    }
}

/// One `workspace/didChangeWatchedFiles` entry; the raw values are the LSP
/// `FileChangeType`.
public struct ExactFileChange: Equatable, Sendable {
    public enum Kind: Int, Sendable {
        case created = 1
        case changed = 2
        case deleted = 3
    }

    public let url: URL
    public let kind: Kind

    public init(url: URL, kind: Kind) {
        self.url = url
        self.kind = kind
    }

    /// What changes on disk under `root` when it goes from `old` to `new`.
    /// Symbolic links and gitlinks are never written to disk, so a path
    /// that becomes one is deleted.
    public static func changes(
        from old: any Snapshot,
        to new: any Snapshot,
        under root: URL
    ) -> [ExactFileChange] {
        func onDisk(_ snapshot: any Snapshot) -> [String: ContentID] {
            var files: [String: ContentID] = [:]
            for file in snapshot.listFiles()
                where file.fileMode != .symlink && file.fileMode != .gitlink
            {
                files[file.path] = file.contentID
            }
            return files
        }
        let before = onDisk(old)
        let after = onDisk(new)
        var changes: [(String, Kind)] = []
        for (path, content) in after {
            if let previous = before[path] {
                if previous != content { changes.append((path, .changed)) }
            } else {
                changes.append((path, .created))
            }
        }
        for path in before.keys where after[path] == nil {
            changes.append((path, .deleted))
        }
        return changes.sorted { $0.0 < $1.0 }.map {
            ExactFileChange(url: root.appendingPathComponent($0.0), kind: $0.1)
        }
    }
}

public protocol ExactSession: AnyObject, Sendable {
    var negotiatedCapabilities: ExactCapabilities { get }
    var readiness: ExactReadiness { get }
    var attribution: ExactAttribution { get }
    var onEnvironmentChange: (@Sendable (ExactAnalysisEnvironment) -> Void)? {
        get set
    }
    /// Called when a started server finishes loading (readiness goes from
    /// preparing to ready, with or without a request waiting on it);
    /// called at once when set on a ready session.
    var onReady: (@Sendable () -> Void)? { get set }
    /// The server process, for the standby memory limit; nil when unknown.
    var processIdentifier: Int32? { get }

    /// Moves a running session to `snapshot` (warm switch): requests pause,
    /// in-flight ones are cancelled, open documents close, `prepareFiles`
    /// rewrites the directory the server reads, `changes` are reported, and
    /// the call returns once the server confirms it took them in. On a
    /// throw the session is unavailable and must be replaced.
    func switchSnapshot(
        to snapshot: any Snapshot,
        profile: ExactProfileKey,
        changes: [ExactFileChange],
        configChanged: Bool,
        prepareFiles: () throws -> Void
    ) throws

    func definition(
        file: String,
        byteOffset: Int
    ) throws -> ExactDefinitionQueryResult
    /// `textDocument/typeDefinition` (P2); defaults to unavailable so test
    /// doubles that predate it keep compiling.
    func typeDefinition(
        file: String,
        byteOffset: Int
    ) throws -> ExactDefinitionQueryResult
    func implementations(
        file: String,
        byteOffset: Int
    ) throws -> [ExactLocation]?
    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool
    ) throws -> [ExactLocation]?
    func prepareCallHierarchy(
        file: String,
        byteOffset: Int
    ) throws -> [ExactCallHierarchyItem]?
    func incomingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]?
    func outgoingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]?
    func definition(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> ExactDefinitionQueryResult
    func typeDefinition(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> ExactDefinitionQueryResult
    func implementations(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> [ExactLocation]?
    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool,
        batch: ExactRequestBatch
    ) throws -> [ExactLocation]?
    func prepareCallHierarchy(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> [ExactCallHierarchyItem]?
    func incomingCalls(
        item: ExactCallHierarchyItem,
        batch: ExactRequestBatch
    ) throws -> [ExactCallRelation]?
    func outgoingCalls(
        item: ExactCallHierarchyItem,
        batch: ExactRequestBatch
    ) throws -> [ExactCallRelation]?
    /// `nil` when the session does not support hover.
    func hover(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> ExactHoverQueryResult?
    func cancel(batch: ExactRequestBatch)
    func cancel()
    func close()
}

public extension ExactSession {
    var onEnvironmentChange: (@Sendable (ExactAnalysisEnvironment) -> Void)? {
        get { nil }
        set {}
    }

    var onReady: (@Sendable () -> Void)? {
        get { nil }
        set {}
    }

    var processIdentifier: Int32? { nil }

    func switchSnapshot(
        to snapshot: any Snapshot,
        profile: ExactProfileKey,
        changes: [ExactFileChange],
        configChanged: Bool,
        prepareFiles: () throws -> Void
    ) throws {
        throw ExactError.unavailable("warm switch unsupported")
    }

    func definition(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> ExactDefinitionQueryResult {
        try inBatch(batch) { try definition(file: file, byteOffset: byteOffset) } ?? .cancelled
    }

    func typeDefinition(
        file: String,
        byteOffset: Int
    ) throws -> ExactDefinitionQueryResult {
        .unavailable("typeDefinition unsupported")
    }

    func typeDefinition(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> ExactDefinitionQueryResult {
        try inBatch(batch) { try typeDefinition(file: file, byteOffset: byteOffset) } ?? .cancelled
    }

    func implementations(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> [ExactLocation]? {
        try inBatch(batch) {
            try implementations(file: file, byteOffset: byteOffset)
        }
    }

    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool,
        batch: ExactRequestBatch
    ) throws -> [ExactLocation]? {
        try inBatch(batch) {
            try references(
                file: file,
                byteOffset: byteOffset,
                includeDeclaration: includeDeclaration
            )
        }
    }

    func prepareCallHierarchy(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> [ExactCallHierarchyItem]? {
        try inBatch(batch) {
            try prepareCallHierarchy(file: file, byteOffset: byteOffset)
        }
    }

    func incomingCalls(
        item: ExactCallHierarchyItem,
        batch: ExactRequestBatch
    ) throws -> [ExactCallRelation]? {
        try inBatch(batch) { try incomingCalls(item: item) }
    }

    func outgoingCalls(
        item: ExactCallHierarchyItem,
        batch: ExactRequestBatch
    ) throws -> [ExactCallRelation]? {
        try inBatch(batch) { try outgoingCalls(item: item) }
    }

    func hover(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> ExactHoverQueryResult? {
        nil
    }

    func cancel(batch: ExactRequestBatch) {
        batch.cancel()
    }

    private func inBatch<Result>(
        _ batch: ExactRequestBatch,
        _ request: () throws -> Result?
    ) throws -> Result? {
        guard batch.acquire() else { return nil }
        defer { batch.release() }
        guard batch.isCurrent else { return nil }
        return try request()
    }
}

public enum ExactError: Error, LocalizedError {
    case missingConfiguration(String)
    case invalidPath(String)
    case invalidUTF8(String)
    case invalidPosition(String, Int)
    case invalidDefinitionResponse(String)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .missingConfiguration(let path):
            "exact configuration not found: \(path)"
        case .invalidPath(let path): "invalid project-relative path: \(path)"
        case .invalidUTF8(let path): "source is not valid UTF-8: \(path)"
        case let .invalidPosition(path, offset):
            "byte offset \(offset) is outside a UTF-8 scalar boundary in \(path)"
        case .invalidDefinitionResponse(let detail):
            "invalid definition response: \(detail)"
        case .unavailable(let detail): "exact provider unavailable: \(detail)"
        }
    }
}

struct LSPPosition: Equatable {
    let line: Int
    let character: Int
}

struct LSPPositionMap {
    let bytes: [UInt8]
    private let lineStarts: [Int]

    init?(utf8 bytes: [UInt8]) {
        guard String(data: Data(bytes), encoding: .utf8) != nil else {
            return nil
        }
        self.bytes = bytes
        var starts = [0]
        for (offset, byte) in bytes.enumerated() where byte == 0x0A {
            starts.append(offset + 1)
        }
        lineStarts = starts
    }

    func position(forByteOffset offset: Int) -> LSPPosition? {
        guard offset >= 0, offset <= bytes.count else { return nil }
        let line = lastLineStart(atMost: offset)
        var byte = lineStarts[line]
        var utf16 = 0
        while byte < offset {
            let width = scalarWidth(firstByte: bytes[byte])
            guard byte + width <= offset else { return nil }
            utf16 += width == 4 ? 2 : 1
            byte += width
        }
        return LSPPosition(line: line, character: utf16)
    }

    func byteOffset(for position: LSPPosition) -> Int? {
        guard position.line >= 0,
              position.line < lineStarts.count,
              position.character >= 0
        else { return nil }

        let start = lineStarts[position.line]
        var end = position.line + 1 < lineStarts.count
            ? lineStarts[position.line + 1] - 1
            : bytes.count
        if end > start, bytes[end - 1] == 0x0D { end -= 1 }

        var byte = start
        var utf16 = 0
        while utf16 < position.character, byte < end {
            let width = scalarWidth(firstByte: bytes[byte])
            let units = width == 4 ? 2 : 1
            guard utf16 + units <= position.character else { return nil }
            byte += width
            utf16 += units
        }
        return utf16 == position.character ? byte : nil
    }

    func lineAndByteColumn(at offset: Int) -> (line: Int, column: Int)? {
        guard position(forByteOffset: offset) != nil else { return nil }
        let line = lastLineStart(atMost: offset)
        return (line + 1, offset - lineStarts[line] + 1)
    }

    private func lastLineStart(atMost offset: Int) -> Int {
        var low = 0
        var high = lineStarts.count
        while low < high {
            let middle = (low + high) / 2
            if lineStarts[middle] <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low - 1
    }

    private func scalarWidth(firstByte: UInt8) -> Int {
        switch firstByte {
        case 0x00...0x7F: 1
        case 0xC2...0xDF: 2
        case 0xE0...0xEF: 3
        case 0xF0...0xF4: 4
        default: preconditionFailure("validated UTF-8 contains an invalid lead byte")
        }
    }
}

/// Flattens an LSP `Hover` result (`MarkupContent`, `MarkedString` or an array
/// of `MarkedString`) into Markdown. Returns `nil` for an empty hover.
public func exactHoverMarkdown(_ value: Any) -> String? {
    guard let hover = value as? [String: Any],
          let contents = hover["contents"]
    else { return nil }
    func marked(_ item: Any) -> String? {
        if let text = item as? String { return text }
        guard let object = item as? [String: Any],
              let value = object["value"] as? String
        else { return nil }
        if let language = object["language"] as? String {
            return "```\(language)\n\(value)\n```"
        }
        return value
    }
    let markdown: String?
    if let items = contents as? [Any] {
        markdown = items.compactMap(marked).joined(separator: "\n\n")
    } else {
        markdown = marked(contents)
    }
    guard let markdown,
          !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return nil }
    return markdown
}

package struct ProfileSnapshot: Snapshot {
    package let snapshotID: SnapshotID
    package let objectFormat: GitObjectFormat
    package let sourceKind: SourceKind
    package let projectRootName: String
    package let configurationPaths: [String]
    package let languages: [LanguageID]
    package let wrapped: any Snapshot
    private let prefix: String

    package init?(_ wrapped: any Snapshot, prefix: String) {
        guard !prefix.isEmpty else { return nil }
        self.wrapped = wrapped
        self.prefix = prefix
        snapshotID = wrapped.snapshotID
        objectFormat = wrapped.objectFormat
        sourceKind = wrapped.sourceKind
        projectRootName = wrapped.projectRootName
        languages = wrapped.languages
        configurationPaths = wrapped.configurationPaths.filter {
            $0.hasPrefix("\(prefix)/")
        }.map { String($0.dropFirst(prefix.count + 1)) }
    }

    package func listFiles() -> [(
        path: String,
        contentID: ContentID,
        fileMode: FileMode
    )] {
        wrapped.listFiles().filter { file in
            file.path.hasPrefix("\(prefix)/")
        }.map { file in
            (
                String(file.path.dropFirst(prefix.count + 1)),
                file.contentID,
                file.fileMode
            )
        }
    }

    package func readBytes(path: String) throws -> [UInt8] {
        try wrapped.readBytes(path: "\(prefix)/\(path)")
    }

    package func fileSize(path: String) throws -> UInt64 {
        try wrapped.fileSize(path: "\(prefix)/\(path)")
    }
}
