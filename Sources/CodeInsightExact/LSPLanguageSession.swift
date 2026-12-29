// TLA+ spec: specs/tla/LSPSessionClient.tla
import CodeInsightCore
import CodeInsightGit
import Foundation

/// How a request turns into a result.
enum LSPRequestFlow {
    /// Pyright, TypeScript: one request per call; the parsed response,
    /// empty or not, is the answer.
    case direct
    /// rust-analyzer, gopls: before every attempt, wait outside the
    /// operation lock until the server reports quiescence (stops when the
    /// batch goes stale or the session is cancelled). Inside the lock, an
    /// empty result from a server that was not quiescent retries without
    /// using the retry budget;
    /// `-32801` (content modified) retries while fewer than two such retries
    /// have been used.
    case awaitQuiescence
}

/// How a warm switch learns the server took in `didChangeWatchedFiles`
/// (S0 measurements, docs/evidence/warm-lsp-switch-2026-10).
enum LSPSwitchReadiness {
    /// Wait up to `LSPLanguageSession.signalWindow` for `$/progress`
    /// `rustAnalyzer/Fetching` to begin, then for the next `serverStatus
    /// quiescent=true`. In the sandbox a source-only change starts no
    /// reload and answers are already right, so no Fetching means ready.
    case rustAnalyzer
    /// No progress at all: a source change is ready at once; a changed
    /// configuration is ready once "Reloading configuration file" is
    /// logged (earlier answers use the old configuration).
    case pyright
    /// Wait for "Initializing JS/TS language features" to end when it
    /// begins within the signal window; tsserver answers requests only
    /// after a project load it starts later.
    case typeScript
}

/// What differs between the language servers behind `LSPLanguageSession`.
/// Executable checks and launch configuration stay in each provider.
struct LSPLanguageSpec {
    /// Used verbatim in error text: "<name> restart exhausted",
    /// "<name> restart failed: …", "<name> exited (status)".
    var serverName: String
    /// Sent with every `initialize`, including after a restart.
    var initializationOptions: [String: Any] = [:]
    var requestFlow: LSPRequestFlow = .direct
    /// For `.awaitQuiescence` servers that report loading with a
    /// `$/progress` instead of `experimental/serverStatus`: its title, and
    /// how long a request may wait for it to end (instead of the request
    /// timeout, which a large workspace's load outlasts).
    var workspaceLoad: (title: String, limit: TimeInterval)?
    /// nil: a warm switch is ready as soon as the changes are sent.
    var switchReadiness: LSPSwitchReadiness?
    /// `initialize` result → negotiated capabilities.
    var capabilities: (Any) -> ExactCapabilities
    /// Runs after capability derivation; a throw closes the client and fails
    /// `start` with that error.
    var startupCheck: ((ExactCapabilities) throws -> Void)?
    /// Paths outside this language are rejected with `invalidPath` before
    /// they are read.
    var acceptsPath: (String) -> Bool = { _ in true }
    /// `languageId` sent with `textDocument/didOpen`.
    var languageID: (String) -> String
    /// When set, the session subscribes to server diagnostics and publishes
    /// the environment this returns for each one.
    var onDiagnostic: (@Sendable (
        _ base: ExactAnalysisEnvironment,
        _ diagnostic: String
    ) -> ExactAnalysisEnvironment)?
    /// A failure in server output that no restart fixes; the session
    /// becomes unavailable with the returned reason.
    var unavailableReason: (@Sendable (_ diagnostic: String) -> String?)?
    /// Published diagnostics `onDiagnostic` sees while a document has one
    /// (servers send them per document, replacing the last set).
    var keepsPublishedDiagnostic: (@Sendable (_ uri: String, _ message: String) -> Bool)?
    /// Reads files a response names outside the snapshot (dependencies).
    var dependencyFile: LSPDependencyReader = localDependencyFile

    /// Initializes a client; returns the server's answer.
    func initialize(_ client: LSPClient, rootURL: URL, timeout: TimeInterval) throws -> Any {
        if let workspaceLoad { client.trackLoadProgress(title: workspaceLoad.title) }
        if let keepsPublishedDiagnostic { client.keepPublishedDiagnostics(matching: keepsPublishedDiagnostic) }
        return try client.initialize(rootURL: rootURL, initializationOptions: initializationOptions, timeout: timeout)
    }
}

