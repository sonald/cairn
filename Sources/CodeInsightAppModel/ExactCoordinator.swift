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

/// The file an analysis path names: a dependency's own, or one under `root`.
public func sourceFile(at path: String, in root: URL) -> URL {
    exactLocationIsInDependency(path) ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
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
        public var sourceIdentity: String = ""
        public let language: LanguageID
        public let analysisProfileID: AnalysisProfileID
        public let configFingerprint: String
        public let environmentFingerprint: String
        public let featureSelection: FeatureSelection
        public let trustMode: TrustMode
        public let toolVersion: String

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

        public init(location: ExactLocation, attribution: ExactAttribution, origin: ExactOrigin) {
            self.location = location
            self.attribution = attribution
            self.origin = origin
        }
    }

    private struct Position: Hashable, Sendable {
        let file: String
        let byteOffset: Int
        /// typeDefinition replies never shadow a definition at the same
        /// position (P2).
        let ofType: Bool
    }

    private var replies: [ReuseKey: [Position: [Entry]]] = [:]

    public init() {}

    public func definition(for key: ReuseKey, file: String, byteOffset: Int, ofType: Bool = false) -> [Entry]? {
        replies[key]?[Position(file: file, byteOffset: byteOffset, ofType: ofType)]
    }

    public mutating func store(
        _ entries: [Entry], for key: ReuseKey, file: String, byteOffset: Int, ofType: Bool = false
    ) {
        replies[key, default: [:]][Position(file: file, byteOffset: byteOffset, ofType: ofType)] = entries
    }

    mutating func discardReplacedContents(for current: ReuseKey) {
        for key in replies.keys where key.versionIdentity == current.versionIdentity
            && key.sourceIdentity != current.sourceIdentity
        {
            replies[key] = nil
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
        /// Only type definitions: the server never answers them.
        case unsupported
        case unavailable(String)
    }

    public typealias TypeDefinitionResult = DefinitionResult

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
        /// Workspace directories the analysis reads dependencies from
        /// (borrowed `node_modules`, the virtual environment). Files under
        /// them are dependency files even though they sit under the project.
        let dependencyRoots: [URL]

        /// The directory the server reads, whose files a switch rewrites.
        var serverDirectory: URL { checkoutRoot ?? workspaceRoot }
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
            let unit = profileRootURL(workspaceRoot: active.workspaceRoot, prefix: active.profilePrefix)
            func relative(_ url: URL) -> String? { snapshotPath(for: url, under: active.workspaceRoot) }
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
        return .local(installed: provider.dependencyRoots, borrowed: active?.dependencyRoots ?? [])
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
        try validateExactLanguage(language)
        do {
            return try localExactProvider(
                for: language,
                projectURL: projectURL,
                pythonPath: dependencies.pythonPath,
                borrowedFromWorkspace: dependencies.borrowedFromWorkspace
            )
        } catch is ExactServerMissing {
            let message = switch language {
            case .python: localized("model.exact.pyrightMissing")
            case .typescript: localized("model.exact.typescriptMissing")
            case .go: localized("model.exact.goplsMissing")
            default: localized("model.exact.rustMissing")
            }
            throw ExactError.unavailable(message)
        }
    }

    /// Retires the current generation. The active session is parked in its
    /// slot, not closed: in-flight requests are cancelled, and a later
    /// `prepare` either switches it warm or closes it.
    public func invalidate(generation: UInt64) {
        epoch &+= 1
        expectedGeneration = generation
        if let parked = active {
            parked.session.cancel()
            park(parked.slot)
        }
        if let prepareTask {
            prepareTask.cancel()
            closeLater { await prepareTask.value }
        }
        prepareTask = nil
        prepareRoot = nil
        active = nil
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
        let session = active?.session
        let close = stopEverything()
        // The active session closes synchronously (existing contract); the
        // cancelled prepare, the parked slot and the prior close chain
        // finish in the background with a completion handle nobody loses
        // (§7.1). The checkout directory is deleted only after all of them,
        // so no language server still reads it.
        session?.close()
        readiness = .off(localized("model.exact.terminating"))
        closeLater { [checkoutStore, checkoutOwner] in
            await close()
            try? checkoutStore.release(owner: checkoutOwner)
        }
    }

    /// Adds `work` to the close chain.
    private func closeLater(_ work: @escaping @Sendable () async -> Void) {
        closeTask = Task.detached(priority: .utility) { [closeTask] in
            await closeTask?.value
            await work()
        }
    }

    /// Cancels the prepare and the restarts in flight and empties both
    /// slots. The caller adds the returned work to the close chain.
    private func stopEverything() -> @Sendable () async -> Void {
        invalidate(generation: expectedGeneration)
        let restarts = cancelRestarts()
        let sessions = takeAllSessions()
        return {
            for session in sessions { session.close() }
            for task in restarts { await task.value }
        }
    }

    private func cancelRestarts() -> [Task<Void, Never>] {
        let pending = Array(restartTasks.values)
        for task in pending { task.cancel() }
        return pending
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
            closeLater { parked.session.close() }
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
        await closeTask?.value
    }

    func cancel(batch: ExactRequestBatch) {
        batch.cancel()
        active?.session.cancel(batch: batch)
    }

    public func prepare(
        projectURL: URL,
        revision: String?,
        analysisProfile: AnalysisProfile,
        profileRoot: String = ".",
        generation: UInt64
    ) throws {
        let language = analysisProfile.language
        try validateExactLanguage(language)
        let profilePrefix = profileRoot == "." ? "" : profileRoot
        guard profilePrefix.isEmpty || safeRelativeComponents(profilePrefix) else {
            throw ExactError.invalidPath(profileRoot)
        }
        let root = projectURL.standardizedFileURL
        // A remote project's server runs on its host against the live
        // capture; its commits have no checkout there.
        let remoteOrigin = RemoteOrigin(placeholder: root)
        let remoteCapture = remoteOrigin.flatMap { origin in
            remoteWorktree.flatMap { $0.transport.remotePath == origin.path ? $0 : nil }
        }
        // A suspended project rejects the prepare outright: its trust or
        // its cache is being revoked, and a session that slipped through
        // now could keep running on stale permissions (§8.2).
        let refusal: Readiness? = if suspendedPrepares.contains(Self.canonicalRepositoryPath(root)) {
            .off(localized("model.exact.revoking"))
        } else if checkoutStore.isUnderMaintenance {
            .off(localized("model.exact.maintenance"))
        } else if remoteOrigin != nil, revision != nil {
            .unavailable(localized("model.exact.remote"))
        } else if remoteOrigin != nil, remoteCapture == nil {
            .unavailable(localized("model.remote.disconnected"))
        } else {
            nil
        }
        invalidate(generation: generation)
        if let refusal {
            readiness = refusal
            return
        }
        let featureSelection = analysisProfile.featureSelection
        let currentEpoch = epoch
        prepareRoot = root

        let priorClose = closeTask
        let slot: Slot = revision == nil ? .worktree : .checkout
        let unitName = analysisProfile.projectUnitName
        let coldStart = coldStartNextPrepare
        coldStartNextPrepare = false
        prepareTask = Task { [weak self, providerFactory, snapshotFactory, sandboxAvailable, checkoutStore, checkoutOwner] in
            await priorClose?.value
            guard let self, self.epoch == currentEpoch else { return }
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
            guard trustMode != .safe || remoteCapture != nil || sandboxAvailable() else {
                self.readiness = .off(localized("model.exact.sandboxMissing"))
                self.prepareTask = nil
                return
            }

            // Decision 7: this prepare owns its root's slot; the other one
            // stays parked unless it serves another project, language,
            // unit, feature selection or trust mode.
            func isSameUnit(_ parked: Active) -> Bool {
                parked.workspaceRoot == root && parked.profilePrefix == profilePrefix && parked.unitName == unitName
            }
            var retired: [any ExactSession] = []
            for (other, parked) in self.slots where other != slot
                && !(isSameUnit(parked)
                    && parked.key.language == language
                    && parked.key.featureSelection == featureSelection
                    && parked.key.trustMode == trustMode)
            {
                self.slots[other] = nil
                self.standbySince[other] = nil
                retired.append(parked.session)
            }
            let candidate = self.slots.removeValue(forKey: slot)
            let candidateFits = !coldStart && candidate.map(isSameUnit) == true
            self.standbySince[slot] = nil
            let takenEpoch = self.slotEpoch
            self.takenSessions = candidate.map { [$0.session] } ?? []

            do {
                let next = try await Task.detached(priority: .utility) { [retired] in
                    for session in retired { session.close() }
                    let snapshot: any Snapshot = try remoteCapture
                        ?? snapshotFactory?(root, revision)
                        ?? makeSnapshot(root: root, revision: revision)
                    let commit = snapshot as? CommitSnapshot
                    // Both modes answer Pyright the workspace unit's
                    // interpreter; links exist only in a commit checkout.
                    let workspaceUnit = profileRootURL(workspaceRoot: root, prefix: profilePrefix)
                    let pythonPath = language == .python
                        ? DependencyBorrowing.pythonInterpreter(unitRoot: workspaceUnit)
                        : nil
                    let links = DependencyBorrowing.links(
                        language: language,
                        snapshot: snapshot,
                        workspaceRoot: root,
                        unitPrefix: profilePrefix
                    )
                    let profile = try ExactProfileKey(
                        snapshot: snapshot,
                        language: language,
                        featureSelection: featureSelection,
                        pathPrefix: profilePrefix
                    )
                    // rust-analyzer takes in Cargo.toml changes itself.
                    guard profile.featureSelection == analysisProfile.featureSelection,
                          language == .rust
                              || profile.configFingerprint == analysisProfile.configFingerprint
                              && profile.environmentFingerprint == analysisProfile.environmentFingerprint
                    else { throw ExactProfileOutdated() }
                    let providerSnapshot = ProfileSnapshot(snapshot, prefix: profilePrefix) ?? snapshot
                    let worktreeSourceIdentity = commit != nil ? "" : ContentID.sha256(
                        of: snapshot.listFiles().sorted { $0.path < $1.path }.flatMap { file in
                            file.path.utf8 + [0, file.contentID.algorithm] + file.contentID.bytes
                        }
                    ).bytes.map { String(format: "%02x", $0) }.joined()
                    let prepareIdentity = UUID().uuidString
                    func reuseKey(toolVersion: String, borrowedFromWorkspace: Bool = false) -> ExactOverlay.ReuseKey {
                        ExactOverlay.ReuseKey(
                            versionIdentity: commit?.commitOID.hex
                                ?? "worktree:" + workspaceUnit.resolvingSymlinksInPath().path,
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

                    // Decision 6. The slot's provider is reused, so its tool
                    // version is the one the key compares.
                    var warm = candidate
                    if let candidate, !candidateFits
                        || (candidate.checkoutRoot != nil) != (commit != nil)
                        || candidate.dependencies.pythonPath != pythonPath
                        || !candidate.key.allowsWarmSwitch(
                            to: reuseKey(toolVersion: candidate.provider.toolVersion)
                        )
                    {
                        candidate.session.close()
                        warm = nil
                    }

                    // The window's own checkout follows the commit; only a
                    // session switched below, or none, reads it.
                    let checkout = try commit.map { _ in
                        try checkoutStore.root(owner: checkoutOwner, source: root)
                    }
                    func checkOut() throws {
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
                    func active(
                        provider: any ExactProvider,
                        session: any ExactSession,
                        dependencies: DependencyContext
                    ) -> Active {
                        Active(
                            generation: generation,
                            key: reuseKey(
                                toolVersion: provider.toolVersion,
                                borrowedFromWorkspace: dependencies.borrowedFromWorkspace
                            ),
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
                            dependencies: dependencies,
                            dependencyRoots: links.values + (pythonPath.map {
                                [$0.deletingLastPathComponent().deletingLastPathComponent()]
                            } ?? [])
                        )
                    }

                    if let warm {
                        // A failed checkout or confirmation leaves the
                        // session unavailable; a fresh one replaces it. The
                        // provider labels borrowed dependencies at start; a
                        // commit that starts or stops borrowing needs a new
                        // one too.
                        let switched: Void? = try? warm.session.switchSnapshot(
                            to: providerSnapshot,
                            profile: profile,
                            changes: ExactFileChange.changes(
                                from: warm.snapshot,
                                to: snapshot,
                                under: warm.serverDirectory
                            ),
                            configChanged: warm.profile.configFingerprint != profile.configFingerprint,
                            prepareFiles: checkOut
                        )
                        if switched != nil, dependencies() == warm.dependencies {
                            return active(
                                provider: warm.provider, session: warm.session, dependencies: warm.dependencies
                            )
                        }
                        warm.session.close()
                    }

                    try checkOut()
                    let provider: any ExactProvider = if let remoteCapture {
                        try RemoteExactProvider(
                            language: language,
                            connection: RemoteExactConnection(remoteCapture.transport),
                            projectRoot: root,
                            unitPrefix: profilePrefix
                        )
                    } else {
                        try providerFactory(
                            profileRootURL(workspaceRoot: checkout?.url ?? root, prefix: profilePrefix),
                            language,
                            dependencies()
                        )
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
                    return active(provider: provider, session: session, dependencies: dependencies())
                }.value
                self.takenSessions = []
                guard self.slotEpoch == takenEpoch else {
                    // Every slot closed meanwhile (trust, close, clearing).
                    await Task.detached { next.session.close() }.value
                    return
                }
                self.slots[slot] = next
                guard self.epoch == currentEpoch,
                      self.expectedGeneration == generation,
                      !Task.isCancelled
                else {
                    // Superseded: the session waits in its slot for the
                    // next prepare.
                    self.park(slot)
                    return
                }
                self.activate(next)
                self.profileOutdatedNotified = false
            } catch {
                self.takenSessions = []
                if let session = candidate?.session {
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
                self.readiness = if let remoteOrigin {
                    .unavailable(remoteExactFailureReason(error, host: remoteOrigin.host))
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
        observe(next)
        analysisEnvironment = next.session.attribution.environment
        readiness = switch next.session.readiness {
        case .unavailable(let reason): .unavailable(reason)
        case .closed: .unavailable(localized("model.exact.closed"))
        // A cold-started server still loading; `onReady` ends it.
        case .preparing: .preparing
        case .ready: .ready
        }
    }

    private func observe(_ source: Active) {
        let session = ObjectIdentifier(source.session)
        let generation = source.generation
        source.session.onEnvironmentChange = { [weak self] environment in
            self?.whileActive(session, generation) { $0.analysisEnvironment = environment }
        }
        source.session.onReady = { [weak self] in
            self?.whileActive(session, generation) { if $0.readiness == .preparing { $0.readiness = .ready } }
        }
    }

    /// Takes in what a session reports, unless another answers by then.
    nonisolated private func whileActive(
        _ session: ObjectIdentifier,
        _ generation: UInt64,
        _ change: @escaping @MainActor (ExactCoordinator) -> Void
    ) {
        Task { @MainActor [weak self] in
            guard let self, expectedGeneration == generation,
                  let active, active.generation == generation,
                  ObjectIdentifier(active.session) == session
            else { return }
            change(self)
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
        func runsTarget() -> Bool {
            slots.values.contains { Self.canonicalRepositoryPath($0.workspaceRoot) == target }
        }
        if !runsTarget(), takenSessions.isEmpty, prepareRoot.map(Self.canonicalRepositoryPath) != target {
            // Whatever is still closing or restarting may be the target's.
            guard closeTask != nil || !restartTasks.isEmpty else { return }
            slotEpoch &+= 1
            let restarts = cancelRestarts()
            await closeTask?.value
            for task in restarts { await task.value }
            guard runsTarget() else { return }
        }
        closeLater(stopEverything())
        await closeTask?.value
        readiness = .off(localized("model.exact.revoked"))
    }

    nonisolated private static func canonicalRepositoryPath(
        _ url: URL
    ) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Deletes the open remote project's cache directory on its host
    /// (stopping any server still there); nothing for a local project.
    public func removeRemoteCache() async throws {
        guard let transport = remoteWorktree?.transport else { return }
        try await Task.detached(priority: .utility) {
            try RemoteExactConnection(transport).removeCache()
        }.value
    }

    /// Stops and awaits every prepare/session this coordinator runs,
    /// regardless of project, and deletes its checkout directory — used by
    /// the app-level clear (§8.4).
    public func stopAllWorkForCacheClear() async {
        let close = stopEverything()
        closeLater { [checkoutStore, checkoutOwner] in
            await close()
            try? checkoutStore.release(owner: checkoutOwner)
        }
        await closeTask?.value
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
        let close = stopEverything()
        readiness = .off(localized("model.exact.cacheCleared"))
        let clearOp = Task.detached(priority: .utility) { [closeTask, checkoutStore, checkoutOwner] in
            await closeTask?.value
            await close()
            try checkoutStore.release(owner: checkoutOwner)
            try checkoutStore.removeAll()
        }
        closeTask = Task.detached(priority: .utility) {
            _ = try? await clearOp.value
        }
        try await clearOp.value
    }

    /// A remote server that could not come back after its link was lost
    /// says so, not what the dead pipe reported.
    private func restartFailureText(_ key: String, _ error: Error) -> String {
        if active?.provider is RemoteExactProvider, remoteWorktree?.transport.isConnected == false {
            return localized("model.remote.disconnected")
        }
        return localizedFormat(key, exactFailureReason(error))
    }

    /// True for a file under a workspace directory the active analysis
    /// borrows dependencies from: it is read from disk, never from the
    /// project snapshot, although it lies under the project root.
    public func isDependencyFile(_ file: URL) -> Bool {
        let components = file.standardizedFileURL.pathComponents
        let remote = (active?.provider as? RemoteExactProvider)?.projectDependencyDirectories ?? []
        return ((active?.dependencyRoots ?? []) + remote).contains {
            components.starts(with: $0.standardizedFileURL.pathComponents)
        }
    }

    func isTrusted(_ repositoryURL: URL) -> Bool {
        let path = Self.canonicalRepositoryPath(repositoryURL)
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

    /// The session a request of `generation` may ask, once a prepare in
    /// flight has ended; without one, what the request answers instead.
    private func admit(
        generation: UInt64,
        batch: ExactRequestBatch
    ) async -> (source: Active?, refusal: DefinitionResult?) {
        if let prepareTask { await prepareTask.value }
        guard batch.isCurrent else { return (nil, .cancelled) }
        guard expectedGeneration == generation else { return (nil, nil) }
        guard let active else { return (nil, inactiveReason.map { .unavailable($0) } ?? .cancelled) }
        return (active.generation == generation ? active : nil, nil)
    }

    public func definition(
        file: String,
        byteOffset: UInt32,
        generation: UInt64,
        batch: ExactRequestBatch = ExactRequestBatch()
    ) async -> DefinitionResult? {
        let (source, refusal) = await admit(generation: generation, batch: batch)
        guard let source else { return refusal }
        return await targets(ofType: false, file: file, byteOffset: Int(byteOffset), from: source, batch: batch)
    }

    /// P2: `textDocument/typeDefinition` with the same generation checks,
    /// batching, and drift admissions as `definition`, but its own cache.
    public func typeDefinition(
        file: String,
        byteOffset: UInt32,
        generation: UInt64,
        batch: ExactRequestBatch = ExactRequestBatch()
    ) async -> TypeDefinitionResult? {
        let (source, refusal) = await admit(generation: generation, batch: batch)
        guard let source else { return refusal }
        guard source.session.negotiatedCapabilities.contains(.typeDefinition) else { return .unsupported }
        return await targets(ofType: true, file: file, byteOffset: Int(byteOffset), from: source, batch: batch)
    }

    private func targets(
        ofType: Bool,
        file: String,
        byteOffset: Int,
        from source: Active,
        batch: ExactRequestBatch
    ) async -> DefinitionResult? {
        guard let requestFile = providerRelativeRequestPath(file: file, source: source) else {
            return .completed([])
        }
        if let cached = overlay.definition(for: source.key, file: file, byteOffset: byteOffset, ofType: ofType) {
            return .completed(cached)
        }
        return await asking(
            source, batch: batch, restarts: !ofType, cancelled: .cancelled, failed: { .unavailable($0) }
        ) { source in
            let session = source.session
            let result = try await Task.detached(priority: .userInitiated) {
                ofType
                    ? try session.typeDefinition(file: requestFile, byteOffset: byteOffset, batch: batch)
                    : try session.definition(file: requestFile, byteOffset: byteOffset, batch: batch)
            }.value
            guard batch.isCurrent else { return .cancelled }
            return self.publish(result, ofType: ofType, from: source, file: file, byteOffset: byteOffset)
        }
    }

    public func hover(
        file: String,
        byteOffset: UInt32,
        generation: UInt64,
        batch: ExactRequestBatch
    ) async -> HoverResult? {
        let (source, refusal) = await admit(generation: generation, batch: batch)
        guard let source else {
            return switch refusal {
            case .unavailable(let reason): .unavailable(reason)
            case .cancelled: .cancelled
            case .completed, .unsupported, nil: nil
            }
        }
        guard source.session.negotiatedCapabilities.contains(.hover) else { return .unsupported }
        guard let requestFile = providerRelativeRequestPath(file: file, source: source) else {
            return .completed(nil, limitations: [])
        }
        let session = source.session
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try session.hover(file: requestFile, byteOffset: Int(byteOffset), batch: batch)
            }.value
            guard batch.isCurrent, isCurrent(source) else { return .cancelled }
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
            return isCurrent(source) ? .unavailable(exactFailureReason(error)) : nil
        }
    }

    public func relations(
        file: String,
        byteOffset: UInt32,
        item: ExactCallHierarchyItem?,
        direction: RelationTreeModel.Direction,
        generation: UInt64,
        batch: ExactRequestBatch = ExactRequestBatch()
    ) async -> RelationQueryResult? {
        guard let source = await admit(generation: generation, batch: batch).source,
              let requestFile = providerRelativeRequestPath(file: file, source: source)
        else { return nil }
        return await asking(source, batch: batch, cancelled: nil, failed: { _ in nil }) { source in
            let result = try await self.requestRelations(
                source,
                file: requestFile,
                byteOffset: Int(byteOffset),
                item: item,
                direction: direction,
                batch: batch
            )
            return batch.isCurrent ? self.publish(result, from: source) : nil
        }
    }

    /// Asks `source`, and with `restarts` once more after replacing a server
    /// that crashed. A failure of the current session also sets the status.
    private func asking<Answer>(
        _ source: Active,
        batch: ExactRequestBatch,
        restarts: Bool = true,
        cancelled: Answer?,
        failed: (String) -> Answer?,
        _ ask: (Active) async throws -> Answer?
    ) async -> Answer? {
        func fail(_ reason: String) -> Answer? {
            readiness = .unavailable(reason)
            return failed(reason)
        }
        do {
            return try await ask(source)
        } catch where restarts && isHelperCrash(error) && !isUnavailable(source.session.readiness) {
            let restarted: Active
            do {
                guard let replacement = try await restartSession(source) else { return nil }
                restarted = replacement
            } catch {
                guard isCurrent(source) else { return nil }
                return fail(restartFailureText("model.exact.restartFailed", error))
            }
            guard batch.isCurrent else { return cancelled }
            do {
                return try await ask(restarted)
            } catch {
                guard batch.isCurrent else { return cancelled }
                guard isCurrent(restarted) else { return nil }
                return fail(restartFailureText("model.exact.restartExhausted", error))
            }
        } catch {
            guard isCurrent(source) else { return nil }
            if case .unavailable(let reason) = source.session.readiness {
                readiness = .unavailable(reason)
            }
            return failed(exactFailureReason(error))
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
            self.closeLater { previous.session.close() }
            return restarted
        }
        restartTasks[restartID] = Task { _ = try? await restartTask.value }
        defer { restartTasks.removeValue(forKey: restartID) }
        return try await restartTask.value
    }

    private func requestRelations(
        _ source: Active,
        file: String,
        byteOffset: Int,
        item: ExactCallHierarchyItem?,
        direction: RelationTreeModel.Direction,
        batch: ExactRequestBatch
    ) async throws -> RelationQueryResult {
        let session = source.session
        let origin = origin(of: source)
        return try await Task.detached(priority: .userInitiated) {
            func answer(_ relations: [Relation]) -> RelationQueryResult {
                .relations(relations, origin: origin, attribution: session.attribution)
            }
            func located(_ locations: [ExactLocation]?) -> RelationQueryResult {
                answer((locations ?? []).map { Relation(name: nil, location: $0, item: nil, callSites: []) })
            }
            let needed: ExactCapabilities = switch direction {
            case .references: .references
            case .implementations: .implementations
            case .callers, .calls: .callHierarchy
            }
            guard session.negotiatedCapabilities.contains(needed) else { return .unsupported }
            switch direction {
            case .references:
                return located(try session.references(
                    file: file, byteOffset: byteOffset, includeDeclaration: false, batch: batch
                ))
            case .implementations:
                return located(try session.implementations(file: file, byteOffset: byteOffset, batch: batch))
            case .callers, .calls:
                let items = try item.map { [$0] }
                    ?? session.prepareCallHierarchy(file: file, byteOffset: byteOffset, batch: batch)
                guard let items, !items.isEmpty else { return .notApplicable }
                return answer(try items.flatMap { item in
                    try (direction == .callers
                        ? session.incomingCalls(item: item, batch: batch)
                        : session.outgoingCalls(item: item, batch: batch)) ?? []
                }.map {
                    Relation(
                        name: $0.item.name, location: $0.item.selectionRange, item: $0.item, callSites: $0.callSites
                    )
                })
            }
        }.value
    }

    private func origin(of source: Active) -> ExactOrigin {
        source.checkoutRoot != nil
            ? .materialized(commitOID: source.key.versionIdentity)
            : .worktree
    }

    private func publish(
        _ result: ExactDefinitionQueryResult,
        ofType: Bool,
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
            guard let location = providerAdmissibleLocation(location: target.location, source: source),
                  supportedTarget(file: location.file, language: source.profile.language),
                  // rust-analyzer answers primitive types with toolchain
                  // primitive_docs.rs positions; they are not jump targets.
                  !ofType || !location.file.contains("primitive_docs.rs")
            else { return nil }
            return ExactOverlay.Entry(
                location: location, attribution: source.session.attribution, origin: origin(of: source)
            )
        }
        overlay.store(entries, for: source.key, file: file, byteOffset: byteOffset, ofType: ofType)
        return .completed(entries)
    }

    private func publish(
        _ result: RelationQueryResult,
        from source: Active
    ) -> RelationQueryResult? {
        guard isCurrent(source) else { return nil }
        readiness = .ready
        analysisEnvironment = analysisEnvironment
            ?? source.session.attribution.environment
        guard case let .relations(found, origin, attribution) = result else { return result }
        var foreignDropped = false
        func admissible(_ location: ExactLocation) -> ExactLocation? {
            guard let location = providerAdmissibleLocation(location: location, source: source) else { return nil }
            guard supportedTarget(file: location.file, language: source.profile.language) else {
                foreignDropped = true
                return nil
            }
            return location
        }
        let relations = found.compactMap { relation in
            admissible(relation.location).map {
                Relation(
                    name: relation.name, location: $0, item: relation.item,
                    callSites: relation.callSites.compactMap(admissible)
                )
            }
        }
        return foreignDropped ? .unsupported : .relations(relations, origin: origin, attribution: attribution)
    }

    private func providerRelativeRequestPath(
        file: String,
        source: Active
    ) -> String? {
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
        let prefix = source.profilePrefix
        func isInUnit(_ path: String) -> Bool { prefix.isEmpty || path.hasPrefix("\(prefix)/") }
        var file = location.file
        if exactLocationIsInDependency(file) {
            // A path under the checkout or workspace is a project file only
            // when the snapshot holds it; anything else there (a borrowed
            // `node_modules`, the venv) stays an absolute dependency path.
            let path = [source.checkoutRoot, source.workspaceRoot].lazy
                .compactMap { $0.flatMap { snapshotPath(for: URL(fileURLWithPath: location.file), under: $0) } }
                .first { (try? source.snapshot.readBytes(path: $0)) != nil }
            if let path {
                guard isInUnit(path) else { return nil }
                file = path
            }
        } else {
            guard safeRelativeComponents(file) else { return nil }
            if !isInUnit(file) { file = "\(prefix)/\(file)" }
        }
        return ExactLocation(
            file: file,
            byteOffset: location.byteOffset,
            line: location.line,
            column: location.column
        )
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

/// A project-relative path without empty, `.` or `..` components.
private func safeRelativeComponents(_ file: String) -> Bool {
    !file.split(separator: "/", omittingEmptySubsequences: false)
        .contains { $0 == "." || $0 == ".." || $0.isEmpty }
}

private func profileRootURL(
    workspaceRoot: URL,
    prefix: String
) -> URL {
    prefix.isEmpty ? workspaceRoot : workspaceRoot.appendingPathComponent(prefix)
}

/// The snapshot-relative path of a file under `root`, or nil when the file
/// lies outside it; empty for `root` itself.
private func snapshotPath(for file: URL, under root: URL) -> String? {
    let rootComponents = root.standardizedFileURL.pathComponents
    let components = file.standardizedFileURL.pathComponents
    guard components.starts(with: rootComponents) else { return nil }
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
