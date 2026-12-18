// TLA+ spec: specs/tla/LSPSessionClient.tla
#if os(macOS)
import CProcessGuard
#endif
import CodeInsightGit
import Darwin
import Foundation

public enum LSPError: Error, LocalizedError {
    case invalidFrame(String)
    case invalidMessage
    case requestFailed(code: Int?, message: String)
    case timeout(String)
    case cancelled(String)
    case connectionClosed
    case childProcessGuardUnavailable
    case processExited(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .invalidFrame(let detail): "invalid LSP frame: \(detail)"
        case .invalidMessage: "LSP message is not a JSON object"
        case let .requestFailed(code, message):
            "LSP request failed\(code.map { " (\($0))" } ?? ""): \(message)"
        case .timeout(let method): "LSP request timed out: \(method)"
        case .cancelled(let method): "LSP request cancelled: \(method)"
        case .connectionClosed: "LSP connection closed"
        case .childProcessGuardUnavailable:
            "LSP child process crash guard unavailable"
        case let .processExited(status, stderr):
            "LSP process exited (\(status)): \(stderr)"
        }
    }
}

public enum LSPFraming {
    public static func encode(_ message: [String: Any]) throws -> Data {
        let body = try JSONSerialization.data(
            withJSONObject: message,
            options: [.sortedKeys]
        )
        var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
        frame.append(body)
        return frame
    }
}

public struct LSPFrameDecoder {
    private static let separator = Data([13, 10, 13, 10])
    private var buffer = Data()

    public init() {}

    public mutating func append<D: DataProtocol>(
        _ bytes: D
    ) throws -> [[String: Any]] {
        buffer.append(contentsOf: bytes)
        var messages: [[String: Any]] = []

        while let headerRange = buffer.range(of: Self.separator) {
            guard let header = String(
                data: buffer[..<headerRange.lowerBound],
                encoding: .ascii
            ) else {
                throw LSPError.invalidFrame("header is not ASCII")
            }
            let contentLength = header.components(separatedBy: "\r\n")
                .compactMap { line -> Int? in
                    let parts = line.split(
                        separator: ":",
                        maxSplits: 1,
                        omittingEmptySubsequences: false
                    )
                    guard parts.count == 2,
                          parts[0].trimmingCharacters(in: .whitespaces)
                            .lowercased() == "content-length"
                    else { return nil }
                    return Int(parts[1].trimmingCharacters(in: .whitespaces))
                }
                .first
            guard let contentLength, contentLength >= 0 else {
                throw LSPError.invalidFrame("missing or invalid Content-Length")
            }

            let bodyStart = headerRange.upperBound
            guard contentLength <= Int.max - bodyStart else {
                throw LSPError.invalidFrame("Content-Length overflow")
            }
            let bodyEnd = bodyStart + contentLength
            guard buffer.count >= bodyEnd else { break }
            let body = buffer[bodyStart..<bodyEnd]
            guard String(data: body, encoding: .utf8) != nil else {
                throw LSPError.invalidFrame("body is not UTF-8")
            }
            guard let message = try JSONSerialization.jsonObject(with: body)
                as? [String: Any]
            else {
                throw LSPError.invalidMessage
            }
            messages.append(message)
            buffer.removeSubrange(..<bodyEnd)
        }
        return messages
    }
}

/// A location's file as read once per response: its reported path, the
/// URL named in errors, and its position map.
typealias ExactLocationFiles = [String: (file: String?, url: URL, map: LSPPositionMap)]

/// Reads a file a server names that the snapshot does not hold (a
/// dependency): the URL to report for it and its bytes.
typealias LSPDependencyReader = @Sendable (URL) throws -> (url: URL, bytes: [UInt8])

/// A dependency on this Mac, reported by its real path: it may be reached
/// through a link borrowed from the workspace.
let localDependencyFile: LSPDependencyReader = { url in
    let resolved = url.resolvingSymlinksInPath()
    return (resolved, [UInt8](try Data(contentsOf: resolved, options: .mappedIfSafe)))
}

func parseExactLocation(
    _ object: [String: Any],
    projectURL: URL,
    snapshot: any Snapshot,
    dependencyFile: LSPDependencyReader = localDependencyFile
) throws -> ExactLocation {
    var files: ExactLocationFiles = [:]
    return try parseExactLocation(
        object, projectURL: projectURL, snapshot: snapshot, files: &files, dependencyFile: dependencyFile
    )
}