/// Capabilities the server's `initialize` result advertises, for the given
/// `<name>Provider` keys. A provider counts when it is `true` or an options
/// object.
func advertisedCapabilities(
    _ initializeResult: Any,
    _ providers: KeyValuePairs<String, ExactCapabilities>
) -> ExactCapabilities {
    let advertised = (initializeResult as? [String: Any])?["capabilities"] as? [String: Any] ?? [:]
    return providers.reduce(into: []) { capabilities, provider in
        let value = advertised[provider.key]
        if value as? Bool == true || value is [String: Any] { capabilities.insert(provider.value) }
    }
}

final class LSPLanguageSession: ExactSession, @unchecked Sendable {
    let negotiatedCapabilities: ExactCapabilities

    var attribution: ExactAttribution {
        stateLock.withLock {
            var attribution = baseAttribution
            attribution.environment = currentEnvironment
            return attribution
        }
    }

    /// A switch waits for its readiness signal no longer than this; a
    /// server that is not ready by then is replaced (decision 9).
    static let switchReadyLimit: TimeInterval = 120
    /// rust-analyzer and tsserver start their reload within this after the
    /// notification (S0: 0.11–0.33 s), or not at all.
    static let signalWindow: TimeInterval = 1
    /// Pyright logs the configuration reload within 0.2 s (S0); without
    /// it the switch fails and a cold start (≈0.4 s) replaces the session.
    static let configReloadWindow: TimeInterval = 5

    /// Lock order: `operationLock` → client's `condition` → `stateLock`.
    /// The client calls `shouldStart`/`shouldContinue` (which take
    /// `stateLock`) with its condition held, so never call into a client or
    /// take `operationLock` while holding `stateLock`: copy what you need,
    /// unlock, then call. `operationLock` guards `openedFiles` and covers
    /// every restart, so no request talks to a client before `initialize`.
    ///
    /// A condition so requests can wait out a switch.
    private let stateLock = NSCondition()
    private let operationLock = NSLock()
    private let restartClient: @Sendable () throws -> LSPClient
    private let projectURL: URL
    /// Written only while both locks are held (a switch), so readers
    /// holding either one see a stable value.
    private var snapshot: any Snapshot
    private let language: LSPLanguageSpec
    private let requestTimeout: TimeInterval
    private let closeGrace: TimeInterval
    private var client: LSPClient
    private var initializingClient: LSPClient?
    private var state: ExactReadiness
    private var openedFiles: Set<String> = []
    private var cancelled = false
    private var cancelGeneration: UInt64 = 0
    private var activeBatch: ExactRequestBatch?
    private var didRestart = false
    private var baseAttribution: ExactAttribution
    private var currentEnvironment: ExactAnalysisEnvironment
    private var environmentObserver: (@Sendable (ExactAnalysisEnvironment) -> Void)?
    private var readyObserver: (@Sendable () -> Void)?
    /// True while a switch runs; requests wait before reading the snapshot.
    private var switching = false
    /// Advances with every switch; a request that read the snapshot under
    /// an older value is cancelled instead of opening stale bytes.
    private var switchGeneration: UInt64 = 0

    var processIdentifier: Int32? {
        stateLock.withLock { client.processIdentifier }
    }

    var readiness: ExactReadiness {
        let (state, client) = stateLock.withLock { (self.state, self.client) }
        // Read at presentation time so diagnostics arriving after process exit
        // are included too.
        guard case .unavailable(let reason) = state,
              case let diagnostic = client.diagnosticSummary, !diagnostic.isEmpty
        else { return state }
        return .unavailable(reason + "\n" + diagnostic)
    }

    var onEnvironmentChange: (@Sendable (ExactAnalysisEnvironment) -> Void)? {
        get { stateLock.withLock { environmentObserver } }
        set {
            let environment = stateLock.withLock {
                environmentObserver = newValue
                return currentEnvironment
            }
            newValue?(environment)
        }
    }

    var onReady: (@Sendable () -> Void)? {
        get { stateLock.withLock { readyObserver } }
        set {
            let isReady = stateLock.withLock {
                readyObserver = newValue
                return state == .ready
            }
            if isReady { newValue?() }
        }
    }

