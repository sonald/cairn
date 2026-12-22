// TLA+ spec: specs/tla/ExactCoordinator.tla
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import Darwin
import Foundation
import Observation

public enum ExactOrigin: Equatable, Sendable {
    case worktree
    case materialized(commitOID: String)
}

/// ExactCoordinator maps locations inside the project/checkout root to
/// relative paths before models see them. RustAnalyzerProvider leaves
/// dependency locations absolute. Review every caller if that convention changes.
public func exactLocationIsInDependency(_ file: String) -> Bool {
    file.hasPrefix("/")
}

/// A dependency file's language: what a project source would be, plus
/// `.d.ts` (TypeScript) and `.pyi` (Python), which most packages ship in
/// place of sources. Project language detection and source counts never
/// use this; such files are read and highlighted, not indexed.
package func dependencyFileLanguageMode(
    path: String,
    languages: [LanguageID]
) -> LanguageMode? {
    if let mode = LanguageMode.classify(path: path, languages: languages) {
        return mode
    }
    if path.hasSuffix(".d.ts"), languages.contains(.typescript) {
        return LanguageMode(language: .typescript)
    }
    if path.hasSuffix(".pyi"), languages.contains(.python) {
        return LanguageMode(language: .python)
    }
    return nil
}

public struct ExactOverlay: Sendable {
    public struct ReuseKey: Hashable, Sendable {
        public let versionIdentity: String
        public let sourceIdentity: String
        public let language: LanguageID
        public let analysisProfileID: AnalysisProfileID
        public let configFingerprint: String
        public let environmentFingerprint: String
        public let featureSelection: FeatureSelection
        public let trustMode: TrustMode
        public let toolVersion: String

        public init(
            versionIdentity: String,
            sourceIdentity: String = "",
            language: LanguageID,
            analysisProfileID: AnalysisProfileID,
            configFingerprint: String,
            environmentFingerprint: String,
            featureSelection: FeatureSelection,
            trustMode: TrustMode,
            toolVersion: String
        ) {
            self.versionIdentity = versionIdentity
            self.sourceIdentity = sourceIdentity
            self.language = language
            self.analysisProfileID = analysisProfileID
            self.configFingerprint = configFingerprint
            self.environmentFingerprint = environmentFingerprint
            self.featureSelection = featureSelection
            self.trustMode = trustMode
            self.toolVersion = toolVersion
        }

        /// Decision 6: a running session may follow `next` only when nothing
        /// but the version and the configuration content differ; those the
        /// server reloads itself. Rust's environment fingerprint is the
        /// Cargo.lock hash, which rust-analyzer reloads like Cargo.toml (S0
        /// item 4), so it does not count. `analysisProfileID` is derived
        /// from the configuration fingerprint, so the unit is compared by
        /// the caller. Go's is the checksum files, which gopls reloads with
        /// `go.mod` (measured in docs/evidence/go-feasibility-2026-11).
        func allowsWarmSwitch(to next: ReuseKey) -> Bool {
            language == next.language
                && featureSelection == next.featureSelection
                && (language == .rust || language == .go
                    || environmentFingerprint == next.environmentFingerprint)
                && trustMode == next.trustMode
                && toolVersion == next.toolVersion
        }
    }

    public struct Entry: Sendable {
        public let location: ExactLocation
        public let attribution: ExactAttribution
        public let origin: ExactOrigin

        public init(
            location: ExactLocation,
            attribution: ExactAttribution,
            origin: ExactOrigin
        ) {
            self.location = location
            self.attribution = attribution
            self.origin = origin
        }
    }

    private struct Position: Hashable, Sendable {
        let file: String
        let byteOffset: Int
    }

    private var definitions: [ReuseKey: [Position: [Entry]]] = [:]
    /// typeDefinition replies live in their own mapping so they can never
    /// evict or shadow a definition entry for the same position (P2).
    private var typeDefinitions: [ReuseKey: [Position: [Entry]]] = [:]

    public init() {}

    public func typeDefinition(
        for key: ReuseKey,
        file: String,
        byteOffset: Int
    ) -> [Entry]? {
        typeDefinitions[key]?[Position(file: file, byteOffset: byteOffset)]
    }

    public mutating func storeTypeDefinition(
        _ entries: [Entry],
        for key: ReuseKey,
        file: String,
        byteOffset: Int
    ) {
        typeDefinitions[key, default: [:]][Position(
            file: file,
            byteOffset: byteOffset
        )] = entries
    }

    public func definition(
        for key: ReuseKey,
        file: String,
        byteOffset: Int
    ) -> [Entry]? {
        definitions[key]?[Position(file: file, byteOffset: byteOffset)]
    }

    public mutating func store(
        _ entries: [Entry],
        for key: ReuseKey,
        file: String,
        byteOffset: Int
    ) {
        definitions[key, default: [:]][Position(
            file: file,
            byteOffset: byteOffset
        )] = entries
    }

    mutating func discardReplacedContents(for current: ReuseKey) {
        func isReplaced(_ key: ReuseKey) -> Bool {
            key.versionIdentity == current.versionIdentity
                && key.sourceIdentity != current.sourceIdentity
        }
        for key in definitions.keys.filter(isReplaced) {
            definitions.removeValue(forKey: key)
        }
        for key in typeDefinitions.keys.filter(isReplaced) {
            typeDefinitions.removeValue(forKey: key)
        }
    }
}

@MainActor
@Observable
public final class ExactCoordinator {
    public enum Readiness: Equatable, Sendable {
        case preparing
        case ready
        case unavailable(String)
        case off(String)
    }

    public typealias ProviderFactory = @Sendable (
        URL,
        LanguageID
    ) throws -> any ExactProvider
    public typealias SnapshotFactory = @Sendable (
        URL,
        String?
    ) throws -> any Snapshot

    public enum RelationQueryResult: Sendable {
        case unsupported
        case notApplicable
        case relations(
            [Relation],
            origin: ExactOrigin,
            attribution: ExactAttribution
        )
    }

    public enum DefinitionResult: Sendable {
        case completed([ExactOverlay.Entry])
        case cancelled
        case unavailable(String)
    }

    public enum TypeDefinitionResult: Sendable {
        case completed([ExactOverlay.Entry])
        case cancelled
        case unsupported
        case unavailable(String)
    }

    public enum HoverResult: Equatable, Sendable {
        case completed(String?, limitations: Set<ExactAnalysisLimitation>)
        case unsupported
        case cancelled
        case unavailable(String)
    }

    public struct Relation: Sendable {
        public let name: String?
        public let location: ExactLocation
        public let item: ExactCallHierarchyItem?
        public let callSites: [ExactLocation]
    }

    private enum RawRelationQueryResult: Sendable {
        case unsupported
        case notApplicable
        case calls([ExactCallRelation])
        case locations([ExactLocation])
    }

    /// Decision 7: one session per root the window reads — its workspace
    /// and its checkout directory.
    enum Slot: Sendable {
        case worktree
        case checkout
    }

    private struct Active: Sendable {
        let generation: UInt64
        let key: ExactOverlay.ReuseKey
        let provider: any ExactProvider
        var session: any ExactSession
        let providerSnapshot: any Snapshot
        let profile: ExactProfileKey
        let trustMode: TrustMode
        let workspaceRoot: URL
        let profilePrefix: String
        let checkoutRoot: URL?
        let slot: Slot
        /// The whole project snapshot, the base of the next switch's diff.
        let snapshot: any Snapshot
        let unitName: String
        let dependencies: DependencyContext

        /// The directory the server reads, whose files a switch rewrites.
        var serverDirectory: URL { checkoutRoot ?? workspaceRoot }
    }

    private struct Prepared: Sendable {
        let dependencyRoots: [URL]
        let active: Active
    }

    /// A parked slot closes after this long without use, or once its server
    /// holds more than `standbyMemoryLimit` (decision 7; S0 measured
    /// rust-analyzer at 4–5 GB on codex). Constants, not settings.
    static let standbyIdleLimit: TimeInterval = 600
    static let standbyMemoryLimit: UInt64 = 2 << 30
    /// Reads a server's memory footprint; tests substitute their own.
    @ObservationIgnored var memoryFootprint: (Int32) -> UInt64? = physicalFootprint(of:)

    public private(set) var readiness: Readiness = .off(localized("model.exact.noProject"))
    /// Called when the project's build configuration changed after
    /// indexing, so the owner can re-index.
    @ObservationIgnored public var onProfileOutdated: (() -> Void)?
    /// ponytail: one notice until a prepare succeeds; if the fresh index
    /// still disagrees the status explains and Refresh Index stays manual.
    @ObservationIgnored private var profileOutdatedNotified = false
    public private(set) var analysisEnvironment: ExactAnalysisEnvironment?
    public private(set) var trustMode: TrustMode?
    public private(set) var trustedRepositories: [TrustedRepository] = []
    public var attribution: ExactAttribution? { active?.session.attribution }
    @ObservationIgnored private var coldStartNextPrepare = false

    /// The next prepare starts a new server instead of following the
    /// parked one: a dependency download changes what the server must
    /// load, and a followed session keeps its old crate graph and labels.
    public func startColdOnNextPrepare() {
        coldStartNextPrepare = true
    }