/// `files` keeps each file read and mapped once while one response with
/// many locations (references, call sites) is converted.
func parseExactLocation(
    _ object: [String: Any],
    projectURL: URL,
    snapshot: any Snapshot,
    files: inout ExactLocationFiles,
    dependencyFile: LSPDependencyReader = localDependencyFile
) throws -> ExactLocation {
    guard let uri = (object["targetUri"] ?? object["uri"]) as? String,
          let range = (object["targetSelectionRange"] ?? object["range"])
            as? [String: Any],
          let start = range["start"] as? [String: Any],
          let line = (start["line"] as? NSNumber)?.intValue,
          let character = (start["character"] as? NSNumber)?.intValue,
          let url = URL(string: uri), url.isFileURL
    else {
        throw ExactError.invalidDefinitionResponse(String(describing: object))
    }
    if files[uri] == nil {
        files[uri] = try exactLocationFile(
            url, projectURL: projectURL, snapshot: snapshot, dependencyFile: dependencyFile
        )
    }
    let (relative, targetURL, map) = files[uri]!
    guard let byteOffset = map.byteOffset(
        for: LSPPosition(line: line, character: character)
    ), let coordinate = map.lineAndByteColumn(at: byteOffset) else {
        throw ExactError.invalidDefinitionResponse(
            "position \(line):\(character) is outside \(targetURL.path)"
        )
    }
    return ExactLocation(
        file: relative ?? targetURL.path,
        byteOffset: byteOffset,
        line: coordinate.line,
        column: coordinate.column
    )
}

private func exactLocationFile(
    _ url: URL,
    projectURL: URL,
    snapshot: any Snapshot,
    dependencyFile: LSPDependencyReader
) throws -> (file: String?, url: URL, map: LSPPositionMap) {
    var targetURL = url.standardizedFileURL
    var relative = projectRelativePath(
        of: targetURL,
        projectURL: projectURL
    )
    let bytes: [UInt8]
    if let path = relative, let captured = try snapshotBytesIfPresent(path: path, snapshot: snapshot) {
        bytes = captured
    } else {
        // Not a snapshot file: a dependency. Report the path the reader
        // gives, never a project-relative one the snapshot cannot serve.
        relative = nil
        (targetURL, bytes) = try dependencyFile(targetURL)
    }
    guard let map = LSPPositionMap(utf8: bytes) else {
        throw ExactError.invalidUTF8(targetURL.path)
    }
    return (relative, targetURL, map)
}

func snapshotBytesIfPresent(path: String, snapshot: any Snapshot) throws -> [UInt8]? {
    do {
        return try snapshot.readBytes(path: path)
    } catch GitError.missingPath {
        return nil
    }
}

func projectRelativePath(of url: URL, projectURL: URL) -> String? {
    let rootComponents = projectURL.pathComponents
    let components = url.standardizedFileURL.pathComponents
    guard components.starts(with: rootComponents) else { return nil }
    return components.dropFirst(rootComponents.count).joined(separator: "/")
}

func relativeProjectPath(
    _ input: String,
    projectURL: URL
) throws -> String {
    let candidate = input.hasPrefix("/")
        ? URL(fileURLWithPath: input)
        : projectURL.appendingPathComponent(input)
    guard let relative = projectRelativePath(
        of: candidate.standardizedFileURL,
        projectURL: projectURL
    ), !relative.isEmpty
    else { throw ExactError.invalidPath(input) }
    return relative
}

func parseCallHierarchyItems(
    _ value: Any,
    projectURL: URL,
    snapshot: any Snapshot,
    dependencyFile: LSPDependencyReader = localDependencyFile
) throws -> [ExactCallHierarchyItem]? {
    if value is NSNull { return nil }
    guard let objects = value as? [[String: Any]] else {
        throw ExactError.invalidDefinitionResponse(String(describing: value))
    }
    var files: ExactLocationFiles = [:]
    return try objects.map {
        try parseCallHierarchyItem(
            $0,
            projectURL: projectURL,
            snapshot: snapshot,
            files: &files,
            dependencyFile: dependencyFile
        )
    }
}

func parseCallHierarchyItem(
    _ object: [String: Any],
    projectURL: URL,
    snapshot: any Snapshot,
    files: inout ExactLocationFiles,
    dependencyFile: LSPDependencyReader = localDependencyFile
) throws -> ExactCallHierarchyItem {
    guard let name = object["name"] as? String,
          let kind = (object["kind"] as? NSNumber)?.intValue,
          let uri = object["uri"] as? String,
          let range = object["range"] as? [String: Any],
          let selectionRange = object["selectionRange"] as? [String: Any]
    else {
        throw ExactError.invalidDefinitionResponse(String(describing: object))
    }
    let data: Data?
    if let value = object["data"] {
        data = try JSONSerialization.data(
            withJSONObject: value,
            options: [.fragmentsAllowed, .sortedKeys]
        )
    } else {
        data = nil
    }
    return ExactCallHierarchyItem(
        name: name,
        kind: kind,
        uri: uri,
        range: try parseExactLocation(
            ["uri": uri, "range": range],
            projectURL: projectURL,
            snapshot: snapshot,
            files: &files,
            dependencyFile: dependencyFile
        ),
        selectionRange: try parseExactLocation(
            ["uri": uri, "range": selectionRange],
            projectURL: projectURL,
            snapshot: snapshot,
            files: &files,
            dependencyFile: dependencyFile
        ),
        data: data
    )
}