    /// Starts a session on the client `makeClient` opens, now and after a crash.
    static func start(
        makeClient: @escaping @Sendable () throws -> LSPClient,
        projectURL: URL,
        snapshot: any Snapshot,
        language: LSPLanguageSpec,
        requestTimeout: TimeInterval,
        closeGrace: TimeInterval,
        profile: ExactProfileKey,
        toolVersion: String,
        analysis: ExactAnalysisEnvironment
    ) throws -> LSPLanguageSession {
        try start(
            client: makeClient(),
            restartClient: makeClient,
            projectURL: projectURL,
            snapshot: snapshot,
            language: language,
            requestTimeout: requestTimeout,
            closeGrace: closeGrace,
            attribution: ExactAttribution(
                provider: language.serverName == "typescript" ? "typescript-language-server" : language.serverName,
                toolVersion: toolVersion,
                configFingerprint: profile.configFingerprint,
                environmentFingerprint: profile.environmentFingerprint,
                featureSelection: profile.featureSelection,
                environment: analysis,
                generatedAt: Date()
            )
        )
    }

    /// Initializes `client`, which is closed when that or the startup check fails.
    static func start(
        client: LSPClient,
        restartClient: @escaping @Sendable () throws -> LSPClient,
        projectURL: URL,
        snapshot: any Snapshot,
        language: LSPLanguageSpec,
        requestTimeout: TimeInterval,
        closeGrace: TimeInterval,
        attribution: ExactAttribution
    ) throws -> LSPLanguageSession {
        do {
            let capabilities = language.capabilities(
                try language.initialize(client, rootURL: projectURL, timeout: requestTimeout)
            )
            try language.startupCheck?(capabilities)
            return LSPLanguageSession(
                client: client,
                restartClient: restartClient,
                capabilities: capabilities,
                projectURL: projectURL,
                snapshot: snapshot,
                language: language,
                requestTimeout: requestTimeout,
                closeGrace: closeGrace,
                attribution: attribution
            )
        } catch {
            client.close(grace: closeGrace)
            throw error
        }
    }

    private init(
        client: LSPClient,
        restartClient: @escaping @Sendable () throws -> LSPClient,
        capabilities: ExactCapabilities,
        projectURL: URL,
        snapshot: any Snapshot,
        language: LSPLanguageSpec,
        requestTimeout: TimeInterval,
        closeGrace: TimeInterval,
        attribution: ExactAttribution
    ) {
        self.client = client
        self.restartClient = restartClient
        negotiatedCapabilities = capabilities
        self.projectURL = projectURL
        self.snapshot = snapshot
        self.language = language
        self.requestTimeout = requestTimeout
        self.closeGrace = closeGrace
        baseAttribution = attribution
        currentEnvironment = attribution.environment
        // rust-analyzer loads the workspace after `initialize` and says so
        // with `quiescent`; the others have nothing to wait for until a
        // request, which they answer once loaded.
        state = language.requestFlow == .awaitQuiescence ? .preparing : .ready
        observe(client)
    }

    // MARK: Requests

    func definition(file: String, byteOffset: Int) throws -> ExactDefinitionQueryResult {
        try definition(file: file, byteOffset: byteOffset, batch: ExactRequestBatch())
    }

    func definition(file: String, byteOffset: Int, batch: ExactRequestBatch) throws -> ExactDefinitionQueryResult {
        try targets("textDocument/definition", file, byteOffset, batch)
    }

    func typeDefinition(file: String, byteOffset: Int) throws -> ExactDefinitionQueryResult {
        try typeDefinition(file: file, byteOffset: byteOffset, batch: ExactRequestBatch())
    }

    func typeDefinition(file: String, byteOffset: Int, batch: ExactRequestBatch) throws -> ExactDefinitionQueryResult {
        try targets("textDocument/typeDefinition", file, byteOffset, batch)
    }

    private func targets(
        _ method: String, _ file: String, _ byteOffset: Int, _ batch: ExactRequestBatch
    ) throws -> ExactDefinitionQueryResult {
        try request(method, file: file, byteOffset: byteOffset, batch: batch) {
            .completed(try (reader.locations($0) ?? []).map(ExactTarget.init(location:)))
        } ?? .cancelled
    }

    func implementations(file: String, byteOffset: Int) throws -> [ExactLocation]? {
        try implementations(file: file, byteOffset: byteOffset, batch: ExactRequestBatch())
    }