    /// How to install the active unit's missing dependencies. Rust and Go
    /// fetch against the analyzed directory (a commit's checkout carries its
    /// own `Cargo.lock`/`go.sum`); TypeScript and Python install into the
    /// workspace unit, which a commit borrows from.
    public var dependencySetup: DependencySetup? {
        guard let active else { return nil }
        let language = active.key.language
        if let remote = active.provider as? RemoteExactProvider,
           let origin = RemoteOrigin(placeholder: active.workspaceRoot)
        {
            // Judged by the capture; the command is for the user's terminal.
            let paths = Set(active.snapshot.listFiles().map(\.path))
            let rootComponents = active.workspaceRoot.pathComponents
            let unit = profileRootURL(workspaceRoot: active.workspaceRoot, prefix: active.profilePrefix)
            func relative(_ url: URL) -> String? {
                let components = url.standardizedFileURL.pathComponents
                guard components.starts(with: rootComponents) else { return nil }
                return components.dropFirst(rootComponents.count).joined(separator: "/")
            }
            let setup = DependencySetup.suggestion(language: language, unitRoot: unit) { url, directory in
                guard let path = relative(url) else { return false }
                return directory ? paths.contains { $0.hasPrefix(path + "/") } : paths.contains(path)
            }
            return setup.flatMap { setup in
                relative(setup.directory).map {
                    setup.onRemote(host: origin.host, directory: $0.isEmpty ? remote.remoteRoot : remote.remoteRoot + "/" + $0)
                }
            }
        }
        let root = language == .rust || language == .go
            ? active.serverDirectory : active.workspaceRoot
        return DependencySetup.suggestion(
            language: language,
            unitRoot: profileRootURL(workspaceRoot: root, prefix: active.profilePrefix)
        )
    }

    /// Reads the files a remote analysis names outside its capture, over
    /// its connection; nil without an active remote analysis.
    public var remoteDependencySource: (@Sendable (URL) throws -> [UInt8])? {
        guard let provider = active?.provider as? RemoteExactProvider else { return nil }
        return { try provider.readDependency($0) }
    }

    /// Reads the dependency source the analysis of `coverage` names, for the
    /// AI tools; it refuses every other file. Nil once another is active.
    public func dependencyReader(for coverage: Coverage) -> DependencyReader? {
        guard coverage == self.coverage, let provider = active?.provider else { return nil }
        if let remote = provider as? RemoteExactProvider { return remote.dependencyReader }
        return .local(installed: provider.dependencyRoots, borrowed: dependencyRoots)
    }

    /// Where the provider finds dependencies: the interpreter Pyright is
    /// told to use, and whether a commit borrows the workspace's.
    private struct DependencyContext: Equatable, Sendable {
        let pythonPath: URL?
        let borrowedFromWorkspace: Bool
    }

    @ObservationIgnored private let providerFactory: @Sendable (
        URL,
        LanguageID,
        DependencyContext
    ) throws -> any ExactProvider
    /// Workspace directories the active analysis reads dependencies from
    /// (borrowed `node_modules`, the virtual environment). Files under
    /// them are dependency files even though they sit under the project.
    @ObservationIgnored private var dependencyRoots: [URL] = []
    @ObservationIgnored private let snapshotFactory: SnapshotFactory?
    /// The open remote project's latest worktree capture, set by the
    /// window; its transport is the analysis' link to the remote host.
    @ObservationIgnored public var remoteWorktree: RemoteSnapshot?
    @ObservationIgnored private let sandboxAvailable: @Sendable () -> Bool
    /// The registry this coordinator consults; application-owned shared
    /// instance in production (§8.2).
    public let trustRegistry: TrustRegistry
    @ObservationIgnored private let checkoutStore: CheckoutStore
    /// The window identity under which this coordinator's checkout
    /// directory lives; released when the coordinator shuts down.
    @ObservationIgnored private let checkoutOwner = UUID()
    @ObservationIgnored private var overlay = ExactOverlay()
    private var active: Active?
    /// Every live session by root; `active` is one of them, the other waits
    /// for the window to come back to its root.
    @ObservationIgnored private var slots: [Slot: Active] = [:]
    @ObservationIgnored private var standbySince: [Slot: Date] = [:]
    /// Sessions a prepare took out of their slot to switch them.
    @ObservationIgnored private var takenSessions: [any ExactSession] = []
    /// Advances whenever every slot closes, so a prepare finishing later
    /// closes the session it took instead of parking it again.
    @ObservationIgnored private var slotEpoch: UInt64 = 0
    @ObservationIgnored private var standbyMonitor: Task<Void, Never>?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    /// Project root the in-flight prepare targets; lets an app-level trust
    /// revoke stop only the affected project's preparation (§8.2).
    @ObservationIgnored private var prepareRoot: URL?
    /// Projects whose prepares are suspended (trust revocation in flight,
    /// cache maintenance): no new session may read the registry or claim
    /// cache directories until the coordinating operation finishes (§8.2,
    /// §8.4).
    @ObservationIgnored private var suspendedPrepares: Set<String> = []
    @ObservationIgnored private var epoch: UInt64 = 0
    @ObservationIgnored private var expectedGeneration: UInt64 = 0
    @ObservationIgnored private var closeTask: Task<Void, Never>?
    @ObservationIgnored private var restartTasks: [UUID: Task<Void, Never>] = [:]
    /// Repositories of prepares in flight that the registry answered with
    /// trust; their servers reach `slots` only when the prepare ends.
    @ObservationIgnored private var trustedPrepares: [UUID: String] = [:]
    /// Advances when the registry's file changed, so a prepare whose query
    /// the change overtook asks again.
    @ObservationIgnored private var trustVersion: UInt64 = 0

    public init(
        providerFactory: ProviderFactory? = nil,
        snapshotFactory: SnapshotFactory? = nil,
        sandboxAvailable: @escaping @Sendable () -> Bool = {
            FileManager.default.isExecutableFile(
                atPath: "/usr/bin/sandbox-exec"
            )
        },
        trustRegistry: TrustRegistry = TrustRegistry(),
        checkoutStore: CheckoutStore = CheckoutStore()
    ) {
        if let providerFactory {
            self.providerFactory = { projectURL, language, _ in
                try providerFactory(projectURL, language)
            }
        } else {
            self.providerFactory = Self.defaultProviderFactory
        }
        self.snapshotFactory = snapshotFactory
        self.sandboxAvailable = sandboxAvailable
        self.trustRegistry = trustRegistry
        self.checkoutStore = checkoutStore
    }

