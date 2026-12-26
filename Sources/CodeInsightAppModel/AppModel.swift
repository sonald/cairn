// TLA+ spec: specs/tla/WorkspacePublication.tla
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import Foundation
import Observation

public enum SnapshotPhase: Int, Sendable {
    case firstPaint
    case cachedReady
    case fullReady
}

public struct SnapshotCoverage: Equatable, Sendable {
    public var filesIndexed = 0
    public var filesTotal = 0

    public func statusText(for phase: SnapshotPhase?) -> String? {
        guard let phase, phase != .fullReady else { return nil }
        return localizedFormat("model.app.files", filesIndexed, filesTotal)
    }
}

public protocol IndexService: Sendable {
    func captureSnapshot(root: URL, revision: String?) async throws -> any Snapshot
    /// `languages` is the project's current set: a worktree open passes the
    /// snapshot's own languages, a commit switch keeps the existing set and
    /// gets an empty session for a language the commit lacks.
    func prepareSnapshots(
        _ snapshot: any Snapshot,
        root: URL,
        languages: [LanguageID]
    ) async throws -> [ProjectIndexer.PreparedSnapshot]
    /// One session per analysis unit of the prepared language.
    func completeSnapshot(
        _ prepared: ProjectIndexer.PreparedSnapshot
    ) async throws -> [EngineSession]
    func flushPersistentIndexCache()
    /// The project's exclusion rules for every later capture and index.
    func setPathRules(_ rules: ProjectPathRules)
    /// Ends the remote project's ssh connection, if any (window closed or
    /// another project opened).
    func closeRemoteConnection()
}

public extension IndexService {
    func setPathRules(_ rules: ProjectPathRules) {}
    func flushPersistentIndexCache() {}
    func closeRemoteConnection() {}
}

public final class ProjectIndexService: IndexService, @unchecked Sendable {
    /// One per application: every window's stores share its byte budget.
    private let sourceBytes: SourceByteCache
    private var store: ProjectIndexStore
    private let lock = NSLock()
    private var indexer = ProjectIndexer()
    private var pathRules = ProjectPathRules()
    private let makeRemoteTransport: @Sendable (RemoteOrigin) throws -> SSHTransport
    /// The window's remote project: one long-lived connection, and its last
    /// capture so a recapture takes only what changed.
    private var remote: (root: URL, transport: SSHTransport, last: RemoteSnapshot?)?

    public func setPathRules(_ rules: ProjectPathRules) {
        lock.withLock { pathRules = rules }
    }

    public convenience init(sourceBytes: SourceByteCache = SourceByteCache()) {
        self.init(sourceBytes: sourceBytes) { try SSHTransport(host: $0.host, remotePath: $0.path) }
    }

    /// `remoteTransport` builds the connection for a remote project; tests
    /// pass one that runs the remote side locally.
    package init(
        sourceBytes: SourceByteCache,
        remoteTransport: @escaping @Sendable (RemoteOrigin) throws -> SSHTransport
    ) {
        self.sourceBytes = sourceBytes
        store = ProjectIndexStore(sourceBytes: sourceBytes)
        makeRemoteTransport = remoteTransport
    }

    /// Closes off the caller's thread: a request stuck on a dead link holds
    /// the connection until its timeout, and the window must not wait on it.
    public func closeRemoteConnection() {
        let closing = lock.withLock {
            defer { remote = nil }
            return remote?.transport
        }
        guard let closing else { return }
        Task.detached(priority: .utility) { closing.close() }
    }

    /// Content identities the service store currently retains. Regression
    /// surface for the project-boundary lifetime contract.
    package var retainedContentIDsForDiagnostics: Set<ContentID> {
        lock.withLock { store.retainedContentIDs() }
    }

    /// Each capture owns its store; published sessions retain their own
    /// bytes while discarded revisions can be released. Persistent drafts
    /// provide reuse without retaining every revision in memory.
    private func beginSnapshotScope() {
        lock.withLock {
            store = ProjectIndexStore(sourceBytes: sourceBytes)
        }
    }

    public func captureSnapshot(
        root: URL,
        revision: String?
    ) async throws -> any Snapshot {
        beginSnapshotScope()
        let rules = lock.withLock { pathRules }
        // A remote project's commits fall through to `CommitSnapshot`, which
        // fails on the placeholder as on any folder that is not a repository.
        if revision == nil, let origin = RemoteOrigin(placeholder: root) {
            return try await captureRemote(origin, root: root, rules: rules)
        }
        return try await detachedValue {
            try Task.checkCancellation()
            let snapshot: any Snapshot = if let revision {
                try CommitSnapshot(repositoryURL: root, revision: revision, pathRules: rules)
            } else {
                try WorktreeSnapshot(repositoryURL: root, pathRules: rules)
            }
            try Task.checkCancellation()
            return snapshot
        }
    }

    private func captureRemote(_ origin: RemoteOrigin, root: URL, rules: ProjectPathRules) async throws -> any Snapshot {
        let (transport, previous, replaced) = try lock.withLock { () throws -> (SSHTransport, RemoteSnapshot?, SSHTransport?) in
            if let remote, remote.root == root { return (remote.transport, remote.last, nil) }
            let replaced = remote?.transport
            let transport = try makeRemoteTransport(origin)
            remote = (root, transport, nil)
            return (transport, nil, replaced)
        }
        replaced?.close()
        let sourceBytes = sourceBytes
        let snapshot = try await detachedValue {
            try RemoteSnapshot(transport: transport, pathRules: rules, sourceBytes: sourceBytes, previous: previous)
        }
        lock.withLock {
            if remote?.transport === transport { remote?.last = snapshot }
        }
        return snapshot
    }

    public func prepareSnapshots(
        _ snapshot: any Snapshot,
        root: URL,
        languages: [LanguageID]
    ) async throws -> [ProjectIndexer.PreparedSnapshot] {
        let store = lock.withLock { self.store }
        let persistent = ProjectIndexer(persistingProjectAt: root)
        lock.withLock { self.indexer = persistent }
        return try await detachedValue {
            try persistent.prepareSnapshots(snapshot, into: store, languages: languages)
        }
    }

    public func completeSnapshot(
        _ prepared: ProjectIndexer.PreparedSnapshot
    ) async throws -> [EngineSession] {
        try await detachedValue {
            try ProjectIndexer().completeSnapshot(prepared)
        }
    }

    public func flushPersistentIndexCache() {
        let indexer: ProjectIndexer = lock.withLock { self.indexer }
        indexer.flushPersistentWrites()
    }
}

private func detachedValue<Value: Sendable>(
    _ operation: @escaping @Sendable () throws -> Value
) async throws -> Value {
    let task = Task.detached(priority: .userInitiated, operation: operation)
    return try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}

/// What the split reference pane shows.
public struct ReferencePaneState: Equatable, Sendable {
    public var file: URL
    public var byteOffset: UInt32

    public init(file: URL, byteOffset: UInt32) {
        self.file = file
        self.byteOffset = byteOffset
    }
}

public final class FileTreeNode: Sendable {
    public let url: URL
    public let name: String
    public let isDirectory: Bool
    public let children: [FileTreeNode]

    fileprivate init(url: URL, isDirectory: Bool, children: [FileTreeNode] = []) {
        self.url = url
        name = url.lastPathComponent
        self.isDirectory = isDirectory
        self.children = children
    }
}

public struct FileTreeModel: Sendable {
    public let root: URL
    public let children: [FileTreeNode]
    public let fileCount: Int
    /// What the project's exclusion rules removed (topmost path of each branch).
    public let ruleExcludedPaths: [String]
    /// Files the capture could not read and left out.
    public let unreadablePaths: [String]

    /// The tree lists every file; languages only decide which files are indexed.
    public init(root: URL, pathRules: ProjectPathRules = ProjectPathRules()) throws {
        let root = root.standardizedFileURL
        let walked = try ProjectTreeWalk.regularFiles(under: root, rules: pathRules)
        self.init(
            root: root,
            snapshotPaths: walked.files.map { ProjectTreeWalk.relativePath(of: $0, under: root) },
            ruleExcludedPaths: walked.ruleExcluded
        )
    }

    public init(
        root: URL,
        snapshotPaths: [String],
        ruleExcludedPaths: [String] = [],
        unreadablePaths: [String] = []
    ) {
        self.root = root.standardizedFileURL
        let paths = snapshotPaths.map { $0.split(separator: "/").map(String.init) }
        children = Self.children(from: paths, under: self.root)
        fileCount = Self.fileCount(in: children)
        self.ruleExcludedPaths = ruleExcludedPaths
        self.unreadablePaths = unreadablePaths
    }

    public func selectionPath(for selectedFile: URL?) -> [FileTreeNode]? {
        guard let selectedFile else { return nil }
        return Self.selectionPath(
            for: selectedFile.standardizedFileURL,
            in: children
        )
    }

    private static func children(
        from paths: [[String]],
        under directory: URL
    ) -> [FileTreeNode] {
        // ponytail: rescans each directory group; replace with a trie only if
        // very large Rust manifests make first paint miss its budget.
        var nodes: [FileTreeNode] = []
        for name in Set(paths.compactMap(\.first)) {
            let matching = paths.filter { $0.first == name }
            let tails = matching.map { Array($0.dropFirst()) }
            let url = directory.appendingPathComponent(name)
            if tails.contains(where: \.isEmpty) {
                nodes.append(FileTreeNode(url: url, isDirectory: false))
            } else {
                nodes.append(FileTreeNode(
                    url: url,
                    isDirectory: true,
                    children: children(from: tails, under: url)
                ))
            }
        }
        return nodes.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name < $1.name
        }
    }

    private static func fileCount(in nodes: [FileTreeNode]) -> Int {
        nodes.reduce(0) { count, node in
            count + (node.isDirectory ? fileCount(in: node.children) : 1)
        }
    }

    private static func selectionPath(
        for selectedFile: URL,
        in nodes: [FileTreeNode]
    ) -> [FileTreeNode]? {
        for node in nodes {
            if node.url.standardizedFileURL == selectedFile { return [node] }
            if let descendants = selectionPath(for: selectedFile, in: node.children) {
                return [node] + descendants
            }
        }
        return nil
    }
}

@MainActor
@Observable
public final class AppModel {
    package enum ReplayFallbackKind: Equatable, Sendable {
        case exact
        case byteUnverified
        case line
        case symbol
        case fileHead
    }

    private enum SnapshotDestination {
        case worktree
        case commit(revision: String, fullOID: String?)
    }

    public private(set) var projectState: ProjectState = .empty
    public private(set) var generation: UInt64 = 0
    /// Detected from the worktree when it is captured (open, Refresh Index);
    /// a commit switch keeps the current set.
    package private(set) var projectLanguages: [LanguageID] = []
    private var workspaceSessions: [AnalysisProfileID: EngineSession] = [:]
    public private(set) var snapshotPhase: SnapshotPhase?
    public private(set) var coverage = SnapshotCoverage()
    public var currentRevision: String? { commitPicker.currentRevision }
    public private(set) var currentSnapshotID: SnapshotID?
    public private(set) var fileTree: FileTreeModel?
    public private(set) var selectedFile: URL?
    public private(set) var selectedByteOffset: UInt32?
    /// Bumps when a navigation lands; the reader follows it.
    public private(set) var navigationGeneration: UInt64 = 0 {
        didSet { navigationToken &+= 1 }
    }
    /// Staleness token for in-flight navigation work. A replay claims it
    /// when it starts, but only bumps `navigationGeneration` once it lands,
    /// so the reader never re-follows the old selection in between.
    @ObservationIgnored private var navigationToken: UInt64 = 0
    /// Where browsing a list last landed. The next browse of the same list
    /// goes on with it while nothing else has navigated since.
    @ObservationIgnored private var browseLanding: (
        list: BrowsedList, token: UInt64, trailNodeID: TrailNodeID?
    )?
    public private(set) var activeNavigationRequest: NavigationRequest?
    public private(set) var replayNotice: String?
    /// Set when the latest session checkpoint write failed; the status bar
    /// surfaces it and the next successful write clears it.
    public var sessionSaveNotice: String? { sessionStore?.saveNotice }
    /// Set when loading a saved session hit a recoverable problem.
    public var sessionLoadNotice: String? { sessionStore?.loadNotice }
    /// True while a saved reading session is being restored; the status
    /// bar shows the restoring hint instead of a modal.
    public private(set) var isRestoringSession = false
    /// Set when an index-derived navigation was rejected because the target
    /// content no longer matches the indexed bytes. Cleared when a semantic
    /// navigation verifies again or the workspace republishes a snapshot.
    public private(set) var staleIndexNotice: String?
    /// True while a Refresh Index capture is in flight.
    public private(set) var isRefreshingIndex = false
    /// Set when Refresh Index failed and the previous index was restored, or
    /// when a bookmark's version stays partially indexed.
    public private(set) var indexRefreshNotice: String?
    /// Short underlying reason for a failed open or switch, shown by the
    /// empty state with its recovery actions. Bounded so unbounded stderr
    /// never drives layout; the full error stays available to diagnostics.
    public private(set) var projectFailureReason: String?
    @ObservationIgnored public private(set) var documentSource: DocumentLoader.ContentSource?
    public let contextWindow: ContextWindowModel
    public let exactCoordinator: ExactCoordinator
    public let commitPicker: CommitPickerModel
    public let compare: CompareModel
    public let relationTree = RelationTreeModel()
    public let navigationHistory = NavigationHistory()
    public let readingTrail = ReadingTrail()
    public let resolutionExplanations = ResolutionExplanationStore()
    public let tabStrip = TabStripModel()
    public let symbolHover = SymbolHoverModel()
    public let projectSearch = SearchPanelModel()
    /// Names painted in fixed colors in every reader of this window.
    public var highlightedNames = HighlightedNames()
    /// The open project's exclusion rules, from application data.
    public private(set) var pathRules = ProjectPathRules()
    /// Dependency files under the project root that a restored session
    /// reopened; the analysis that names its dependency directories may
    /// still be preparing.
    private var restoredDependencyFiles: Set<URL> = []
    /// The split reference pane beside the reader: a project file and the
    /// position being read there. Nil when the window shows one reader.
    public var referencePane: ReferencePaneState?
    @ObservationIgnored private var pathRulesStore: ProjectPathRulesStore?
    package var bookmarkModel = BookmarkModel()

    public var canTrustCurrentRepository: Bool {
        guard case .ready = projectState, let projectRoot else { return false }
        return !exactCoordinator.isTrusted(projectRoot)
    }

    /// The ssh host and directory when the open project is remote (its root
    /// is then a local placeholder holding no source).
    package private(set) var remoteOrigin: RemoteOrigin?
    /// Set when the remote project's link was found lost; Refresh Index
    /// reconnects and clears it.
    public private(set) var remoteDisconnectedNotice: String?
    @ObservationIgnored private var remoteTransport: SSHTransport?