func parseCallRelations(
    _ value: Any,
    itemKey: String,
    callSiteURI: (ExactCallHierarchyItem) -> String,
    projectURL: URL,
    snapshot: any Snapshot,
    dependencyFile: LSPDependencyReader = localDependencyFile
) throws -> [ExactCallRelation]? {
    if value is NSNull { return nil }
    guard let objects = value as? [[String: Any]] else {
        throw ExactError.invalidDefinitionResponse(String(describing: value))
    }
    var files: ExactLocationFiles = [:]
    return try objects.map { object in
        guard let itemObject = object[itemKey] as? [String: Any],
              let ranges = object["fromRanges"] as? [[String: Any]]
        else {
            throw ExactError.invalidDefinitionResponse(
                String(describing: object)
            )
        }
        let item = try parseCallHierarchyItem(
            itemObject,
            projectURL: projectURL,
            snapshot: snapshot,
            files: &files,
            dependencyFile: dependencyFile
        )
        let uri = callSiteURI(item)
        return ExactCallRelation(
            item: item,
            callSites: try ranges.map {
                try parseExactLocation(
                    ["uri": uri, "range": $0],
                    projectURL: projectURL,
                    snapshot: snapshot,
                    files: &files,
                    dependencyFile: dependencyFile
                )
            }
        )
    }
}

func exactLSPRange(
    for location: ExactLocation,
    projectURL: URL,
    snapshot: any Snapshot,
    dependencyFile: LSPDependencyReader = localDependencyFile
) throws -> [String: Any] {
    let bytes: [UInt8]
    if location.file.hasPrefix("/") {
        bytes = try dependencyFile(URL(fileURLWithPath: location.file)).bytes
    } else {
        bytes = try snapshot.readBytes(
            path: try relativeProjectPath(
                location.file,
                projectURL: projectURL
            )
        )
    }
    guard let map = LSPPositionMap(utf8: bytes) else {
        throw ExactError.invalidUTF8(location.file)
    }
    guard let position = map.position(forByteOffset: location.byteOffset) else {
        throw ExactError.invalidPosition(location.file, location.byteOffset)
    }
    return [
        "start": ["line": position.line, "character": position.character],
        "end": ["line": position.line, "character": position.character],
    ]
}

func exactLocations(
    _ value: Any,
    projectURL: URL,
    snapshot: any Snapshot,
    dependencyFile: LSPDependencyReader = localDependencyFile
) throws -> [ExactLocation]? {
    if value is NSNull { return nil }
    let objects: [[String: Any]]
    if let dictionary = value as? [String: Any] {
        objects = [dictionary]
    } else if let array = value as? [[String: Any]] {
        objects = array
    } else {
        throw ExactError.invalidDefinitionResponse(String(describing: value))
    }
    var files: ExactLocationFiles = [:]
    return try objects.map {
        try parseExactLocation(
            $0,
            projectURL: projectURL,
            snapshot: snapshot,
            files: &files,
            dependencyFile: dependencyFile
        )
    }
}

/// Maps file URIs between the root a session reads and the root its server
/// sees: a remote project's local placeholder and the remote directory.
/// Outgoing messages go local → remote, incoming ones remote → local, so a
/// path the rest of the app reads from disk by mistake lands in the empty
/// placeholder. Paths compare by decoded components (`%40` and `%20`
/// spellings agree, `/proj` never matches `/proj2`); URIs outside the root
/// and call hierarchy `data` pass untouched.
public struct LSPURIRewrite: Sendable {
    let local: [String]
    let remote: [String]

    public init(local: URL, remote: String) {
        self.local = local.standardizedFileURL.pathComponents
        self.remote = URL(fileURLWithPath: remote, isDirectory: true).standardizedFileURL.pathComponents
    }

    func outgoing(_ message: [String: Any]) -> [String: Any] {
        Self.rewrite(message, from: local, to: remote) as? [String: Any] ?? message
    }

    func incoming(_ message: [String: Any]) -> [String: Any] {
        Self.rewrite(message, from: remote, to: local) as? [String: Any] ?? message
    }

    private static func rewrite(_ value: Any, from: [String], to: [String]) -> Any {
        if let text = value as? String {
            guard text.hasPrefix("file://"), let url = URL(string: text), url.isFileURL else { return text }
            let components = url.standardizedFileURL.pathComponents
            guard components.count > 1, from.count > 1, components.starts(with: from) else { return text }
            let path = NSString.path(withComponents: to + components.dropFirst(from.count))
            return URL(fileURLWithPath: path, isDirectory: text.hasSuffix("/")).absoluteString
        }
        if let object = value as? [String: Any] {
            var result = object
            for (key, item) in object where key != "data" {
                result[key] = rewrite(item, from: from, to: to)
            }
            return result
        }
        if let array = value as? [Any] {
            return array.map { rewrite($0, from: from, to: to) }
        }
        return value
    }
}