    private static let defaultProviderFactory: @Sendable (
        URL,
        LanguageID,
        DependencyContext
    ) throws -> any ExactProvider = { projectURL, language, dependencies in
        switch language {
        case .python:
            guard let executable = PyrightProvider.findExecutable(
                projectURL: projectURL
            ) else {
                throw ExactError.unavailable(
                    localized("model.exact.pyrightMissing")
                )
            }
            return try PyrightProvider(
                projectURL: projectURL,
                executableURL: executable,
                pythonPath: dependencies.pythonPath,
                borrowedFromWorkspace: dependencies.borrowedFromWorkspace
            )
        case .rust:
            break
        case .typescript:
            guard let node = TypeScriptLanguageServerProvider
                .findExecutable(
                    named: "node",
                    projectURL: projectURL
                ),
                let languageServer = TypeScriptLanguageServerProvider
                    .findExecutable(
                        named: "typescript-language-server",
                        projectURL: projectURL
                    )
            else {
                throw ExactError.unavailable(
                    localized("model.exact.typescriptMissing")
                )
            }
            let tsserver = TypeScriptLanguageServerProvider
                .findExecutable(
                    named: "tsserver.js",
                    projectURL: projectURL
                )
                ?? TypeScriptLanguageServerProvider.tsserverURL(
                    fromLanguageServer: languageServer
                )
                ?? [
                    "/opt/homebrew/lib/node_modules/typescript/lib/tsserver.js",
                    "/usr/local/lib/node_modules/typescript/lib/tsserver.js",
                ].first { FileManager.default.isReadableFile(atPath: $0) }
                .map(URL.init(fileURLWithPath:))
            guard let tsserver else {
                throw ExactError.unavailable(
                    localized("model.exact.typescriptMissing")
                )
            }
            return try TypeScriptLanguageServerProvider(
                projectURL: projectURL,
                nodeURL: node,
                languageServerURL: languageServer,
                tsserverURL: tsserver,
                borrowedFromWorkspace: dependencies.borrowedFromWorkspace
            )
        case .go:
            guard let gopls = GoplsProvider.findExecutable(named: "gopls", projectURL: projectURL),
                  let go = GoplsProvider.findExecutable(named: "go", projectURL: projectURL)
            else {
                throw ExactError.unavailable(localized("model.exact.goplsMissing"))
            }
            return try GoplsProvider(projectURL: projectURL, executableURL: gopls, goURL: go)
        case .javascript, .swift:
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedFailureReasonErrorKey:
                    localizedFormat("model.exact.unsupportedLanguage", String(describing: language)),
            ])
        }
        guard let executable = RustAnalyzerProvider.findExecutable() else {
            throw ExactError.unavailable(localized("model.exact.rustMissing"))
        }
        return try RustAnalyzerProvider(
            projectURL: projectURL,
            executableURL: executable
        )
    }

    public convenience init(
        providerFactory legacyProviderFactory: @escaping @Sendable (
            URL
        ) throws -> any ExactProvider,
        snapshotFactory: SnapshotFactory? = nil,
        sandboxAvailable: @escaping @Sendable () -> Bool = {
            FileManager.default.isExecutableFile(
                atPath: "/usr/bin/sandbox-exec"
            )
        },
        trustRegistry: TrustRegistry = TrustRegistry(),
        checkoutStore: CheckoutStore = CheckoutStore()
    ) {
        let providerFactory: ProviderFactory
        providerFactory = { projectURL, language in
            try validateExactLanguage(language)
            return try legacyProviderFactory(projectURL)
        }
        self.init(
            providerFactory: providerFactory,
            snapshotFactory: snapshotFactory,
            sandboxAvailable: sandboxAvailable,
            trustRegistry: trustRegistry,
            checkoutStore: checkoutStore
        )
    }

    /// Retires the current generation. The active session is parked in its
    /// slot, not closed: in-flight requests are cancelled, and a later
    /// `prepare` either switches it warm or closes it.
    public func invalidate(generation: UInt64) {
        epoch &+= 1
        expectedGeneration = generation
        let previousClose = closeTask
        let previousPrepare = prepareTask
        if let parked = active {
            parked.session.cancel()
            park(parked.slot)
        }
        prepareTask?.cancel()
        prepareTask = nil
        prepareRoot = nil
        if previousClose != nil || previousPrepare != nil {
            closeTask = Task.detached(priority: .utility) {
                await previousClose?.value
                await previousPrepare?.value
            }
        } else {
            closeTask = nil
        }
        active = nil
        dependencyRoots = []
        readiness = .preparing
        analysisEnvironment = nil
        trustMode = nil
    }

    /// A workspace with nothing to analyze: no provider starts after
    /// `invalidate`, so the status names the reason instead of preparing.
    func markUnavailable(_ reason: String) {
        readiness = .unavailable(reason)
    }

    public func shutdown() {
        epoch &+= 1
        let previousClose = closeTask
        let previousPrepare = prepareTask
        let pendingRestarts = Array(restartTasks.values)
        prepareTask?.cancel()
        prepareTask = nil
        prepareRoot = nil
        for task in pendingRestarts { task.cancel() }
        closeTask = nil
        let oldSession = active?.session
        let parkedSessions = takeAllSessions()
        let checkoutStore = checkoutStore
        let checkoutOwner = checkoutOwner
        active = nil
        // The active session closes synchronously (existing contract); the
        // cancelled prepare, the parked slot and the prior close chain
        // finish in the background with a completion handle nobody loses
        // (§7.1). The checkout directory is deleted only after all of them,
        // so no language server still reads it.
        oldSession?.close()
        readiness = .off(localized("model.exact.terminating"))
        analysisEnvironment = nil
        trustMode = nil
        closeTask = Task.detached(priority: .utility) {
            await previousClose?.value
            await previousPrepare?.value
            for task in pendingRestarts { await task.value }
            for session in parkedSessions { session.close() }
            try? checkoutStore.release(owner: checkoutOwner)
        }
    }

    /// Empties both slots and stops any switch in progress (decision 7:
    /// trust revocation, closing, clearing checkouts). The caller closes
    /// the returned sessions after the prepare that may hold one finished.
    private func takeAllSessions() -> [any ExactSession] {
        slotEpoch &+= 1
        let sessions = slots.values.map(\.session) + takenSessions
        slots.removeAll()
        standbySince.removeAll()
        takenSessions.removeAll()
        standbyMonitor?.cancel()
        standbyMonitor = nil
        for session in sessions { session.cancel() }
        return sessions
    }

    private func park(_ slot: Slot) {
        guard slots[slot] != nil, standbySince[slot] == nil else { return }
        standbySince[slot] = Date()
        guard standbyMonitor == nil else { return }
        standbyMonitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                self.releaseStandby(now: Date())
                if self.standbySince.isEmpty {
                    self.standbyMonitor = nil
                    return
                }
            }
        }
    }

    /// Closes parked slots idle past `standbyIdleLimit` or whose server
    /// holds more than `standbyMemoryLimit`; the next visit starts cold.
    func releaseStandby(now: Date) {
        for (slot, since) in standbySince {
            guard let parked = slots[slot] else {
                standbySince[slot] = nil
                continue
            }
            let footprint = parked.session.processIdentifier
                .flatMap(memoryFootprint) ?? 0
            guard now.timeIntervalSince(since) > Self.standbyIdleLimit
                || footprint > Self.standbyMemoryLimit
            else { continue }
            slots[slot] = nil
            standbySince[slot] = nil
            let session = parked.session
            let previousClose = closeTask
            closeTask = Task.detached(priority: .utility) {
                await previousClose?.value
                session.close()
            }
        }
    }

    /// Whether `slot` holds a session, for tests.
    func hasSession(in slot: Slot) -> Bool { slots[slot] != nil }

    /// Awaitable, idempotent shutdown used by explicit window/project
    /// close: waits until cancelled prepare work, the previous close chain,
    /// and the old session's provider have all finished exiting, so the
    /// caller may safely release or delete cache directories afterwards.
    public func shutdownAndWait() async {
        shutdown()
        let chain = closeTask
        await chain?.value
    }

    func cancel(batch: ExactRequestBatch) {
        batch.cancel()
        active?.session.cancel(batch: batch)
    }

    public func prepare(
        projectURL: URL,
        revision: String?,
        featureSelection: FeatureSelection = .defaultFeatures,
        generation: UInt64
    ) {
        prepareSupported(
            projectURL: projectURL,
            revision: revision,
            analysisProfile: AnalysisProfile(
                language: .rust,
                projectRoot: PathID(rawValue: 0),
                projectUnitName: ".",
                configFingerprint: "",
                environmentFingerprint: "",
                featureSelection: featureSelection,
                featureNames: [],
                edition: nil,
                trustMode: .safe
            ),
            profileRoot: "",
            verifyProfileMatches: false,
            generation: generation
        )
    }

    public func prepare(
        projectURL: URL,
        revision: String?,
        analysisProfile: AnalysisProfile,
        generation: UInt64
    ) throws {
        try prepare(
            projectURL: projectURL,
            revision: revision,
            analysisProfile: analysisProfile,
            profileRoot: ".",
            generation: generation
        )
    }

    public func prepare(
        projectURL: URL,
        revision: String?,
        analysisProfile: AnalysisProfile,
        profileRoot: String,
        generation: UInt64
    ) throws {
        try validateExactLanguage(analysisProfile.language)
        let profilePrefix = try exactProfilePrefix(profileRoot)
        prepareSupported(
            projectURL: projectURL,
            revision: revision,
            analysisProfile: analysisProfile,
            profileRoot: profilePrefix,
            verifyProfileMatches: true,
            generation: generation
        )
    }

    private func prepareSupported(
        projectURL: URL,
        revision: String?,
        analysisProfile: AnalysisProfile,
        profileRoot: String,
        verifyProfileMatches: Bool,
        generation: UInt64
    ) {
        let root = projectURL.standardizedFileURL
        // A suspended project rejects the prepare outright: its trust or
        // its cache is being revoked, and a session that slipped through
        // now could keep running on stale permissions (§8.2).
        guard !suspendedPrepares.contains(Self.canonicalRepositoryPath(root))
        else {
            invalidate(generation: generation)
            readiness = .off(localized("model.exact.revoking"))
            return
        }
        guard !checkoutStore.isUnderMaintenance else {
            invalidate(generation: generation)
            readiness = .off(localized("model.exact.maintenance"))
            return
        }
        // A remote project's server runs on its host against the live
        // capture; its commits have no checkout there.
        let remote: (origin: RemoteOrigin, worktree: RemoteSnapshot)?
        if let origin = RemoteOrigin(placeholder: root) {
            guard revision == nil else {
                invalidate(generation: generation)
                markUnavailable(localized("model.exact.remote"))
                return
            }
            guard let worktree = remoteWorktree,
                  worktree.transport.remotePath == origin.path
            else {
                invalidate(generation: generation)
                markUnavailable(localized("model.remote.disconnected"))
                return
            }
            remote = (origin, worktree)
        } else {
            remote = nil
        }
        let language = analysisProfile.language
        let featureSelection = analysisProfile.featureSelection
        let profilePrefix = profileRoot
        invalidate(generation: generation)
        let currentEpoch = epoch
        let verifyProfileMatches = verifyProfileMatches
        let providerFactory = providerFactory
        let snapshotFactory = snapshotFactory
        let sandboxAvailable = sandboxAvailable
        let checkoutStore = checkoutStore
        let checkoutOwner = checkoutOwner
        prepareRoot = root

        let priorClose = closeTask
        let slot: Slot = revision == nil ? .worktree : .checkout
        let unitName = analysisProfile.projectUnitName
        let coldStart = coldStartNextPrepare
        coldStartNextPrepare = false
        prepareTask = Task { [weak self] in
            await priorClose?.value
            guard let self else { return }
            let currentEpoch = currentEpoch
            let generation = generation
            guard self.epoch == currentEpoch else { return }
            let (trustMode, trustedRepositories) = await self.queryTrust(root)
            guard self.epoch == currentEpoch,
                  self.expectedGeneration == generation,
                  !Task.isCancelled
            else { return }
            self.trustedRepositories = trustedRepositories
            self.trustMode = trustMode
            let trustedPrepare = UUID()
            if trustMode == .trusted {
                self.trustedPrepares[trustedPrepare] = Self.canonicalRepositoryPath(root)
            }
            defer { self.trustedPrepares[trustedPrepare] = nil }
            guard trustMode != .safe || remote != nil || sandboxAvailable() else {
                self.readiness = .off(localized("model.exact.sandboxMissing"))
                self.prepareTask = nil
                return
            }

            // Decision 7: this prepare owns its root's slot; the other one
            // stays parked unless it serves another project, language,
            // unit, feature selection or trust mode.
            var retired: [any ExactSession] = []
            for (other, parked) in self.slots where other != slot
                && !(parked.workspaceRoot == root
                    && parked.key.language == language
                    && parked.profilePrefix == profilePrefix
                    && parked.unitName == unitName
                    && parked.key.featureSelection == featureSelection
                    && parked.key.trustMode == trustMode)
            {
                self.slots[other] = nil
                self.standbySince[other] = nil
                retired.append(parked.session)
            }
            let candidate = self.slots.removeValue(forKey: slot)
            self.standbySince[slot] = nil
            let takenEpoch = self.slotEpoch
            self.takenSessions = candidate.map { [$0.session] } ?? []

            do {
                let prepared = try await Task.detached(priority: .utility) {
                    for session in retired { session.close() }
                    let snapshot: any Snapshot = if let remote {
                        remote.worktree
                    } else if let snapshotFactory {
                        try snapshotFactory(root, revision)
                    } else {
                        try makeSnapshot(root: root, revision: revision)
                    }
                    let commit = snapshot as? CommitSnapshot
                    // Both modes answer Pyright the workspace unit's
                    // interpreter; links exist only in a commit checkout.
                    let pythonPath = language == .python
                        ? DependencyBorrowing.pythonInterpreter(
                            unitRoot: profileRootURL(workspaceRoot: root, prefix: profilePrefix)
                        )
                        : nil
                    let links = DependencyBorrowing.links(
                        language: language,
                        snapshot: snapshot,
                        workspaceRoot: root,
                        unitPrefix: profilePrefix
                    )
                    var dependencyRoots = Array(links.values)
                    if let pythonPath {
                        dependencyRoots.append(
                            pythonPath.deletingLastPathComponent().deletingLastPathComponent()
                        )
                    }
                    let profile = try ExactProfileKey(
                        snapshot: snapshot,
                        language: language,
                        featureSelection: featureSelection,
                        pathPrefix: profilePrefix
                    )
                    if verifyProfileMatches {
                        try validateProfile(
                            profile,
                            matches: analysisProfile,
                            language: language
                        )
                    }
                    let providerSnapshot = ProfileSnapshot(
                        snapshot,
                        prefix: profilePrefix
                    ) ?? snapshot
                    var worktreeSourceIdentity = ""
                    if commit == nil {
                        var sourceBytes: [UInt8] = []
                        for file in snapshot.listFiles().sorted(by: { $0.path < $1.path }) {
                            sourceBytes += file.path.utf8
                            sourceBytes.append(0)
                            sourceBytes.append(file.contentID.algorithm)
                            sourceBytes += file.contentID.bytes
                        }
                        worktreeSourceIdentity = ContentID.sha256(of: sourceBytes)
                            .bytes.map { String(format: "%02x", $0) }.joined()
                    }
                    let prepareIdentity = UUID().uuidString
                    func reuseKey(
                        versionIdentity: String,
                        toolVersion: String,
                        borrowedFromWorkspace: Bool = false
                    ) -> ExactOverlay.ReuseKey {
                        ExactOverlay.ReuseKey(
                            versionIdentity: versionIdentity,
                            sourceIdentity: commit == nil
                                ? worktreeSourceIdentity
                                : (borrowedFromWorkspace ? prepareIdentity : ""),
                            language: language,
                            analysisProfileID: analysisProfile.id,
                            configFingerprint: profile.configFingerprint,
                            environmentFingerprint: profile.environmentFingerprint,
                            featureSelection: profile.featureSelection,
                            trustMode: trustMode,
                            toolVersion: toolVersion
                        )
                    }
                    let worktreeIdentity = "worktree:" + profileRootURL(
                        workspaceRoot: root,
                        prefix: profilePrefix
                    ).resolvingSymlinksInPath().path
                    let versionIdentity = commit?.commitOID.hex
                        ?? worktreeIdentity

                    // Decision 6. The slot's provider is reused, so its tool
                    // version is the one the key compares.
                    var warm: Active?
                    if let candidate {
                        let key = reuseKey(
                            versionIdentity: versionIdentity,
                            toolVersion: candidate.provider.toolVersion
                        )
                        if !coldStart,
                           candidate.workspaceRoot == root,
                           candidate.profilePrefix == profilePrefix,
                           candidate.unitName == unitName,
                           (candidate.checkoutRoot != nil) == (commit != nil),
                           candidate.dependencies.pythonPath == pythonPath,
                           candidate.key.allowsWarmSwitch(to: key)
                        {
                            warm = candidate
                        } else {
                            candidate.session.close()
                        }
                    }

                    // The window's own checkout follows the commit; only a
                    // session switched below, or none, reads it.
                    let checkout = try commit.map { _ in
                        try checkoutStore.root(owner: checkoutOwner, source: root)
                    }
                    let checkOut: () throws -> Void = {
                        if let checkout, let commit {
                            try checkout.checkout(commit: commit.commitOID, links: links)
                        }
                    }
                    // Read after the checkout: links the commit's own
                    // content displaces are not borrowed.
                    func dependencies() -> DependencyContext {
                        DependencyContext(
                            pythonPath: pythonPath,
                            borrowedFromWorkspace: checkout.map {
                                !$0.borrowedLinks.isEmpty || pythonPath != nil
                            } ?? false
                        )
                    }
                    let providerRoot = profileRootURL(
                        workspaceRoot: checkout?.url ?? root,
                        prefix: profilePrefix
                    )
                    func active(
                        provider: any ExactProvider,
                        session: any ExactSession,
                        key: ExactOverlay.ReuseKey,
                        dependencies: DependencyContext
                    ) -> Prepared {
                        Prepared(dependencyRoots: dependencyRoots, active: Active(
                            generation: generation,
                            key: key,
                            provider: provider,
                            session: session,
                            providerSnapshot: providerSnapshot,
                            profile: profile,
                            trustMode: trustMode,
                            workspaceRoot: root,
                            profilePrefix: profilePrefix,
                            checkoutRoot: checkout?.url,
                            slot: slot,
                            snapshot: snapshot,
                            unitName: unitName,
                            dependencies: dependencies
                        ))
                    }

                    if let warm {
                        do {
                            try warm.session.switchSnapshot(
                                to: providerSnapshot,
                                profile: profile,
                                changes: ExactFileChange.changes(
                                    from: warm.snapshot,
                                    to: snapshot,
                                    under: warm.serverDirectory
                                ),
                                configChanged: warm.profile.configFingerprint
                                    != profile.configFingerprint,
                                prepareFiles: checkOut
                            )
                            // The provider labels borrowed dependencies at
                            // start; a commit that starts or stops
                            // borrowing needs a new one.
                            if dependencies() == warm.dependencies {
                                return active(
                                    provider: warm.provider,
                                    session: warm.session,
                                    key: reuseKey(
                                        versionIdentity: versionIdentity,
                                        toolVersion: warm.provider.toolVersion,
                                        borrowedFromWorkspace: warm.dependencies.borrowedFromWorkspace
                                    ),
                                    dependencies: warm.dependencies
                                )
                            }
                            warm.session.close()
                        } catch {
                            // Checkout or confirmation failed: the session
                            // is unavailable; a fresh one replaces it.
                            warm.session.close()
                        }
                    }

                    try checkOut()
                    let provider: any ExactProvider = if let remote {
                        try RemoteExactProvider(
                            language: language,
                            connection: RemoteExactConnection(remote.worktree.transport),
                            projectRoot: root,
                            unitPrefix: profilePrefix
                        )
                    } else {
                        try providerFactory(providerRoot, language, dependencies())
                    }
                    guard provider.language == language else {
                        throw ExactError.unavailable(
                            "exact provider language "
                                + "\(String(describing: provider.language)) does not match "
                                + "analysis profile language \(String(describing: language))"
                        )
                    }
                    let session = try provider.prepare(
                        snapshot: providerSnapshot,
                        profile: profile,
                        trustMode: trustMode
                    )
                    return active(
                        provider: provider,
                        session: session,
                        key: reuseKey(
                            versionIdentity: versionIdentity,
                            toolVersion: provider.toolVersion,
                            borrowedFromWorkspace: dependencies().borrowedFromWorkspace
                        ),
                        dependencies: dependencies()
                    )
                }.value
                self.takenSessions = []
                guard self.slotEpoch == takenEpoch else {
                    // Every slot closed meanwhile (trust, close, clearing).
                    await Task.detached {
                        prepared.active.session.close()
                    }.value
                    return
                }
                self.slots[slot] = prepared.active
                guard self.epoch == currentEpoch,
                      self.expectedGeneration == generation,
                      !Task.isCancelled
                else {
                    // Superseded: the session waits in its slot for the
                    // next prepare.
                    self.park(slot)
                    return
                }
                self.activate(prepared.active)
                self.dependencyRoots = prepared.dependencyRoots
                self.profileOutdatedNotified = false
            } catch {
                self.takenSessions = []
                if let candidate {
                    let session = candidate.session
                    await Task.detached(priority: .utility) { session.close() }.value
                }
                if error is CancellationError { return }
                guard self.epoch == currentEpoch,
                      self.expectedGeneration == generation
                else { return }
                if error is ExactProfileOutdated {
                    self.readiness = .unavailable(localized("model.exact.profileOutdated"))
                    if !self.profileOutdatedNotified {
                        self.profileOutdatedNotified = true
                        self.onProfileOutdated?()
                    }
                    return
                }
                self.readiness = if let remote {
                    .unavailable(remoteExactFailureReason(error, host: remote.origin.host))
                } else if trustMode == .safe && isSandboxUnavailable(error) {
                    .off(localizedFormat("model.exact.safeDisabled", exactFailureReason(error)))
                } else {
                    .unavailable(exactFailureReason(error))
                }
            }
            if self.epoch == currentEpoch {
                self.prepareTask = nil
                self.prepareRoot = nil
            }
        }
    }

    private func activate(_ next: Active) {
        overlay.discardReplacedContents(for: next.key)
        active = next
        slots[next.slot] = next
        standbySince[next.slot] = nil
        for other in slots.keys where other != next.slot { park(other) }
        observeEnvironment(from: next)
        analysisEnvironment = next.session.attribution.environment
        switch next.session.readiness {
        case .unavailable(let reason):
            readiness = .unavailable(reason)
        case .closed:
            readiness = .unavailable(localized("model.exact.closed"))
        case .preparing:
            // A cold-started server still loading; `onReady` ends it.
            readiness = .preparing
        case .ready:
            readiness = .ready
        }
        observeReady(from: next)
    }

    private func observeReady(from source: Active) {
        let sessionID = ObjectIdentifier(source.session)
        source.session.onReady = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.readiness == .preparing,
                      let active = self.active,
                      ObjectIdentifier(active.session) == sessionID
                else { return }
                self.readiness = .ready
            }
        }
    }

    /// Whether requests may go out without waiting for a prepare. The
    /// status bar says preparing while an activated server loads, but
    /// requests went to it before that was shown and still do: it answers
    /// once loaded.
    public var acceptsRequests: Bool {
        switch readiness {
        case .ready: true
        case .preparing: prepareTask == nil && active?.session.readiness == .preparing
        case .unavailable, .off: false
        }
    }

    /// What exact requests answer for right now; nil while no server is
    /// active. Requests about other snapshots (another `generation`) or other
    /// analysis units come back empty, so a caller outside the reader checks
    /// this first.
    public struct Coverage: Equatable, Sendable {
        /// The analysis unit's project-relative directory; "" for the root.
        public let unitPrefix: String
        public let unitName: String
        public let provider: String
        public let generation: UInt64
    }

    public var coverage: Coverage? {
        active.map {
            Coverage(unitPrefix: $0.profilePrefix, unitName: $0.unitName,
                     provider: $0.session.attribution.provider, generation: $0.generation)
        }
    }

    public func refreshReadiness() {
        if case .unavailable(let reason) = active?.session.readiness {
            readiness = .unavailable(reason)
        }
    }

    public func refreshTrust() async {
        trustedRepositories = await trustRegistry.trustedRepositories()
    }

    /// The registry's answer for `root`, asked again when its file changed
    /// meanwhile: `stopRevokedWork` cannot see a prepare still asking.
    private func queryTrust(_ root: URL) async -> (TrustMode, [TrustedRepository]) {
        while true {
            let version = trustVersion
            let mode = await trustRegistry.query(root) ?? .safe
            let repositories = await trustRegistry.trustedRepositories()
            if version == trustVersion { return (mode, repositories) }
        }
    }

    public func grantTrust(
        _ repositoryURL: URL,
        grantedAt: Date = Date()
    ) async throws {
        try await trustRegistry.grant(
            repositoryURL,
            mode: .trusted,
            grantedAt: grantedAt
        )
        await refreshTrust()
    }

    public func revokeTrust(_ repositoryURL: URL) async throws {
        // The registry goes first: a prepare that starts anywhere while the
        // old server is still closing must already read the repository as
        // untrusted (§8.2). A failed write stops nothing. This project's own
        // prepares are refused until its old work has exited.
        let suspendedRoot = Self.canonicalRepositoryPath(repositoryURL)
        suspendedPrepares.insert(suspendedRoot)
        defer { suspendedPrepares.remove(suspendedRoot) }
        try await trustRegistry.revoke(repositoryURL)
        await stopWorkspaces(rootedAt: repositoryURL)
        await refreshTrust()
    }

    /// Stops the work that runs with trust the registry no longer grants,
    /// because another Cairn process revoked it. Safe work keeps running.
    /// Returns whether anything stopped.
    public func stopRevokedWork() async -> Bool {
        trustVersion &+= 1
        await refreshTrust()
        let granted = Set(trustedRepositories.map(\.path))
        let inUse = slots.values.filter { $0.trustMode == .trusted }
            .map { Self.canonicalRepositoryPath($0.workspaceRoot) }
        let revoked = Set(inUse).union(trustedPrepares.values).subtracting(granted)
        for path in revoked {
            suspendedPrepares.insert(path)
            defer { suspendedPrepares.remove(path) }
            await stopWorkspaces(rootedAt: URL(fileURLWithPath: path, isDirectory: true))
        }
        return !revoked.isEmpty
    }

    /// Whether prepares for `repositoryURL` are currently suspended.
    public func prepareIsSuspended(for repositoryURL: URL) -> Bool {
        suspendedPrepares.contains(Self.canonicalRepositoryPath(repositoryURL))
    }

    /// Suspends and resumes prepares for tests and app-level maintenance.
    func suspendPrepares(for repositoryURL: URL) {
        suspendedPrepares.insert(Self.canonicalRepositoryPath(repositoryURL))
    }

    func resumePrepares(for repositoryURL: URL) {
        suspendedPrepares.remove(Self.canonicalRepositoryPath(repositoryURL))
    }

    /// Stops and awaits the exit of every prepare/session this coordinator
    /// runs for `repositoryURL`. Safe to call for unrelated roots.
    public func stopWorkspaces(rootedAt repositoryURL: URL) async {
        let target = Self.canonicalRepositoryPath(repositoryURL)
        let affectsSession = slots.values.contains {
            Self.canonicalRepositoryPath($0.workspaceRoot) == target
        }
        let affectsPrepare = prepareRoot.map {
            Self.canonicalRepositoryPath($0) == target
        } ?? false
        let hasPendingClose = !takenSessions.isEmpty
            || closeTask != nil
            || !restartTasks.isEmpty
        guard affectsSession || affectsPrepare || hasPendingClose else { return }
        if affectsSession || affectsPrepare || !takenSessions.isEmpty {
            let stoppedGeneration = expectedGeneration
            invalidate(generation: stoppedGeneration)
            let pendingRestarts = Array(restartTasks.values)
            for task in pendingRestarts { task.cancel() }
            closeAllSessions()
            await closeTask?.value
            for task in pendingRestarts { await task.value }
            readiness = .off(localized("model.exact.revoked"))
        } else {
            slotEpoch &+= 1
            let pendingClose = closeTask
            let pendingRestarts = Array(restartTasks.values)
            for task in pendingRestarts { task.cancel() }
            await pendingClose?.value
            for task in pendingRestarts { await task.value }
            if slots.values.contains(where: {
                Self.canonicalRepositoryPath($0.workspaceRoot) == target
            }) {
                let stoppedGeneration = expectedGeneration
                invalidate(generation: stoppedGeneration)
                closeAllSessions()
                await closeTask?.value
                readiness = .off(localized("model.exact.revoked"))
            }
        }
    }

    /// Adds closing both slots to the close chain.
    private func closeAllSessions() {
        let sessions = takeAllSessions()
        guard !sessions.isEmpty else { return }
        let previousClose = closeTask
        closeTask = Task.detached(priority: .utility) {
            await previousClose?.value
            for session in sessions { session.close() }
        }
    }

    nonisolated private static func canonicalRepositoryPath(
        _ url: URL
    ) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Stops and awaits every prepare/session this coordinator runs,
    /// regardless of project, and deletes its checkout directory — used by
    /// the app-level clear (§8.4).
    /// Deletes the open remote project's cache directory on its host
    /// (stopping any server still there); nothing for a local project.
    public func removeRemoteCache() async throws {
        guard let transport = remoteWorktree?.transport else { return }
        try await Task.detached(priority: .utility) {
            try RemoteExactConnection(transport).removeCache()
        }.value
    }

    public func stopAllWorkForCacheClear() async {
        let stoppedGeneration = expectedGeneration
        invalidate(generation: stoppedGeneration)
        let pendingRestarts = Array(restartTasks.values)
        for task in pendingRestarts { task.cancel() }
        closeAllSessions()
        await closeTask?.value
        for task in pendingRestarts { await task.value }
        let checkoutStore = checkoutStore
        let checkoutOwner = checkoutOwner
        await Task.detached(priority: .utility) {
            try? checkoutStore.release(owner: checkoutOwner)
        }.value
        readiness = .off(localized("model.exact.cacheCleared"))
    }

    /// Bytes the checkout directories occupy, for the settings page.
    public var checkoutDirectorySize: UInt64 { checkoutStore.totalSize() }

    /// Single-coordinator clear: stops this coordinator's work, then deletes
    /// every checkout directory. Refused while another coordinator still
    /// holds one.
    public func clearCheckouts() async throws {
        checkoutStore.beginMaintenance()
        defer { checkoutStore.endMaintenance() }
        epoch &+= 1
        let previousClose = closeTask
        let previousPrepare = prepareTask
        let pendingRestarts = Array(restartTasks.values)
        prepareTask?.cancel()
        prepareTask = nil
        prepareRoot = nil
        for task in pendingRestarts { task.cancel() }
        let sessions = takeAllSessions()
        active = nil
        readiness = .off(localized("model.exact.cacheCleared"))
        analysisEnvironment = nil
        trustMode = nil
        let checkoutStore = checkoutStore
        let checkoutOwner = checkoutOwner
        let clearOp = Task.detached(priority: .utility) {
            await previousClose?.value
            await previousPrepare?.value
            for task in pendingRestarts { await task.value }
            for session in sessions { session.close() }
            try checkoutStore.release(owner: checkoutOwner)
            try checkoutStore.removeAll()
        }
        closeTask = Task.detached(priority: .utility) {
            _ = try? await clearOp.value
        }
        try await clearOp.value
    }

    /// True for a file under a workspace directory the active analysis
    /// borrows dependencies from: it is read from disk, never from the
    /// project snapshot, although it lies under the project root.
    /// A remote server that could not come back after its link was lost
    /// says so, not what the dead pipe reported.
    private func restartFailureText(_ key: String, _ error: Error) -> String {
        if active?.provider is RemoteExactProvider, remoteWorktree?.transport.isConnected == false {
            return localized("model.remote.disconnected")
        }
        return localizedFormat(key, exactFailureReason(error))
    }

    public func isDependencyFile(_ file: URL) -> Bool {
        let components = file.standardizedFileURL.pathComponents
        let remote = (active?.provider as? RemoteExactProvider)?.projectDependencyDirectories ?? []
        return (dependencyRoots + remote).contains {
            components.starts(with: $0.standardizedFileURL.pathComponents)
        }
    }

    func isTrusted(_ repositoryURL: URL) -> Bool {
        let path = repositoryURL.resolvingSymlinksInPath().standardizedFileURL.path
        return trustedRepositories.contains { $0.path == path }
    }

    /// The status's own reason when no session answers. Nil while one is
    /// still coming: a request then gets no answer rather than a complaint.
    private var inactiveReason: String? {
        switch readiness {
        case .unavailable(let reason), .off(let reason): reason
        case .preparing, .ready: nil
        }
    }

    public func definition(
        file: String,
        byteOffset: UInt32,
        generation: UInt64,
        batch: ExactRequestBatch? = nil
    ) async -> DefinitionResult? {
        if let prepareTask { await prepareTask.value }
        guard batch?.isCurrent != false else { return .cancelled }
        guard expectedGeneration == generation else { return nil }
        guard let current = active else {
            return inactiveReason.map { .unavailable($0) } ?? .cancelled
        }
        guard current.generation == generation else { return nil }
        guard let requestFile = providerRelativeRequestPath(
            file: file,
            source: current
        ) else {
            return .completed([])
        }
        let offset = Int(byteOffset)
        if let cached = overlay.definition(
            for: current.key,
            file: file,
            byteOffset: offset
        ) {
            return .completed(cached)
        }

        do {
            let result = try await request(
                session: current.session,
                file: requestFile,
                byteOffset: offset,
                batch: batch
            )
            guard batch?.isCurrent != false else { return .cancelled }
            return publish(
                result,
                from: current,
                file: file,
                byteOffset: offset
            )
        } catch where isHelperCrash(error)
            && !isUnavailable(current.session.readiness)
        {
            return await restartOnce(
                current,
                file: requestFile,
                byteOffset: offset,
                batch: batch
            )
        } catch {
            guard isCurrent(current) else { return nil }
            if case .unavailable(let reason) = current.session.readiness {
                readiness = .unavailable(reason)
            }
            return .unavailable(exactFailureReason(error))
        }
    }

    /// P2: `textDocument/typeDefinition` with the same generation checks,
    /// batching, and drift admissions as `definition`, but its own cache.
    public func typeDefinition(
        file: String,
        byteOffset: UInt32,
        generation: UInt64,
        batch: ExactRequestBatch? = nil
    ) async -> TypeDefinitionResult? {
        if let prepareTask { await prepareTask.value }
        guard batch?.isCurrent != false else { return .cancelled }
        guard expectedGeneration == generation else { return nil }
        guard let current = active else {
            return inactiveReason.map { .unavailable($0) } ?? .cancelled
        }
        guard current.generation == generation else { return nil }
        guard current.session.negotiatedCapabilities.contains(.typeDefinition)
        else {
            return .unsupported
        }
        guard let requestFile = providerRelativeRequestPath(
            file: file,
            source: current
        ) else {
            return .completed([])
        }
        let offset = Int(byteOffset)
        if let cached = overlay.typeDefinition(
            for: current.key,
            file: file,
            byteOffset: offset
        ) {
            return .completed(cached)
        }

        do {
            let result = try await requestTypeDefinition(
                session: current.session,
                file: requestFile,
                byteOffset: offset,
                batch: batch
            )
            guard batch?.isCurrent != false else { return .cancelled }
            return publishTypeDefinition(
                result,
                from: current,
                file: file,
                byteOffset: offset
            )
        } catch {
            guard isCurrent(current) else { return nil }
            if case .unavailable(let reason) = current.session.readiness {
                readiness = .unavailable(reason)
            }
            return .unavailable(exactFailureReason(error))
        }
    }

    public func hover(
        file: String,
        byteOffset: UInt32,
        generation: UInt64,
        batch: ExactRequestBatch
    ) async -> HoverResult? {
        if let prepareTask { await prepareTask.value }
        guard batch.isCurrent else { return .cancelled }
        guard expectedGeneration == generation else { return nil }
        guard let current = active else {
            return inactiveReason.map { .unavailable($0) } ?? .cancelled
        }
        guard current.generation == generation else { return nil }
        guard current.session.negotiatedCapabilities.contains(.hover) else {
            return .unsupported
        }
        guard let requestFile = providerRelativeRequestPath(
            file: file,
            source: current
        ) else {
            return .completed(nil, limitations: [])
        }
        let session = current.session
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try session.hover(
                    file: requestFile,
                    byteOffset: Int(byteOffset),
                    batch: batch
                )
            }.value
            guard batch.isCurrent, isCurrent(current) else { return .cancelled }
            switch result {
            case nil:
                return .unsupported
            case .cancelled:
                return .cancelled
            case .completed(let markdown):
                let environment = analysisEnvironment
                    ?? session.attribution.environment
                return .completed(markdown, limitations: environment.limitations)
            }
        } catch {
            guard isCurrent(current) else { return nil }
            return .unavailable(exactFailureReason(error))
        }
    }

    public func relations(
        file: String,
        byteOffset: UInt32,
        item: ExactCallHierarchyItem?,
        direction: RelationTreeModel.Direction,
        generation: UInt64,
        batch: ExactRequestBatch? = nil
    ) async -> RelationQueryResult? {
        if let prepareTask { await prepareTask.value }
        guard batch?.isCurrent != false,
              expectedGeneration == generation,
              let current = active,
              current.generation == generation
        else { return nil }
        guard let requestFile = providerRelativeRequestPath(
            file: file,
            source: current
        ) else { return nil }

        do {
            let result = try await requestRelations(
                session: current.session,
                file: requestFile,
                byteOffset: Int(byteOffset),
                item: item,
                direction: direction,
                batch: batch
            )
            guard batch?.isCurrent != false else { return nil }
            return publish(result, from: current)
        } catch where isHelperCrash(error)
            && !isUnavailable(current.session.readiness)
        {
            return await restartRelationsOnce(
                current,
                file: requestFile,
                byteOffset: Int(byteOffset),
                item: item,
                direction: direction,
                batch: batch
            )
        } catch {
            guard isCurrent(current) else { return nil }
            if case .unavailable(let reason) = current.session.readiness {
                readiness = .unavailable(reason)
            }
            return nil
        }
    }

    private func restartOnce(
        _ previous: Active,
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch?
    ) async -> DefinitionResult? {
        let restarted: Active
        do {
            guard let session = try await restartSession(previous) else {
                return nil
            }
            restarted = session
        } catch {
            guard isCurrent(previous) else { return nil }
            readiness = .unavailable(restartFailureText("model.exact.restartFailed", error))
            return .unavailable(restartFailureText("model.exact.restartFailed", error))
        }
        guard batch?.isCurrent != false else { return .cancelled }
        do {
            let result = try await request(
                session: restarted.session,
                file: file,
                byteOffset: byteOffset,
                batch: batch
            )
            guard batch?.isCurrent != false else { return .cancelled }
            return publish(
                result,
                from: restarted,
                file: file,
                byteOffset: byteOffset
            )
        } catch {
            guard batch?.isCurrent != false, isCurrent(restarted) else {
                return batch?.isCurrent == false ? .cancelled : nil
            }
            readiness = .unavailable(
                restartFailureText("model.exact.restartExhausted", error)
            )
            return .unavailable(restartFailureText("model.exact.restartExhausted", error))
        }
    }

    /// Replaces a crashed session. The restart belongs to the coordinator,
    /// not to the request that saw the crash: cancelling that request must
    /// not leave the status preparing with the dead session installed.
    /// Returns nil when the generation or session moved on meanwhile.
    private func restartSession(_ previous: Active) async throws -> Active? {
        guard isCurrent(previous) else { return nil }
        let restartID = UUID()
        let restartTask = Task<Active?, Error> { @MainActor in
            guard self.isCurrent(previous) else { return nil }
            self.readiness = .preparing
            try? await Task.sleep(for: .milliseconds(100))
            guard self.isCurrent(previous) else { return nil }
            let newSession = try await Task.detached(priority: .utility) {
                try previous.provider.prepare(
                    snapshot: previous.providerSnapshot,
                    profile: previous.profile,
                    trustMode: previous.trustMode
                )
            }.value
            guard self.isCurrent(previous) else {
                await Task.detached { newSession.close() }.value
                return nil
            }
            var restarted = previous
            restarted.session = newSession
            self.activate(restarted)
            let previousClose = self.closeTask
            self.closeTask = Task.detached(priority: .utility) {
                await previousClose?.value
                previous.session.close()
            }
            return restarted
        }
        restartTasks[restartID] = Task { _ = try? await restartTask.value }
        defer { restartTasks.removeValue(forKey: restartID) }
        return try await restartTask.value
    }

    private func request(
        session: any ExactSession,
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch?
    ) async throws -> ExactDefinitionQueryResult {
        try await Task.detached(priority: .userInitiated) {
            if let batch {
                try session.definition(
                    file: file,
                    byteOffset: byteOffset,
                    batch: batch
                )
            } else {
                try session.definition(file: file, byteOffset: byteOffset)
            }
        }.value
    }

    private func requestTypeDefinition(
        session: any ExactSession,
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch?
    ) async throws -> ExactDefinitionQueryResult {
        try await Task.detached(priority: .userInitiated) {
            if let batch {
                try session.typeDefinition(
                    file: file,
                    byteOffset: byteOffset,
                    batch: batch
                )
            } else {
                try session.typeDefinition(file: file, byteOffset: byteOffset)
            }
        }.value
    }

    private func requestRelations(
        session: any ExactSession,
        file: String,
        byteOffset: Int,
        item: ExactCallHierarchyItem?,
        direction: RelationTreeModel.Direction,
        batch: ExactRequestBatch?
    ) async throws -> RawRelationQueryResult {
        try await Task.detached(priority: .userInitiated) {
            switch direction {
            case .references:
                guard session.negotiatedCapabilities.contains(.references)
                else { return .unsupported }
                let locations = if let batch {
                    try session.references(
                        file: file,
                        byteOffset: byteOffset,
                        includeDeclaration: false,
                        batch: batch
                    ) ?? []
                } else {
                    try session.references(
                        file: file,
                        byteOffset: byteOffset,
                        includeDeclaration: false
                    ) ?? []
                }
                return .locations(locations)
            case .implementations:
                guard session.negotiatedCapabilities.contains(.implementations)
                else { return .unsupported }
                let locations = if let batch {
                    try session.implementations(
                        file: file,
                        byteOffset: byteOffset,
                        batch: batch
                    ) ?? []
                } else {
                    try session.implementations(
                        file: file,
                        byteOffset: byteOffset
                    ) ?? []
                }
                return .locations(locations)
            case .callers, .calls:
                guard session.negotiatedCapabilities.contains(.callHierarchy)
                else { return .unsupported }
                let items: [ExactCallHierarchyItem]
                if let item {
                    items = [item]
                } else {
                    let prepared = if let batch {
                        try session.prepareCallHierarchy(
                            file: file,
                            byteOffset: byteOffset,
                            batch: batch
                        )
                    } else {
                        try session.prepareCallHierarchy(
                            file: file,
                            byteOffset: byteOffset
                        )
                    }
                    guard let prepared, !prepared.isEmpty
                    else { return .notApplicable }
                    items = prepared
                }
                var relations: [ExactCallRelation] = []
                for item in items {
                    switch direction {
                    case .callers:
                        if let batch {
                            relations += try session.incomingCalls(
                                item: item,
                                batch: batch
                            ) ?? []
                        } else {
                            relations += try session.incomingCalls(item: item) ?? []
                        }
                    case .calls:
                        if let batch {
                            relations += try session.outgoingCalls(
                                item: item,
                                batch: batch
                            ) ?? []
                        } else {
                            relations += try session.outgoingCalls(item: item) ?? []
                        }
                    case .implementations:
                        break
                    case .references:
                        break
                    }
                }
                return .calls(relations)
            }
        }.value
    }

    private func restartRelationsOnce(
        _ previous: Active,
        file: String,
        byteOffset: Int,
        item: ExactCallHierarchyItem?,
        direction: RelationTreeModel.Direction,
        batch: ExactRequestBatch?
    ) async -> RelationQueryResult? {
        let restarted: Active
        do {
            guard let session = try await restartSession(previous) else {
                return nil
            }
            restarted = session
        } catch {
            guard isCurrent(previous) else { return nil }
            readiness = .unavailable(restartFailureText("model.exact.restartFailed", error))
            return nil
        }
        guard batch?.isCurrent != false else { return nil }
        do {
            let result = try await requestRelations(
                session: restarted.session,
                file: file,
                byteOffset: byteOffset,
                item: item,
                direction: direction,
                batch: batch
            )
            guard batch?.isCurrent != false else { return nil }
            return publish(result, from: restarted)
        } catch {
            guard batch?.isCurrent != false, isCurrent(restarted) else {
                return nil
            }
            readiness = .unavailable(
                restartFailureText("model.exact.restartExhausted", error)
            )
            return nil
        }
    }

    private func publish(
        _ result: ExactDefinitionQueryResult,
        from source: Active,
        file: String,
        byteOffset: Int
    ) -> DefinitionResult? {
        guard isCurrent(source) else { return nil }
        if case .cancelled = result { return .cancelled }
        if case .unavailable(let reason) = result { return .unavailable(reason) }
        readiness = .ready
        analysisEnvironment = analysisEnvironment
            ?? source.session.attribution.environment
        guard case .completed(let targets) = result else { return nil }
        let entries = targets.compactMap { target -> ExactOverlay.Entry? in
            guard let workspaceLocation = providerAdmissibleLocation(
                location: target.location,
                source: source
            ) else { return nil }
            guard supportedTarget(
                file: workspaceLocation.file,
                language: source.profile.language
            )
            else { return nil }
            return ExactOverlay.Entry(
                location: workspaceLocation,
                attribution: source.session.attribution,
                origin: source.checkoutRoot != nil
                    ? .materialized(commitOID: source.key.versionIdentity)
                    : .worktree
            )
        }
        overlay.store(entries, for: source.key, file: file, byteOffset: byteOffset)
        return .completed(entries)
    }

    private func publishTypeDefinition(
        _ result: ExactDefinitionQueryResult,
        from source: Active,
        file: String,
        byteOffset: Int
    ) -> TypeDefinitionResult? {
        guard isCurrent(source) else { return nil }
        if case .cancelled = result { return .cancelled }
        if case .unavailable(let reason) = result { return .unavailable(reason) }
        readiness = .ready
        analysisEnvironment = analysisEnvironment
            ?? source.session.attribution.environment
        guard case .completed(let targets) = result else { return nil }
        let entries = targets.compactMap { target -> ExactOverlay.Entry? in
            guard let workspaceLocation = providerAdmissibleLocation(
                location: target.location,
                source: source
            ) else { return nil }
            guard supportedTarget(
                file: workspaceLocation.file,
                language: source.profile.language
            )
            else { return nil }
            // rust-analyzer answers primitive types with toolchain
            // primitive_docs.rs positions; they are not jump targets.
            if workspaceLocation.file.contains("primitive_docs.rs") {
                return nil
            }
            return ExactOverlay.Entry(
                location: workspaceLocation,
                attribution: source.session.attribution,
                origin: source.checkoutRoot != nil
                    ? .materialized(commitOID: source.key.versionIdentity)
                    : .worktree
            )
        }
        overlay.storeTypeDefinition(
            entries, for: source.key, file: file, byteOffset: byteOffset
        )
        return .completed(entries)
    }

    private func publish(
        _ result: RawRelationQueryResult,
        from source: Active
    ) -> RelationQueryResult? {
        guard isCurrent(source) else { return nil }
        readiness = .ready
        let environment = analysisEnvironment
            ?? source.session.attribution.environment
        analysisEnvironment = environment
        let origin: ExactOrigin = source.checkoutRoot != nil
            ? .materialized(commitOID: source.key.versionIdentity)
            : .worktree
        let value: RelationQueryResult
        switch result {
        case .unsupported:
            value = .unsupported
        case .notApplicable:
            value = .notApplicable
        case .calls(let relations):
            var foreignDropped = false
            let mapped = relations.compactMap { raw -> Relation? in
                guard let itemLocation = providerAdmissibleLocation(
                    location: raw.item.selectionRange,
                    source: source
                ) else { return nil }
                if !supportedTarget(
                    file: itemLocation.file,
                    language: source.profile.language
                ) {
                    foreignDropped = true
                    return nil
                }
                let callSites = raw.callSites.compactMap {
                    providerAdmissibleLocation(location: $0, source: source)
                }.filter { location in
                    if !supportedTarget(
                        file: location.file,
                        language: source.profile.language
                    ) {
                        foreignDropped = true
                        return false
                    }
                    return true
                }
                return Relation(
                    name: raw.item.name,
                    location: itemLocation,
                    item: raw.item,
                    callSites: callSites
                )
            }
            value = foreignDropped
                ? .unsupported
                : .relations(mapped, origin: origin, attribution: source.session.attribution)
        case .locations(let locations):
            var foreignDropped = false
            let mapped = locations.compactMap { location -> Relation? in
                guard let itemLocation = providerAdmissibleLocation(
                    location: location,
                    source: source
                ) else { return nil }
                if !supportedTarget(
                    file: itemLocation.file,
                    language: source.profile.language
                ) {
                    foreignDropped = true
                    return nil
                }
                return Relation(
                    name: nil,
                    location: itemLocation,
                    item: nil,
                    callSites: []
                )
            }
            value = foreignDropped
                ? .unsupported
                : .relations(mapped, origin: origin, attribution: source.session.attribution)
        }
        return value
    }

    private func observeEnvironment(from source: Active) {
        let generation = source.generation
        let sessionID = ObjectIdentifier(source.session)
        source.session.onEnvironmentChange = { [weak self] environment in
            Task { @MainActor [weak self] in
                guard let self,
                      self.expectedGeneration == generation,
                      let active = self.active,
                      active.generation == generation,
                      ObjectIdentifier(active.session) == sessionID
                else { return }
                self.analysisEnvironment = environment
            }
        }
    }

    private func providerRelativeRequestPath(
        file: String,
        source: Active
    ) -> String? {
        guard !file.hasPrefix("/") else { return nil }
        guard safeRelativeComponents(file) else { return nil }
        guard !source.profilePrefix.isEmpty else { return file }
        return file.hasPrefix("\(source.profilePrefix)/")
            ? String(file.dropFirst(source.profilePrefix.count + 1))
            : nil
    }

    private func providerAdmissibleLocation(
        location: ExactLocation,
        source: Active
    ) -> ExactLocation? {
        let file: String
        if location.file.hasPrefix("/") {
            // A path under the checkout or workspace is a project file only
            // when the snapshot holds it; anything else there (a borrowed
            // `node_modules`, the venv) stays an absolute dependency path.
            let snapshot = (source.providerSnapshot as? ProfileSnapshot)?.wrapped
                ?? source.providerSnapshot
            var mappedUnderWorkspace: String?
            let roots = [
                source.checkoutRoot,
                source.workspaceRoot,
            ].compactMap { $0 }
            for root in roots {
                if let path = snapshotPath(
                    for: URL(fileURLWithPath: location.file),
                    under: root
                ), (try? snapshot.readBytes(path: path)) != nil {
                    mappedUnderWorkspace = path
                    break
                }
            }
            if let path = mappedUnderWorkspace {
                guard source.profilePrefix.isEmpty
                    || path.hasPrefix("\(source.profilePrefix)/")
                else {
                    return nil
                }
                file = path
            } else {
                file = location.file
            }
        } else {
            guard safeRelativeComponents(location.file) else { return nil }
            let prefix = source.profilePrefix
            file = !prefix.isEmpty
                && location.file.hasPrefix("\(prefix)/")
                ? location.file
                : prefix.isEmpty ? location.file : "\(prefix)/\(location.file)"
        }
        return ExactLocation(
            file: file,
            byteOffset: location.byteOffset,
            line: location.line,
            column: location.column
        )
    }

    private func safeRelativeComponents(
        _ file: String
    ) -> Bool {
        !file.split(
            separator: "/",
            omittingEmptySubsequences: false
        ).contains { $0 == "." || $0 == ".." || $0.isEmpty }
    }

    private func isCurrent(_ candidate: Active) -> Bool {
        expectedGeneration == candidate.generation
            && active?.generation == candidate.generation
            && active?.key == candidate.key
            && active?.session === candidate.session
    }
}

