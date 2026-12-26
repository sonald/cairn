// TLA+ spec: specs/tla/LSPPipe.tla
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
        let body = try JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
        return Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body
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
            guard let header = String(data: buffer[..<headerRange.lowerBound], encoding: .ascii) else {
                throw LSPError.invalidFrame("header is not ASCII")
            }
            let lengths = header.components(separatedBy: "\r\n").compactMap { line -> Int? in
                let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                return parts.count == 2 && parts[0].lowercased() == "content-length" ? Int(parts[1]) : nil
            }
            guard let contentLength = lengths.first, contentLength >= 0 else {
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
            guard let message = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            else { throw LSPError.invalidMessage }
            messages.append(message)
            buffer.removeSubrange(..<bodyEnd)
        }
        return messages
    }
}

/// Reads a file a server names that the snapshot does not hold (a
/// dependency): the URL to report for it and its bytes.
typealias LSPDependencyReader = @Sendable (URL) throws -> (url: URL, bytes: [UInt8])

/// A dependency on this Mac, reported by its real path: it may be reached
/// through a link borrowed from the workspace.
let localDependencyFile: LSPDependencyReader = { url in
    let resolved = url.resolvingSymlinksInPath()
    return (resolved, [UInt8](try Data(contentsOf: resolved, options: .mappedIfSafe)))
}

/// Turns one response into locations, reading and mapping each file it names
/// once. Reports a dependency by the path its reader gives.
final class LSPResponseReader {
    private let projectURL: URL
    private let snapshot: any Snapshot
    private let dependencyFile: LSPDependencyReader
    private var files: [String: (path: String, map: LSPPositionMap)] = [:]

    init(projectURL: URL, snapshot: any Snapshot, dependencyFile: @escaping LSPDependencyReader = localDependencyFile) {
        self.projectURL = projectURL
        self.snapshot = snapshot
        self.dependencyFile = dependencyFile
    }

    /// A `Location` or `LocationLink`.
    func location(_ object: [String: Any]) throws -> ExactLocation {
        guard let uri = (object["targetUri"] ?? object["uri"]) as? String,
              let range = (object["targetSelectionRange"] ?? object["range"]) as? [String: Any],
              let start = range["start"] as? [String: Any],
              let line = (start["line"] as? NSNumber)?.intValue,
              let character = (start["character"] as? NSNumber)?.intValue,
              let url = URL(string: uri), url.isFileURL
        else { throw invalid(object) }
        let (path, map) = try files[uri] ?? file(at: url)
        files[uri] = (path, map)
        guard let byteOffset = map.byteOffset(for: LSPPosition(line: line, character: character)),
              let coordinate = map.lineAndByteColumn(at: byteOffset)
        else { throw ExactError.invalidDefinitionResponse("position \(line):\(character) is outside \(url.path)") }
        return ExactLocation(file: path, byteOffset: byteOffset, line: coordinate.line, column: coordinate.column)
    }

    private func file(at url: URL) throws -> (path: String, map: LSPPositionMap) {
        var path = projectRelativePath(of: url, projectURL: projectURL)
        var bytes = try path.flatMap { try snapshotBytesIfPresent(path: $0, snapshot: snapshot) }
        if bytes == nil {
            // Not a snapshot file: a dependency, never reported by a
            // project-relative path the snapshot cannot serve.
            let dependency = try dependencyFile(url.standardizedFileURL)
            (path, bytes) = (dependency.url.path, dependency.bytes)
        }
        guard let path, let map = LSPPositionMap(utf8: bytes ?? []) else { throw ExactError.invalidUTF8(url.path) }
        return (path, map)
    }

    /// One location or a list; nil for `null`.
    func locations(_ value: Any) throws -> [ExactLocation]? {
        if let object = value as? [String: Any] { return [try location(object)] }
        return try objects(value)?.map(location)
    }

    func callHierarchyItems(_ value: Any) throws -> [ExactCallHierarchyItem]? {
        try objects(value)?.map(callHierarchyItem)
    }