public final class LSPClient: @unchecked Sendable {
    #if os(macOS)
    private let process: Process?
    #endif
    private let inputHandle: FileHandle
    private let outputHandle: FileHandle
    private let errorHandle: FileHandle?
    private let condition = NSCondition()
    private let serverReplyQueue = DispatchQueue(label: "CodeInsight.LSPClient.serverReply")
    // NSCondition waits take wall-clock dates; keep the I/O budget on the monotonic clock.
    private static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var writing = false
    private var decoder = LSPFrameDecoder()
    private var nextID = 1
    private var pendingRequestIDs: Set<Int> = []
    private var cancelledRequestIDs: Set<Int> = []
    private var responses: [Int: [String: Any]] = [:]
    private var stderr = Data()
    private var serverDiagnostics = ""
    private var serverIsQuiescent = false
    /// A `$/progress` title whose end makes the server quiescent (gopls's
    /// workspace load), and that progress's token once it began.
    private var loadProgressTitle: String?
    private var loadProgressToken: String?
    private var loadProgressBegan = false
    /// A server tracked by `loadProgressTitle` that has not begun it this
    /// long after `initialized` is taken as loaded.
    static let loadProgressWindow: TimeInterval = 5
    /// Published diagnostics the diagnostic text carries: per document,
    /// the first message `keepsPublishedDiagnostic` accepts in its latest
    /// publication, so one stays in the text while any document has one.
    private var keepsPublishedDiagnostic: (@Sendable (_ uri: String, _ message: String) -> Bool)?
    private var keptPublishedDiagnostics: [String: String] = [:]
    /// Readiness signals in arrival order (`$/progress` begin/end,
    /// `experimental/serverStatus`, `window/logMessage`) for confirming a
    /// warm switch; `signalBase` counts the entries trimmed from the front.
    private var signals: [(method: String, params: [String: Any])] = []
    private var signalBase = 0
    private var readError: Error?
    private var reachedEOF = false
    private var closed = false
    private var closing = false
    private var handlesReleased = false
    private var terminationObserver: (@Sendable (Int32) -> Void)?
    private var diagnosticObserver: (@Sendable (String) -> Void)?
    /// `workspace/configuration` answers by section; other sections get null.
    private let configuration: [String: Any]
    private let uriRewrite: LSPURIRewrite?

    public private(set) var didForceKill = false
    public private(set) var didReap = false

    public var isRunning: Bool {
        condition.lock()
        defer { condition.unlock() }
        return transportIsOpen
    }

    public var processIdentifier: Int32? {
        #if os(macOS)
        process?.processIdentifier
        #else
        nil
        #endif
    }

    var diagnosticText: String {
        condition.lock()
        defer { condition.unlock() }
        return diagnosticTextLocked
    }