private func isUnavailable(_ readiness: ExactReadiness) -> Bool {
    if case .unavailable = readiness { return true }
    return false
}

private func isHelperCrash(_ error: any Error) -> Bool {
    guard let error = error as? LSPError else { return false }
    return switch error {
    case .connectionClosed, .processExited:
        true
    default:
        false
    }
}

private func isSandboxUnavailable(_ error: any Error) -> Bool {
    guard case let ExactError.unavailable(detail) = error else { return false }
    return detail.contains("sandbox-exec")
}

private func validateExactLanguage(_ language: LanguageID) throws {
    switch language {
    case .rust, .python, .typescript, .go:
        return
    case .javascript, .swift:
        throw CocoaError(.featureUnsupported, userInfo: [
            NSLocalizedFailureReasonErrorKey:
                localizedFormat("model.exact.unsupportedLanguage", String(describing: language)),
        ])
    }
}

private func exactProfilePrefix(_ profileRoot: String) throws -> String {
    guard !profileRoot.isEmpty, profileRoot != "." else { return "" }
    let components = profileRoot.split(
        separator: "/",
        omittingEmptySubsequences: false
    )
    guard !profileRoot.hasPrefix("/"),
          !components.isEmpty,
          components.allSatisfy({
              $0 != "." && $0 != ".." && !$0.isEmpty
          })
    else { throw ExactError.invalidPath(profileRoot) }
    return components.joined(separator: "/")
}