    func implementations(file: String, byteOffset: Int, batch: ExactRequestBatch) throws -> [ExactLocation]? {
        guard negotiatedCapabilities.contains(.implementations) else { return nil }
        return try request("textDocument/implementation", file: file, byteOffset: byteOffset, batch: batch) {
            try reader.locations($0)
        }
    }

    func references(file: String, byteOffset: Int, includeDeclaration: Bool) throws -> [ExactLocation]? {
        try references(
            file: file, byteOffset: byteOffset, includeDeclaration: includeDeclaration, batch: ExactRequestBatch()
        )
    }

    func references(
        file: String, byteOffset: Int, includeDeclaration: Bool, batch: ExactRequestBatch
    ) throws -> [ExactLocation]? {
        guard negotiatedCapabilities.contains(.references) else { return nil }
        return try request(
            "textDocument/references", file: file, byteOffset: byteOffset,
            context: ["includeDeclaration": includeDeclaration], batch: batch
        ) { try reader.locations($0) }
    }

    func hover(file: String, byteOffset: Int, batch: ExactRequestBatch) throws -> ExactHoverQueryResult? {
        guard negotiatedCapabilities.contains(.hover) else { return nil }
        return try request("textDocument/hover", file: file, byteOffset: byteOffset, batch: batch) {
            ExactHoverQueryResult.completed(exactHoverMarkdown($0))
        } ?? .cancelled
    }

    func prepareCallHierarchy(file: String, byteOffset: Int) throws -> [ExactCallHierarchyItem]? {
        try prepareCallHierarchy(file: file, byteOffset: byteOffset, batch: ExactRequestBatch())
    }

    func prepareCallHierarchy(
        file: String, byteOffset: Int, batch: ExactRequestBatch
    ) throws -> [ExactCallHierarchyItem]? {
        guard negotiatedCapabilities.contains(.callHierarchy) else { return nil }
        return try request("textDocument/prepareCallHierarchy", file: file, byteOffset: byteOffset, batch: batch) {
            try reader.callHierarchyItems($0)
        }
    }

    func incomingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? {
        try incomingCalls(item: item, batch: ExactRequestBatch())
    }

    func incomingCalls(item: ExactCallHierarchyItem, batch: ExactRequestBatch) throws -> [ExactCallRelation]? {
        try calls("callHierarchy/incomingCalls", item, batch) { try reader.callRelations($0, itemKey: "from") }
    }

    func outgoingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? {
        try outgoingCalls(item: item, batch: ExactRequestBatch())
    }

    func outgoingCalls(item: ExactCallHierarchyItem, batch: ExactRequestBatch) throws -> [ExactCallRelation]? {
        try calls("callHierarchy/outgoingCalls", item, batch) {
            try reader.callRelations($0, itemKey: "to", callSiteURI: item.uri)
        }
    }

    private func calls(
        _ method: String, _ item: ExactCallHierarchyItem, _ batch: ExactRequestBatch,
        parse: (Any) throws -> [ExactCallRelation]?
    ) throws -> [ExactCallRelation]? {
        guard negotiatedCapabilities.contains(.callHierarchy), let view = currentView(batch) else { return nil }
        let reader = LSPResponseReader(
            projectURL: projectURL, snapshot: view.snapshot, dependencyFile: language.dependencyFile
        )
        var object: [String: Any] = [
            "name": item.name,
            "kind": item.kind,
            "uri": item.uri,
            "range": try reader.lspRange(at: item.range),
            "selectionRange": try reader.lspRange(at: item.selectionRange),
        ]
        if let data = item.data {
            object["data"] = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        }
        return try request(
            method, params: ["item": object], view: view, batch: batch,
            beforeRequest: { try open(item: item, client: $0) }, parse: parse
        )
    }

    private func request<Result>(
        _ method: String,
        file: String,
        byteOffset: Int,
        context: [String: Any]? = nil,
        batch: ExactRequestBatch,
        parse: (Any) throws -> Result?
    ) throws -> Result? {
        let path = try relativeProjectPath(file, projectURL: projectURL)
        guard language.acceptsPath(path) else { throw ExactError.invalidPath(path) }
        guard let view = currentView(batch) else { return nil }
        let bytes = try view.snapshot.readBytes(path: path)
        var params: [String: Any] = [
            "textDocument": ["uri": uri(path)],
            "position": try LSPResponseReader.lspPosition(at: byteOffset, in: bytes, of: path),
        ]
        params["context"] = context
        return try request(
            method, params: params, view: view, batch: batch,
            beforeRequest: { try open(path: path, bytes: bytes, client: $0) }, parse: parse
        )
    }