    public var activeAnalysisProfile: AnalysisProfile? {
        guard case let .ready(session, _) = projectState else { return nil }
        return session.analysisProfile
    }

    package var querySessions: [(EngineSession, QueryContext)] {
        guard case .ready = projectState,
              snapshotPhase == .fullReady || snapshotPhase == .cachedReady
        else {
            return []
        }
        return querySessionTuples()
    }

    /// What the open detected, one row per analysis unit: its language, its
    /// source files in the shown snapshot and its unit root (`.` or a
    /// relative path).
    package var detectedLanguageUnits: [(language: LanguageID, sourceFiles: Int, unitRoot: String)] {
        querySessions.map { session, _ in
            (
                session.analysisProfile.language,
                Self.sessionCoverage(for: session).filesTotal,
                session.paths.resolve(session.analysisProfile.projectRoot)
            )
        }
    }

    public var currentFeatureSelection: FeatureSelection? {
        activeAnalysisProfile?.featureSelection
    }

    public var availableFeatureSelections: [FeatureSelection] {
        guard activeAnalysisProfile?.language == .rust else {
            return [.defaultFeatures]
        }
        return FeatureSelection.allCases
    }

    private let indexService: any IndexService
    private let navigationSink: @MainActor (URL, UInt32?) -> Void
    @ObservationIgnored private var snapshotTask: Task<Void, Never>?
    @ObservationIgnored private var compareSnapshotTask: Task<Void, Never>?
    @ObservationIgnored private var replayTask: Task<Void, Never>?
    @ObservationIgnored private var semanticValidationTask: Task<Void, Never>?
    @ObservationIgnored private var sessionCheckpointTask: Task<Void, Never>?
    /// When the current dirty checkpoint period started. Continuous
    /// activity keeps re-arming the 250 ms debounce, so this instant caps
    /// how long a dirty state can stay unsaved (~2 s).
    @ObservationIgnored private var sessionCheckpointDirtyAt: ContinuousClock.Instant?
    /// True while a restore's tabs may be incomplete. Survives an index
    /// refresh or snapshot switch that interrupts the restore; lifted only by
    /// restore completion, the user's first tab/navigation action, or a new
    /// workspace open/close.
    @ObservationIgnored private var sessionRestoreWritesSuspended = false
    @ObservationIgnored private var sessionRestoreOwner: UUID?
    @ObservationIgnored package var sessionFileResolutionWillBegin: (@MainActor (URL) async -> Void)?
    /// Nil when this model persists no reading session.
    @ObservationIgnored private var sessionStore: SessionCheckpointStore?
    /// Notified after a per-project checkpoint was successfully written.
    /// The launch restore pointer is application-owned state (§7.3): the
    /// model only reports the fact, it never writes the global pointer.
    @ObservationIgnored package var onSessionCheckpointWritten: (@MainActor (String) -> Void)?
    package private(set) var projectRoot: URL?
    /// The latest fully indexed state, which a session checkpoint may save.
    package private(set) var lastInstalledWorkspace: (projectRoot: URL?, revision: String?, generation: UInt64?)
    @ObservationIgnored private var snapshotDestinations: [
        SnapshotID: SnapshotDestination
    ] = [:]
    @ObservationIgnored private var pendingReplay: (
        record: NavigationRecord,
        replayedAgainstCurrentWorktree: Bool,
        opensInNewTab: Bool
    )?
    package var hasPendingReplay: Bool { pendingReplay != nil }

    /// `sessionURL` names where this model saves its reading session, path
    /// rules and bookmarks; without it nothing is saved.
    package init(
        sessionURL: URL? = nil,
        sharedBookmarkStore: SharedBookmarkStore? = nil,
        indexService: any IndexService = ProjectIndexService(),
        contextWindow: ContextWindowModel = ContextWindowModel(),
        exactCoordinator: ExactCoordinator = ExactCoordinator(),
        commitPicker: CommitPickerModel = CommitPickerModel(),
        compare: CompareModel = CompareModel(),
        navigationSink: @MainActor @escaping (URL, UInt32?) -> Void = { _, _ in }
    ) {
        self.indexService = indexService
        self.contextWindow = contextWindow
        self.exactCoordinator = exactCoordinator
        self.commitPicker = commitPicker
        self.compare = compare
        self.navigationSink = navigationSink
        contextWindow.attachExactCoordinator(exactCoordinator)
        contextWindow.dependencySource = { [weak self] in self?.dependencySource }
        contextWindow.onStaleIndexContent = { [weak self] _ in
            self?.markStaleIndexContent()
        }
        relationTree.attachExactCoordinator(exactCoordinator)
        symbolHover.attach(
            syntactic: { [weak contextWindow] token in
                await contextWindow?.hoverFallback(
                    file: token.file,
                    offset: token.lowerBound,
                    contentID: token.contentID,
                    document: token.document
                )
            },
            exact: { [weak contextWindow] token, batch in
                await contextWindow?.exactHover(
                    file: token.file,
                    offset: token.lowerBound,
                    contentID: token.contentID,
                    batch: batch
                )
            },
            dependencyProbe: { [weak self] token in
                guard let root = self?.projectRoot,
                      let document = token.document,
                      let pathRoot = rustPathRoot(endingAt: token.range, in: document)
                else { return false }
                let file = root.appendingPathComponent(token.file)
                return await Task.detached(priority: .userInitiated) {
                    DependencySourceProbe.standard().isMissingSource(
                        pathRoot: pathRoot,
                        file: file,
                        projectRoot: root
                    )
                }.value
            }
        )
        relationTree.onContextsReset = { [weak self] in
            self?.contextWindow.cancelExactUpgrade()
            self?.retainTrailExplanations()
        }
        relationTree.onExplanationChange = { [weak self] node in
            self?.refreshExplanation(for: node)
        }
        relationTree.onSelect = { [weak self] node in
            guard let self,
                  contextWindow.mode != .pinned,
                  let target = node.queryTarget ?? node.target
            else { return }
            Task { [weak self] in
                _ = await self?.contextWindow.explicitJump(
                    file: target.path,
                    offset: target.byteOffset
                )
            }
        }
        guard let sessionURL = sessionURL?.standardizedFileURL else { return }
        let directory = sessionURL.deletingLastPathComponent()
        sessionStore = SessionCheckpointStore(
            legacyURL: sessionURL,
            // See `TabStripModel.install`: old sessions may hold only Reading Sets.
            maximumTabCount: tabStrip.maximumCount + 1
        )
        pathRulesStore = ProjectPathRulesStore(directory: directory.appendingPathComponent("rules", isDirectory: true))
        // One shared records authority per process when the application
        // provides it; otherwise this model owns a private one (tests,
        // single-window paths) (§8.1).
        bookmarkModel = BookmarkModel(
            sharedStore: sharedBookmarkStore
                ?? SharedBookmarkStore(fileURL: directory.appendingPathComponent("bookmarks.json"))
        )
    }

    package static var defaultSessionURL: URL {
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "dev.cairn.Cairn"
        return FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
            .appendingPathComponent("Cairn", isDirectory: true)
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("session.json")
    }