private func profileRootURL(
    workspaceRoot: URL,
    prefix: String
) -> URL {
    guard !prefix.isEmpty else { return workspaceRoot }
    return prefix.split(separator: "/").reduce(workspaceRoot) {
        $0.appendingPathComponent(String($1))
    }
}

/// The snapshot-relative path of a file under `root`, or nil when the file
/// lies outside it.
private func snapshotPath(for file: URL, under root: URL) -> String? {
    let rootComponents = root.standardizedFileURL.pathComponents
    let components = file.standardizedFileURL.pathComponents
    guard components.starts(with: rootComponents),
          components.count > rootComponents.count
    else { return nil }
    return components.dropFirst(rootComponents.count).joined(separator: "/")
}

/// A process's physical footprint (Activity Monitor's Memory column), for
/// the standby limit; nil when unknown. Unlike the resident size it keeps
/// counting pages the system compressed, which a parked server soon is.
func physicalFootprint(of pid: Int32) -> UInt64? {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    return result == 0 ? info.ri_phys_footprint : nil
}

private func makeSnapshot(root: URL, revision: String?) throws -> any Snapshot {
    if let revision {
        return try CommitSnapshot(repositoryURL: root, revision: revision)
    }
    return try WorktreeSnapshot(repositoryURL: root)
}