    var diagnosticSummary: String {
        condition.lock()
        defer { condition.unlock() }
        let errors = String(decoding: stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let text = errors.isEmpty
            ? serverDiagnostics.trimmingCharacters(in: .whitespacesAndNewlines)
            : errors
        return text.count > 1_000 ? "…" + text.suffix(1_000) : text
    }

    var isQuiescent: Bool {
        condition.lock()
        defer { condition.unlock() }
        return serverIsQuiescent
    }

    private var diagnosticTextLocked: String {
        return String(decoding: stderr, as: UTF8.self)
            + serverDiagnostics
            + (keptPublishedDiagnostics.values.min().map {
                "\ntextDocument/publishDiagnostics: \($0)"
            } ?? "")
    }

    #if os(macOS)
    /// `preamble` goes to the process's standard input before any message
    /// (the launch script of a remote server; at most 60 000 bytes, so the
    /// pipe takes it before the process starts reading). `uriRewrite` maps
    /// every message's file URIs.
    public init(
        executableURL: URL,
        arguments: [String] = [],
        workingDirectory: URL? = nil,
        environment: [String: String]? = nil,
        configuration: [String: Any] = [:],
        preamble: [UInt8] = [],
        uriRewrite: LSPURIRewrite? = nil
    ) throws {
        guard preamble.count <= 60_000 else { throw LSPError.connectionClosed }
        self.configuration = configuration
        self.uriRewrite = uriRewrite
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        self.process = process
        inputHandle = input.fileHandleForWriting
        outputHandle = output.fileHandleForReading
        errorHandle = errors.fileHandleForReading
        if !preamble.isEmpty { inputHandle.write(Data(preamble)) }
        guard Self.configureWritePipe(inputHandle) else {
            let error = NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno)
            )
            releaseHandles()
            throw error
        }
        guard ci_process_guard_install() else {
            releaseHandles()
            throw LSPError.childProcessGuardUnavailable
        }
        installHandlers()
        do {
            try process.run()
        } catch {
            releaseHandles()
            throw error
        }
        guard ci_process_guard_register(
            process.processIdentifier,
            getpgid(process.processIdentifier) == process.processIdentifier
        ) else {
            let pid = process.processIdentifier
            if getpgid(pid) == pid {
                Darwin.kill(-pid, SIGKILL)
            }
            Darwin.kill(pid, SIGKILL)
            process.waitUntilExit()
            releaseHandles()
            throw LSPError.childProcessGuardUnavailable
        }
        if !process.isRunning {
            ci_process_guard_unregister(process.processIdentifier)
        }
    }
    #endif

    /// Takes ownership of the client endpoints. Simulate peer EOF by closing the server endpoint.
    init(
        readHandle: FileHandle,
        writeHandle: FileHandle,
        errorReadHandle: FileHandle? = nil,
        configuration: [String: Any] = [:],
        uriRewrite: LSPURIRewrite? = nil
    ) {
        self.configuration = configuration
        self.uriRewrite = uriRewrite
        #if os(macOS)
        process = nil
        #endif
        inputHandle = writeHandle
        outputHandle = readHandle
        errorHandle = errorReadHandle
        precondition(
            Self.configureWritePipe(inputHandle),
            "failed to configure LSP write pipe"
        )
        installHandlers()
    }

    private static func configureWritePipe(_ handle: FileHandle) -> Bool {
        let fd = handle.fileDescriptor
        let flags = Darwin.fcntl(fd, F_GETFL)
        return flags != -1 && Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1
            && Darwin.fcntl(fd, F_SETNOSIGPIPE, 1) != -1
    }

    public func observeTermination(
        _ observer: @escaping @Sendable (Int32) -> Void
    ) {
        condition.lock()
        #if os(macOS)
        if let process, !process.isRunning {
            let status = process.terminationStatus
            condition.unlock()
            observer(status)
            return
        }
        #endif
        #if os(iOS)
        if reachedEOF {
            condition.unlock()
            observer(-1)
            return
        }
        #endif
        terminationObserver = observer
        condition.unlock()
    }

    public func observeDiagnostics(
        _ observer: @escaping @Sendable (String) -> Void
    ) {
        condition.lock()
        diagnosticObserver = observer
        let diagnostic = diagnosticTextLocked
        condition.unlock()
        if !diagnostic.isEmpty { observer(diagnostic) }
    }

    @discardableResult
    public func initialize(
        rootURL: URL,
        initializationOptions: [String: Any] = [:],
        timeout: TimeInterval
    ) throws -> Any {
        let result = try request("initialize", params: [
            // Sandboxed servers cannot probe the parent with kill(pid, 0).
            // CProcessGuard already reaps them when the client exits or crashes.
            "processId": NSNull(),
            "clientInfo": ["name": "CodeInsight", "version": "4"],
            "rootUri": rootURL.absoluteString,
            "workspaceFolders": [[
                "uri": rootURL.absoluteString,
                "name": rootURL.lastPathComponent,
            ]],
            "capabilities": [
                "textDocument": [
                    "callHierarchy": [String: Any](),
                    "definition": ["linkSupport": true],
                    "hover": ["contentFormat": ["markdown", "plaintext"]],
                    "implementation": ["linkSupport": true],
                    "references": [String: Any](),
                ],
                "window": ["workDoneProgress": true],
                "workspace": ["configuration": true],
                "experimental": ["serverStatusNotification": true],
            ],
            "initializationOptions": initializationOptions,
            "trace": "off",
        ], timeout: timeout)
        try notify("initialized", params: [:], timeout: timeout)
        condition.lock()
        let tracksLoad = loadProgressTitle != nil
        condition.unlock()
        if tracksLoad {
            DispatchQueue.global().asyncAfter(
                deadline: .now() + Self.loadProgressWindow
            ) { [weak self] in self?.loadProgressNeverBegan() }
        }
        return result
    }

    /// Call before `initialize`.
    func keepPublishedDiagnostics(matching keeps: @escaping @Sendable (_ uri: String, _ message: String) -> Bool) {
        condition.lock()
        keepsPublishedDiagnostic = keeps
        condition.unlock()
    }

    /// Call before `initialize`: the server is quiescent once a `$/progress`
    /// with this title ends.
    func trackLoadProgress(title: String) {
        condition.lock()
        loadProgressTitle = title
        condition.unlock()
    }

    private func loadProgressNeverBegan() {
        condition.lock()
        guard !loadProgressBegan, !serverIsQuiescent else {
            condition.unlock()
            return
        }
        serverIsQuiescent = true
        let observer = diagnosticObserver
        let diagnostic = diagnosticTextLocked
        condition.broadcast()
        condition.unlock()
        observer?(diagnostic)
    }

    public func notify(_ method: String, params: Any? = nil, timeout: TimeInterval = 30) throws {
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let params { message["params"] = params }
        try send(message, method: method, deadline: Self.uptime + timeout)
    }

    public func request(
        _ method: String,
        params: Any? = nil,
        timeout: TimeInterval,
        shouldStart: @Sendable () -> Bool = { true }
    ) throws -> Any {
        let deadline = Self.uptime + timeout
        condition.lock()
        guard !closed else {
            condition.unlock()
            throw LSPError.connectionClosed
        }
        guard shouldStart() else {
            condition.unlock()
            throw LSPError.cancelled(method)
        }
        let id = nextID
        nextID += 1
        pendingRequestIDs.insert(id)
        condition.unlock()
        defer {
            condition.lock()
            pendingRequestIDs.remove(id)
            cancelledRequestIDs.remove(id)
            responses.removeValue(forKey: id)
            condition.unlock()
        }

        var message: [String: Any] = [
            "jsonrpc": "2.0", "id": id, "method": method,
        ]
        if let params { message["params"] = params }
        try send(message, method: method, deadline: deadline, requestID: id)
        condition.lock()
        defer { condition.unlock() }
        while responses[id] == nil,
              !cancelledRequestIDs.contains(id),
              readError == nil,
              !reachedEOF,
              transportIsOpen, Self.uptime < deadline
        {
            _ = condition.wait(until: Date(timeIntervalSinceNow: deadline - Self.uptime))
        }

        if cancelledRequestIDs.contains(id) { throw LSPError.cancelled(method) }
        if let response = responses[id] {
            if let error = response["error"] as? [String: Any] {
                let code = (error["code"] as? NSNumber)?.intValue
                let message = error["message"] as? String
                    ?? String(describing: error)
                throw LSPError.requestFailed(code: code, message: message)
            }
            return response["result"] ?? NSNull()
        }
        if let readError { throw readError }
        #if os(macOS)
        if let process, !process.isRunning {
            let detail = String(decoding: stderr, as: UTF8.self)
            throw LSPError.processExited(process.terminationStatus, detail)
        }
        #endif
        if reachedEOF { throw LSPError.connectionClosed }
        throw LSPError.timeout(method)
    }

    func waitForQuiescence(
        method: String,
        timeout: TimeInterval,
        shouldContinue: @Sendable () -> Bool = { true }
    ) throws {
        condition.lock()
        let deadline = Date().addingTimeInterval(max(0, timeout))
        while !serverIsQuiescent,
              shouldContinue(),
              readError == nil,
              !reachedEOF,
              transportIsOpen,
              Date() < deadline
        {
            _ = condition.wait(
                until: min(deadline, Date().addingTimeInterval(0.01))
            )
        }
        defer { condition.unlock() }
        if serverIsQuiescent { return }
        if !shouldContinue() { throw LSPError.cancelled(method) }
        if let readError { throw readError }
        #if os(macOS)
        if let process, !process.isRunning {
            let detail = String(decoding: stderr, as: UTF8.self)
            throw LSPError.processExited(process.terminationStatus, detail)
        }
        #endif
        if reachedEOF || closed { throw LSPError.connectionClosed }
        throw LSPError.timeout(method)
    }

    /// Position after the newest recorded signal; pass it to
    /// `waitForSignal(after:)` to see only what arrives later.
    var signalMark: Int {
        condition.lock()
        defer { condition.unlock() }
        return signalBase + signals.count
    }

    /// Waits for the first signal after `mark` that `matches`, and returns
    /// its params with the mark just past it; nil when `timeout` passes
    /// first. Throws when the server goes away or `shouldContinue` stops.
    func waitForSignal(
        after mark: Int,
        timeout: TimeInterval,
        shouldContinue: @Sendable () -> Bool = { true },
        matching matches: (String, [String: Any]) -> Bool
    ) throws -> (mark: Int, params: [String: Any])? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(max(0, timeout))
        var next = mark
        while true {
            next = max(next, signalBase)
            while next < signalBase + signals.count {
                let signal = signals[next - signalBase]
                next += 1
                if matches(signal.method, signal.params) {
                    return (next, signal.params)
                }
            }
            if let readError { throw readError }
            #if os(macOS)
            if let process, !process.isRunning {
                let detail = String(decoding: stderr, as: UTF8.self)
                throw LSPError.processExited(process.terminationStatus, detail)
            }
            #endif
            if reachedEOF || closed { throw LSPError.connectionClosed }
            if !shouldContinue() { throw LSPError.cancelled("readiness signal") }
            guard Date() < deadline else { return nil }
            _ = condition.wait(
                until: min(deadline, Date().addingTimeInterval(0.01))
            )
        }
    }

    public func cancelOutstandingRequests() {
        condition.lock()
        let ids = Array(pendingRequestIDs)
        cancelledRequestIDs.formUnion(ids)
        condition.broadcast()
        condition.unlock()
        // Cancellation takes effect locally even if the server cannot read.
        // Give all advisory notifications one short, shared write budget.
        let deadline = Self.uptime + 0.05
        for id in ids where Self.uptime < deadline {
            try? send(
                ["jsonrpc": "2.0", "method": "$/cancelRequest", "params": ["id": id]],
                method: "$/cancelRequest", deadline: deadline
            )
        }
    }

    public func close(grace: TimeInterval = 1) {
        condition.lock()
        guard !closed, !closing else {
            condition.unlock()
            return
        }
        closing = true
        condition.unlock()

        cancelOutstandingRequests()
        let grace = max(0.01, grace)
        if isRunning {
            _ = try? request("shutdown", timeout: grace)
            try? notify("exit", timeout: grace)
        }

        #if os(macOS)
        if let process {
            if !waitForExit(grace) {
                process.terminate()
                if !waitForExit(grace) {
                    didForceKill = true
                    Darwin.kill(process.processIdentifier, SIGKILL)
                    process.waitUntilExit()
                    didReap = true
                }
            }
            ci_process_guard_unregister(process.processIdentifier)
        }
        #endif
        finishClose()
    }

    deinit {
        outputHandle.readabilityHandler = nil
        errorHandle?.readabilityHandler = nil
        #if os(macOS)
        if let process, process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
        if let process {
            ci_process_guard_unregister(process.processIdentifier)
        }
        #endif
        releaseHandles()
    }

    private var transportIsOpen: Bool {
        #if os(macOS)
        if let process { return process.isRunning }
        #endif
        return !reachedEOF && !closed
    }

    private func installHandlers() {
        outputHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            guard !data.isEmpty else {
                // EOF on stdout: stop monitoring this stream before waking
                // waiters so no further callbacks are scheduled. Already
                // received messages and diagnostics stay intact.
                handle.readabilityHandler = nil
                condition.lock()
                reachedEOF = true
                #if os(iOS)
                let observer = closing ? nil : terminationObserver
                #endif
                condition.broadcast()
                condition.unlock()
                #if os(iOS)
                observer?(-1)
                #endif
                return
            }
            receive(data)
        }
        errorHandle?.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else {
                // EOF on stderr ends only this stream's monitor; it does not
                // close the whole transport while stdout is still open.
                handle.readabilityHandler = nil
                return
            }
            condition.lock()
            stderr.append(data)
            if stderr.count > 16_384 {
                stderr = Data(stderr.suffix(16_384))
            }
            let observer = diagnosticObserver
            let diagnostic = diagnosticTextLocked
            condition.unlock()
            observer?(diagnostic)
        }
        #if os(macOS)
        process?.terminationHandler = { [weak self] process in
            ci_process_guard_unregister(process.processIdentifier)
            guard let self else { return }
            condition.lock()
            let observer = terminationObserver
            condition.broadcast()
            condition.unlock()
            observer?(process.terminationStatus)
        }
        #endif
    }

    private func send(
        _ message: [String: Any], method: String, deadline: TimeInterval, requestID: Int? = nil
    ) throws {
        let data = try LSPFraming.encode(uriRewrite?.outgoing(message) ?? message)
        try sendEncoded(data, method: method, deadline: deadline, requestID: requestID)
    }

    private func sendEncoded(
        _ data: Data, method: String, deadline: TimeInterval, requestID: Int? = nil
    ) throws {
        condition.lock()
        defer { condition.unlock() }
        // A queued request can expire or be cancelled without touching the pipe.
        while writing {
            try checkWrite(method: method, requestID: requestID, deadline: deadline, bytesSent: 0)
            _ = condition.wait(until: Date(timeIntervalSinceNow: deadline - Self.uptime))
        }
        writing = true
        defer { writing = false; condition.broadcast() }

        try data.withUnsafeBytes { bytes in
            var offset = 0
            do {
                while offset < bytes.count {
                    try checkWrite(method: method, requestID: requestID, deadline: deadline, bytesSent: offset)
                    let fd = inputHandle.fileDescriptor
                    let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if n > 0 {
                        offset += n
                    } else if n < 0 && errno == EAGAIN {
                        // Wait for capacity without blocking response handling, cancellation or close.
                        // The writer owns the fd until it relinquishes the frame.
                        let ms = Int32(min(50, max(1, ceil((deadline - Self.uptime) * 1000))))
                        var pipe = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        condition.unlock()
                        let ready = Darwin.poll(&pipe, 1, ms)
                        let pollError = errno
                        condition.lock()
                        if ready < 0 && pollError != EINTR { throw LSPError.connectionClosed }
                    } else if n == 0 || errno != EINTR {
                        throw LSPError.connectionClosed
                    }
                }
            } catch {
                // A header/body prefix cannot be followed by another JSON-RPC frame.
                if offset > 0 {
                    try? inputHandle.close()
                    discardWriteStreamLocked()
                }
                throw error
            }
        }
    }

    /// Called with condition held. An already-started frame may finish after
    /// cancellation so a responsive server and later requests keep their stream.
    private func checkWrite(method: String, requestID: Int?, deadline: TimeInterval, bytesSent: Int) throws {
        if let readError { throw readError }
        // A server may close stdout immediately after its initialize reply.
        // It can still accept the matching initialized notification on stdin.
        guard !closed, !handlesReleased, requestID == nil || !reachedEOF,
              !closing || method == "shutdown" || method == "exit"
        else { throw LSPError.connectionClosed }
        let cancelled = requestID.map { cancelledRequestIDs.contains($0) } ?? false
        let timedOut = Self.uptime >= deadline
        if cancelled && (bytesSent == 0 || timedOut) { throw LSPError.cancelled(method) }
        if timedOut { throw LSPError.timeout(method) }
    }

    private func discardWriteStreamLocked() {
        readError = LSPError.connectionClosed
        condition.broadcast()
        #if os(macOS)
        if let process, process.isRunning {
            didForceKill = true
            Darwin.kill(process.processIdentifier, SIGKILL)
        }
        #endif
    }

    private func receive(_ data: Data) {
        var serverRequests: [(id: Any, method: String, params: Any?)] = []
        var diagnosticsChanged = false
        condition.lock()
        let wasQuiescent = serverIsQuiescent
        do {
            for received in try decoder.append(data) {
                let message = uriRewrite?.incoming(received) ?? received
                if let method = message["method"] as? String,
                   let id = message["id"]
                {
                    serverRequests.append((id, method, message["params"]))
                } else if let method = message["method"] as? String {
                    if method == "experimental/serverStatus",
                       let params = message["params"] as? [String: Any],
                       let quiescent = params["quiescent"] as? Bool
                    {
                        serverIsQuiescent = quiescent
                    }
                    if let params = message["params"] as? [String: Any] {
                        recordSignal(method: method, params: params)
                    }
                    if method == "textDocument/publishDiagnostics",
                       let keeps = keepsPublishedDiagnostic,
                       let params = message["params"] as? [String: Any],
                       let uri = params["uri"] as? String
                    {
                        let kept = (params["diagnostics"] as? [[String: Any]] ?? [])
                            .lazy.compactMap { $0["message"] as? String }
                            .first(where: { keeps(uri, $0) })
                        if keptPublishedDiagnostics[uri] != kept {
                            keptPublishedDiagnostics[uri] = kept
                            diagnosticsChanged = true
                        }
                    }
                    if method == "window/showMessage"
                        || method == "window/logMessage"
                        || method.localizedCaseInsensitiveContains("status")
                    {
                        serverDiagnostics += "\n\(method): \(String(describing: message["params"]))"
                        if serverDiagnostics.utf8.count > 65_536 {
                            serverDiagnostics = String(serverDiagnostics.suffix(32_768))
                        }
                        diagnosticsChanged = true
                    }
                } else if let id = (message["id"] as? NSNumber)?.intValue,
                          pendingRequestIDs.contains(id)
                {
                    responses[id] = message
                }
            }
        } catch {
            readError = error
        }
        // Quiescence observers (the session's readiness) hear every change.
        if serverIsQuiescent != wasQuiescent { diagnosticsChanged = true }
        let diagnosticObserver = diagnosticsChanged ? diagnosticObserver : nil
        let diagnostic = diagnosticsChanged ? diagnosticTextLocked : ""
        condition.broadcast()
        condition.unlock()

        diagnosticObserver?(diagnostic)
        if !serverRequests.isEmpty {
            let encodedReplies = serverRequests.map { request in
                (
                    method: request.method,
                    data: encodedServerReply(
                        id: request.id,
                        method: request.method,
                        params: request.params
                    )
                )
            }
            serverReplyQueue.async { [weak self] in
                guard let self else { return }
                for reply in encodedReplies {
                    self.sendEncodedServerReply(data: reply.data, method: reply.method)
                }
            }
        }
    }

    /// Called with `condition` held.
    private func recordSignal(method: String, params: [String: Any]) {
        let kind = (params["value"] as? [String: Any])?["kind"] as? String
        switch method {
        case "$/progress":
            guard kind == "begin" || kind == "end" else { return }
            // rust-analyzer starts a reload without sending quiescent=false
            // (a manifest change never does), so the sticky value would
            // still say ready; the next quiescent=true ends the reload.
            if kind == "begin",
               params["token"] as? String == "rustAnalyzer/Fetching"
            {
                serverIsQuiescent = false
            }
            let token = "\(params["token"] ?? "")"
            if kind == "begin", let loadProgressTitle,
               (params["value"] as? [String: Any])?["title"] as? String == loadProgressTitle
            {
                loadProgressToken = token
                loadProgressBegan = true
                serverIsQuiescent = false
            } else if kind == "end", token == loadProgressToken {
                loadProgressToken = nil
                serverIsQuiescent = true
            }
        case "experimental/serverStatus", "window/logMessage":
            break
        default:
            return
        }
        signals.append((method, params))
        if signals.count > 4_096 {
            signals.removeFirst(2_048)
            signalBase += 2_048
        }
    }

    private func encodedServerReply(id: Any, method: String, params: Any?) -> Data? {
        let result: Any
        switch method {
        case "workspace/configuration":
            let items = ((params as? [String: Any])?["items"] as? [Any]) ?? []
            result = items.map { item -> Any in
                (item as? [String: Any])?["section"]
                    .flatMap { $0 as? String }
                    .flatMap { configuration[$0] } ?? NSNull()
            }
        case "workspace/workspaceFolders":
            result = []
        case "client/registerCapability", "window/workDoneProgress/create":
            result = NSNull()
        default:
            result = NSNull()
        }
        let message: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return try? LSPFraming.encode(uriRewrite?.outgoing(message) ?? message)
    }

    private func sendEncodedServerReply(data: Data?, method: String) {
        do {
            guard let data else { throw LSPError.connectionClosed }
            try sendEncoded(data, method: method, deadline: Self.uptime + 30)
        } catch {
            condition.lock()
            // The server needs this reply to make progress. Future queries may
            // recover on a fresh connection, even when no reply bytes were written.
            if !closing && !closed && readError == nil { discardWriteStreamLocked() }
            condition.unlock()
        }
    }

    #if os(macOS)
    private func waitForExit(_ seconds: TimeInterval) -> Bool {
        guard let process else { return true }
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard !process.isRunning else { return false }
        process.waitUntilExit()
        didReap = true
        return true
    }
    #endif

    private func finishClose() {
        condition.lock()
        closed = true
        closing = false
        condition.broadcast()
        condition.unlock()
        releaseHandles()
    }

    private func releaseHandles() {
        condition.lock()
        guard !handlesReleased else {
            condition.unlock()
            return
        }
        handlesReleased = true
        condition.broadcast()
        while writing { condition.wait() }
        condition.unlock()
        outputHandle.readabilityHandler = nil
        errorHandle?.readabilityHandler = nil
        try? inputHandle.close()
        try? outputHandle.close()
        try? errorHandle?.close()
    }
}