    /// Two phases per attempt, each under the operation lock: prepare (pick
    /// the client, open documents) and request. With `.awaitQuiescence` the
    /// session waits between them, outside the lock. A crash or closed
    /// connection in either phase restarts the server once; a second one is
    /// "restart exhausted". A switch since `view` cancels the request: its
    /// bytes and positions belong to the old snapshot.
    private func request<Result>(
        _ method: String,
        params: Any,
        view: View,
        batch: ExactRequestBatch,
        beforeRequest: (LSPClient) throws -> Void,
        parse: (Any) throws -> Result?
    ) throws -> Result? {
        guard batch.acquire() else { return nil }
        defer { batch.release() }
        let awaitsQuiescence = language.requestFlow == .awaitQuiescence
        var client: LSPClient?
        var hasRestarted = false
        // Content-modified retries used; only `.awaitQuiescence` retries.
        var retries = 0
        while true {
            do {
                let prepared = try withOperationLock(batch) {
                    // One step, so a cancel cannot fall between the check and the reset.
                    let isWanted = stateLock.withLock {
                        guard isCurrent(view) else { return false }
                        cancelled = false
                        return true
                    }
                    guard isWanted else { throw LSPError.cancelled(method) }
                    let current = try client ?? clientForRequest()
                    client = current
                    try beforeRequest(current)
                    return current
                }
                guard let prepared else { return nil }
                if awaitsQuiescence {
                    try prepared.waitForQuiescence(
                        method: method, timeout: language.workspaceLoad?.limit ?? requestTimeout
                    ) { self.isCurrent(view, batch) }
                }
                markReady()
                let outcome = try withOperationLock(batch) { () -> (answer: Result?, isFinal: Bool) in
                    guard isCurrent(view, batch) else { throw LSPError.cancelled(method) }
                    let wasQuiescent = prepared.isQuiescent
                    let response = try prepared.request(method, params: params, timeout: requestTimeout) {
                        self.isCurrent(view, batch)
                    }
                    let answer = try parse(response)
                    // An empty answer from a server still loading is asked for
                    // again without using the retry budget.
                    let isFinal = answer != nil || !awaitsQuiescence || wasQuiescent && prepared.isQuiescent
                    if isFinal { markReady() } else { markPreparing() }
                    return (answer, isFinal)
                }
                if outcome?.isFinal != false { return outcome?.answer }
            } catch LSPError.cancelled {
                return nil
            } catch LSPError.requestFailed(let code, _) where awaitsQuiescence && code == -32801 && retries < 2 {
                // rust-analyzer reports content-modified while its workspace
                // snapshot catches up.
                markPreparing()
                retries += 1
            } catch LSPError.processExited, LSPError.connectionClosed {
                guard !hasRestarted else {
                    let reason = "\(language.serverName) restart exhausted"
                    becomeUnavailable(reason)
                    throw ExactError.unavailable(reason)
                }
                client = try withOperationLock(batch) { try restartAfterCrash(replacing: client) }
                guard client != nil else { return nil }
                hasRestarted = true
                retries = 0
            }
        }
    }

    /// Runs `operation` for `batch`; nil once that is no longer current.
    private func withOperationLock<Result>(
        _ batch: ExactRequestBatch, _ operation: () throws -> Result
    ) throws -> Result? {
        repeat {
            guard batch.isCurrent else { return nil }
        } while !operationLock.lock(before: Date(timeIntervalSinceNow: 0.01))
        defer {
            stateLock.withLock { if activeBatch === batch { activeBatch = nil } }
            operationLock.unlock()
        }
        guard batch.isCurrent else { return nil }
        stateLock.withLock { activeBatch = batch }
        return try operation()
    }

    /// The snapshot a request reads, and the generations it belongs to.
    private struct View {
        let snapshot: any Snapshot
        let switchGeneration: UInt64
        let cancelGeneration: UInt64
    }