    /// Call sites lie in `callSiteURI`, or in each relation's own item.
    func callRelations(_ value: Any, itemKey: String, callSiteURI: String? = nil) throws -> [ExactCallRelation]? {
        try objects(value)?.map { object in
            guard let itemObject = object[itemKey] as? [String: Any],
                  let ranges = object["fromRanges"] as? [[String: Any]]
            else { throw invalid(object) }
            let item = try callHierarchyItem(itemObject)
            return ExactCallRelation(item: item, callSites: try ranges.map {
                try location(["uri": callSiteURI ?? item.uri, "range": $0])
            })
        }
    }

    private func callHierarchyItem(_ object: [String: Any]) throws -> ExactCallHierarchyItem {
        guard let name = object["name"] as? String,
              let kind = (object["kind"] as? NSNumber)?.intValue,
              let uri = object["uri"] as? String,
              let range = object["range"] as? [String: Any],
              let selectionRange = object["selectionRange"] as? [String: Any]
        else { throw invalid(object) }
        return ExactCallHierarchyItem(
            name: name,
            kind: kind,
            uri: uri,
            range: try location(["uri": uri, "range": range]),
            selectionRange: try location(["uri": uri, "range": selectionRange]),
            data: try object["data"].map {
                try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys])
            }
        )
    }

    private func objects(_ value: Any) throws -> [[String: Any]]? {
        if value is NSNull { return nil }
        guard let objects = value as? [[String: Any]] else { throw invalid(value) }
        return objects
    }

    private func invalid(_ value: Any) -> ExactError { .invalidDefinitionResponse(String(describing: value)) }

    /// The empty LSP range at `location`.
    func lspRange(at location: ExactLocation) throws -> [String: Any] {
        let bytes = location.file.hasPrefix("/")
            ? try dependencyFile(URL(fileURLWithPath: location.file)).bytes
            : try snapshot.readBytes(path: relativeProjectPath(location.file, projectURL: projectURL))
        let position = try Self.lspPosition(at: location.byteOffset, in: bytes, of: location.file)
        return ["start": position, "end": position]
    }

    static func lspPosition(at byteOffset: Int, in bytes: [UInt8], of path: String) throws -> [String: Any] {
        guard let map = LSPPositionMap(utf8: bytes) else { throw ExactError.invalidUTF8(path) }
        guard let position = map.position(forByteOffset: byteOffset) else {
            throw ExactError.invalidPosition(path, byteOffset)
        }
        return ["line": position.line, "character": position.character]
    }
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
        condition.withLock { transportIsOpen }
    }

    public var processIdentifier: Int32? {
        #if os(macOS)
        process?.processIdentifier
        #else
        nil
        #endif
    }

    var diagnosticText: String {
        condition.withLock { diagnosticTextLocked }
    }

    var diagnosticSummary: String {
        let texts = condition.withLock { [String(decoding: stderr, as: UTF8.self), serverDiagnostics] }
        let text = texts.lazy.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
        return text.count > 1_000 ? "…" + text.suffix(1_000) : text
    }

    var isQuiescent: Bool {
        condition.withLock { serverIsQuiescent }
    }

    private var diagnosticTextLocked: String {
        String(decoding: stderr, as: UTF8.self) + serverDiagnostics
            + (keptPublishedDiagnostics.values.min().map { "\ntextDocument/publishDiagnostics: \($0)" } ?? "")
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

    public func observeTermination(_ observer: @escaping @Sendable (Int32) -> Void) {
        let status = condition.withLock { () -> Int32? in
            #if os(macOS)
            if let process, !process.isRunning { return process.terminationStatus }
            #else
            if reachedEOF { return -1 }
            #endif
            terminationObserver = observer
            return nil
        }
        if let status { observer(status) }
    }

    public func observeDiagnostics(_ observer: @escaping @Sendable (String) -> Void) {
        let diagnostic = condition.withLock {
            diagnosticObserver = observer
            return diagnosticTextLocked
        }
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
        if condition.withLock({ loadProgressTitle != nil }) {
            DispatchQueue.global().asyncAfter(deadline: .now() + Self.loadProgressWindow) { [weak self] in
                self?.loadProgressNeverBegan()
            }
        }
        return result
    }

    /// Call before `initialize`.
    func keepPublishedDiagnostics(matching keeps: @escaping @Sendable (_ uri: String, _ message: String) -> Bool) {
        condition.withLock { keepsPublishedDiagnostic = keeps }
    }

    /// Call before `initialize`: the server is quiescent once a `$/progress`
    /// with this title ends.
    func trackLoadProgress(title: String) {
        condition.withLock { loadProgressTitle = title }
    }

    private func loadProgressNeverBegan() {
        let notice = condition.withLock { () -> (observer: (@Sendable (String) -> Void)?, text: String)? in
            guard !loadProgressBegan, !serverIsQuiescent else { return nil }
            serverIsQuiescent = true
            condition.broadcast()
            return (diagnosticObserver, diagnosticTextLocked)
        }
        if let notice { notice.observer?(notice.text) }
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
        let id = try condition.withLock {
            guard !closed else { throw LSPError.connectionClosed }
            guard shouldStart() else { throw LSPError.cancelled(method) }
            defer { nextID += 1 }
            pendingRequestIDs.insert(nextID)
            return nextID
        }
        defer {
            condition.withLock {
                pendingRequestIDs.remove(id)
                cancelledRequestIDs.remove(id)
                responses.removeValue(forKey: id)
            }
        }

        var message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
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
                throw LSPError.requestFailed(
                    code: (error["code"] as? NSNumber)?.intValue,
                    message: error["message"] as? String ?? String(describing: error)
                )
            }
            return response["result"] ?? NSNull()
        }
        try throwIfDisconnected()
        throw LSPError.timeout(method)
    }

    /// Called with `condition` held: throws when the server can no longer answer.
    private func throwIfDisconnected() throws {
        if let readError { throw readError }
        #if os(macOS)
        if let process, !process.isRunning {
            let detail = String(decoding: stderr, as: UTF8.self)
            throw LSPError.processExited(process.terminationStatus, detail)
        }
        #endif
        if reachedEOF { throw LSPError.connectionClosed }
    }

    func waitForQuiescence(
        method: String,
        timeout: TimeInterval,
        shouldContinue: @Sendable () -> Bool = { true }
    ) throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: max(0, timeout))
        while !serverIsQuiescent, shouldContinue(), readError == nil, !reachedEOF, transportIsOpen, Date() < deadline {
            _ = condition.wait(until: min(deadline, Date(timeIntervalSinceNow: 0.01)))
        }
        if serverIsQuiescent { return }
        if !shouldContinue() { throw LSPError.cancelled(method) }
        try throwIfDisconnected()
        if closed { throw LSPError.connectionClosed }
        throw LSPError.timeout(method)
    }

    /// Position after the newest recorded signal; pass it to
    /// `waitForSignal(after:)` to see only what arrives later.
    var signalMark: Int {
        condition.withLock { signalBase + signals.count }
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
        let deadline = Date(timeIntervalSinceNow: max(0, timeout))
        var next = mark
        while true {
            next = max(next, signalBase)
            if let found = signals[min(next - signalBase, signals.count)...].firstIndex(where: { matches($0.method, $0.params) }) {
                return (signalBase + found + 1, signals[found].params)
            }
            next = signalBase + signals.count
            try throwIfDisconnected()
            if closed { throw LSPError.connectionClosed }
            if !shouldContinue() { throw LSPError.cancelled("readiness signal") }
            guard Date() < deadline else { return nil }
            _ = condition.wait(until: min(deadline, Date(timeIntervalSinceNow: 0.01)))
        }
    }

    public func cancelOutstandingRequests() {
        let ids = condition.withLock {
            cancelledRequestIDs.formUnion(pendingRequestIDs)
            condition.broadcast()
            return pendingRequestIDs
        }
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
        let isFirst = condition.withLock {
            guard !closed, !closing else { return false }
            closing = true
            return true
        }
        guard isFirst else { return }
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
        condition.withLock {
            closed = true
            closing = false
            condition.broadcast()
        }
        releaseHandles()
    }

    deinit {
        outputHandle.readabilityHandler = nil
        errorHandle?.readabilityHandler = nil
        #if os(macOS)
        if let process {
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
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
            let (observer, diagnostic) = condition.withLock {
                self.stderr = Data((self.stderr + data).suffix(16_384))
                return (self.diagnosticObserver, self.diagnosticTextLocked)
            }
            observer?(diagnostic)
        }
        #if os(macOS)
        process?.terminationHandler = { [weak self] process in
            ci_process_guard_unregister(process.processIdentifier)
            guard let self else { return }
            let observer = condition.withLock {
                self.condition.broadcast()
                return self.terminationObserver
            }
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
                guard let method = message["method"] as? String else {
                    if let id = (message["id"] as? NSNumber)?.intValue, pendingRequestIDs.contains(id) {
                        responses[id] = message
                    }
                    continue
                }
                if let id = message["id"] {
                    serverRequests.append((id, method, message["params"]))
                    continue
                }
                if let params = message["params"] as? [String: Any] {
                    recordSignal(method: method, params: params)
                    if method == "textDocument/publishDiagnostics", keep(published: params) { diagnosticsChanged = true }
                }
                if method == "window/showMessage" || method == "window/logMessage"
                    || method.localizedCaseInsensitiveContains("status")
                {
                    serverDiagnostics += "\n\(method): \(String(describing: message["params"]))"
                    if serverDiagnostics.utf8.count > 65_536 {
                        serverDiagnostics = String(serverDiagnostics.suffix(32_768))
                    }
                    diagnosticsChanged = true
                }
            }
        } catch {
            readError = error
        }
        // Quiescence observers (the session's readiness) hear every change.
        if serverIsQuiescent != wasQuiescent { diagnosticsChanged = true }
        let observer = diagnosticsChanged ? diagnosticObserver : nil
        let diagnostic = diagnosticsChanged ? diagnosticTextLocked : ""
        condition.broadcast()
        condition.unlock()

        observer?(diagnostic)
        let replies = serverRequests.map { id, method, params in
            (method: method, data: encodedServerReply(id: id, method: method, params: params))
        }
        guard !replies.isEmpty else { return }
        serverReplyQueue.async { [weak self] in
            for reply in replies { self?.sendEncodedServerReply(data: reply.data, method: reply.method) }
        }
    }

    /// Keeps the first message of a document's latest publication that
    /// `keepsPublishedDiagnostic` accepts; false when nothing changed.
    /// Called with `condition` held.
    private func keep(published params: [String: Any]) -> Bool {
        guard let keeps = keepsPublishedDiagnostic, let uri = params["uri"] as? String else { return false }
        let kept = (params["diagnostics"] as? [[String: Any]] ?? [])
            .lazy.compactMap { $0["message"] as? String }.first { keeps(uri, $0) }
        guard keptPublishedDiagnostics[uri] != kept else { return false }
        keptPublishedDiagnostics[uri] = kept
        return true
    }

    /// Called with `condition` held.
    private func recordSignal(method: String, params: [String: Any]) {
        switch method {
        case "$/progress":
            let value = params["value"] as? [String: Any]
            let token = "\(params["token"] ?? "")"
            switch value?["kind"] as? String {
            case "begin":
                // rust-analyzer starts a reload without sending quiescent=false
                // (a manifest change never does), so the sticky value would
                // still say ready; the next quiescent=true ends the reload.
                if token == "rustAnalyzer/Fetching" { serverIsQuiescent = false }
                if let loadProgressTitle, value?["title"] as? String == loadProgressTitle {
                    loadProgressToken = token
                    loadProgressBegan = true
                    serverIsQuiescent = false
                }
            case "end":
                if token == loadProgressToken {
                    loadProgressToken = nil
                    serverIsQuiescent = true
                }
            default: return
            }
        case "experimental/serverStatus":
            if let quiescent = params["quiescent"] as? Bool { serverIsQuiescent = quiescent }
        case "window/logMessage": break
        default: return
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
            result = items.map { (($0 as? [String: Any])?["section"] as? String).flatMap { configuration[$0] } ?? NSNull() }
        case "workspace/workspaceFolders":
            result = []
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