    package func scheduleSessionCheckpoint(panelPreset: PanelPresetModel) {
        guard sessionStore != nil, !isRefreshingIndex else { return }
        if sessionCheckpointTask == nil {
            sessionCheckpointDirtyAt = .now
        }
        sessionCheckpointTask?.cancel()
        let checkpointGeneration = lastInstalledWorkspace.generation
        let checkpointLanguages = projectLanguages
        let debounceDeadline = ContinuousClock.now + .milliseconds(250)
        let dirtyDeadline = (sessionCheckpointDirtyAt ?? .now) + .seconds(2)
        sessionCheckpointTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                until: min(debounceDeadline, dirtyDeadline),
                clock: .continuous
            )
            guard !Task.isCancelled,
                  let self,
                  lastInstalledWorkspace.generation == checkpointGeneration,
                  projectLanguages == checkpointLanguages
            else { return }
            sessionCheckpointDirtyAt = nil
            try? writeSessionCheckpointNow(
                panelPreset: panelPreset,
                allowsPendingTopology: false
            )
            sessionCheckpointTask = nil
        }
    }

    package func cancelPendingSessionCheckpoint() {
        sessionCheckpointTask?.cancel()
        sessionCheckpointTask = nil
    }

    /// Stable per-project session file name.
    nonisolated package static func sessionProjectKey(for root: URL) -> String {
        SessionCheckpointStore.projectKey(for: root)
    }

    /// When the project was last read: its session checkpoint's modification
    /// time. Nil when the project has no saved session.
    package func lastSessionDate(forProjectRoot root: String) -> Date? {
        sessionStore?.lastSessionDate(forProjectRoot: root)
    }

    /// Loads the newest saved session for `root`; see `SessionCheckpointStore.load`.
    package func loadSessionSnapshot(forProject root: URL) -> SessionLoadResult {
        sessionStore?.load(forProject: root) ?? SessionLoadResult(snapshot: nil)
    }

    /// Loads the legacy single-file session for one-time migration.
    package func loadLegacySessionSnapshot() -> SessionLoadResult {
        sessionStore?.loadLegacy() ?? SessionLoadResult(snapshot: nil)
    }

    package func writeSessionCheckpoint(
        panelPreset: PanelPresetModel,
        allowsPendingTopology: Bool = false
    ) throws {
        cancelPendingSessionCheckpoint()
        try writeSessionCheckpointNow(
            panelPreset: panelPreset,
            allowsPendingTopology: allowsPendingTopology
        )
    }

    private func writeSessionCheckpointNow(
        panelPreset: PanelPresetModel,
        allowsPendingTopology: Bool
    ) throws {
        guard !sessionRestoreWritesSuspended,
              let sessionStore,
              let snapshot = makeSessionSnapshot(
                  panelPreset: panelPreset,
                  allowsPendingTopology: allowsPendingTopology
              )
        else { return }
        try sessionStore.write(snapshot) { projectRoot in
            onSessionCheckpointWritten?(projectRoot)
        }
    }

    /// Clears the current project's saved reading session: removes its
    /// per-project snapshot, closes every tab, resets in-memory navigation
    /// state, and commits an empty snapshot so a later exit cannot write
    /// the cleared state back. Source files, bookmarks, and global
    /// settings are untouched, and the legacy migration source is retired
    /// so the cleared session cannot be re-imported.
    package func clearSessionForCurrentProject(
        panelPreset: PanelPresetModel
    ) throws {
        guard let root = projectRoot,
              let sessionStore
        else { return }
        cancelPendingSessionCheckpoint()
        resetReading()
        highlightedNames.removeAll()
        projectSearch.clearSession()
        referencePane = nil
        relationTree.updateProjectState(projectState)
        activeNavigationRequest = nil
        sessionStore.clear(projectRoot: root)
        // The empty snapshot is now the last valid state for this project.
        sessionRestoreWritesSuspended = false
        try writeSessionCheckpoint(panelPreset: panelPreset)
    }

    private func makeSessionSnapshot(
        panelPreset: PanelPresetModel,
        allowsPendingTopology: Bool
    ) -> SessionCodec.Snapshot? {
        guard let root = projectRoot,
              lastInstalledWorkspace.projectRoot?.standardizedFileURL
                == root.standardizedFileURL,
              allowsPendingTopology || lastInstalledWorkspace.generation == generation
        else { return nil }
        let languages = projectLanguages
        guard !languages.isEmpty else { return nil }
        var entries: [SessionCodec.Tab] = []
        entries.reserveCapacity(tabStrip.tabs.count)
        // Relative LRU order: rank tabs by their activation recency so the
        // restored strip evicts in the same order without ever persisting
        // the runtime activation clock.
        let byActivation = tabStrip.tabs.indices.sorted {
            tabStrip.tabs[$0].lastActivated < tabStrip.tabs[$1].lastActivated
        }
        for (index, tab) in tabStrip.tabs.enumerated() {
            switch tab.content {
            case .file(let file):
                let path: String
                if !isDependencyFile(file),
                   let relative = Self.relativePath(of: file, under: root)
                {
                    path = relative
                } else if exactLocationIsInDependency(file.path) {
                    path = file.path
                } else {
                    return nil
                }
                entries.append(.file(.init(
                    path: path,
                    anchorContentID: tab.anchorContentID,
                    scrollAnchor: tab.scrollAnchor,
                    selectionAnchor: tab.selectionAnchor,
                    isPreview: tab.isPreview,
                    activationRank: byActivation.firstIndex(of: index)
                )))
            case .readingSet(let title, let excerpts):
                entries.append(.readingSet(.init(
                    title: title,
                    excerpts: excerpts,
                    scrollOffset: tab.readingSetScrollOffset,
                    skippedReasons: tab.readingSetSkippedReasons,
                    collectionID: tab.collectionID,
                    collectionNote: tab.collectionNote,
                    activationRank: byActivation.firstIndex(of: index)
                )))
            }
        }
        return SessionCodec.Snapshot(
            projectRoot: root.path,
            languages: languages,
            revision: lastInstalledWorkspace.revision,
            activeTabOrdinal: tabStrip.activeIndex,
            panelPreset: panelPreset.rawValue,
            tabs: entries,
            navigationHistory: navigationHistory.exportState(),
            readingTrail: SessionCodec.TrailState(readingTrail),
            // R6.3: the tracking mode survives per window; the pin does not.
            contextTracking: contextWindow.tracking.rawValue,
            highlights: highlightedNames.entries,
            referencePane: referencePane.flatMap { pane in
                Self.relativePath(of: pane.file, under: root).map {
                    SessionCodec.ReferencePane(path: $0, byteOffset: pane.byteOffset)
                }
            },
            queryHistory: projectSearch.history,
            lastQuery: projectSearch.currentQueryState
        )
    }

    /// Drops what the reader has open in this project: tabs, selection,
    /// history and trail.
    private func resetReading() {
        tabStrip.reset()
        selectedFile = nil
        selectedByteOffset = nil
        navigationGeneration &+= 1
        navigationHistory.reset()
        readingTrail.reset()
        resolutionExplanations.removeAll()
    }

    private func cancelWorkspaceTasks() {
        snapshotTask?.cancel()
        compareSnapshotTask?.cancel()
        replayTask?.cancel()
        snapshotTask = nil
        compareSnapshotTask = nil
        replayTask = nil
    }

    /// Every open, refresh and switch starts a generation: results of an
    /// earlier one can no longer publish.
    private func beginGeneration(invalidatesExact: Bool = true) {
        generation &+= 1
        bookmarkModel.workspaceDidChange(to: generation)
        if invalidatesExact { exactCoordinator.invalidate(generation: generation) }
    }

    /// The current generation's index is complete: checkpoints may save it.
    private func markInstalled() {
        lastInstalledWorkspace = (projectRoot, currentRevision, generation)
    }

    /// Shared by an open and a close: stops the work in flight, advances the
    /// generation, and drops the project state; `publish` moves on to the
    /// next one in between. Snapshot switches and index refreshes keep their
    /// own narrower scopes (tabs, trail, and history survive those).
    private func resetWorkspace(closing: Bool, publish: () -> Void) {
        cancelWorkspaceTasks()
        semanticValidationTask?.cancel()
        semanticValidationTask = nil
        compare.clear()
        // A close shuts the Exact provider down itself.
        beginGeneration(invalidatesExact: !closing)
        remoteDisconnectedNotice = nil
        projectLanguages = []
        workspaceSessions.removeAll(keepingCapacity: true)
        commitPicker.setCurrentRevision(nil)
        currentSnapshotID = nil
        projectSearch.setTextSnapshot(nil)
        snapshotDestinations.removeAll(keepingCapacity: true)
        pendingReplay = nil
        documentSource = nil
        publish()
        snapshotPhase = nil
        coverage = SnapshotCoverage()
        fileTree = nil
        resetReading()
        replayNotice = nil
        staleIndexNotice = nil
        projectFailureReason = nil
        sessionRestoreWritesSuspended = false
        endIndexRefresh()
    }

    private func closeRemote() {
        indexService.closeRemoteConnection()
        remoteTransport = nil
        exactCoordinator.remoteWorktree = nil
    }

    /// Explicit project teardown for a closing window (§7.1): cancels
    /// every task this model owns, invalidates late installs by advancing
    /// the generation, resets the in-memory project state, and waits for
    /// the Exact provider to actually exit before releasing its cache
    /// references. Idempotent; never touches global caches or other
    /// windows' state.
    public func closeProject() async {
        cancelPendingSessionCheckpoint()
        sessionCheckpointDirtyAt = nil
        resetWorkspace(closing: true) {
            closeRemote()
            remoteOrigin = nil
            // A closing window bypasses the transition state machine: its
            // surfaces are closing with it, and no late callback may publish a
            // ready/failed state back onto this model (§7.1).
            projectState = .empty
            projectSearch.clearSession()
            projectSearch.updateProjectState(.empty)
            contextWindow.updateProjectState(.empty, root: nil, contentSource: nil)
            relationTree.updateProjectState(.empty)
            projectRoot = nil
        }
        activeNavigationRequest = nil
        restoredDependencyFiles.removeAll()
        contextWindow.cancelExactUpgrade()
        await exactCoordinator.shutdownAndWait()
    }

    private func beginWorkspaceOpen(root: URL) {
        resetWorkspace(closing: false) {
            if projectRoot != root {
                projectSearch.clearSession()
                restoredDependencyFiles.removeAll()
                highlightedNames.removeAll()
                referencePane = nil
                cancelDependencyFetch()
                closeRemote()
            }
            projectRoot = root
            remoteOrigin = RemoteOrigin(placeholder: root)
            pathRules = pathRulesStore?.load(forProject: root) ?? ProjectPathRules()
            indexService.setPathRules(pathRules)
            commitPicker.load(repositoryURL: root)
            transition(to: .indexing(root: root, startedAt: .now))
        }
    }

    /// Opens `root` with the languages its worktree contains. The returned
    /// task finishes when the open is published (ready or failed) or
    /// superseded; callers that only start an open can ignore it.
    @discardableResult
    public func openProject(root: URL) -> Task<Void, Never> {
        let root = root.standardizedFileURL
        beginWorkspaceOpen(root: root)
        // The staged capture/prepare/complete chain is shared with snapshot
        // switches and index refreshes; storing it in snapshotTask lets a
        // newer open cancel an in-flight one instead of abandoning it.
        let task = snapshotLoadTask(
            revision: nil,
            generation: generation,
            root: root
        ) { [weak self] generation, root, error in
            self?.failWorkspace(generation: generation, root: root, error: error)
        }
        snapshotTask = task
        return task
    }

    private func failWorkspace(
        generation expectedGeneration: UInt64,
        root expectedRoot: URL,
        error: Error? = nil
    ) {
        guard canPublishWorkspaceResult(
            generation: expectedGeneration,
            root: expectedRoot
        ) else { return }
        pendingReplay = nil
        workspaceSessions.removeAll(keepingCapacity: true)
        projectFailureReason = error.map(Self.failureSummary)
        publishProjectState(.failed, root: expectedRoot)
    }

    /// Bounded, human-readable summary of an underlying open/switch error.
    /// Errors like a provider's exit report can embed unbounded stderr; the
    /// UI reason stays short while the original error is not replaced.
    nonisolated package static func failureSummary(_ error: Error) -> String {
        let text = (error as? SSHTransport.Failure).map(remoteFailureText)
            ?? (error as? LocalizedError)?.errorDescription
            ?? String(describing: error)
        guard text.count > 280 else { return text }
        return String(text.prefix(280)) + "…"
    }

    /// A remote failure in the UI language; ssh's own words stay as they
    /// are, and a failed connect names the command to try in a terminal.
    nonisolated package static func remoteFailureText(_ failure: SSHTransport.Failure) -> String {
        switch failure {
        case let .invalidTarget(message): localizedFormat("model.remote.invalidTarget", message)
        case let .connectFailed(message, command): localizedFormat("model.remote.connectFailed", message, command)
        // The transport's own notes on a lost link are English diagnostics.
        case .disconnected: localized("model.remote.disconnected")
        case .timedOut: localized("model.remote.timedOut")
        case let .remote(message): localizedFormat("model.remote.error", message)
        }
    }

    /// The current content of a worktree's files: nil reads the local disk;
    /// a remote project reads the remote directory as it is now, and while
    /// the link is down falls back to the captured bytes still in memory.
    nonisolated private static func worktreeSource(
        of snapshot: any Snapshot,
        root: URL
    ) -> DocumentLoader.ContentSource? {
        guard let remote = snapshot as? RemoteSnapshot else { return nil }
        return { file in
            guard let path = relativePath(of: file, under: root) else { throw CocoaError(.fileReadNoSuchFile) }
            do {
                guard let bytes = try remote.transport.readFile(path) else { throw CocoaError(.fileReadNoSuchFile) }
                return bytes
            } catch let failure as SSHTransport.Failure where failure.isConnectionLoss {
                guard let bytes = remote.capturedBytes(path: path) else { throw failure }
                return bytes
            }
        }
    }

    private func adoptRemoteTransport(_ transport: SSHTransport) {
        remoteTransport = transport
        remoteDisconnectedNotice = nil
        transport.onConnectionLoss = { [weak self, weak transport] _ in
            Task { @MainActor in
                guard let self, let transport, self.remoteTransport === transport,
                      let origin = self.remoteOrigin
                else { return }
                self.remoteDisconnectedNotice = localizedFormat("model.remote.lost", origin.displayName)
            }
        }
    }

    /// Restores a saved session. The language set is detected from the
    /// worktree again; the saved `languages` field is not consulted, and
    /// tabs the detected set cannot analyze restore as previews or are
    /// skipped by the same rules as any other restore.
    package func restoreSession(_ snapshot: SessionCodec.Snapshot) async -> Bool {
        cancelPendingSessionCheckpoint()
        let owner = UUID()
        sessionRestoreOwner = owner
        isRestoringSession = true
        defer {
            if sessionRestoreOwner == owner { isRestoringSession = false }
        }
        let root = URL(
            fileURLWithPath: snapshot.projectRoot,
            isDirectory: true
        ).standardizedFileURL
        // Suspend checkpoint writes so an exit, a debounced save, or a
        // project-switch flush cannot replace the last valid snapshot with a
        // partial strip. Armed after the open (which resets it, with no await
        // in between); a failed, cancelled, or refresh/switch-interrupted
        // restore stays protected until the user acts or a new open.
        func openWorktree() -> Task<Void, Never> {
            defer { sessionRestoreWritesSuspended = true }
            return openProject(root: root)
        }
        // False when another open, switch or refresh has taken over.
        func finishes(_ task: Task<Void, Never>?) async -> Bool {
            let started = generation
            await task?.value
            return canPublishWorkspaceResult(generation: started, root: root)
        }
        let worktree = openWorktree()
        // Opening another project drops the previous one's highlights and
        // reference pane; these are the restored project's own.
        highlightedNames = HighlightedNames(restoring: snapshot.highlights)
        referencePane = snapshot.referencePane.map {
            ReferencePaneState(file: root.appendingPathComponent($0.path), byteOffset: $0.byteOffset)
        }
        guard await finishes(worktree), snapshotPhase == .fullReady else { return false }

        var revisionUnavailable = false
        if let revision = snapshot.revision {
            let worktreeGeneration = generation
            let revisionExists = await Task.detached {
                (try? CommitSnapshot(
                    repositoryURL: root,
                    revision: revision
                )) != nil
            }.value
            guard canPublishWorkspaceResult(generation: worktreeGeneration, root: root) else { return false }
            if revisionExists {
                switchSnapshot(revision: revision)
                guard await finishes(snapshotTask) else { return false }
            }
            revisionUnavailable = !revisionExists || snapshotPhase != .fullReady
            if revisionExists, revisionUnavailable {
                guard await finishes(openWorktree()), snapshotPhase == .fullReady else { return false }
            }
        }

        let restoreGeneration = generation
        let source = documentSource
        projectSearch.restoreHistory(snapshot.queryHistory, lastQuery: snapshot.lastQuery)
        var restored: [Int: (index: Int, place: RestoredPlace)] = [:]
        // The strip installs as one batch: no per-tab open side effects
        // (preview replacement, dedup activation, LRU eviction), with the
        // saved preview flag and relative activation ranks reinstated.
        tabStrip.beginRestoredBatch()
        // A refresh or snapshot switch keeps the strip, so an interrupted
        // restore still closes its batch; a new open resets the strip and a
        // newer restore takes ownership.
        defer {
            if sessionRestoreOwner == owner {
                tabStrip.endRestoredBatch(activating: nil)
            }
        }
        for (ordinal, entry) in snapshot.tabs.enumerated() {
            guard canPublishWorkspaceResult(generation: restoreGeneration, root: root) else { return false }
            var place = RestoredPlace()
            let index: Int?
            switch entry {
            case .file(let saved):
                let dependency = exactLocationIsInDependency(saved.path)
                guard let file = dependency
                    ? URL(fileURLWithPath: saved.path).standardizedFileURL
                    : safeProjectFile(saved.path, under: root)
                else { continue }
                if dependency { restoredDependencyFiles.insert(file) }
                if let languageMode = languageMode(for: file) {
                    await sessionFileResolutionWillBegin?(file)
                    let resolved = await Self.resolveSessionFile(
                        saved,
                        file: file,
                        source: dependency ? dependencySource : source,
                        revision: currentRevision,
                        languageMode: languageMode
                    )
                    guard canPublishWorkspaceResult(generation: restoreGeneration, root: root) else { return false }
                    guard self.languageMode(for: file) == languageMode, let resolved else { continue }
                    place = resolved
                } else if dependency || fileTree?.selectionPath(for: file)?.last?.isDirectory != false {
                    continue
                }
                index = tabStrip.installRestoredFileTab(
                    file,
                    isPreview: saved.isPreview,
                    activationRank: saved.activationRank,
                    anchorContentID: place.contentID,
                    scrollAnchor: place.scroll,
                    selectionAnchor: place.selection
                )
            case .readingSet(let saved):
                index = tabStrip.installRestoredReadingSetTab(
                    title: saved.title,
                    excerpts: saved.excerpts,
                    skippedReasons: saved.skippedReasons,
                    collectionID: saved.collectionID,
                    collectionNote: saved.collectionNote,
                    scrollOffset: saved.scrollOffset,
                    activationRank: saved.activationRank
                )
            }
            if let index { restored[ordinal] = (index, place) }
        }
        guard canPublishWorkspaceResult(generation: restoreGeneration, root: root) else { return false }

        let active = snapshot.activeTabOrdinal.flatMap { restored[$0] }
        let selected = active ?? restored.min { $0.key < $1.key }?.value
        var notices: [String] = []
        if snapshot.activeTabOrdinal != nil, active == nil, selected != nil {
            notices.append(
                localized("model.app.activeTab")
            )
        }
        if revisionUnavailable {
            notices.append(localized("model.app.revisionFallback"))
        }
        if let selected {
            for (anchor, fallback) in [
                (localized("model.app.selection"), selected.place.selectionFallback),
                (localized("model.app.scroll"), selected.place.scrollFallback),
            ] {
                if let fallback,
                   let notice = Self.replayNotice(
                       fallback: fallback,
                       replayedAgainstCurrentWorktree: false
                   )
                {
                    notices.append("\(anchor) \(notice)")
                }
            }
        }
        replayNotice = notices.isEmpty ? nil : notices.joined(separator: " · ")
        // Finish the batch before the restored state is observed: the
        // active tab takes the freshest activation slot.
        tabStrip.endRestoredBatch(activating: selected?.index)
        // Publish the active file and navigation generation as well as the
        // strip selection, so the Reader applies its pending saved position.
        if let selected { activateTab(selected.index) }
        // Navigation state (history + trail) installs after the tabs so
        // the committed first snapshot captures the complete reading
        // state, not a half-restored one. It installs verbatim: pushing the
        // records again could duplicate nodes or truncate the forward branch.
        if let trail = snapshot.readingTrail { readingTrail.restore(trail) }
        if let history = snapshot.navigationHistory { navigationHistory.restore(history) }
        // The restored state is complete: release write protection and
        // commit the first full snapshot for this project so the disk
        // reflects what was restored, not what the previous session left.
        sessionRestoreWritesSuspended = false
        if sessionStore != nil,
           let preset = PanelPresetModel(rawValue: snapshot.panelPreset)
        {
            try? writeSessionCheckpointNow(
                panelPreset: preset,
                allowsPendingTopology: false
            )
        }
        return true
    }

    /// Where a restored file tab reads now, and what each anchor fell back to.
    private struct RestoredPlace: Sendable {
        var contentID: ContentID?
        var scroll: SessionCodec.Anchor?
        var selection: SessionCodec.Anchor?
        var scrollFallback: ReplayFallbackKind?
        var selectionFallback: ReplayFallbackKind?
    }

    nonisolated private static func resolveSessionFile(
        _ saved: SessionCodec.FileTab,
        file: URL,
        source: DocumentLoader.ContentSource?,
        revision: String?,
        languageMode: LanguageMode
    ) async -> RestoredPlace? {
        try? await detachedValue {
            let (document, tier) = try documentLoader(reading: source).load(file: file, languageMode: languageMode)
            func resolve(
                _ anchor: SessionCodec.Anchor?
            ) -> (SessionCodec.Anchor?, ReplayFallbackKind?) {
                guard let anchor else { return (nil, nil) }
                let replayed = replayOffset(
                    JumpRecord(
                        path: file.path,
                        contentID: saved.anchorContentID,
                        byteOffset: anchor.byteOffset,
                        line: anchor.line,
                        column: anchor.column,
                        symbolAnchor: anchor.symbolAnchor,
                        revision: revision
                    ),
                    document: document,
                    tier: tier
                )
                let coordinate = document.lineTable.lineColumn(at: replayed.offset)
                return (
                    SessionCodec.Anchor(
                        byteOffset: replayed.offset,
                        line: coordinate?.line ?? 1,
                        column: coordinate?.column ?? 1,
                        symbolAnchor: anchor.symbolAnchor
                    ),
                    replayed.fallback
                )
            }
            var place = RestoredPlace(contentID: document.contentID)
            (place.scroll, place.scrollFallback) = resolve(saved.scrollAnchor)
            (place.selection, place.selectionFallback) = resolve(saved.selectionAnchor)
            return place
        }
    }

    public func flushPersistentIndexCache() {
        indexService.flushPersistentIndexCache()
    }

    public func restartExactAnalysis() {
        prepareExact(generation: generation)
    }

    public enum DependencyFetch: Equatable {
        case running
        case failed(String)
        /// Succeeded for this directory; a limitation that survives it is
        /// not one a project fetch fixes (e.g. the sysroot's own crates).
        case finished(URL)
    }

    public private(set) var dependencyFetch: DependencyFetch?
    @ObservationIgnored private var dependencyFetchTask: Task<Void, Never>?

    /// Runs the one download Cairn does itself (`cargo fetch --locked`),
    /// then restarts analysis to pick the crates up.
    public func fetchDependencies() {
        guard dependencyFetch != .running,
              let setup = exactCoordinator.dependencySetup,
              setup.runsInApp
        else { return }
        dependencyFetch = .running
        let fetchGeneration = generation
        dependencyFetchTask = Task { [weak self] in
            do {
                try await setup.fetch()
                guard let self, !Task.isCancelled else { return }
                dependencyFetch = .finished(setup.directory)
                if generation == fetchGeneration {
                    exactCoordinator.startColdOnNextPrepare()
                    restartExactAnalysis()
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                dependencyFetch = if case let ExactError.unavailable(detail) = error {
                    .failed(detail)
                } else {
                    .failed(error.localizedDescription)
                }
            }
        }
    }

    public func cancelDependencyFetch() {
        dependencyFetchTask?.cancel()
        dependencyFetchTask = nil
        dependencyFetch = nil
    }

    /// Restarts analysis once an install the user ran shows up on disk.
    public func recheckInstalledDependencies() {
        guard exactCoordinator.analysisEnvironment?.limitations
                .contains(.dependenciesUnavailableOffline) == true,
              exactCoordinator.readiness == .ready,
              exactCoordinator.dependencySetup?.isInstalled == true
        else { return }
        exactCoordinator.startColdOnNextPrepare()
        restartExactAnalysis()
    }

    public func grantCurrentRepositoryTrust() async throws {
        guard let root = projectRoot else { return }
        let trustGeneration = generation
        try await exactCoordinator.grantTrust(root)
        guard generation == trustGeneration,
              projectRoot?.standardizedFileURL == root.standardizedFileURL,
              case .ready = projectState
        else { return }
        prepareExact(generation: trustGeneration)
    }

    public func revokeRepositoryTrust(_ repositoryURL: URL) async throws {
        try await exactCoordinator.revokeTrust(repositoryURL)
        guard projectRoot?.resolvingSymlinksInPath().standardizedFileURL
            == repositoryURL.resolvingSymlinksInPath().standardizedFileURL,
              case .ready = projectState
        else { return }
        // Re-prepare in Safe mode with the CURRENT generation: a feature
        // or commit switch during the revoke's await changed it, and the
        // switch's own prepare was refused while trust revocation was
        // suspended — that project is left "off" unless this call restarts
        // it against the now-untrusted registry (§8.2).
        prepareExact(generation: generation)
    }

    public func switchFeatureSelection(_ featureSelection: FeatureSelection) {
        guard snapshotPhase == .fullReady,
              case let .ready(session, _) = projectState,
              session.analysisProfile.language == .rust,
              session.analysisProfile.featureSelection != featureSelection
        else { return }
        let activeRelation = relationTree.root?.symbol.map {
            ($0, relationTree.direction)
        }
        generation &+= 1
        let profileGeneration = generation
        bookmarkModel.workspaceDidChange(to: profileGeneration)
        let reprofiled = session.reprofiled(featureSelection: featureSelection)
        let oldProfileID = session.analysisProfile.id
        workspaceSessions[oldProfileID] = nil
        workspaceSessions[reprofiled.analysisProfile.id] = reprofiled
        guard transition(to: ready(reprofiled)) else {
            assertionFailure("Illegal project state transition while reprofiling")
            return
        }
        if let activeRelation {
            relationTree.setRoot(
                target: .engine(activeRelation.0),
                direction: activeRelation.1
            )
        }
        markInstalled()
        prepareExact(generation: profileGeneration)
    }

    public func switchToCommit(_ revision: String, leaving current: JumpRecord? = nil) {
        switchDestination(revision, leaving: current)
    }

    public func switchToWorktree(leaving current: JumpRecord? = nil) {
        switchDestination(nil, leaving: current)
    }

    private func switchDestination(_ revision: String?, leaving current: JumpRecord?) {
        pendingReplay = nil
        if selectedFile != nil, let current {
            let record = visit(current)
            navigationHistory.push(record)
            pendingReplay = (record, false, false)
        }
        switchSnapshot(revision: revision)
    }

    /// `jump` as a visit of the trail node the reader is at.
    private func visit(_ jump: JumpRecord) -> NavigationRecord {
        NavigationRecord(jump: jump, trailNodeID: readingTrail.activeNodeID)
    }

    /// State captured before a refresh so a failed refresh can restore the
    /// previous index instead of failing the workspace.
    @ObservationIgnored private var refreshRestoreState: (
        languages: [LanguageID],
        sessions: [AnalysisProfileID: EngineSession],
        phase: SnapshotPhase?,
        coverage: SnapshotCoverage,
        fileTree: FileTreeModel?,
        snapshotID: SnapshotID?,
        textSnapshot: (any Snapshot)?,
        documentSource: DocumentLoader.ContentSource?,
        remoteWorktree: RemoteSnapshot?,
        readySession: EngineSession?,
        staleNotice: String?
    )?

    /// Recaptures the current worktree (or selected commit) as a new index
    /// generation. Tabs, Reading Sets, bookmarks, the trail, history, and the
    /// selected file are preserved; file positions restore through the
    /// existing replay fallbacks. A failed refresh restores the previous
    /// index instead of failing the workspace. Repeated triggers cancel the
    /// in-flight capture; this never routes through openProject, which would
    /// reset tabs and trail.
    /// Saves the open project's rules and refreshes the index under them;
    /// tabs, reading sets, bookmarks, the trail and layout stay.
    public func updatePathRules(lines: [String], leaving current: JumpRecord?) throws {
        guard let root = projectRoot else { return }
        let rules = ProjectPathRules(lines: ProjectPathRulesStore.sanitized(lines))
        try pathRulesStore?.save(rules, forProject: root)
        pathRules = rules
        indexService.setPathRules(rules)
        refreshIndex(leaving: current)
        // The rules decide which files the compared commit has.
        if let revision = compare.rightRevision { selectCompareCommit(revision) }
    }

    public func refreshIndex(leaving current: JumpRecord?) {
        guard let root = projectRoot else { return }
        switch projectState {
        case .ready, .browsing: break
        case .empty, .indexing, .failed: return
        }
        snapshotTask?.cancel()
        replayTask?.cancel()
        semanticValidationTask?.cancel()
        beginGeneration()
        let refreshGeneration = generation
        // The compared commit does not change under a refresh, so an installed
        // comparison stays and only its diff is redone. One still loading, or
        // failed, belongs to the old generation and loads again.
        if let revision = compare.rightRevision, compare.rightSnapshotID == nil {
            clearCompare()
            selectCompareCommit(revision)
        }
        isRefreshingIndex = true
        indexRefreshNotice = nil
        if refreshRestoreState == nil {
            let readySession: EngineSession? = if case let .ready(session, _) = projectState { session } else { nil }
            refreshRestoreState = (
                projectLanguages,
                workspaceSessions,
                snapshotPhase,
                coverage,
                fileTree,
                currentSnapshotID,
                projectSearch.textSnapshot,
                documentSource,
                exactCoordinator.remoteWorktree,
                readySession,
                staleIndexNotice
            )
        }
        workspaceSessions.removeAll(keepingCapacity: true)
        snapshotPhase = nil
        coverage = SnapshotCoverage()
        publishProjectState(.indexing(root: root, startedAt: .now), root: root)
        pendingReplay = nil
        if selectedFile != nil, let current {
            // Position restore rides the existing replay fallback chain; a
            // refresh, unlike a destination switch, adds no history entry.
            pendingReplay = (visit(current), false, false)
        }
        snapshotTask = snapshotLoadTask(
            revision: currentRevision,
            generation: refreshGeneration,
            root: root
        ) { [weak self] generation, root, error in
            self?.refreshIndexDidFail(generation: generation, root: root, error: error)
        } onSuccess: { [weak self] in
            self?.refreshIndexDidSucceed(generation: refreshGeneration, root: root)
        }
    }

    /// Hands the workspace over to a new open or switch flow: any in-flight
    /// index refresh stops owning the state.
    private func endIndexRefresh() {
        isRefreshingIndex = false
        indexRefreshNotice = nil
        refreshRestoreState = nil
    }

    private func refreshIndexDidSucceed(generation: UInt64, root: URL) {
        guard canPublishWorkspaceResult(
            generation: generation,
            root: root) else { return }
        endIndexRefresh()
        staleIndexNotice = nil
        projectFailureReason = nil
    }

    private func refreshIndexDidFail(
        generation: UInt64,
        root: URL,
        error: Error? = nil
    ) {
        guard canPublishWorkspaceResult(
            generation: generation,
            root: root) else { return }
        isRefreshingIndex = false
        let reason = error.map(Self.failureSummary)
        indexRefreshNotice = reason.map {
            localizedFormat("model.app.refreshDetail", $0)
        } ?? localized("model.app.refreshFailed")
        pendingReplay = nil
        guard let restore = refreshRestoreState else { return }
        refreshRestoreState = nil
        projectLanguages = restore.languages
        workspaceSessions = restore.sessions
        snapshotPhase = restore.phase
        coverage = restore.coverage
        fileTree = restore.fileTree
        currentSnapshotID = restore.snapshotID
        projectSearch.setTextSnapshot(restore.textSnapshot)
        documentSource = restore.documentSource
        exactCoordinator.remoteWorktree = restore.remoteWorktree
        updateCompareFile()
        staleIndexNotice = restore.staleNotice
        if let session = restore.readySession {
            publishProjectState(ready(session), root: root)
            // Only a fully indexed state counts as installed, as at the
            // other install sites; a restored first paint stays unsaved.
            if restore.phase == .fullReady {
                markInstalled()
            }
            prepareExact(generation: generation)
        } else if restore.languages.isEmpty {
            publishProjectState(.browsing(root: root), root: root)
        }
    }

    public func selectCompareCommit(_ revision: String) {
        guard let root = projectRoot,
              !projectLanguages.isEmpty
        else { return }
        compareSnapshotTask?.cancel()
        let compareGeneration = compare.beginLoading(revision: revision)
        let mainGeneration = generation
        compareSnapshotTask = Task { [weak self, indexService] in
            do {
                let snapshot = try await indexService.captureSnapshot(
                    root: root,
                    revision: revision)
                try Task.checkCancellation()
                guard let self,
                      canPublishWorkspaceResult(
                          generation: mainGeneration,
                          root: root)
                else { return }
                guard compare.install(
                    snapshot: snapshot,
                    root: root,
                    revision: revision,
                    generation: compareGeneration
                ) else { return }
                updateCompareFile()
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      canPublishWorkspaceResult(
                          generation: mainGeneration,
                          root: root)
                else { return }
                compare.fail(generation: compareGeneration, error: error)
            }
        }
    }

    public func clearCompare() {
        compareSnapshotTask?.cancel()
        compareSnapshotTask = nil
        compare.clear()
    }

    public func navigate(
        to url: URL,
        byteOffset: UInt32? = nil,
        leaving current: JumpRecord? = nil
    ) {
        navigate(
            NavigationRequest(
                destination: SourceDestination(file: url, byteOffset: byteOffset),
                cause: .fileSelection,
                policy: byteOffset == nil ? .passive : .explicitSemantic
            ),
            leaving: current
        )
    }

    /// A panel can withdraw its request while a remote validation is in flight.
    /// nil means superseded, false means the destination could not be verified.
    package func navigate(
        _ request: NavigationRequest,
        leaving current: JumpRecord? = nil,
        stillWanted: @escaping @MainActor () -> Bool = { true },
        completion: @escaping @MainActor (Bool?) -> Void = { _ in }
    ) {
        // Index-derived positions carry the content identity of the bytes
        // that produced them. The shared entry verifies the destination
        // before committing viewport, history, or Trail changes; positions
        // from the currently displayed document (outline, in-file find) and
        // pre-validated replays/bookmarks pass nil and commit directly.
        guard let byteOffset = request.destination.byteOffset,
              let expectedContentID = request.destination.expectedContentID
        else {
            commitNavigation(request, leaving: current)
            completion(true)
            return
        }
        let file = request.destination.file.standardizedFileURL
        // Fast path: the destination is what the active Reader already shows,
        // so compare against the displayed document without re-reading.
        if let activeFile = tabStrip.activeTab?.fileURL?.standardizedFileURL,
           activeFile == file,
           let displayed = tabStrip.activeDocument
        {
            if displayed.contentID == expectedContentID,
               displayed.byteUTF16Map.utf16Offset(forByte: Int(byteOffset)) != nil
            {
                commitNavigation(request, leaving: current)
                completion(true)
            } else {
                markStaleIndexContent()
                completion(false)
            }
            return
        }
        // Slow path: verify the bytes the Reader will load, off the main
        // actor, and only publish while the request is still current.
        guard let root = projectRoot else { return completion(nil) }
        let workspaceGeneration = generation
        let navigationTokenAtRequest = navigationToken
        let source = documentSource
        semanticValidationTask?.cancel()
        semanticValidationTask = Task { [weak self] in
            var result: Bool?
            defer { completion(result) }
            let verified: Bool
            do {
                verified = try await detachedValue {
                    try Self.semanticDestinationMatches(
                        expectedContentID: expectedContentID,
                        byteOffset: byteOffset,
                        file: file,
                        source: source
                    )
                }
            } catch let failure as SSHTransport.Failure where failure.isConnectionLoss {
                // Not a changed file: the window already says the link is lost.
                if !Task.isCancelled, stillWanted() { result = false }
                return
            } catch {
                verified = false
            }
            guard let self,
                  !Task.isCancelled,
                  self.canPublishWorkspaceResult(
                      generation: workspaceGeneration,
                      root: root),
                  self.navigationToken == navigationTokenAtRequest, stillWanted()
            else { return }
            result = verified
            if verified {
                self.commitNavigation(request, leaving: current)
            } else {
                self.markStaleIndexContent()
            }
        }
    }

    private func commitNavigation(
        _ request: NavigationRequest,
        leaving current: JumpRecord?
    ) {
        sessionRestoreWritesSuspended = false
        replayTask?.cancel()
        if request.cause != .historyReplay { replayNotice = nil }
        if request.destination.expectedContentID != nil { staleIndexNotice = nil }
        var currentTrailNodeID = readingTrail.activeNodeID
        // Decided here, not when the key is pressed: a jump still being
        // verified may be superseded, and the first one to land must be the
        // one that records where the reader came from.
        let continuesBrowsing = request.browsing != nil
            && browseLanding?.list == request.browsing
            && browseLanding?.token == navigationToken
            && (!request.policy.recordInTrail || browseLanding?.trailNodeID == currentTrailNodeID)
        var browseNodeID = continuesBrowsing ? browseLanding?.trailNodeID : nil
        if request.policy.recordInTrail,
           let destination = trailJump(for: request.destination)
        {
            if continuesBrowsing {
                readingTrail.moveActiveNode(to: destination)
            } else {
                _ = readingTrail.recordNavigation(
                    from: current,
                    to: destination,
                    cause: request.cause,
                    explanation: request.explanation
                )
                currentTrailNodeID = currentTrailNodeID
                    ?? readingTrail.edges.last?.from
                browseNodeID = readingTrail.activeNodeID
            }
        }
        if let current, !continuesBrowsing {
            navigationHistory.push(NavigationRecord(
                jump: current,
                trailNodeID: currentTrailNodeID
            ))
        }
        activeNavigationRequest = request
        tabStrip.open(
            request.destination.file,
            inNewTab: false,
            selectionByteOffset: request.destination.byteOffset
        )
        selectFile(
            request.destination.file,
            byteOffset: request.destination.byteOffset
        )
        browseLanding = request.browsing.map { ($0, navigationToken, browseNodeID) }
    }

    /// The reader took over at the previewed place: browsing after this
    /// records it like any other departure.
    package func endBrowsing() { browseLanding = nil }

    package func markStaleIndexContent() {
        staleIndexNotice = localized("model.app.fileChanged")
    }

    /// Verifies that the bytes the Reader would load for `file` still match
    /// the indexed identity and that `byteOffset` resolves inside them.
    /// Snapshot-backed destinations read through `source`; worktree files
    /// read the current disk content.
    nonisolated package static func semanticDestinationMatches(
        expectedContentID: ContentID,
        byteOffset: UInt32,
        file: URL,
        source: DocumentLoader.ContentSource?
    ) throws -> Bool {
        let bytes: [UInt8]
        if let source {
            bytes = try source(file)
        } else {
            bytes = Array(try Data(contentsOf: file, options: .mappedIfSafe))
        }
        guard String(bytes: bytes, encoding: .utf8) != nil else { return false }
        guard ContentID.sha256(of: bytes) == expectedContentID else { return false }
        return ByteUTF16Map(validUTF8: bytes)
            .utf16Offset(forByte: Int(byteOffset)) != nil
    }

    /// Content identity the current index holds for a project-relative path,
    /// for producers of index-derived navigation positions. Dependency
    /// targets return nil; their identity comes from their own source.
    public func indexedContentID(forPath path: String) -> ContentID? {
        guard let root = projectRoot,
              !exactLocationIsInDependency(path)
        else { return nil }
        let file = root.appendingPathComponent(path).standardizedFileURL
        guard let relative = Self.relativePath(of: file, under: root) else {
            return nil
        }
        for (session, _) in querySessions {
            if let entry = session.manifest.files.first(where: {
                session.paths.resolve($0.pathID) == relative
            }) {
                return entry.contentID
            }
        }
        return nil
    }

    public func openInNewTab(
        _ url: URL,
        selectionByteOffset: UInt32? = nil
    ) {
        sessionRestoreWritesSuspended = false
        replayTask?.cancel()
        tabStrip.open(
            url,
            inNewTab: true,
            selectionByteOffset: selectionByteOffset
        )
        selectFile(url, byteOffset: selectionByteOffset)
    }

    /// false when the strip holds as many Reading Sets as it can.
    @discardableResult
    package func openReadingSet(
        title: String,
        excerpts: [ReadingSetExcerpt],
        skippedReasons: [String] = [],
        collectionID: UUID? = nil,
        collectionNote: String? = nil
    ) -> Bool {
        guard tabStrip.openReadingSet(
            title: title,
            excerpts: excerpts,
            skippedReasons: skippedReasons,
            collectionID: collectionID,
            collectionNote: collectionNote
        ) else { return false }
        sessionRestoreWritesSuspended = false
        replayTask?.cancel()
        selectReadingSet()
        return true
    }

    /// nil when the file is absent or cannot be read back; callers that
    /// can report the difference use `readCapturedProjectSource`.
    package func capturedProjectSource(
        at path: String
    ) -> (contentID: ContentID, bytes: [UInt8])? {
        (try? readCapturedProjectSource(at: path)) ?? nil
    }

    /// nil when the path is not a source of the current snapshot; throws
    /// when its captured bytes cannot be read back.
    package func readCapturedProjectSource(
        at path: String
    ) throws -> (contentID: ContentID, bytes: [UInt8])? {
        let language = LanguageMode.classify(
            path: path,
            languages: projectLanguages
        )?.language
        guard let language else { return nil }
        let session = workspaceSessions.values.first {
            $0.snapshotID == currentSnapshotID
                && $0.analysisProfile.language == language
        }
        guard let session else { return nil }
        return try session.capturedSource(atManifestPath: path)
    }

    package func bookmarkEligibility() -> BookmarkEligibility {
        do {
            _ = try bookmarkPlace()
            return .eligible
        } catch {
            return .unavailable(error)
        }
    }

    /// The position a bookmark made now would mark.
    private func bookmarkPlace() throws(BookmarkEligibility.Reason) -> (
        path: String, document: ReaderDocument, byteOffset: UInt32, anchor: BookmarkRecord.SnapshotAnchor
    ) {
        guard let root = projectRoot, let tab = tabStrip.activeTab else { throw .empty }
        guard let file = tab.fileURL else { throw .readingSet }
        guard compare.rightRevision == nil else { throw .comparison }
        guard selectedFile?.standardizedFileURL == file.standardizedFileURL,
              let document = tabStrip.activeDocument
        else { throw .readerNotReady }
        guard let path = Self.relativePath(of: file, under: root) else { throw .dependency }
        // Bookmarks anchor to captured snapshot source; files Cairn reads but
        // does not analyse (JavaScript) have none.
        guard LanguageMode.classify(path: path, languages: projectLanguages) != nil else { throw .unanalyzed }
        guard let byteOffset = tab.selectionByteOffset ?? selectedByteOffset,
              document.byteUTF16Map.utf16Offset(forByte: Int(byteOffset)) != nil
        else { throw .noSelection }
        guard let anchor = currentBookmarkAnchor(),
              capturedProjectSource(at: path)?.contentID == document.contentID
        else { throw .capturedSourceMismatch }
        return (path, document, byteOffset, anchor)
    }

    package func captureCurrentBookmark() -> BookmarkRecord? {
        guard let root = projectRoot,
              let (path, document, byteOffset, anchor) = try? bookmarkPlace(),
              let line = document.lineTable.lineColumn(at: byteOffset)?.line
        else { return nil }
        bookmarkModel.clearAttempt()
        let facet = document.outlineFacets
            .filter { $0.range.contains(byteOffset) }
            .min { $0.range.length < $1.range.length }
        return BookmarkRecord(
            id: UUID(),
            projectPath: root.path,
            snapshot: anchor,
            path: path,
            contentID: document.contentID,
            byteOffset: byteOffset,
            line: line,
            symbolName: facet?.name,
            symbolKind: facet?.kind.rawValue,
            context: BookmarkRecord.context(in: document, line: line),
            note: "",
            updatedAt: .now
        )
    }

    package func bookmarkStatus(for record: BookmarkRecord) -> BookmarkStatus {
        guard let anchor = currentBookmarkAnchor(), anchor == record.snapshot else {
            return .notEvaluated
        }
        // A source that cannot be read back is not an absent file: a commit
        // blob makes the revision unavailable, a worktree file has drifted
        // since capture.
        let captured: (contentID: ContentID, bytes: [UInt8])?
        do {
            captured = try readCapturedProjectSource(at: record.path)
        } catch {
            if case .worktree = record.snapshot { return .drifted }
            return .revisionUnavailable
        }
        return BookmarkStatus.evaluate(
            record: record,
            snapshot: anchor,
            revisionAvailable: true,
            capturedSource: captured
        )
    }

    package func bookmarkMarkers(
        for file: URL,
        document: ReaderDocument
    ) -> [Int: [String]] {
        guard let root = projectRoot,
              let path = Self.relativePath(of: file, under: root),
              let anchor = currentBookmarkAnchor(),
              let captured = capturedProjectSource(at: path),
              captured.contentID == document.contentID
        else { return [:] }
        return bookmarkModel.records.reduce(into: [:]) { result, record in
            guard record.projectPath == root.path,
                  record.snapshot == anchor,
                  record.path == path,
                  record.contentID == document.contentID,
                  bookmarkStatus(for: record) == .exactContent
            else { return }
            result[Int(record.line), default: []].append(bookmarkModel.title(for: record))
        }
    }

    package func explicitBookmarkLineOpen(
        _ record: BookmarkRecord,
        line: UInt32
    ) -> (file: URL, byteOffset: UInt32, line: UInt32)? {
        guard let captured = capturedBookmarkDocument(for: record),
              let target = bookmarkModel.lineTarget(in: captured.document, requestedLine: line)
        else { return nil }
        return (captured.file, target.byteOffset, target.line)
    }

    package func bookmarkPreview(_ record: BookmarkRecord) -> ReaderDocument? {
        capturedBookmarkDocument(for: record)?.document
    }

    package func reanchorBookmark(
        record: BookmarkRecord,
        expectedContentID: ContentID,
        line: UInt32,
        updatedAt: Date = .now
    ) -> BookmarkReanchorResult {
        guard bookmarkModel.records.contains(record),
              let captured = capturedBookmarkDocument(for: record),
              captured.document.contentID == expectedContentID
        else { return .unsupportedSnapshot }
        return bookmarkModel.reanchorWorktree(
            id: record.id,
            document: captured.document,
            line: line,
            updatedAt: updatedAt
        )
    }

    private func capturedBookmarkDocument(
        for record: BookmarkRecord
    ) -> (file: URL, document: ReaderDocument)? {
        guard let root = projectRoot,
              record.projectPath == root.path,
              record.snapshot == .worktree,
              currentBookmarkAnchor() == .worktree,
              let file = safeProjectFile(record.path, under: root),
              let languageMode = languageMode(for: file),
              let captured = capturedProjectSource(at: record.path),
              let loaded = try? DocumentLoader(source: { _ in captured.bytes })
                .load(file: file, languageMode: languageMode),
              loaded.document.contentID == captured.contentID
        else { return nil }
        return (file, loaded.document)
    }

    package func openStrictBookmark(
        _ record: BookmarkRecord,
        leaving original: JumpRecord?
    ) {
        func reject(_ message: String?) {
            guard let message else { return }
            bookmarkModel.beginAttempt(for: record, workspaceGeneration: generation, message: message)
        }
        guard let root = projectRoot,
              root.path == record.projectPath,
              let anchor = currentBookmarkAnchor()
        else { return reject(localized("model.app.bookmarkMismatch")) }
        guard anchor == record.snapshot else {
            openStrictBookmarkAcrossSnapshots(
                record,
                root: root,
                leaving: original
            )
            return
        }
        let status = bookmarkStatus(for: record)
        guard status == .exactContent else { return reject(status.attemptMessage) }
        guard let source = capturedDocumentSource(for: root),
              let file = safeProjectFile(record.path, under: root)
        else { return reject(localized("model.app.bookmarkUnavailable")) }
        guard let bytes = try? source(file) else { return reject(localized("model.app.bookmarkFileAbsent")) }
        guard ContentID.sha256(of: bytes) == record.contentID,
              let targetOffset = record.resolvedOffset(in: bytes)
        else { return reject(localized("model.app.bookmarkContentMismatch")) }
        // A commit already reads these bytes, and so does a local file that is
        // unchanged since indexing (a remote one is not awaited here). Otherwise
        // hold this one file at its captured bytes: the others keep reading as
        // before, including those outside the index such as a README.
        let current: DocumentLoader.ContentSource = documentSource ?? { Array(try Data(contentsOf: $0)) }
        let readsCapturedBytes = switch record.snapshot {
        case .commit: true
        case .worktree: remoteOrigin == nil
            && (try? current(file)).map { ContentID.sha256(of: $0) } == record.contentID
        }
        if !readsCapturedBytes {
            let path = record.path
            documentSource = { file in
                try Self.relativePath(of: file, under: root) == path ? source(file) : current(file)
            }
            publishProjectState(projectState, root: root)
        }
        navigate(to: file, byteOffset: targetOffset, leaving: original)
        bookmarkModel.clearAttempt()
    }

    private func openStrictBookmarkAcrossSnapshots(
        _ record: BookmarkRecord,
        root: URL,
        leaving original: JumpRecord?
    ) {
        let workspaceGeneration = generation
        let languages = projectLanguages
        // What a missing or changed file means for this kind of snapshot.
        let (revision, changed): (String?, BookmarkStatus) = switch record.snapshot {
        case .worktree: (nil, .drifted)
        case let .commit(fullOID): (fullOID, .fileAbsent)
        }
        let indexService = indexService
        bookmarkModel.beginStrictJump(
            for: record,
            workspaceGeneration: workspaceGeneration
        ) { [weak self, indexService] attemptGeneration in
            guard let self else { return nil }
            @MainActor func isCurrent() -> Bool {
                self.canPublishWorkspaceResult(generation: workspaceGeneration, root: root)
                    && self.bookmarkModel.isCurrentJump(attemptGeneration, workspaceGeneration: workspaceGeneration)
            }
            guard isCurrent() else { return nil }
            guard !languages.isEmpty else { return localized("model.app.bookmarkCaptureFailed") }

            let snapshot: any Snapshot
            do {
                snapshot = try await indexService.captureSnapshot(
                    root: root,
                    revision: revision)
            } catch is CancellationError {
                return nil
            } catch {
                return revision == nil
                    ? localized("model.app.bookmarkCaptureFailed")
                    : BookmarkStatus.revisionUnavailable.attemptMessage
            }
            guard isCurrent() else { return nil }
            guard revision == nil || (snapshot as? CommitSnapshot)?.commitOID.hex == revision
            else { return localized("model.app.bookmarkCaptureFailed") }
            guard let entry = snapshot.listFiles().first(where: {
                $0.path == record.path && $0.fileMode.isRegularFile
            }) else { return BookmarkStatus.fileAbsent.attemptMessage }
            guard entry.contentID == record.contentID else { return changed.attemptMessage }
            guard let bytes = try? snapshot.readBytes(path: record.path)
            else { return BookmarkStatus.fileAbsent.attemptMessage }
            guard ContentID.sha256(of: bytes) == record.contentID else { return changed.attemptMessage }
            guard let targetOffset = record.resolvedOffset(in: bytes),
                  ByteUTF16Map(validUTF8: bytes).utf16Offset(forByte: Int(targetOffset)) != nil
            else { return BookmarkStatus.offsetInvalid.attemptMessage }

            let prepared: [ProjectIndexer.PreparedSnapshot]
            do {
                prepared = try await indexService.prepareSnapshots(
                    snapshot,
                    root: root,
                    languages: languages
                )
            } catch is CancellationError {
                return nil
            } catch {
                return localized("model.app.bookmarkPrepareFailed")
            }
            guard isCurrent(),
                  let cached = self.validatedWorkspaceSessions(
                      prepared.flatMap(\.cachedSessions),
                      snapshotID: snapshot.snapshotID
                  )
            else { return localized("model.app.bookmarkInstallFailed") }
            let active = cached.values
                .first(where: { Self.sessionCoverage(for: $0).filesTotal > 0 })
                ?? cached.values.first!

            self.generation &+= 1
            let installedGeneration = self.generation
            guard self.bookmarkModel.advanceWorkspace(
                to: installedGeneration,
                attemptGeneration: attemptGeneration
            ) else { return nil }
            self.cancelWorkspaceTasks()
            // The jump cancels an in-flight Refresh Index; without this the
            // refresh never ends and session checkpoints stay suspended.
            self.endIndexRefresh()
            self.exactCoordinator.invalidate(generation: installedGeneration)
            self.compare.clear()
            self.commitPicker.setCurrentRevision(revision)
            let paths = self.showFiles(of: snapshot, root: root, revision: revision)
            self.documentSource = Self.capturedSource(of: snapshot, paths: paths, root: root)
            self.workspaceSessions = cached
            self.snapshotPhase = .cachedReady
            self.coverage = self.workspaceCoverage()
            self.publishProjectState(self.ready(active), root: root)
            self.navigate(
                to: root.appendingPathComponent(record.path),
                byteOffset: targetOffset,
                leaving: original
            )
            self.snapshotTask = Task { [weak self] in
                do {
                    let installed = try await self?.completeIndex(
                        prepared, snapshotID: snapshot.snapshotID, generation: installedGeneration, root: root
                    )
                    if installed == false { throw CocoaError(.fileReadCorruptFile) }
                } catch {
                    // The cached index stays readable; Refresh Index retries.
                    guard let self,
                          self.canPublishWorkspaceResult(
                              generation: installedGeneration,
                              root: root)
                    else { return }
                    self.indexRefreshNotice = localizedFormat(
                        "model.app.fullIndexFailed", Self.failureSummary(error)
                    )
                }
            }
            return nil
        }
    }

    package func preflightBookmark(_ record: BookmarkRecord) {
        let workspaceGeneration = generation
        guard let root = projectRoot, !projectLanguages.isEmpty else {
            bookmarkModel.beginAttempt(for: record, workspaceGeneration: workspaceGeneration) {
                .revisionUnavailable
            }
            return
        }
        let indexService = indexService
        bookmarkModel.beginAttempt(for: record, workspaceGeneration: workspaceGeneration) {
            guard case let .commit(fullOID) = record.snapshot else {
                return .notEvaluated
            }
            do {
                let snapshot = try await indexService.captureSnapshot(
                    root: root,
                    revision: fullOID)
                guard let file = snapshot.listFiles().first(where: {
                    $0.path == record.path
                }) else {
                    return BookmarkStatus.evaluate(
                        record: record,
                        snapshot: record.snapshot,
                        revisionAvailable: true,
                        capturedSource: nil
                    )
                }
                let bytes = try snapshot.readBytes(path: record.path)
                return BookmarkStatus.evaluate(
                    record: record,
                    snapshot: record.snapshot,
                    revisionAvailable: true,
                    capturedSource: (file.contentID, bytes)
                )
            } catch {
                return .revisionUnavailable
            }
        }
    }

    /// Opens each commit once while a reading set's excerpts are read.
    private final class CommitReader {
        private let root: URL?
        private var opened: [String: CommitSnapshot] = [:]

        init(root: URL?) { self.root = root }

        func snapshot(_ revision: String) -> CommitSnapshot? {
            if let snapshot = opened[revision] { return snapshot }
            opened[revision] = root.flatMap { try? CommitSnapshot(repositoryURL: $0, revision: revision) }
            return opened[revision]
        }
    }

    private static func localBytes(at path: String) -> [UInt8]? {
        (try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)).map(Array.init)
    }

    package func readingSetSources(
        for excerpts: [ReadingSetExcerpt]
    ) -> [[UInt8]?] {
        let commits = CommitReader(root: projectRoot)
        return excerpts.map { excerpt in
            let bytes: [UInt8]?
            switch excerpt.sourceKind {
            case .projectCommit:
                guard let revision = excerpt.revision else { return nil }
                let captured = currentRevision == revision ? capturedProjectSource(at: excerpt.path)?.bytes : nil
                bytes = captured ?? (try? commits.snapshot(revision)?.readBytes(path: excerpt.path))
            case .worktreeCaptured:
                guard currentRevision == nil else { return nil }
                bytes = capturedProjectSource(at: excerpt.path)?.bytes
            case .aiAnswer: return nil
            case .dependencyCaptured:
                guard exactLocationIsInDependency(excerpt.path) else { return nil }
                bytes = Self.localBytes(at: excerpt.path)
            }
            guard let bytes,
                  ContentID.sha256(of: bytes) == excerpt.contentID
            else { return nil }
            return bytes
        }
    }

    package func trailReadingSet(
        to selectedNodeID: TrailNodeID
    ) -> (
        title: String,
        excerpts: [ReadingSetExcerpt],
        skippedReasons: [String]
    ) {
        guard let selectedNode = readingTrail.nodes[selectedNodeID] else {
            return (localized("model.app.trail"), [], [localized("model.app.nodeUnavailable")])
        }
        var cursor = selectedNodeID
        var edges: [TrailEdge] = []
        var visited: Set<TrailNodeID> = [cursor]
        while let edge = readingTrail.edges.last(where: { $0.to == cursor }),
              visited.insert(edge.from).inserted
        {
            edges.append(edge)
            cursor = edge.from
        }
        edges.reverse()

        let commits = CommitReader(root: projectRoot)
        var excerpts: [ReadingSetExcerpt] = []
        var skippedReasons: [String] = []
        for edge in edges {
            do throws(SkippedExcerpt) {
                excerpts.append(try trailExcerpt(for: edge, commits: commits))
            } catch {
                skippedReasons.append(error.reason)
            }
        }
        let title = selectedNode.jump.symbolAnchor
            ?? URL(fileURLWithPath: selectedNode.jump.path).lastPathComponent
        return (title, excerpts, skippedReasons)
    }

    private struct SkippedExcerpt: Error {
        let reason: String

        init(_ reason: String) { self.reason = reason }
    }

    private func trailExcerpt(
        for edge: TrailEdge,
        commits: CommitReader
    ) throws(SkippedExcerpt) -> ReadingSetExcerpt {
        guard let inspector = edge.frozenInspectorDisplay
        else { throw SkippedExcerpt(localized("model.app.noEvidence", language: "en")) }
        guard let jump = readingTrail.nodes[edge.to]?.jump, let contentID = jump.contentID
        else { throw SkippedExcerpt(localized("model.app.noContentID", language: "en")) }
        let sourceKind: ReadingSetExcerpt.SourceKind
        let read: [UInt8]?
        if exactLocationIsInDependency(jump.path) {
            sourceKind = .dependencyCaptured
            guard languageMode(for: URL(fileURLWithPath: jump.path)) != nil
            else { throw SkippedExcerpt(localized("model.app.languageUnsupported", language: "en")) }
            read = Self.localBytes(at: jump.path)
        } else if let revision = jump.revision {
            sourceKind = .projectCommit
            guard projectRoot != nil,
                  !jump.path.hasPrefix("/"),
                  !jump.path.split(separator: "/").contains("..")
            else { throw SkippedExcerpt(localized("model.app.invalidPath", language: "en")) }
            guard let snapshot = commits.snapshot(revision)
            else { throw SkippedExcerpt(localized("model.app.revisionUnavailable", language: "en")) }
            read = try? snapshot.readBytes(path: jump.path)
        } else {
            sourceKind = .worktreeCaptured
            guard currentRevision == nil, jump.snapshotID == currentSnapshotID
            else { throw SkippedExcerpt(localized("model.app.worktreeUnavailable", language: "en")) }
            read = capturedProjectSource(at: jump.path)?.bytes
        }
        guard let bytes = read
        else { throw SkippedExcerpt(localized("model.app.sourceUnreadable", language: "en")) }
        guard ContentID.sha256(of: bytes) == contentID
        else { throw SkippedExcerpt(localized("model.app.sourceChanged", language: "en")) }
        guard let root = projectRoot
        else { throw SkippedExcerpt(localized("model.app.languageUnavailable", language: "en")) }
        guard let languageMode = languageMode(for: sourceFile(at: jump.path, in: root))
        else { throw SkippedExcerpt(localized("model.app.languageUnsupported", language: "en")) }
        guard let excerpt = makeReadingSetExcerpt(
            role: edge.readingSetRole ?? localized("model.app.trailTarget", language: "en"),
            symbol: jump.symbolAnchor ?? inspector.nodeTitle,
            path: jump.path,
            targetByte: jump.byteOffset,
            languageMode: languageMode,
            bytes: bytes,
            contentID: contentID,
            revision: jump.revision,
            sourceKind: sourceKind,
            inspector: inspector
        ) else { throw SkippedExcerpt(localized("model.app.excerptFailed", language: "en")) }
        return excerpt
    }

    package func openReadingSetExcerpt(_ excerpt: ReadingSetExcerpt) {
        guard excerpt.sourceKind != .dependencyCaptured,
              let bytes = readingSetSources(for: [excerpt]).first ?? nil,
              let offset = LineTable(bytes: bytes).byteOffset(
                  line: excerpt.line,
                  column: excerpt.column
              ),
              let root = projectRoot
        else { return }
        guard let file = safeProjectFile(excerpt.path, under: root) else { return }
        switch excerpt.sourceKind {
        case .worktreeCaptured, .projectCommit:
            if currentRevision == excerpt.revision {
                openInNewTab(file, selectionByteOffset: offset)
                return
            }
            guard let revision = excerpt.revision else { return }
            pendingReplay = (
                NavigationRecord(jump: JumpRecord(
                    path: excerpt.path,
                    contentID: excerpt.contentID,
                    byteOffset: offset,
                    line: excerpt.line,
                    column: excerpt.column,
                    symbolAnchor: excerpt.symbol,
                    snapshotID: nil,
                    revision: revision
                )),
                false,
                true
            )
            switchSnapshot(revision: revision)
        case .aiAnswer, .dependencyCaptured:
            break
        }
    }

    public func activateTab(_ index: Int) {
        guard tabStrip.tabs.indices.contains(index) else { return }
        tabStrip.activate(index)
        showActiveTab()
    }

    public func selectRelativeTab(_ delta: Int) {
        guard tabStrip.tabs.count > 1 else { return }
        tabStrip.selectRelative(delta)
        showActiveTab()
    }

    private func showActiveTab() {
        sessionRestoreWritesSuspended = false
        guard let tab = tabStrip.activeTab else { return }
        guard let file = tab.fileURL else {
            selectReadingSet()
            return
        }
        activeNavigationRequest = NavigationRequest(
            destination: SourceDestination(
                file: file,
                byteOffset: tab.selectionByteOffset
            ),
            cause: .tabActivation,
            policy: .passive
        )
        selectFile(file, byteOffset: tab.selectionByteOffset)
    }

    public func closeTab(_ index: Int) {
        let closesActive = tabStrip.activeIndex == index
        sessionRestoreWritesSuspended = false
        _ = tabStrip.close(index)
        guard closesActive else { return }
        if let tab = tabStrip.activeTab, let file = tab.fileURL {
            selectFile(file, byteOffset: tab.selectionByteOffset)
        } else if tabStrip.activeTab != nil {
            selectReadingSet()
        } else {
            selectedFile = nil
            selectedByteOffset = nil
            navigationGeneration &+= 1
            updateCompareFile()
        }
    }

    // Pending commands use a private history copy so rapid Back/Forward
    // still accumulate while the visible cursor waits for successful loading.
    @ObservationIgnored private var pendingHistoryNavigation: (
        generation: UInt64, navigationToken: UInt64,
        history: NavigationHistory
    )?

    public func goBack(from current: JumpRecord?) {
        let current = current.map(visit)
        navigateHistory { $0.goBack(from: current) }
    }

    public func goForward() {
        navigateHistory { $0.goForward() }
    }

    private func navigateHistory(_ step: (NavigationHistory) -> NavigationRecord?) {
        let history: NavigationHistory
        if let pending = pendingHistoryNavigation,
           pending.generation == generation,
           pending.navigationToken == navigationToken {
            history = pending.history
        } else {
            history = NavigationHistory()
            history.restore(navigationHistory.exportState())
        }
        guard let record = step(history) else { return }
        let state = history.exportState()
        pendingHistoryNavigation = (generation, navigationToken, history)
        replay(record) { [weak self] in
            guard let self else { return }
            navigationHistory.restore(state)
            pendingHistoryNavigation = nil
        }
        if pendingHistoryNavigation != nil {
            pendingHistoryNavigation = (generation, navigationToken, history)
        }
    }

    public func restoreTrailNode(_ id: TrailNodeID) {
        guard let node = readingTrail.nodes[id] else { return }
        replay(NavigationRecord(jump: node.jump, trailNodeID: id))
    }

    package func navigationExplanation(
        for node: RelationTreeModel.Node,
        frozenInspectorDisplay: ReadingSetExcerpt.FrozenInspectorDisplay? = nil,
        readingSetRole: String? = nil
    ) -> NavigationExplanation? {
        guard let materialized = relationTree.materializedExplanation(for: node)
        else { return nil }
        let id: ResolutionExplanationID
        if let existing = node.explanationID {
            resolutionExplanations.update(existing, to: materialized)
            id = existing
        } else {
            id = resolutionExplanations.create(materialized)
            node.explanationID = id
        }
        return NavigationExplanation(
            explanationID: id,
            observedAtNavigation: ResolutionExplanationSnapshot(explanation: materialized),
            frozenInspectorDisplay: frozenInspectorDisplay,
            // Without the frozen evidence the role names nothing.
            readingSetRole: frozenInspectorDisplay == nil ? nil : readingSetRole
        )
    }

    @discardableResult
    public func transition(to next: ProjectState) -> Bool {
        switch (projectState, next) {
        case (.empty, .indexing),
             (.ready, .indexing),
             (.failed, .indexing),
             (.browsing, .indexing),
             (.indexing, .ready),
             (.indexing, .failed),
             (.ready, .failed),
             (.ready, .ready):
            projectState = next
            let root = if case let .indexing(root, _) = next {
                root
            } else {
                fileTree?.root
            }
            publishProjectState(next, root: root)
            return true
        case let (.indexing(currentRoot, _), .indexing(nextRoot, _))
            where currentRoot.standardizedFileURL != nextRoot.standardizedFileURL:
            projectState = next
            publishProjectState(next, root: nextRoot)
            return true
        default:
            return false
        }
    }

    private func switchSnapshot(revision: String?) {
        guard let root = projectRoot else { return }
        cancelWorkspaceTasks()
        endIndexRefresh()
        compare.clear()
        beginGeneration()
        commitPicker.setCurrentRevision(revision)
        workspaceSessions.removeAll(keepingCapacity: true)
        snapshotPhase = nil
        coverage = SnapshotCoverage()
        publishProjectState(.indexing(root: root, startedAt: .now), root: root)

        snapshotTask = snapshotLoadTask(
            revision: revision,
            generation: generation,
            root: root
        ) { [weak self] generation, root, error in
            self?.failWorkspace(generation: generation, root: root, error: error)
        }
    }

    /// Completes every unit's index and installs it: nil when the workspace
    /// has moved on, false when the sessions do not make up the project.
    private func completeIndex(
        _ prepared: [ProjectIndexer.PreparedSnapshot],
        snapshotID: SnapshotID,
        generation: UInt64,
        root: URL
    ) async throws -> Bool? {
        var completed: [EngineSession] = []
        for item in prepared {
            completed += try await indexService.completeSnapshot(item)
            guard canPublishWorkspaceResult(generation: generation, root: root) else { return nil }
        }
        guard installWorkspaceSessions(
            completed,
            generation: generation,
            root: root,
            expectedSnapshotID: snapshotID,
            phase: .fullReady
        ) else { return false }
        markInstalled()
        prepareExact(generation: generation)
        return true
    }

    /// The staged capture/prepare/complete publication chain shared by
    /// opens, destination switches and index refreshes. A worktree capture
    /// (`revision == nil`) sets the project's language set; a commit keeps
    /// the current one.
    private func snapshotLoadTask(
        revision: String?,
        generation: UInt64,
        root: URL,
        onFailure: @escaping @MainActor (UInt64, URL, Error?) -> Void,
        onSuccess: (@MainActor () -> Void)? = nil
    ) -> Task<Void, Never> {
        Task { [weak self, indexService] in
            do {
                let snapshot = try await indexService.captureSnapshot(
                    root: root,
                    revision: revision)
                try Task.checkCancellation()
                guard let self,
                      self.canPublishWorkspaceResult(
                          generation: generation,
                          root: root)
                else { return }
                if revision == nil {
                    self.projectLanguages = snapshot.languages
                }
                let languages = self.projectLanguages
                self.publishFirstPaint(snapshot, root: root, revision: revision)
                guard !languages.isEmpty else {
                    self.workspaceSessions.removeAll(keepingCapacity: true)
                    self.snapshotPhase = .fullReady
                    self.publishProjectState(.browsing(root: root), root: root)
                    self.markInstalled()
                    onSuccess?()
                    return
                }
                await Task.yield()
                guard self.canPublishWorkspaceResult(
                    generation: generation,
                    root: root) else { return }

                let prepared = try await indexService.prepareSnapshots(
                    snapshot,
                    root: root,
                    languages: languages
                )
                try Task.checkCancellation()
                guard self.canPublishWorkspaceResult(
                    generation: generation,
                    root: root) else { return }
                guard self.installWorkspaceSessions(
                    prepared.flatMap(\.cachedSessions),
                    generation: generation,
                    root: root,
                    expectedSnapshotID: snapshot.snapshotID,
                    phase: .cachedReady
                ) else {
                    onFailure(generation, root, nil)
                    return
                }
                await Task.yield()
                guard self.canPublishWorkspaceResult(
                    generation: generation,
                    root: root) else { return }

                guard let installed = try await self.completeIndex(
                    prepared, snapshotID: snapshot.snapshotID, generation: generation, root: root
                ) else { return }
                if installed { onSuccess?() } else { onFailure(generation, root, nil) }
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      self.canPublishWorkspaceResult(
                          generation: generation,
                          root: root)
                else { return }
                onFailure(generation, root, error)
            }
        }
    }

    /// Makes `snapshot` the one the window lists and searches; returns its files.
    private func showFiles(of snapshot: any Snapshot, root: URL, revision: String?) -> [String] {
        let paths = snapshot.listFiles().filter(\.fileMode.isRegularFile).map(\.path)
        fileTree = FileTreeModel(
            root: root,
            snapshotPaths: paths,
            ruleExcludedPaths: snapshot.ruleExcludedPaths,
            unreadablePaths: snapshot.unreadablePaths
        )
        currentSnapshotID = snapshot.snapshotID
        projectSearch.setTextSnapshot(snapshot)
        snapshotDestinations[snapshot.snapshotID] = if let revision {
            .commit(revision: revision, fullOID: (snapshot as? CommitSnapshot)?.commitOID.hex)
        } else {
            .worktree
        }
        return paths
    }

    /// Reads the snapshot's own bytes, not the files as they are now.
    nonisolated private static func capturedSource(
        of snapshot: any Snapshot,
        paths: [String],
        root: URL
    ) -> DocumentLoader.ContentSource {
        { file in
            guard let path = relativePath(of: file, under: root), paths.contains(path)
            else { throw CocoaError(.fileReadNoSuchFile) }
            return try snapshot.readBytes(path: path)
        }
    }

    private func publishFirstPaint(
        _ snapshot: any Snapshot,
        root: URL,
        revision: String?
    ) {
        let selectedPath = selectedFile.flatMap {
            Self.relativePath(of: $0, under: root)
        }
        let paths = showFiles(of: snapshot, root: root, revision: revision)
        if let selectedPath, paths.contains(selectedPath) {
            selectedFile = root.appendingPathComponent(selectedPath)
        } else if selectedFile != nil {
            selectedFile = nil
            selectedByteOffset = nil
        }
        if revision == nil, let remote = snapshot as? RemoteSnapshot {
            adoptRemoteTransport(remote.transport)
            exactCoordinator.remoteWorktree = remote
        }
        documentSource = revision == nil
            ? Self.worktreeSource(of: snapshot, root: root)
            : Self.capturedSource(of: snapshot, paths: paths, root: root)
        snapshotPhase = .firstPaint
        coverage = SnapshotCoverage(
            filesIndexed: 0,
            filesTotal: paths.filter {
                LanguageMode.classify(path: $0, languages: projectLanguages) != nil
            }.count
        )
        updateCompareFile()
        if pendingReplay == nil { navigationGeneration &+= 1 }
        staleIndexNotice = nil
        projectFailureReason = nil
        if let pending = pendingReplay {
            pendingReplay = nil
            replayWithinCurrentSnapshot(
                pending.record,
                replayedAgainstCurrentWorktree:
                    pending.replayedAgainstCurrentWorktree
                        && pending.record.jump.snapshotID != currentSnapshotID,
                opensInNewTab: pending.opensInNewTab
            )
        }
    }

    /// Every open, refresh and switch advances `generation`, and the
    /// language set is only written inside the task that owns it, so the
    /// generation and root identify the workspace a result belongs to.
    private func canPublishWorkspaceResult(
        generation expectedGeneration: UInt64,
        root expectedRoot: URL
    ) -> Bool {
        !Task.isCancelled
            && generation == expectedGeneration
            && projectRoot?.standardizedFileURL == expectedRoot.standardizedFileURL
    }

    private func prepareExact(generation: UInt64) {
        guard let projectRoot,
              case let .ready(session, _) = projectState,
              canPublishWorkspaceResult(
                  generation: generation,
                  root: projectRoot)
        else { return }
        symbolHover.invalidate()
        do {
            try exactCoordinator.prepare(
                projectURL: projectRoot,
                revision: currentRevision,
                analysisProfile: session.analysisProfile,
                profileRoot: session.paths.resolve(
                    session.analysisProfile.projectRoot
                ),
                generation: generation
            )
        } catch CocoaError.featureUnsupported {
            // An indexed language may have no Exact provider. Clear the
            // previous file's session when crossing that boundary.
            exactCoordinator.invalidate(generation: generation)
            exactCoordinator.markUnavailable(localizedFormat(
                "model.exact.unsupportedLanguage", String(describing: session.analysisProfile.language)
            ))
        } catch {
            assertionFailure("Exact preflight failed for an installed profile: \(error)")
        }
    }

    private func updateCompareFile() {
        compare.update(
            file: selectedFile,
            leftSource: documentSource,
            languageMode: selectedFile.flatMap(languageMode(for:))
        )
    }

    private func currentBookmarkAnchor() -> BookmarkRecord.SnapshotAnchor? {
        guard let snapshotID = currentSnapshotID,
              let destination = snapshotDestinations[snapshotID]
        else { return nil }
        switch destination {
        case .worktree: return .worktree
        case let .commit(_, fullOID?): return .commit(fullOID: fullOID)
        case .commit: return nil
        }
    }

    private func capturedDocumentSource(
        for root: URL
    ) -> DocumentLoader.ContentSource? {
        let sessions = workspaceSessions.values.filter {
            $0.snapshotID == currentSnapshotID
        }
        guard !sessions.isEmpty else { return nil }
        return { file in
            guard let path = Self.relativePath(of: file, under: root) else {
                throw CocoaError(.fileReadNoSuchFile)
            }
            for session in sessions {
                if let captured = try session.capturedSource(atManifestPath: path) { return captured.bytes }
            }
            throw CocoaError(.fileReadNoSuchFile)
        }
    }

    private func safeProjectFile(_ path: String, under root: URL) -> URL? {
        let file = root.appendingPathComponent(path).standardizedFileURL
        guard file.pathComponents.starts(with: root.pathComponents),
              file.pathComponents.count > root.pathComponents.count
        else { return nil }
        return file
    }

    private func selectFile(_ file: URL, byteOffset: UInt32?) {
        let file = file.standardizedFileURL
        selectedFile = file
        selectedByteOffset = byteOffset
        navigationGeneration &+= 1
        navigationSink(file, byteOffset)
        if let active = routedSession(for: file),
           case let .ready(_, context) = projectState,
           context.analysisProfileID != active.analysisProfile.id,
           let root = projectRoot
        {
            publishProjectState(ready(active), root: root)
            prepareExact(generation: generation)
        }
        updateCompareFile()
    }

    private func selectReadingSet() {
        activeNavigationRequest = nil
        selectedFile = nil
        selectedByteOffset = nil
        navigationGeneration &+= 1
        updateCompareFile()
    }

    private func publishProjectState(_ state: ProjectState, root: URL?) {
        projectState = state
        if case .browsing = state {
            exactCoordinator.markUnavailable(ProjectState.browseOnlyReason)
        }
        if case .ready = state {
            symbolHover.invalidate()
            let sessions = querySessionTuples()
            if sessions.isEmpty { projectSearch.updateProjectState(state) }
            else { projectSearch.updateWorkspaceSessions(sessions) }
        } else {
            projectSearch.updateProjectState(state)
        }
        contextWindow.updateProjectState(
            state,
            root: root,
            contentSource: documentSource
        )
        relationTree.updateProjectState(state)
    }

    /// Counts only the session's own unit, so units of one language do not
    /// count each other's files.
    private static func sessionCoverage(for session: EngineSession) -> SnapshotCoverage {
        let activeFiles = session.activePathIDs
        return SnapshotCoverage(
            filesIndexed: activeFiles.filter {
                session.content(at: $0) != nil
            }.count,
            filesTotal: activeFiles.count
        )
    }

    /// Every unit session, in project-language order and by unit root
    /// within a language.
    private func querySessionTuples() -> [(EngineSession, QueryContext)] {
        let languages = projectLanguages
        let sessions = Array(workspaceSessions.values)
        guard !languages.isEmpty,
              Set(sessions.map { $0.analysisProfile.language }) == Set(languages),
              Set(sessions.map(\.snapshotID)).count == 1
        else { return [] }
        func order(_ session: EngineSession) -> (Int, String) {
            (
                languages.firstIndex(of: session.analysisProfile.language) ?? languages.count,
                session.paths.resolve(session.analysisProfile.projectRoot)
            )
        }
        return sessions.sorted { order($0) < order($1) }.map { ($0, context(for: $0)) }
    }

    private func context(for session: EngineSession) -> QueryContext {
        QueryContext(
            snapshotID: session.snapshotID,
            analysisProfileID: session.analysisProfile.id,
            generation: generation
        )
    }

    private func ready(_ session: EngineSession) -> ProjectState { .ready(session, context(for: session)) }

    private func installWorkspaceSessions(
        _ candidates: [EngineSession],
        generation expectedGeneration: UInt64,
        root expectedRoot: URL,
        expectedSnapshotID: SnapshotID,
        phase: SnapshotPhase
    ) -> Bool {
        guard canPublishWorkspaceResult(
            generation: expectedGeneration,
            root: expectedRoot) else { return false }
        guard let byProfile = validatedWorkspaceSessions(
            candidates,
            snapshotID: expectedSnapshotID
        ) else { return false }
        workspaceSessions = byProfile
        snapshotPhase = phase
        coverage = workspaceCoverage()
        let sessions = querySessionTuples().map(\.0)
        guard let active = selectedFile.flatMap(routedSession(for:))
            ?? sessions.first(where: { Self.sessionCoverage(for: $0).filesTotal > 0 })
            ?? sessions.first
        else { return false }
        publishProjectState(ready(active), root: expectedRoot)
        return true
    }

    private func validatedWorkspaceSessions(
        _ candidates: [EngineSession],
        snapshotID: SnapshotID
    ) -> [AnalysisProfileID: EngineSession]? {
        let languages = projectLanguages
        var byProfile: [AnalysisProfileID: EngineSession] = [:]
        for session in candidates { byProfile[session.analysisProfile.id] = session }
        guard !languages.isEmpty,
              byProfile.values.allSatisfy({ $0.snapshotID == snapshotID }),
              Set(byProfile.keys) == Set(byProfile.values.map { $0.analysisProfile.id }),
              Set(byProfile.values.map { $0.snapshotID }).count == 1,
              Set(byProfile.values.map { $0.analysisProfile.language }) == Set(languages),
              Set(byProfile.values.map { ObjectIdentifier($0.paths) }).count == 1
        else { return nil }
        return byProfile
    }

    private func workspaceCoverage() -> SnapshotCoverage {
        workspaceSessions.values.map(Self.sessionCoverage(for:)).reduce(into: SnapshotCoverage()) {
            $0.filesIndexed += $1.filesIndexed
            $0.filesTotal += $1.filesTotal
        }
    }

    private func routedSession(for file: URL) -> EngineSession? {
        guard let mode = languageMode(for: file),
              let session = unitSession(
                  language: mode.language,
                  relativePath: projectRoot.flatMap {
                      Self.relativePath(of: file, under: $0)
                  }
              )
        else { return nil }
        return session
    }

    /// The language's session whose unit is the deepest holding the path;
    /// outside every unit (or without a path), the language's first session.
    private func unitSession(
        language: LanguageID,
        relativePath: String?
    ) -> EngineSession? {
        let sessions = workspaceSessions.values.filter {
            $0.analysisProfile.language == language
        }
        let roots = sessions.map { $0.paths.resolve($0.analysisProfile.projectRoot) }
        guard let relativePath,
              let root = deepestUnitRoot(containing: relativePath, among: roots),
              let index = roots.firstIndex(of: root)
        else { return sessions.first }
        return sessions[index]
    }

    nonisolated private static func relativePath(
        of file: URL,
        under root: URL
    ) -> String? {
        let root = root.standardizedFileURL
        let file = file.standardizedFileURL
        guard file.pathComponents.starts(with: root.pathComponents),
              file.pathComponents.count > root.pathComponents.count
        else { return nil }
        return file.pathComponents.dropFirst(root.pathComponents.count)
            .joined(separator: "/")
    }

    /// How dependency files (named by the analysis, outside the snapshot)
    /// are read: nil means this Mac's disk; a remote project reads them on
    /// its host and never from this Mac, failing while no analysis is up.
    public var dependencySource: DocumentLoader.ContentSource? {
        guard remoteOrigin != nil else { return nil }
        return exactCoordinator.remoteDependencySource ?? { _ in throw CocoaError(.fileReadNoSuchFile) }
    }

    /// A file read from disk, not from the project snapshot, although it
    /// may lie under the project root: a borrowed `node_modules` or venv
    /// file the analysis names, or one a restored session reopened.
    public func isDependencyFile(_ file: URL) -> Bool {
        exactCoordinator.isDependencyFile(file)
            || restoredDependencyFiles.contains(file.standardizedFileURL)
    }

    package func languageMode(for file: URL) -> LanguageMode? {
        guard let root = projectRoot
        else { return nil }
        let file = file.standardizedFileURL
        if !isDependencyFile(file),
           let path = Self.relativePath(of: file, under: root)
        {
            let classified = LanguageMode.classify(
                path: path,
                languages: projectLanguages
            )
            if let classified,
               let session = unitSession(
                   language: classified.language,
                   relativePath: path
               ),
               let occurrence = session.manifest.files.first(where: {
                   session.paths.resolve($0.pathID) == path
               }),
               let key = session.content(at: occurrence.pathID)?.0,
               key.languageMode == classified
            {
                return key.languageMode
            }
            // JavaScript is not analysed but reads as source for its reading
            // heights; `.javascript` keeps the index and Exact out.
            return classified ?? (TextFormat.detect(fileName: file.lastPathComponent) == .javascript
                ? LanguageMode(language: .javascript) : nil)
        }
        guard exactLocationIsInDependency(file.path) else { return nil }
        return dependencyFileLanguageMode(
            path: file.path,
            languages: projectLanguages
        )
    }

    private func trailJump(
        for destination: SourceDestination
    ) -> JumpRecord? {
        guard let byteOffset = destination.byteOffset else { return nil }
        let file = destination.file.standardizedFileURL
        let path: String
        let captured: (contentID: ContentID, bytes: [UInt8])?
        let isDependency: Bool
        if let root = fileTree?.root,
           let relative = Self.relativePath(of: file, under: root),
           !isDependencyFile(file)
        {
            path = relative
            captured = capturedProjectSource(at: relative)
            isDependency = false
        } else if exactLocationIsInDependency(file.path) {
            path = file.path
            let read = dependencySource ?? { Array(try Data(contentsOf: $0, options: .mappedIfSafe)) }
            captured = (try? read(file)).map { (ContentID.sha256(of: $0), $0) }
            isDependency = true
        } else {
            return nil
        }
        let coordinate = captured.flatMap {
            LineTable(bytes: $0.bytes).lineColumn(at: byteOffset)
        }
        return JumpRecord(
            path: path,
            contentID: captured?.contentID,
            byteOffset: byteOffset,
            line: coordinate?.line ?? 1,
            column: coordinate?.column ?? 1,
            symbolAnchor: destination.symbolAnchor,
            snapshotID: currentSnapshotID,
            revision: isDependency ? nil : currentRevision
        )
    }

    private func refreshExplanation(for node: RelationTreeModel.Node) {
        guard let id = node.explanationID,
              let materialized = relationTree.materializedExplanation(for: node)
        else { return }
        resolutionExplanations.update(id, to: materialized)
    }

    private func retainTrailExplanations() {
        resolutionExplanations.retain(readingTrail.referencedExplanationIDs)
    }

    package func replay(
        _ record: NavigationRecord,
        onSuccess: (() -> Void)? = nil
    ) {
        let jump = record.jump
        if exactLocationIsInDependency(jump.path) {
            replayWithinCurrentSnapshot(record, onSuccess: onSuccess)
            return
        }
        if let targetSnapshotID = jump.snapshotID {
            if targetSnapshotID == currentSnapshotID || currentSnapshotID == nil {
                replayWithinCurrentSnapshot(record, onSuccess: onSuccess)
                return
            }
            guard let destination = snapshotDestinations[targetSnapshotID] else {
                pendingHistoryNavigation = nil
                replayNotice = localized("model.app.versionUnavailable")
                return
            }
            switch destination {
            case .worktree:
                replayAcrossVersions(record, revision: nil,
                                     replayedAgainstCurrentWorktree: true,
                                     onSuccess: onSuccess)
            case let .commit(revision, _):
                replayAcrossVersions(record, revision: revision, onSuccess: onSuccess)
            }
        } else if jump.revision == currentRevision {
            replayWithinCurrentSnapshot(record, onSuccess: onSuccess)
        } else {
            replayAcrossVersions(record, revision: jump.revision, onSuccess: onSuccess)
        }
    }

    /// Prepare the destination before changing the visible workspace. A
    /// missing blob, failed index, or cancelled request leaves it intact.
    private func replayAcrossVersions(
        _ record: NavigationRecord,
        revision: String?,
        replayedAgainstCurrentWorktree: Bool = false,
        onSuccess: (() -> Void)? = nil
    ) {
        guard let root = projectRoot,
              let file = safeProjectFile(record.jump.path, under: root)
        else { return }
        let replayGeneration = generation
        let languages = projectLanguages
        let mode = languageMode(for: file)
        navigationToken &+= 1
        let replayNavigationToken = navigationToken
        replayTask?.cancel()
        replayTask = Task { [weak self, indexService] in
            do {
                let snapshot = try await indexService.captureSnapshot(
                    root: root, revision: revision)
                guard snapshot.listFiles().contains(where: {
                    $0.path == record.jump.path && $0.fileMode.isRegularFile
                }) else { throw CocoaError(.fileReadNoSuchFile) }
                try Task.checkCancellation()
                let source: DocumentLoader.ContentSource? = if revision == nil {
                    Self.worktreeSource(of: snapshot, root: root)
                } else {
                    { _ in try snapshot.readBytes(path: record.jump.path) }
                }
                let position = try await detachedValue {
                    try Self.replayPosition(record.jump, file: file, source: source, languageMode: mode)
                }
                let prepared = try await indexService.prepareSnapshots(
                    snapshot, root: root, languages: languages
                )
                var completed: [EngineSession] = []
                for item in prepared {
                    completed.append(contentsOf: try await indexService.completeSnapshot(item))
                    try Task.checkCancellation()
                }
                guard let self,
                      canPublishWorkspaceResult(generation: replayGeneration,
                                                root: root),
                      navigationToken == replayNavigationToken
                else { return }
                // A browse-only project has no sessions to validate.
                guard languages.isEmpty
                        || validatedWorkspaceSessions(completed,
                                                      snapshotID: snapshot.snapshotID) != nil
                else { throw CocoaError(.fileReadCorruptFile) }
                snapshotTask?.cancel()
                compareSnapshotTask?.cancel()
                endIndexRefresh()
                compare.clear()
                beginGeneration()
                commitPicker.setCurrentRevision(revision)
                pendingReplay = nil
                publishFirstPaint(snapshot, root: root, revision: revision)
                if languages.isEmpty {
                    workspaceSessions.removeAll(keepingCapacity: true)
                    snapshotPhase = .fullReady
                    publishProjectState(.browsing(root: root), root: root)
                } else {
                    _ = installWorkspaceSessions(completed, generation: generation,
                                                 root: root,
                                                 expectedSnapshotID: snapshot.snapshotID,
                                                 phase: .fullReady)
                }
                markInstalled()
                prepareExact(generation: generation)
                onSuccess?()
                readingTrail.restore(record.trailNodeID)
                replayNotice = Self.replayNotice(
                    fallback: position.fallback,
                    replayedAgainstCurrentWorktree: replayedAgainstCurrentWorktree
                        && record.jump.snapshotID != snapshot.snapshotID
                )
                navigate(NavigationRequest(
                    destination: SourceDestination(file: file, byteOffset: mode == nil ? nil : position.offset),
                    cause: .historyReplay, policy: .replay
                ))
            } catch {
                guard let self, !Task.isCancelled,
                      canPublishWorkspaceResult(generation: replayGeneration,
                                                root: root),
                      navigationToken == replayNavigationToken
                else { return }
                pendingHistoryNavigation = nil
                replayNotice = localized("model.app.destinationVersionUnavailable")
            }
        }
    }

    private func replayWithinCurrentSnapshot(
        _ record: NavigationRecord,
        replayedAgainstCurrentWorktree: Bool = false,
        opensInNewTab: Bool = false,
        onSuccess: (() -> Void)? = nil
    ) {
        guard let root = fileTree?.root else { return }
        let jump = record.jump
        let dependency = exactLocationIsInDependency(jump.path)
        let file = sourceFile(at: jump.path, in: root).standardizedFileURL
        guard dependency || file.pathComponents.starts(with: root.pathComponents)
        else { return }
        let languageMode = languageMode(for: file)
        let source = dependency ? dependencySource : documentSource
        let replayGeneration = generation
        navigationToken &+= 1
        let replayNavigationToken = navigationToken
        let replaySnapshotID = currentSnapshotID
        replayTask?.cancel()
        replayTask = Task { [weak self] in
            let replayed: (offset: UInt32, fallback: ReplayFallbackKind)
            do {
                replayed = try await detachedValue {
                    try Self.replayPosition(jump, file: file, source: source, languageMode: languageMode)
                }
                try Task.checkCancellation()
            } catch {
                guard let self, !Task.isCancelled,
                      generation == replayGeneration,
                      navigationToken == replayNavigationToken
                else { return }
                pendingHistoryNavigation = nil
                replayNotice = localized("model.app.destinationUnavailable")
                return
            }
            guard let self,
                  canPublishWorkspaceResult(
                      generation: replayGeneration,
                      root: root),
                  navigationToken == replayNavigationToken,
                  currentSnapshotID == replaySnapshotID,
                  self.languageMode(for: file) == languageMode
            else { return }
            onSuccess?()
            readingTrail.restore(record.trailNodeID)
            replayNotice = Self.replayNotice(
                fallback: replayed.fallback,
                replayedAgainstCurrentWorktree: replayedAgainstCurrentWorktree
            )
            let offset = languageMode == nil ? nil : replayed.offset
            if opensInNewTab {
                openInNewTab(file, selectionByteOffset: offset)
            } else {
                navigate(NavigationRequest(
                    destination: SourceDestination(file: file, byteOffset: offset),
                    cause: .historyReplay, policy: .replay
                ))
            }
        }
    }

    /// The local disk where `source` is nil.
    nonisolated private static func documentLoader(reading source: DocumentLoader.ContentSource?) -> DocumentLoader {
        source.map { DocumentLoader(source: $0) } ?? DocumentLoader()
    }

    /// Where `record` lands in the file as it reads now; a file without a
    /// language opens at its head.
    nonisolated private static func replayPosition(
        _ record: JumpRecord,
        file: URL,
        source: DocumentLoader.ContentSource?,
        languageMode: LanguageMode?
    ) throws -> (offset: UInt32, fallback: ReplayFallbackKind) {
        guard let languageMode else {
            // Non-source previews also need an actual read; a tree
            // entry or fileExists cannot establish readability.
            if let source { _ = try source(file) } else { _ = try Data(contentsOf: file) }
            return (0, .exact)
        }
        return try replayOffset(record, file: file, source: source, languageMode: languageMode)
    }

    nonisolated package static func replayOffset(
        _ record: JumpRecord,
        file: URL,
        source: DocumentLoader.ContentSource?,
        languageMode: LanguageMode = LanguageMode(language: .rust)
    ) throws -> (offset: UInt32, fallback: ReplayFallbackKind) {
        let loaded = try documentLoader(reading: source).load(file: file, languageMode: languageMode)
        return replayOffset(record, document: loaded.document, tier: loaded.tier)
    }

    nonisolated package static func replayOffset(
        _ record: JumpRecord,
        document: ReaderDocument,
        tier: FileTier
    ) -> (offset: UInt32, fallback: ReplayFallbackKind) {
        let byteIsValid = document.byteUTF16Map.utf16Offset(
            forByte: Int(record.byteOffset)
        ) != nil
        if let contentID = record.contentID,
           contentID == document.contentID,
           byteIsValid
        {
            return (record.byteOffset, .exact)
        }
        if record.contentID == nil, byteIsValid {
            return (record.byteOffset, .byteUnverified)
        }
        // Content changed: a unique symbol anchor returns to the original
        // declaration even when code was inserted above it, while the
        // saved line/column would land in whatever now occupies that
        // position. Line/column only applies when no unique symbol
        // matches (including ambiguous overloads, which must degrade
        // rather than guess).
        if let symbolAnchor = record.symbolAnchor {
            let facets = if tier == .regular {
                document.outlineFacets
            } else {
                (try? DocumentLoader().loadSyntax(for: document))?
                    .outlineFacets ?? []
            }
            let matches = facets.filter { $0.name == symbolAnchor }
            if matches.count == 1, let facet = matches.first {
                return (facet.nameRange.lowerBound, .symbol)
            }
        }
        if let lineOffset = document.lineTable.byteOffset(
            line: record.line,
            column: record.column
        ) {
            return (lineOffset, .line)
        }
        return (0, .fileHead)
    }

    nonisolated private static func replayNotice(
        fallback: ReplayFallbackKind,
        replayedAgainstCurrentWorktree: Bool
    ) -> String? {
        var parts: [String] = []
        if replayedAgainstCurrentWorktree {
            parts.append(localized("model.app.currentWorktree"))
        }
        switch fallback {
        case .exact:
            break
        case .byteUnverified:
            parts.append(localized("model.app.byteOffset"))
        case .line:
            parts.append(localized("model.app.lineColumn"))
        case .symbol:
            parts.append(localized("model.app.symbolAnchor"))
        case .fileHead:
            parts.append(localized("model.app.fileHead"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