    /// Waits out a switch in progress; nil once `batch` is no longer current.
    private func currentView(_ batch: ExactRequestBatch) -> View? {
        stateLock.withLock {
            while switching {
                guard batch.isCurrent else { return nil }
                _ = stateLock.wait(until: Date(timeIntervalSinceNow: 0.01))
            }
            return View(snapshot: snapshot, switchGeneration: switchGeneration, cancelGeneration: cancelGeneration)
        }
    }

    /// Whether nothing was cancelled, closed or switched since `view`. Call
    /// with `stateLock` held.
    private func isCurrent(_ view: View) -> Bool {
        state != .closed && cancelGeneration == view.cancelGeneration && switchGeneration == view.switchGeneration
    }

    private func isCurrent(_ view: View, _ batch: ExactRequestBatch) -> Bool {
        batch.isCurrent && stateLock.withLock { isCurrent(view) }
    }

    private func clientForRequest() throws -> LSPClient {
        let (state, client, canRestart) = stateLock.withLock { (self.state, self.client, !didRestart) }
        return switch state {
        case .preparing, .ready: client
        case .unavailable where canRestart: try restartAfterCrash(replacing: nil)
        case .unavailable(let reason): throw ExactError.unavailable(reason)
        case .closed: throw ExactError.unavailable("session is closed")
        }
    }

    private func open(path: String, bytes: [UInt8], client: LSPClient) throws {
        // Recorded only once sent: a failed send (dead client) must not
        // stop the replacement client from receiving `didOpen`.
        guard !openedFiles.contains(path) else { return }
        guard let text = String(data: Data(bytes), encoding: .utf8) else { throw ExactError.invalidUTF8(path) }
        try client.notify("textDocument/didOpen", params: ["textDocument": [
            "uri": uri(path), "languageId": language.languageID(path), "version": 1, "text": text,
        ]], timeout: requestTimeout)
        openedFiles.insert(path)
    }

    private func open(item: ExactCallHierarchyItem, client: LSPClient) throws {
        guard let url = URL(string: item.uri), url.isFileURL else { throw ExactError.invalidDefinitionResponse(item.uri) }
        // Dependency items (outside the project, or under it through a
        // borrowed link) are not snapshot files; the server reads them.
        guard let path = url.path(under: projectURL),
              let bytes = try snapshotBytesIfPresent(path: path, snapshot: snapshot)
        else { return }
        try open(path: path, bytes: bytes, client: client)
    }

    private func uri(_ path: String) -> String { projectURL.appendingPathComponent(path).absoluteString }

    /// Reads one response against the snapshot. Used with `operationLock` held.
    private var reader: LSPResponseReader {
        LSPResponseReader(projectURL: projectURL, snapshot: snapshot, dependencyFile: language.dependencyFile)
    }

    // MARK: Cancelling and closing

    func cancel(batch: ExactRequestBatch) {
        batch.cancel()
        stateLock.withLock { activeBatch === batch ? client : nil }?.cancelOutstandingRequests()
    }

    func cancel() {
        let clients = stateLock.withLock {
            cancelled = true
            cancelGeneration &+= 1
            return [client, initializingClient]
        }
        for client in clients { client?.cancelOutstandingRequests() }
    }

    func close() {
        let clients: [LSPClient?] = stateLock.withLock {
            guard state != .closed else { return [] }
            state = .closed
            cancelled = true
            cancelGeneration &+= 1
            defer { initializingClient = nil }
            return [client, initializingClient === client ? nil : initializingClient]
        }
        for client in clients {
            client?.cancelOutstandingRequests()
            client?.close(grace: closeGrace)
        }
    }

    deinit {
        close()
    }

    // MARK: Switching