private func supportedTarget(
    file: String,
    language: LanguageID
) -> Bool {
    exactLocationIsInDependency(file)
        ? dependencyFileLanguageMode(path: file, languages: [language]) != nil
        : LanguageMode.classify(path: file, language: language) != nil
}

private func validateProfile(
    _ profile: ExactProfileKey,
    matches analysisProfile: AnalysisProfile,
    language: LanguageID
) throws {
    guard profile.language == language else {
        throw ExactError.unavailable(
            "exact profile language does not match analysis profile"
        )
    }
    let matches: Bool
    switch language {
    case .python:
        matches = profile.configFingerprint == analysisProfile.configFingerprint
            && profile.environmentFingerprint
                == analysisProfile.environmentFingerprint
            && profile.featureSelection == analysisProfile.featureSelection
    case .rust:
        matches = profile.featureSelection == analysisProfile.featureSelection
    case .typescript, .go:
        matches = profile.configFingerprint == analysisProfile.configFingerprint
            && profile.environmentFingerprint
                == analysisProfile.environmentFingerprint
            && profile.featureSelection == analysisProfile.featureSelection
    case .javascript, .swift:
        matches = false
    }
    guard matches else { throw ExactProfileOutdated() }
}

/// The build configuration (Cargo.toml, pyproject.toml, tsconfig.json,
/// go.mod and their lock files) changed after the index was built.
struct ExactProfileOutdated: Error {}

/// Why a remote project's analysis did not start, naming the host and,
/// where one command fixes it, the command to run there.
private func remoteExactFailureReason(_ error: Error, host: String) -> String {
    if let failure = error as? SSHTransport.Failure {
        return failure.isConnectionLoss ? localized("model.remote.disconnected")
            : AppModel.remoteFailureText(failure)
    }
    guard let reason = error as? RemoteExactUnavailable else { return exactFailureReason(error) }
    let text = switch reason {
    case .sandboxMissing: localizedFormat("model.exact.remote.sandboxMissing", host)
    case let .sandboxDenied(detail): localizedFormat("model.exact.remote.sandboxDenied", host, detail)
    case let .cacheUnwritable(path): localizedFormat("model.exact.remote.cacheUnwritable", host, path)
    case let .toolsMissing(tools, _):
        localizedFormat("model.exact.remote.toolsMissing", host, tools.joined(separator: ", "))
    case .typescriptOnlyInProject: localizedFormat("model.exact.remote.typescriptInProject", host)
    case let .probeFailed(detail): localizedFormat("model.exact.remote.probeFailed", host, detail)
    }
    guard let command = reason.installCommand else { return text }
    return text + " " + localizedFormat("model.exact.remote.install", host, command)
}

private func exactFailureReason(_ error: Error) -> String {
    if case ExactError.unavailable(let detail) = error { return detail }
    return (error as? LocalizedError)?.errorDescription ?? String(describing: error)
}

extension RemoteExactConnection {
    /// Remote exact analysis over the window's own connection.
    init(_ transport: SSHTransport) {
        self.init(
            remoteRoot: transport.remotePath,
            runScript: { try transport.runScript($0, fields: $1) },
            scriptLaunch: { transport.scriptLaunch($0, fields: $1) },
            readFile: { try transport.readFile($0) },
            readAbsolute: { try transport.readAbsolute($0, within: $1) }
        )
    }
}