    /// Decision 5's fixed order. The operation lock is held from closing
    /// documents to the readiness confirmation, so no request can open a
    /// file while the directory is rewritten or answer before the server
    /// has taken the change in.
    func switchSnapshot(
        to newSnapshot: any Snapshot,
        profile: ExactProfileKey,
        changes: [ExactFileChange],
        configChanged: Bool,
        prepareFiles: () throws -> Void
    ) throws {
        let inFlight = try stateLock.withLock {
            guard state == .ready || state == .preparing else {
                throw ExactError.unavailable("cannot switch a session that is \(state)")
            }
            switching = true
            switchGeneration &+= 1
            state = .preparing
            cancelled = false
            return client
        }
        // Requests that already read the old snapshot stop here or at
        // their next lock (generation check).
        inFlight.cancelOutstandingRequests()
        operationLock.lock()
        defer {
            operationLock.unlock()
            stateLock.withLock {
                switching = false
                stateLock.broadcast()
            }
        }
        do {
            let client = try stateLock.withLock {
                guard state != .closed else { throw ExactError.unavailable("session is closed") }
                guard !cancelled else { throw LSPError.cancelled("switchSnapshot") }
                return client
            }
            for path in openedFiles.sorted() {
                try client.notify(
                    "textDocument/didClose", params: ["textDocument": ["uri": uri(path)]], timeout: requestTimeout
                )
            }
            openedFiles.removeAll()
            try prepareFiles()
            stateLock.withLock {
                snapshot = newSnapshot
                baseAttribution.configFingerprint = profile.configFingerprint
                baseAttribution.environmentFingerprint = profile.environmentFingerprint
                baseAttribution.generatedAt = Date()
            }
            if !changes.isEmpty {
                let mark = client.signalMark
                try client.notify("workspace/didChangeWatchedFiles", params: ["changes": changes.map {
                    ["uri": $0.url.absoluteString, "type": $0.kind.rawValue]
                }], timeout: requestTimeout)
                try awaitSwitchReadiness(client, after: mark, configChanged: configChanged)
            }
            // The server may have exited, or a restart before this switch may have failed, and with
            // nothing to send nothing else would tell.
            let isReady = stateLock.withLock {
                if state == .preparing { state = .ready }
                return state == .ready
            }
            guard isReady else { throw ExactError.unavailable("\(language.serverName) is not running") }
        } catch {
            // Half switched: the old answers are wrong and a restart would
            // reopen the same directory, so stay unavailable until the
            // coordinator replaces the session.
            becomeUnavailable("\(language.serverName) switch failed: \(error)", forGood: true)
            throw error
        }
    }

    private func awaitSwitchReadiness(_ client: LSPClient, after mark: Int, configChanged: Bool) throws {
        func wait(
            after mark: Int, _ timeout: TimeInterval, for matches: (String, [String: Any]) -> Bool
        ) throws -> (mark: Int, params: [String: Any])? {
            try client.waitForSignal(after: mark, timeout: timeout, shouldContinue: {
                self.stateLock.withLock { !self.cancelled && self.state != .closed }
            }, matching: matches)
        }
        func progress(_ method: String, _ params: [String: Any], _ kind: String) -> [String: Any]? {
            guard method == "$/progress", let value = params["value"] as? [String: Any], value["kind"] as? String == kind
            else { return nil }
            return value
        }
        let missing: String
        switch language.switchReadiness {
        case nil:
            return
        case .rustAnalyzer:
            guard let fetching = try wait(after: mark, Self.signalWindow, for: {
                progress($0, $1, "begin") != nil && $1["token"] as? String == "rustAnalyzer/Fetching"
            }), try wait(after: fetching.mark, Self.switchReadyLimit, for: {
                $0 == "experimental/serverStatus" && $1["quiescent"] as? Bool == true
            }) == nil else { return }
            missing = "quiescence"
        case .pyright:
            guard configChanged, try wait(after: mark, Self.configReloadWindow, for: {
                $0 == "window/logMessage"
                    && ($1["message"] as? String)?.contains("Reloading configuration file") == true
            }) == nil else { return }
            missing = "configuration reload"
        case .typeScript:
            guard let begin = try wait(after: mark, Self.signalWindow, for: {
                (progress($0, $1, "begin")?["title"] as? String)?
                    .contains("Initializing JS/TS language features") == true
            }) else { return }
            let token = "\(begin.params["token"] ?? "")"
            guard try wait(after: begin.mark, Self.switchReadyLimit, for: {
                progress($0, $1, "end") != nil && "\($1["token"] ?? "")" == token
            }) == nil else { return }
            missing = "project load"
        }
        throw LSPError.timeout("\(language.serverName) \(missing) after switch")
    }

    // MARK: Crashes and readiness

    /// Call with `operationLock` held. `failed` is the client the caller
    /// saw fail; when another request already replaced it, the caller gets
    /// the replacement instead of "restart exhausted".
    private func restartAfterCrash(replacing failed: LSPClient?) throws -> LSPClient {
        let (current, isReplaced) = try stateLock.withLock {
            if let failed, client !== failed, state == .preparing || state == .ready { return (client, true) }
            guard state != .closed, !didRestart else {
                throw ExactError.unavailable(
                    state == .closed ? "session is closed" : "\(language.serverName) restart exhausted"
                )
            }
            didRestart = true
            state = .preparing
            return (client, false)
        }
        if isReplaced { return current }
        current.close(grace: closeGrace)
        Thread.sleep(forTimeInterval: 0.1)
        let newClient: LSPClient
        do {
            newClient = try restartClient()
        } catch {
            becomeUnavailable("\(language.serverName) restart exhausted: \(error)")
            throw error
        }
        /// Closes the new client instead when the session closed meanwhile.
        func unlessClosed(_ change: () -> Void) throws {
            let isOpen = stateLock.withLock {
                if state != .closed { change() }
                return state != .closed
            }
            guard !isOpen else { return }
            newClient.close(grace: closeGrace)
            throw ExactError.unavailable("session is closed")
        }
        try unlessClosed { initializingClient = newClient }
        defer { stateLock.withLock { if initializingClient === newClient { initializingClient = nil } } }
        do {
            _ = try language.initialize(newClient, rootURL: projectURL, timeout: requestTimeout)
        } catch {
            newClient.close(grace: closeGrace)
            becomeUnavailable("\(language.serverName) restart failed: \(error)")
            throw error
        }
        try unlessClosed {
            client = newClient
            // The old client's termination callback may have fired since the
            // first `.preparing`; it no longer describes this session.
            state = .preparing
        }
        openedFiles.removeAll()
        observe(newClient)
        return newClient
    }

    private func observe(_ observed: LSPClient) {
        observed.observeTermination { [weak self, weak observed] status in
            guard let self, let observed else { return }
            becomeUnavailable("\(language.serverName) exited (\(status))", from: observed)
        }
        let onDiagnostic = language.onDiagnostic
        let unavailableReason = language.unavailableReason
        // `experimental/serverStatus` reaches the diagnostics observer too.
        let watchesQuiescence = language.requestFlow == .awaitQuiescence
        guard onDiagnostic != nil || unavailableReason != nil || watchesQuiescence else { return }
        observed.observeDiagnostics { [weak self, weak observed] diagnostic in
            guard let self, let observed else { return }
            if let reason = unavailableReason?(diagnostic) { becomeUnavailable(reason, from: observed, forGood: true) }
            if let onDiagnostic {
                publish(onDiagnostic(stateLock.withLock { self.baseAttribution.environment }, diagnostic), from: observed)
            }
            // The first quiescence after start or a crash restart: the same
            // signal requests wait for. A switch confirms its own readiness.
            if watchesQuiescence, observed.isQuiescent { markReady(observed) }
        }
    }

    /// Does nothing once closed, or when `source` is no longer the session's
    /// client. `forGood` also uses up the one restart.
    private func becomeUnavailable(_ reason: String, from source: LSPClient? = nil, forGood: Bool = false) {
        stateLock.withLock {
            guard state != .closed, source == nil || client === source else { return }
            state = .unavailable(reason)
            if forGood { didRestart = true }
        }
    }

    private func publish(_ environment: ExactAnalysisEnvironment, from source: LSPClient) {
        let observer = stateLock.withLock { () -> (@Sendable (ExactAnalysisEnvironment) -> Void)? in
            guard state != .closed, client === source, currentEnvironment.limitations != environment.limitations
            else { return nil }
            currentEnvironment = environment
            return environmentObserver
        }
        observer?(environment)
    }

    // A switch owns the state until it confirms readiness.
    private func markPreparing() {
        stateLock.withLock { if !switching, state == .ready { state = .preparing } }
    }

    /// A request that waited out the load can get here before the load's own
    /// signal is heard; it tells the ready observer then, since a failed
    /// answer reaches no one else.
    private func markReady(_ source: LSPClient? = nil) {
        let observer = stateLock.withLock { () -> (@Sendable () -> Void)? in
            guard !switching, state == .preparing, source == nil || client === source else { return nil }
            state = .ready
            return readyObserver
        }
        observer?()
    }
}
