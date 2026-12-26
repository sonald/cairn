import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightReaderCore
import Foundation
import Observation

public enum ReferenceTarget: Sendable {
    case engine(SymbolOccurrenceID)
    case localBinding(pathID: PathID, bindingIndex: UInt32)
}

@MainActor
@Observable
public final class RelationTreeModel {
    public enum Direction: Hashable, Sendable {
        case callers
        case calls
        case implementations
        case references
    }

    public final class Node {
        public enum ExpansionIdentity: Sendable {
            case engine(SymbolOccurrenceID)
            case exact(ExactCallHierarchyItem)
        }

        public enum Kind: Hashable, Sendable {
            case root
            case group
            case edge
            case evidenceLine
            case truncated
            case loading
            case error
        }

        package enum CandidateGroup: Hashable {
            case possible, corrected

            func title(count: Int) -> String {
                switch self {
                case .possible: localizedFormat("model.relation.possible", count)
                case .corrected: localizedFormat("model.relation.correctedCandidates", count)
                }
            }
        }

        package var candidateGroup: CandidateGroup?
        package var isVerificationStatus = false
        package var certainty: Certainty? { loadedEdge?.certainty }
        package var isCorrectedCandidate: Bool { loadedEdge?.isCorrectedCandidate == true }

        package var dependencyModifier: String? {
            modifiers.first { $0 == localized("model.relation.dependency") }
        }
        package var nameOnlyModifier: String? {
            modifiers.first { $0 == localized("model.relation.nameOnly") }
        }
        package var correctedModifier: String? {
            let count = loadedEdge?.explanation?.correctedCandidateCount ?? 0
            return modifiers.first {
                $0 == localized("model.relation.corrected")
                    || $0 == localizedFormat("model.relation.correctedCount", count)
            }
        }

        public let kind: Kind
        public internal(set) var title: String
        public fileprivate(set) var subtitle: String?
        public fileprivate(set) var badge: String?
        public fileprivate(set) var dispatchLabel: String?
        public fileprivate(set) var modifiers: [String]
        public fileprivate(set) var target: (path: String, byteOffset: UInt32)?
        public fileprivate(set) var line: UInt32?
        public fileprivate(set) var symbol: SymbolOccurrenceID?
        public let representsLocation: Bool
        public fileprivate(set) var expansionIdentity: ExpansionIdentity?
        public var explanation: RelationRowExplanation? { loadedEdge?.explanation }
        public internal(set) var explanationID: ResolutionExplanationID?
        public fileprivate(set) var children: [Node]?
        public fileprivate(set) var isExpandable: Bool

        public fileprivate(set) weak var parent: Node?
        fileprivate var evidence: [ResolutionEvidence] { loadedEdge?.evidence ?? [] }
        fileprivate let cycleKey: CycleKey?
        fileprivate(set) var queryTarget: (path: String, byteOffset: UInt32)?
        fileprivate var callSites: [ExactLocation] { loadedEdge?.callSites ?? [] }
        fileprivate var nextCallSiteIndex = 0
        fileprivate var loadRequestID: UInt64?
        fileprivate var loadTask: Task<Void, Never>?
        fileprivate var loadedEdge: LoadedEdge?

        fileprivate init(
            kind: Kind,
            title: String,
            subtitle: String? = nil,
            badge: String? = nil,
            dispatchLabel: String? = nil,
            modifiers: [String] = [],
            target: (path: String, byteOffset: UInt32)? = nil,
            line: UInt32? = nil,
            children: [Node]? = [],
            isExpandable: Bool = false,
            parent: Node? = nil,
            symbol: SymbolOccurrenceID? = nil,
            representsLocation: Bool = false,
            expansionIdentity: ExpansionIdentity? = nil,
            queryTarget: (path: String, byteOffset: UInt32)? = nil,
            loadedEdge: LoadedEdge? = nil
        ) {
            self.kind = kind
            self.title = title
            self.subtitle = subtitle
            self.badge = badge
            self.dispatchLabel = dispatchLabel
            self.modifiers = modifiers
            self.target = target
            self.line = line
            self.children = children
            self.isExpandable = isExpandable
            self.parent = parent
            self.symbol = symbol
            self.representsLocation = representsLocation
            self.expansionIdentity = expansionIdentity
            self.queryTarget = queryTarget
            cycleKey = (queryTarget ?? target).map { RelationTreeModel.cycleKey(path: $0.path, byteOffset: $0.byteOffset) }
            self.loadedEdge = loadedEdge
        }
    }

    struct LoadedEdge: Sendable {
        let title: String
        var certainty: Certainty
        let dispatch: DispatchKind
        let symbol: SymbolOccurrenceID?
        let path: String
        let byteOffset: UInt32
        let line: UInt32
        let evidence: [ResolutionEvidence]
        var candidate: CandidateObservation? = nil
        var exactQuery: (file: String, byteOffset: UInt32, line: UInt32)? = nil
        var fuzzyTarget: (file: String, byteOffset: UInt32)? = nil
        var identityTarget: (file: String, byteOffset: UInt32)? = nil
        var exactItem: ExactCallHierarchyItem? = nil
        var callSites: [ExactLocation] = []
        var exactOrigin: ExactOrigin? = nil
        var explanation: RelationRowExplanation? = nil
        var isCorrectedCandidate: Bool = false

        /// Where the row's symbol is, when that is not the row's own place.
        var identity: (path: String, byteOffset: UInt32) {
            (identityTarget?.file ?? path, identityTarget?.byteOffset ?? byteOffset)
        }

        /// What the static index says about the row.
        var observation: CandidateObservation? {
            candidate ?? symbol.map {
                CandidateObservation(
                    target: .occurrence($0),
                    certainty: certainty,
                    dispatch: dispatch,
                    provenance: .fuzzyResolver,
                    completeness: .unknown,
                    evidence: evidence
                )
            }
        }
    }

    enum ExactState: Sendable {
        case legacy
        case unsupported
        case notApplicable
        case queried(ExactAnalysisEnvironment)
    }

    struct LoadResult: Sendable {
        let edges: [LoadedEdge]
        let isTruncated: Bool
        var exactState: ExactState = .legacy
    }

    typealias Loader = @Sendable (
        EngineSession,
        QueryContext,
        SymbolOccurrenceID,
        Direction
    ) async throws -> LoadResult
    typealias ExactResolver = @MainActor @Sendable (
        String,
        UInt32,
        UInt64,
        ExactRequestBatch
    ) async -> ExactCoordinator.DefinitionResult?
    typealias ExactRelationsResolver = @MainActor @Sendable (
        String,
        UInt32,
        ExactCallHierarchyItem?,
        Direction,
        UInt64,
        ExactRequestBatch
    ) async -> ExactCoordinator.RelationQueryResult?

    public private(set) var root: Node?
    public private(set) var direction: Direction = .callers
    public private(set) var generation: UInt64 = 0
    public private(set) var requestID: UInt64 = 0
    public private(set) var selectedRelationSymbol: SymbolOccurrenceID?
    public private(set) var heuristicCandidateCount = 0
    public private(set) var relationQueryContexts: [
        RelationQueryContextID: RelationQueryContext
    ] = [:]
    public static let possibleValidationBatchSize = 32
    public var onSelect: @MainActor (Node) -> Void = { _ in }
    public var onNodeChange: @MainActor (Node) -> Void = { _ in }
    public var onExplanationChange: @MainActor (Node) -> Void = { _ in }
    public var onContextsReset: @MainActor () -> Void = {}
    public var hasTruncatedResults: Bool {
        root.map(Self.containsTruncatedNode) ?? false
    }

    private let loader: Loader
    private let queryTimeout: Duration
    private var exactResolver: ExactResolver?
    private var exactRelationsResolver: ExactRelationsResolver?
    private var exactBatch: ExactRequestBatch?
    private var possibleValidationBatch: ExactRequestBatch?
    private var scheduledPossibleRows: Set<ObjectIdentifier> = []
    private var cancelExactBatch: (@MainActor (ExactRequestBatch) -> Void)?
    private var session: EngineSession?
    private var context: QueryContext?

    public convenience init() {
        self.init(loader: Self.load)
    }

    init(
        loader: @escaping Loader,
        exactResolver: ExactResolver? = nil,
        exactRelationsResolver: ExactRelationsResolver? = nil,
        queryTimeout: Duration = .seconds(30)
    ) {
        self.loader = loader
        self.queryTimeout = queryTimeout
        self.exactResolver = exactResolver
        self.exactRelationsResolver = exactRelationsResolver
    }

    func attachExactCoordinator(_ coordinator: ExactCoordinator) {
        exactResolver = { [weak coordinator] file, offset, generation, batch in
            await coordinator?.definition(
                file: file,
                byteOffset: offset,
                generation: generation,
                batch: batch
            )
        }
        exactRelationsResolver = {
            [weak coordinator] file, offset, item, direction, generation, batch in
            await coordinator?.relations(
                file: file,
                byteOffset: offset,
                item: item,
                direction: direction,
                generation: generation,
                batch: batch
            )
        }
        cancelExactBatch = { [weak coordinator] batch in
            coordinator?.cancel(batch: batch)
        }
    }

    public func updateProjectState(_ state: ProjectState) {
        requestID &+= 1
        startOver()
        root = nil
        session = nil
        context = nil
        switch state {
        case let .ready(session, context):
            self.session = session
            self.context = context
        case .indexing:
            root = Node(kind: .loading, title: localized("model.relation.indexing"))
        case .browsing:
            root = Node(kind: .error, title: ProjectState.browseOnlyReason)
        case .empty, .failed:
            break
        }
    }

    private func startOver() {
        cancelLoads()
        generation &+= 1
        selectedRelationSymbol = nil
        heuristicCandidateCount = 0
        relationQueryContexts.removeAll()
        onContextsReset()
    }

    @discardableResult
    public func setRoot(
        target: ReferenceTarget,
        direction: Direction,
        document: ReaderDocument? = nil
    ) -> Task<Void, Never>? {
        startOver()
        self.direction = direction
        switch target {
        case let .localBinding(pathID, bindingIndex):
            guard direction == .references,
                  let session,
                  let document,
                  let file = session.manifest.files.first(where: {
                      $0.pathID == pathID && $0.contentID == document.contentID
                  }),
                  session.content(at: file.pathID)?.0.languageMode
                    == document.languageMode,
                  let index = Int(exactly: bindingIndex),
                  document.localBindings.indices.contains(index),
                  case let binding = document.localBindings[index],
                  binding.kind == .param || binding.kind == .letBinding,
                  let coordinate = document.lineTable.lineColumn(
                      at: binding.declarationRange.lowerBound
                  ),
                  let title = Self.bindingTitle(binding, in: document)
            else {
                root = nil
                return nil
            }
            let path = session.paths.resolve(file.pathID)
            let node = Node(
                kind: .root,
                title: title,
                subtitle: binding.kind == .param ? localized("model.relation.parameter") : localized("model.relation.local"),
                target: (path, binding.declarationRange.lowerBound),
                line: coordinate.line
            )
            node.children = makeReferenceChildren(
                document.referencesByBinding[index],
                path: path,
                bindingKind: binding.kind,
                under: node,
                document: document
            )
            root = node
            return nil

        case let .engine(symbol):
            return setEngineRoot(symbol, direction: direction)
        }
    }

    private func setEngineRoot(
        _ symbol: SymbolOccurrenceID,
        direction: Direction
    ) -> Task<Void, Never>? {
        guard let session, let location = Self.location(for: symbol, in: session),
              let title = Self.symbolTitle(symbol, in: session)
        else {
            root = nil
            return nil
        }

        let node = Node(
            kind: .root,
            title: title,
            target: (location.path, location.byteOffset),
            line: location.line,
            children: nil,
            isExpandable: Self.canExpand(
                symbol,
                direction: direction,
                session: session
            ),
            symbol: symbol,
            expansionIdentity: .engine(symbol),
            queryTarget: (location.path, location.byteOffset)
        )
        if !node.isExpandable { node.children = [] }
        root = node
        exactBatch = ExactRequestBatch()
        return expansionTask(for: node)
    }

    private func makeReferenceChildren(
        _ references: [CodeInsightCore.ByteRange],
        path: String,
        bindingKind: BindingKind,
        under parent: Node,
        document: ReaderDocument
    ) -> [Node] {
        let label = bindingKind == .param ? localized("model.relation.parameterReference") : localized("model.relation.localReference")
        let rows = references.prefix(500).compactMap { range -> Node? in
            guard let coordinate = document.lineTable.lineColumn(at: range.lowerBound)
            else { return nil }
            return Node(
                kind: .edge,
                title: "\(URL(fileURLWithPath: path).lastPathComponent):"
                    + "\(coordinate.line):\(coordinate.column)",
                subtitle: label,
                badge: localized("model.relation.inferred"),
                target: (path, range.lowerBound),
                line: coordinate.line,
                children: [],
                isExpandable: false,
                parent: parent,
                representsLocation: true
            )
        }
        guard references.count > 500 else { return rows }
        return rows + [
            Node(
                kind: .truncated,
                title: localizedFormat("model.relation.referencesTruncated", references.count),
                parent: parent
            ),
        ]
    }

    public func expand(_ node: Node) async {
        await expansionTask(for: node)?.value
    }

    public func select(_ node: Node) {
        if !node.callSites.isEmpty {
            let callSite = node.callSites[node.nextCallSiteIndex % node.callSites.count]
            if let offset = UInt32(exactly: callSite.byteOffset),
               let line = UInt32(exactly: callSite.line)
            {
                node.target = (callSite.file, offset)
                node.line = line
            }
            node.nextCallSiteIndex = (node.nextCallSiteIndex + 1)
                % node.callSites.count
        }
        selectedRelationSymbol = node.kind == .edge
            && node.symbol?.localKind == .declarationFacet
            ? node.symbol
            : nil
        onSelect(node)
    }

    public func clearSelection() {
        selectedRelationSymbol = nil
    }

    public func validatePossible(_ nodes: [Node]) {
        guard exactResolver != nil, let context else { return }
        let candidates = nodes.compactMap { node -> (Node, LoadedEdge)? in
            guard node.kind == .edge,
                  let edge = node.loadedEdge,
                  edge.certainty == .probable || edge.certainty == .possible,
                  edge.exactQuery != nil,
                  edge.fuzzyTarget != nil,
                  !scheduledPossibleRows.contains(ObjectIdentifier(node))
            else { return nil }
            return (node, edge)
        }.prefix(Self.possibleValidationBatchSize)
        guard !candidates.isEmpty, let parent = candidates.first?.0.parent else {
            return
        }
        scheduledPossibleRows.formUnion(
            candidates.map { ObjectIdentifier($0.0) }
        )
        let batch = possibleValidationBatch ?? ExactRequestBatch()
        possibleValidationBatch = batch
        let currentGeneration = generation
        let direction = direction
        let rows = candidates.map(\.0)
        let loaded = LoadResult(
            edges: candidates.map(\.1),
            isTruncated: false
        )
        Task { [weak self, weak parent] in
            guard let self, let parent else { return }
            let promoted = await promoteExactEdges(
                loaded,
                direction: direction,
                generation: context.generation,
                batch: batch
            )
            guard batch.isCurrent,
                  possibleValidationBatch === batch,
                  generation == currentGeneration
            else { return }
            // A row with no reconciliation got no definition answer; the
            // next visibility pass asks again. Nothing to republish then.
            let unanswered = zip(rows, promoted.edges).filter {
                $0.1.explanation?.reconciliationRefs.isEmpty != false
            }.map { ObjectIdentifier($0.0) }
            scheduledPossibleRows.subtract(unanswered)
            guard unanswered.count < rows.count else { return }
            let container = parent.kind == .group ? parent.parent : parent
            guard let container else { return }
            let selectedIDs = Dictionary(
                zip(rows, promoted.edges.prefix(rows.count))
                    .map { (ObjectIdentifier($0.0), $0.1) },
                uniquingKeysWith: { first, _ in first }
            )
            var combined = (container.children ?? []).flatMap(Self.edgeRows).compactMap { row in
                selectedIDs[ObjectIdentifier(row)] ?? row.loadedEdge
            }
            combined += promoted.edges.dropFirst(rows.count)
            // Only relation rows are rebuilt. Status, truncation, loading and
            // evidence rows describe the root query, which this does not
            // redo; the status goes once a row is verified, as in makeChildren.
            var children = makeChildren(
                from: LoadResult(
                    edges: Self.deduplicateExact(combined),
                    isTruncated: false
                ),
                under: container,
                direction: direction
            ).filter { $0.kind == .edge || $0.kind == .group }
            let hasExact = children.contains {
                $0.kind == .edge && $0.certainty == .exact
            }
            children += (container.children ?? []).filter {
                $0.kind != .edge && $0.kind != .group
                    && !(hasExact && $0.isVerificationStatus)
            }
            container.children = reusingPublishedRows(
                children,
                from: container.children ?? [],
                parent: container
            )
            onNodeChange(container)
        }
    }

    public func cancelPossibleValidation() {
        guard let possibleValidationBatch else { return }
        possibleValidationBatch.cancel()
        cancelExactBatch?(possibleValidationBatch)
        self.possibleValidationBatch = nil
        scheduledPossibleRows.removeAll()
    }

    public func materializedExplanation(
        for node: Node
    ) -> MaterializedResolutionExplanation? {
        guard let explanation = node.explanation else { return nil }
        return switch explanation.primaryTrace {
        case .candidateOnly(let candidate):
            .init(trace: .candidateOnly(candidate))
        case .verificationOnly(let verification):
            .init(trace: .verificationOnly(verification))
        case .corroborated(let candidate, let verification):
            .init(trace: .corroborated(candidate: candidate, verification: verification))
        case .conflict(let candidate, let reference):
            relationQueryContexts[explanation.contextID]?.reconciliations[reference.reconciliationID].map {
                .init(trace: .conflict(candidate: candidate, reconciliation: $0))
            }
        }
    }

    private func cancelLoads() {
        cancelPossibleValidation()
        if let exactBatch {
            exactBatch.cancel()
            cancelExactBatch?(exactBatch)
            self.exactBatch = nil
        }
        func cancel(_ node: Node) {
            node.loadTask?.cancel()
            for child in node.children ?? [] { cancel(child) }
        }
        if let root { cancel(root) }
    }

    /// What an expansion hears back, in whatever order the answers arrive.
    private enum ExpansionUpdate: Sendable {
        case candidates(LoadResult)
        case candidatesFailed
        case exact(ExactCoordinator.RelationQueryResult?)
        case baseReferences(ExactCoordinator.RelationQueryResult)
        case timedOut
    }

    private func expansionTask(for node: Node) -> Task<Void, Never>? {
        guard node.isExpandable, node.children == nil,
              let identity = node.expansionIdentity, let session, let context,
              let exactBatch
        else { return nil }

        requestID &+= 1
        let currentRequestID = requestID
        let currentGeneration = generation
        node.loadRequestID = currentRequestID
        node.children = [Self.loadingNode(under: node)]

        let loader = self.loader
        let exactRelationsResolver = self.exactRelationsResolver
        let direction = self.direction
        let queryTimeout = self.queryTimeout
        let root: SymbolOccurrenceID?
        let exactItem: ExactCallHierarchyItem?
        switch identity {
        case let .engine(symbol): (root, exactItem) = (symbol, nil)
        case let .exact(item): (root, exactItem) = (nil, item)
        }
        let task = Task { [weak self, weak node] in
            guard let self, let node else { return }
            @MainActor func isCurrent() -> Bool {
                generation == currentGeneration
                    && node.loadRequestID == currentRequestID
                    && self.session === session
            }
            var loaded = LoadResult(edges: [], isTruncated: false)
            var engineLoadFailed = false
            var exactResult: ExactCoordinator.RelationQueryResult?
            var baseReferences: ExactCoordinator.RelationQueryResult?
            var hasEngineResult = false
            var pendingQueryCount = 0
            let relationContextID = RelationQueryContextID()
            let query = node.queryTarget ?? node.target
            let (updates, continuation) = AsyncStream<ExpansionUpdate>.makeStream()
            var queryTasks: [Task<Void, Never>] = []
            if let root {
                pendingQueryCount += 1
                queryTasks.append(Task.detached(priority: .userInitiated) {
                    guard !Task.isCancelled else { return }
                    do {
                        continuation.yield(.candidates(try await loader(session, context, root, direction)))
                    } catch {
                        continuation.yield(.candidatesFailed)
                    }
                })
            }
            if let exactRelationsResolver, let query {
                pendingQueryCount += 1
                queryTasks.append(Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    continuation.yield(.exact(await exactRelationsResolver(
                        query.path, query.byteOffset, exactItem, direction, context.generation, exactBatch
                    )))
                })
            }
            // Servers answer implementations without subclasses (Pyright: not
            // at all; tsserver: no sub-interfaces; rust-analyzer: no
            // sub-traits). References to the base confirm the static ones.
            if direction == .implementations,
               let root, session.analysisProfile.language != .go,
               let kind = Self.facet(for: root, in: session)?.1.kind,
               [.pythonClass, .typescriptClass, .typescriptInterface, .rustTrait].contains(kind),
               let exactRelationsResolver, let query
            {
                pendingQueryCount += 1
                queryTasks.append(Task { @MainActor in
                    guard !Task.isCancelled else { return }
                    continuation.yield(.baseReferences(await exactRelationsResolver(
                        query.path, query.byteOffset, nil, .references, context.generation, exactBatch
                    ) ?? .unsupported))
                })
            }
            relationQueryContexts[relationContextID] = RelationQueryContext(
                candidateQuery: root != nil
                    ? .pending
                    : .completed(RelationSetObservation(
                        completeness: .complete,
                        returnedCount: 0
                    )),
                exactQuery: exactRelationsResolver != nil && query != nil
                    ? .pending
                    : .notStarted
            )
            if pendingQueryCount == 0 { continuation.finish() }
            let timeoutTask = Task.detached {
                do {
                    try await Task.sleep(for: queryTimeout)
                } catch {
                    return
                }
                continuation.yield(.timedOut)
                continuation.finish()
            }
            defer {
                timeoutTask.cancel()
                queryTasks.forEach { $0.cancel() }
                continuation.finish()
            }
            await withTaskCancellationHandler {
                for await update in updates {
                    guard isCurrent() else { return }
                    pendingQueryCount -= 1
                    switch update {
                    case .candidates(let candidates):
                        loaded = candidates
                        hasEngineResult = true
                        heuristicCandidateCount = candidates.edges.count
                        relationQueryContexts[relationContextID]?.candidateQuery =
                            .completed(RelationSetObservation(
                                completeness: candidates.isTruncated ? .truncated : .complete,
                                returnedCount: candidates.edges.count
                            ))
                    case .candidatesFailed:
                        engineLoadFailed = true
                        relationQueryContexts[relationContextID]?.candidateQuery = .failed
                    case .exact(let answer):
                        exactResult = direction == .implementations
                            && session.analysisProfile.language != .go
                            ? answer.map { Self.droppingImportSites($0, session: session) }
                            : answer
                        if let exactResult {
                            relationQueryContexts[relationContextID]?.exactQuery =
                                .completed(Self.relationQueryObservation(exactResult))
                        }
                    case .baseReferences(let references):
                        baseReferences = references
                    case .timedOut:
                        // It must not erase an exact answer that already arrived.
                        pendingQueryCount = 0
                        if !hasEngineResult { engineLoadFailed = true }
                    }
                    guard hasEngineResult || exactResult != nil else {
                        if pendingQueryCount == 0 { break }
                        continue
                    }
                    let merged = Self.confirmingBases(
                        exactResult,
                        references: baseReferences,
                        candidates: loaded.edges,
                        root: root,
                        session: session
                    )
                    if let merged, merged.confirmed {
                        relationQueryContexts[relationContextID]?.exactQuery =
                            .completed(Self.relationQueryObservation(merged.result))
                    }
                    let displayed = if let exactResult = merged?.result {
                        mergeExact(
                            exactResult,
                            into: loaded,
                            direction: direction,
                            root: root,
                            session: session,
                            contextID: relationContextID
                        )
                    } else {
                        candidateOnly(loaded, contextID: relationContextID, exactState: loaded.exactState)
                    }
                    var children = makeChildren(
                        from: displayed,
                        under: node,
                        direction: direction
                    )
                    if pendingQueryCount > 0 {
                        children.removeAll {
                            ($0.kind == .group && $0.children?.isEmpty == true)
                                || ($0.kind == .truncated
                                    && $0.isVerificationStatus)
                        }
                        children.append(Self.loadingNode(under: node))
                    }
                    node.children = preservingPublishedRows(
                        children,
                        from: node.children
                    )
                    onNodeChange(node)
                    if pendingQueryCount == 0 { break }
                }
            } onCancel: {
                continuation.finish()
            }
            guard !Task.isCancelled, isCurrent() else { return }
            if exactResult == nil, engineLoadFailed || exactItem != nil {
                node.children = [
                    Node(
                        kind: .error,
                        title: localized("model.relation.error"),
                        parent: node
                    ),
                ] + evidenceNodes(node.evidence, parent: node)
                onNodeChange(node)
            }
        }
        node.loadTask = task
        return task
    }

    private nonisolated static func loadingNode(under parent: Node?) -> Node {
        Node(kind: .loading, title: localized("model.relation.loading"), parent: parent)
    }

    private func promoteExactEdges(
        _ loaded: LoadResult,
        direction: Direction,
        generation: UInt64,
        batch: ExactRequestBatch
    ) async -> LoadResult {
        guard let exactResolver, let session else { return loaded }
        var edges = loaded.edges
        var grouped: [SourceLocation: [Int]] = [:]
        var groupOrder: [SourceLocation] = []
        for (index, edge) in edges.prefix(500).enumerated() {
            guard let query = edge.exactQuery,
                  edge.fuzzyTarget != nil,
                  edge.observation != nil
            else { continue }
            let site = SourceLocation(
                path: query.file,
                byteOffset: query.byteOffset,
                line: query.line
            )
            if grouped[site] == nil { groupOrder.append(site) }
            grouped[site, default: []].append(index)
        }
        guard !groupOrder.isEmpty else { return loaded }

        var results: [SourceLocation: ExactCoordinator.DefinitionResult] = [:]
        await withTaskGroup(
            of: (SourceLocation, ExactCoordinator.DefinitionResult?).self
        ) { group in
            for site in groupOrder {
                group.addTask {
                    let exact = await exactResolver(
                        site.path,
                        site.byteOffset,
                        generation,
                        batch
                    )
                    return (site, exact)
                }
            }
            for await (site, result) in group {
                if let result { results[site] = result }
            }
        }

        let contextID = RelationQueryContextID()
        func explain(_ trace: ResolutionTrace, _ refs: [ReconciliationRef]) -> RelationRowExplanation {
            RelationRowExplanation(primaryTrace: trace, contextID: contextID, reconciliationRefs: refs)
        }
        var context = RelationQueryContext(candidateQuery: .completed(
            RelationSetObservation(
                completeness: loaded.isTruncated ? .truncated : .complete,
                returnedCount: loaded.edges.count,
                totalCount: loaded.isTruncated ? nil : loaded.edges.count
            )
        ))
        var additions: [LoadedEdge] = []
        for site in groupOrder {
            guard case .completed(let entries) = results[site],
                  let indexes = grouped[site]
            else { continue }
            let candidatePairs = indexes.compactMap { index in
                edges[index].observation.map { (index, $0) }
            }
            let candidates = candidatePairs.map(\.1)
            let providerTargets: [VerificationObservation] = entries.compactMap {
                entry in
                guard UInt32(exactly: entry.location.byteOffset) != nil,
                      UInt32(exactly: entry.location.line).map({ $0 > 0 }) == true
                else { return nil }
                return VerificationObservation(
                    target: ExactTarget(location: entry.location),
                    attribution: entry.attribution,
                    origin: entry.origin
                )
            }
            var roles: [ReconciliationRole] = []
            var matchedTargets: Set<Int> = []
            for (candidateIndex, candidate) in candidates.enumerated() {
                let edge = edges[candidatePairs[candidateIndex].0]
                let comparisons = providerTargets.map {
                    Self.compare(
                        candidate: .candidate(candidate.target),
                        exact: $0.target,
                        candidateLocation: edge.fuzzyTarget,
                        in: session
                    )
                }
                let match = comparisons.firstIndex(of: .same)
                if let match { matchedTargets.insert(match) }
                let role: ReconciliationRole = if let match {
                    .corroborated(candidateIndex: candidateIndex, targetIndex: match)
                } else if comparisons.isEmpty {
                    .notCorroboratedCandidate(candidateIndex: candidateIndex)
                } else if comparisons.allSatisfy({ $0 == .different }) {
                    .correctedCandidate(candidateIndex: candidateIndex)
                } else {
                    .inconclusiveCandidate(candidateIndex: candidateIndex)
                }
                roles.append(role)
            }
            let unmatchedTargets = providerTargets.indices.filter { !matchedTargets.contains($0) }
            roles += unmatchedTargets.map { .providerOnly(targetIndex: $0) }
            let reconciliation = CallSiteReconciliation(
                querySite: site,
                candidates: candidates,
                providerTargets: providerTargets,
                roles: roles
            )
            context.reconciliations[reconciliation.id] = reconciliation
            let refs = roles.map {
                ReconciliationRef(
                    contextID: contextID,
                    reconciliationID: reconciliation.id,
                    role: $0
                )
            }

            for ((edgeIndex, candidate), ref) in zip(candidatePairs, refs) {
                switch ref.role {
                case .corroborated(_, let targetIndex):
                    edges[edgeIndex] = verificationEdge(
                        providerTargets[targetIndex],
                        replacing: edges[edgeIndex],
                        direction: direction,
                        explanation: explain(
                            .corroborated(candidate: candidate, verification: providerTargets[targetIndex]),
                            refs
                        )
                    )
                case .correctedCandidate:
                    edges[edgeIndex].isCorrectedCandidate = true
                    edges[edgeIndex].explanation = explain(.conflict(candidate: candidate, reconciliation: ref), [ref])
                case .inconclusiveCandidate, .notCorroboratedCandidate:
                    edges[edgeIndex].explanation = explain(.candidateOnly(candidate), [ref])
                case .providerOnly:
                    break
                }
            }
            // A caller's call site resolves to the callee, so an unmatched
            // definition answer says nothing about who calls the root; real
            // callers come from exact incoming calls.
            for targetIndex in unmatchedTargets where direction != .callers {
                let exemplar = edges[candidatePairs.first?.0 ?? indexes[0]]
                additions.append(verificationEdge(
                    providerTargets[targetIndex],
                    replacing: exemplar,
                    direction: direction,
                    providerOnly: true,
                    explanation: explain(.verificationOnly(providerTargets[targetIndex]), refs)
                ))
            }
        }
        if !context.reconciliations.isEmpty {
            relationQueryContexts[contextID] = context
        }
        edges += additions
        return LoadResult(edges: edges, isTruncated: loaded.isTruncated)
    }

    nonisolated static func compare(
        candidate: ObservedTarget,
        exact: ExactTarget,
        in session: EngineSession
    ) -> TargetComparison {
        guard case .candidate(.occurrence(let candidateID)) = candidate,
              let candidateLocation = location(for: candidateID, in: session)
        else { return .notComparable }
        if let exactID = symbol(at: exact.location, in: session) {
            return exactID == candidateID ? .same : .different
        }
        guard normalizedPath(candidateLocation.path)
                == normalizedPath(exact.location.file),
              candidateLocation.byteOffset
                == UInt32(exactly: exact.location.byteOffset)
        else { return .notComparable }
        return .same
    }

    private nonisolated static func compare(
        candidate: ObservedTarget,
        exact: ExactTarget,
        candidateLocation: (file: String, byteOffset: UInt32)?,
        in session: EngineSession
    ) -> TargetComparison {
        if let candidateLocation,
              normalizedPath(candidateLocation.file)
                == normalizedPath(exact.location.file),
              candidateLocation.byteOffset
                == UInt32(exactly: exact.location.byteOffset)
        {
            return .same
        }
        return compare(candidate: candidate, exact: exact, in: session)
    }

    private func verificationEdge(
        _ verification: VerificationObservation,
        replacing edge: LoadedEdge,
        direction: Direction,
        providerOnly: Bool = false,
        explanation: RelationRowExplanation
    ) -> LoadedEdge {
        // A caller's call site resolves to the root; the row stays the caller.
        // Its call site is kept like an exact incoming call's, so two sites
        // in one caller fold into one row that cycles both.
        if direction == .callers, !providerOnly {
            return LoadedEdge(
                title: edge.title,
                certainty: .exact,
                dispatch: edge.dispatch,
                symbol: edge.symbol,
                path: edge.path,
                byteOffset: edge.byteOffset,
                line: edge.line,
                evidence: [],
                identityTarget: edge.identityTarget,
                // ponytail: column is unknown here and no call-site reader uses it.
                callSites: [ExactLocation(
                    file: edge.path,
                    byteOffset: Int(edge.byteOffset),
                    line: Int(edge.line),
                    column: 0
                )],
                exactOrigin: verification.origin,
                explanation: explanation
            )
        }
        let location = verification.target.location
        let byteOffset = UInt32(location.byteOffset)
        let line = UInt32(location.line)
        let symbol = session.flatMap { Self.symbol(at: location, in: $0) }
        return LoadedEdge(
            title: providerOnly ? Self.title(of: symbol, at: location, in: session) : edge.title,
            certainty: .exact,
            dispatch: direction == .implementations
                ? .traitDispatch
                : edge.dispatch,
            symbol: symbol,
            path: location.file,
            byteOffset: byteOffset,
            line: line,
            evidence: [],
            identityTarget: (location.file, byteOffset),
            exactOrigin: verification.origin,
            explanation: explanation
        )
    }

    private func mergeExact(
        _ result: ExactCoordinator.RelationQueryResult,
        into loaded: LoadResult,
        direction: Direction,
        root: SymbolOccurrenceID?,
        session: EngineSession,
        contextID: RelationQueryContextID
    ) -> LoadResult {
        switch result {
        case .unsupported:
            return candidateOnly(loaded, contextID: contextID, exactState: .unsupported)
        case .notApplicable:
            return candidateOnly(loaded, contextID: contextID, exactState: .notApplicable)
        case let .relations(relations, origin, attribution):
            let filesByPath = Self.filesByNormalizedPath(in: session)
            var exactEdges = relations.compactMap { relation -> LoadedEdge? in
                guard let byteOffset = UInt32(exactly: relation.location.byteOffset),
                      let line = UInt32(exactly: relation.location.line),
                      line > 0
                else { return nil }
                let symbol = Self.symbol(
                    at: relation.location,
                    in: session,
                    filesByPath: filesByPath
                )
                // tsserver lists a class among its own implementations.
                if direction == .implementations, let root, symbol == root { return nil }
                let verification = VerificationObservation(
                    target: ExactTarget(location: relation.location),
                    attribution: attribution,
                    origin: origin
                )
                return LoadedEdge(
                    title: relation.name ?? Self.title(of: symbol, at: relation.location, in: session),
                    certainty: .exact,
                    dispatch: direction == .implementations
                        ? .traitDispatch
                        : .direct,
                    symbol: symbol,
                    path: relation.location.file,
                    byteOffset: byteOffset,
                    line: line,
                    evidence: [],
                    identityTarget: direction == .references ? nil : (
                        relation.location.file,
                        byteOffset
                    ),
                    exactItem: relation.item,
                    callSites: relation.callSites.filter {
                        UInt32(exactly: $0.byteOffset) != nil
                            && UInt32(exactly: $0.line).map { $0 > 0 } == true
                    },
                    exactOrigin: origin,
                    explanation: RelationRowExplanation(
                        primaryTrace: .verificationOnly(verification),
                        contextID: contextID
                    )
                )
            }
            exactEdges = Self.deduplicateExact(exactEdges)
            let exactIndexes = Dictionary(
                exactEdges.enumerated().map { (Self.relationKey($1), $0) },
                uniquingKeysWith: { _, last in last }
            )
            var matchedExactIndexes: Set<Int> = []
            var edges = loaded.edges.map { heuristic in
                guard let index = exactIndexes[Self.relationKey(heuristic)] else {
                    return candidateOnly(heuristic, contextID: contextID)
                }
                matchedExactIndexes.insert(index)
                if let candidate = heuristic.observation,
                   case .verificationOnly(let verification) =
                    exactEdges[index].explanation?.primaryTrace
                {
                    exactEdges[index].candidate = candidate
                    exactEdges[index].explanation = RelationRowExplanation(
                        primaryTrace: .corroborated(
                            candidate: candidate,
                            verification: verification
                        ),
                        contextID: contextID
                    )
                }
                return exactEdges[index]
            }
            edges += exactEdges.indices.compactMap {
                matchedExactIndexes.contains($0) ? nil : exactEdges[$0]
            }
            return LoadResult(
                // Several heuristic rows (call sites) can match one exact edge.
                edges: Self.deduplicateExact(edges),
                isTruncated: loaded.isTruncated,
                exactState: .queried(attribution.environment)
            )
        }
    }

    /// tsserver answers `implementation` on a base with the specifier of
    /// `import { Base as B }` too; an import is never an implementation.
    private nonisolated static func droppingImportSites(
        _ result: ExactCoordinator.RelationQueryResult,
        session: EngineSession
    ) -> ExactCoordinator.RelationQueryResult {
        guard case let .relations(relations, origin, attribution) = result else { return result }
        let filesByPath = filesByNormalizedPath(in: session)
        let kept = relations.filter { relation in
            guard let file = filesByPath[normalizedPath(relation.location.file)],
                  let offset = UInt32(exactly: relation.location.byteOffset),
                  let index = contentIndex(at: file.pathID, in: session)
            else { return true }
            return !index.imports.contains { $0.range.contains(offset) }
        }
        return .relations(kept, origin: origin, attribution: attribution)
    }

    /// Adds the static subtype candidates the server's references to the base
    /// confirm: a reference lands on the candidate's recorded base name, or
    /// on the `import Base as B` its base name `B` comes through. Unconfirmed
    /// candidates stay inferred.
    private nonisolated static func confirmingBases(
        _ exact: ExactCoordinator.RelationQueryResult?,
        references: ExactCoordinator.RelationQueryResult?,
        candidates: [LoadedEdge],
        root: SymbolOccurrenceID?,
        session: EngineSession
    ) -> (result: ExactCoordinator.RelationQueryResult, confirmed: Bool)? {
        guard case let .relations(found, origin, attribution)? = references,
              let root,
              let rootName = facet(for: root, in: session)?.1.nameID
        else { return exact.map { ($0, false) } }
        let filesByPath = filesByNormalizedPath(in: session)
        var referenced: [PathID: [UInt32]] = [:]
        for reference in found {
            guard let file = filesByPath[normalizedPath(reference.location.file)],
                  let offset = UInt32(exactly: reference.location.byteOffset)
            else { continue }
            referenced[file.pathID, default: []].append(offset)
        }
        let confirmed = candidates.compactMap { edge -> ExactCoordinator.Relation? in
            guard edge.certainty != .exact,
                  let symbol = edge.symbol,
                  let offsets = referenced[symbol.pathID],
                  let index = contentIndex(at: symbol.pathID, in: session),
                  index.supertypes.contains(where: { relation in
                      relation.facetIndex == symbol.localIndex
                          && (offsets.contains(relation.nameRange.lowerBound)
                              || index.imports.contains { binding in
                                  binding.importedName == rootName
                                      && binding.localName == relation.nameID
                                      && offsets.contains { binding.range.contains($0) }
                              })
                  })
            else { return nil }
            return ExactCoordinator.Relation(
                name: nil,
                location: ExactLocation(
                    file: edge.path,
                    byteOffset: Int(edge.byteOffset),
                    line: Int(edge.line),
                    column: 0
                ),
                item: nil,
                callSites: []
            )
        }
        guard !confirmed.isEmpty else { return exact.map { ($0, false) } }
        if case let .relations(relations, exactOrigin, exactAttribution)? = exact {
            return (.relations(relations + confirmed, origin: exactOrigin, attribution: exactAttribution), true)
        }
        return (.relations(confirmed, origin: origin, attribution: attribution), true)
    }

    private func candidateOnly(
        _ loaded: LoadResult,
        contextID: RelationQueryContextID,
        exactState: ExactState
    ) -> LoadResult {
        LoadResult(
            edges: loaded.edges.map { candidateOnly($0, contextID: contextID) },
            isTruncated: loaded.isTruncated,
            exactState: exactState
        )
    }

    private func candidateOnly(_ edge: LoadedEdge, contextID: RelationQueryContextID) -> LoadedEdge {
        guard let candidate = edge.observation else { return edge }
        var edge = edge
        edge.explanation = RelationRowExplanation(
            primaryTrace: .candidateOnly(candidate),
            contextID: contextID
        )
        return edge
    }

    private nonisolated static func relationQueryObservation(
        _ result: ExactCoordinator.RelationQueryResult
    ) -> RelationQueryObservation {
        switch result {
        case .unsupported:
            .unsupported
        case .notApplicable:
            .notApplicable
        case .relations(_, let origin, let attribution):
            .completed(
                attribution: attribution,
                origin: origin,
                exhaustiveness: .bestEffort
            )
        }
    }

    private func makeChildren(
        from loaded: LoadResult,
        under parent: Node,
        direction: Direction
    ) -> [Node] {
        let capped = Array(loaded.edges.prefix(500))
        let corrected = capped.filter(\.isCorrectedCandidate)
        let main = capped.filter { !$0.isCorrectedCandidate }
        let possible = main.filter { $0.certainty == .probable }
            + main.filter { $0.certainty == .possible }
        var children = makeRows(
            main.filter {
                $0.certainty != .probable && $0.certainty != .possible
            },
            under: parent,
            direction: direction
        )
        func addGroup(_ kind: Node.CandidateGroup, _ edges: [LoadedEdge]) {
            guard !edges.isEmpty else { return }
            let group = Node(
                kind: .group,
                title: kind.title(count: edges.count),
                isExpandable: true,
                parent: parent
            )
            group.candidateGroup = kind
            group.children = makeRows(edges, under: group, direction: direction)
            children.append(group)
        }
        addGroup(.possible, possible)
        addGroup(.corrected, corrected)
        if !main.contains(where: { $0.certainty == .exact }),
           let title = verifiedStatusTitle(
               state: loaded.exactState,
               direction: direction
           )
        {
            let status = Node(kind: .truncated, title: title, parent: parent)
            status.isVerificationStatus = true
            children.append(status)
        }
        if loaded.isTruncated || loaded.edges.count > 500 {
            let title = if direction == .references {
                loaded.isTruncated
                    ? localizedFormat("model.relation.partialReferences", loaded.edges.count)
                    : localizedFormat("model.relation.referencesTruncated", loaded.edges.count)
            } else {
                loaded.edges.count > 500
                    ? localizedFormat("model.relation.relationsTruncated", loaded.edges.count)
                    : localized("model.relation.truncated")
            }
            children.append(Node(kind: .truncated, title: title, parent: parent))
        }
        children += evidenceNodes(parent.evidence, parent: parent)
        return children
    }

    private func verifiedStatusTitle(
        state: ExactState,
        direction: Direction
    ) -> String? {
        if case .queried(let environment) = state {
            if !environment.limitations.isEmpty {
                let limitations = environment.limitations
                    .sorted { $0.rawValue < $1.rawValue }
                    .map(localizedLimitation)
                    .joined(separator: "; ")
                return localizedFormat("model.relation.limited", limitations)
            }
            return switch direction {
            case .callers: localized("model.relation.noCallers")
            case .calls: localized("model.relation.noCalls")
            case .implementations: localized("model.relation.noImplementations")
            case .references: localized("model.relation.noReferences")
            }
        }
        return switch (state, direction) {
        case (.unsupported, .callers), (.unsupported, .calls):
            localized("model.relation.unsupportedCalls")
        case (.notApplicable, .callers), (.notApplicable, .calls):
            localized("model.relation.notCallable")
        case (.unsupported, .implementations):
            localized("model.relation.unsupportedImplementations")
        case (.notApplicable, .implementations):
            localized("model.relation.notImplementable")
        case (.unsupported, .references):
            localized("model.relation.unsupportedReferences")
        case (.notApplicable, .references):
            localized("model.relation.notReferenceable")
        case (.legacy, _):
            localized("model.relation.noProvider")
        case (.queried, _):
            nil
        }
    }

    private func preservingPublishedRows(
        _ children: [Node],
        from previousChildren: [Node]?
    ) -> [Node] {
        let previousPublished = (previousChildren ?? []).filter { !Self.edgeRows(of: $0).isEmpty }
        guard !previousPublished.isEmpty else { return children }

        func byKey(_ rows: [Node]) -> [CycleKey: Node] {
            Dictionary(rows.compactMap { row in row.cycleKey.map { ($0, row) } }, uniquingKeysWith: { _, last in last })
        }
        let previousRows = byKey(previousPublished.flatMap(Self.edgeRows))
        let currentRows = byKey(children.flatMap(Self.edgeRows))
        // Duplicate keys are legitimate (two call sites to one callee), but
        // an old row survives only while the new batch still has a row for it.
        var remaining: [CycleKey: Int] = [:]
        var topLevelKeys: Set<CycleKey> = []
        var groupKeys: [Node.CandidateGroup?: Set<CycleKey>] = [:]
        for child in children {
            let keys = Self.edgeRows(of: child).compactMap(\.cycleKey)
            for key in keys { remaining[key, default: 0] += 1 }
            if child.kind == .group {
                groupKeys[child.candidateGroup, default: []].formUnion(keys)
            } else {
                topLevelKeys.formUnion(keys)
            }
        }

        var consumed: Set<CycleKey> = []
        func keep(_ row: Node, ifIn keys: Set<CycleKey>, under parent: Node?) -> Bool {
            guard let key = row.cycleKey, keys.contains(key), remaining[key, default: 0] > 0,
                  let current = currentRows[key],
                  let parent = parent ?? current.parent
            else { return false }
            remaining[key, default: 0] -= 1
            consumed.insert(key)
            updatePublishedRow(row, from: current, parent: parent)
            return true
        }
        func recount(_ group: Node) {
            guard let kind = group.candidateGroup else { return }
            group.title = kind.title(count: group.children?.count ?? 0)
        }
        var result: [Node] = []
        for item in previousPublished {
            if item.kind == .edge {
                if keep(item, ifIn: topLevelKeys, under: item.parent) { result.append(item) }
                continue
            }
            item.children = item.children?.filter {
                keep($0, ifIn: groupKeys[item.candidateGroup] ?? [], under: item)
            }
            item.isExpandable = item.children?.isEmpty == false
            recount(item)
            if item.isExpandable { result.append(item) }
        }

        let isFinalBatch = children.contains { $0.kind == .loading } == false
        for child in children {
            switch child.kind {
            case .edge:
                guard let key = child.cycleKey, consumed.insert(key).inserted else { continue }
                if let old = previousRows[key], let parent = child.parent ?? old.parent {
                    updatePublishedRow(old, from: child, parent: parent)
                    result.append(old)
                } else {
                    result.append(child)
                }
            case .group:
                let fresh = (child.children ?? []).filter { row in
                    row.cycleKey.map { !consumed.contains($0) } ?? true
                }
                let rows = fresh.map { row in
                    guard let key = row.cycleKey, let old = previousRows[key],
                          consumed.insert(key).inserted
                    else { return row }
                    updatePublishedRow(old, from: row, parent: child)
                    return old
                }
                child.children = rows
                guard !rows.isEmpty else { continue }
                if let existing = result.first(where: {
                    $0.kind == .group && $0.candidateGroup == child.candidateGroup
                }) {
                    existing.children?.append(contentsOf: rows)
                    existing.children?.forEach { $0.parent = existing }
                    recount(existing)
                } else {
                    result.append(child)
                }
                consumed.formUnion(rows.compactMap(\.cycleKey))
            default:
                if isFinalBatch { result.append(child) }
            }
        }
        if !isFinalBatch { result.append(Self.loadingNode(under: previousPublished[0].parent)) }
        return result
    }

    /// The relation rows `node` stands for: itself, or the ones in its group.
    private nonisolated static func edgeRows(of node: Node) -> [Node] {
        node.kind == .group ? node.children?.filter { $0.kind == .edge } ?? [] : node.kind == .edge ? [node] : []
    }

    private func reusingPublishedRows(
        _ children: [Node],
        from previous: [Node],
        parent: Node
    ) -> [Node] {
        // Rows sharing a key queue up in order; each old node is reused once.
        var previousRows = Dictionary(
            grouping: previous.flatMap { $0.kind == .group ? $0.children ?? [] : [$0] },
            by: \.cycleKey
        )
        func takePrevious(_ row: Node) -> Node? {
            guard let key = row.cycleKey, previousRows[key]?.isEmpty == false else { return nil }
            return previousRows[key]?.removeFirst()
        }
        let previousGroups = Dictionary(
            previous.filter { $0.kind == .group }.map {
                ($0.candidateGroup, $0)
            },
            uniquingKeysWith: { first, _ in first }
        )
        return children.map { child in
            if child.kind == .edge, let old = takePrevious(child) {
                updatePublishedRow(old, from: child, parent: parent)
                return old
            }
            guard child.kind == .group else { return child }
            let group = previousGroups[child.candidateGroup] ?? child
            group.title = child.title
            group.isExpandable = child.isExpandable
            group.parent = parent
            group.children = child.children?.map { row in
                guard let old = takePrevious(row) else { return row }
                updatePublishedRow(old, from: row, parent: group)
                return old
            }
            group.children?.forEach { $0.parent = group }
            return group
        }
    }

    private func updatePublishedRow(
        _ previous: Node,
        from current: Node,
        parent: Node
    ) {
        let loadedChildren = previous.isExpandable
            && previous.children?.isEmpty == false
        previous.title = current.title
        previous.subtitle = current.subtitle
        previous.badge = current.badge
        previous.dispatchLabel = current.dispatchLabel
        previous.modifiers = current.modifiers
        previous.target = current.target
        previous.line = current.line
        previous.symbol = current.symbol
        previous.expansionIdentity = current.expansionIdentity
        previous.queryTarget = current.queryTarget
        previous.isExpandable = current.isExpandable
        previous.parent = parent
        previous.loadedEdge = current.loadedEdge
        if previous.explanationID != nil {
            onExplanationChange(previous)
        }
        if !loadedChildren {
            previous.children = current.children
        }
    }

    private func makeRows(
        _ edges: [LoadedEdge],
        under parent: Node,
        direction: Direction
    ) -> [Node] {
        edges.map { edge in
            let identity: Node.ExpansionIdentity? = if let item = edge.exactItem {
                .exact(item)
            } else if let symbol = edge.symbol {
                .engine(symbol)
            } else {
                nil
            }
            let cycleKey = Self.relationKey(edge)
            var expandable = (direction == .calls || direction == .callers)
                && identity != nil && edge.certainty != .unresolved && !edge.isCorrectedCandidate
            var ancestor: Node? = parent
            while let current = ancestor, expandable {
                if current.cycleKey == cycleKey || (edge.symbol != nil && current.symbol == edge.symbol) {
                    expandable = false
                }
                ancestor = current.parent
            }
            let badge: String? = switch edge.certainty {
            case .exact: localized("model.relation.verified")
            case .unresolved: localized("model.relation.unresolved")
            case .strong, .probable, .possible: localized("model.relation.inferred")
            }
            // Only Rust implementations are trait dispatch; elsewhere the
            // "Implementations" tab already says what the row is.
            let dispatchLabel = edge.certainty == .unresolved
                || direction == .implementations
                    && session?.analysisProfile.language != .rust
                ? nil
                : resolutionDispatchLabel(edge.dispatch)
            var modifiers: [String] = []
            if edge.certainty == .unresolved, edge.exactOrigin != nil {
                modifiers.append(localized("model.relation.external"))
            }
            if direction == .calls,
               edge.certainty == .probable || edge.certainty == .possible,
               !edge.evidence.isEmpty,
               edge.evidence.allSatisfy({
                   if case .methodNameOnly = $0 { return true }
                   return false
               })
            {
                modifiers.append(localized("model.relation.nameOnly"))
            }
            if edge.exactOrigin != nil,
               edge.identity.path.hasPrefix("/")
            {
                modifiers.append(localized("model.relation.dependency"))
            }
            if case .corroborated = edge.explanation?.primaryTrace {
                modifiers.append(localized("model.relation.heuristic"))
            }
            let correctedCount = edge.explanation?.correctedCandidateCount ?? 0
            if edge.certainty == .exact, correctedCount > 0 {
                modifiers.append(localizedFormat("model.relation.correctedCount", correctedCount))
            }
            if edge.isCorrectedCandidate {
                modifiers.append(localized("model.relation.corrected"))
            }
            if !edge.callSites.isEmpty {
                modifiers.append(localizedFormat("model.relation.callSites", edge.callSites.count))
            }
            let subtitle = ([dispatchLabel] + modifiers).compactMap { $0 }
                .joined(separator: " · ")
            return Node(
                kind: .edge,
                title: edge.title,
                subtitle: subtitle,
                badge: badge,
                dispatchLabel: dispatchLabel,
                modifiers: modifiers,
                target: (edge.path, edge.byteOffset),
                line: edge.line,
                children: expandable ? nil : [],
                isExpandable: expandable,
                parent: parent,
                symbol: edge.symbol,
                representsLocation: direction == .references,
                expansionIdentity: identity,
                queryTarget: edge.identity,
                loadedEdge: edge
            )
        }
    }

    private nonisolated static func cycleKey(path: String, byteOffset: UInt32) -> CycleKey {
        CycleKey(path: normalizedPath(path), byteOffset: Int(byteOffset))
    }

    private nonisolated static func relationKey(_ edge: LoadedEdge) -> CycleKey {
        cycleKey(path: edge.identity.path, byteOffset: edge.identity.byteOffset)
    }

    private nonisolated static func deduplicateExact(
        _ edges: [LoadedEdge]
    ) -> [LoadedEdge] {
        var result: [LoadedEdge] = []
        var indexes: [CycleKey: Int] = [:]
        for edge in edges {
            let key = relationKey(edge)
            guard edge.certainty == .exact, let index = indexes[key] else {
                if edge.certainty == .exact { indexes[key] = result.count }
                result.append(edge)
                continue
            }
            func callSiteKey(_ site: ExactLocation) -> CycleKey {
                CycleKey(path: normalizedPath(site.file), byteOffset: site.byteOffset)
            }
            var existingCallSites = Set(result[index].callSites.map(callSiteKey))
            result[index].callSites += edge.callSites.filter {
                existingCallSites.insert(callSiteKey($0)).inserted
            }
            if result[index].explanation == nil {
                result[index].explanation = edge.explanation
            } else {
                for ref in edge.explanation?.reconciliationRefs ?? []
                    where result[index].explanation?.reconciliationRefs.contains(ref) == false
                {
                    result[index].explanation?.reconciliationRefs.append(ref)
                }
            }
        }
        return result
    }

    private nonisolated static func normalizedPath(_ path: String) -> String {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL.path
        }
        return NSString(string: path).standardizingPath
    }

    private nonisolated static func title(
        of symbol: SymbolOccurrenceID?,
        at location: ExactLocation,
        in session: EngineSession?
    ) -> String {
        if let symbol, let session, let title = symbolTitle(symbol, in: session) { return title }
        return "\(URL(fileURLWithPath: location.file).lastPathComponent):\(location.line)"
    }

    /// The first manifest file per normalized path, built once for a list of
    /// Exact relations instead of one manifest scan per relation.
    private nonisolated static func filesByNormalizedPath(
        in session: EngineSession
    ) -> [String: FileOccurrence] {
        Dictionary(
            session.manifest.files.map {
                (normalizedPath(session.paths.resolve($0.pathID)), $0)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private nonisolated static func symbol(
        at location: ExactLocation,
        in session: EngineSession,
        filesByPath: [String: FileOccurrence]? = nil
    ) -> SymbolOccurrenceID? {
        let wanted = normalizedPath(location.file)
        let file = if let filesByPath {
            filesByPath[wanted]
        } else {
            session.manifest.files.first {
                normalizedPath(session.paths.resolve($0.pathID)) == wanted
            }
        }
        guard let offset = UInt32(exactly: location.byteOffset),
              let file,
              let index = contentIndex(at: file.pathID, in: session),
              let facetIndex = index.symbols.firstIndex(where: {
                  $0.nameRange.lowerBound == offset
                      || $0.nameRange.contains(offset)
              })
        else { return nil }
        return SymbolOccurrenceID(
            snapshotID: session.snapshotID,
            pathID: file.pathID,
            localKind: .declarationFacet,
            localIndex: UInt32(facetIndex)
        )
    }

    private func evidenceNodes(
        _ evidence: [ResolutionEvidence],
        parent: Node
    ) -> [Node] {
        evidence.map {
            Node(
                kind: .evidenceLine,
                title: Self.evidenceLabel($0),
                parent: parent
            )
        }
    }

    private nonisolated static func load(
        session: EngineSession,
        context: QueryContext,
        symbol: SymbolOccurrenceID,
        direction: Direction
    ) async throws -> LoadResult {
        switch direction {
        case .callers:
            let fuzzyTarget = location(for: symbol, in: session)
            let callers = try session.callers(of: symbol, context: context)
            return LoadResult(
                edges: callers.compactMap { caller -> LoadedEdge? in
                    guard let location = location(for: caller.callSite, in: session)
                    else { return nil }
                    let callerSymbol = caller.region.associatedFacetIndex.map {
                        SymbolOccurrenceID(
                            snapshotID: session.snapshotID,
                            pathID: caller.callSite.pathID,
                            localKind: .declarationFacet,
                            localIndex: $0
                        )
                    }
                    var edge = LoadedEdge(
                        title: caller.associatedFacet.map {
                            session.names.resolve($0.nameID)
                        } ?? location.path,
                        symbol: callerSymbol,
                        at: location,
                        candidate: CandidateObservation(
                            target: .occurrence(symbol),
                            certainty: caller.certainty,
                            dispatch: caller.dispatch,
                            provenance: caller.provenance,
                            completeness: caller.completeness,
                            evidence: caller.evidence
                        )
                    )
                    edge.exactQuery = (location.path, location.byteOffset, location.line)
                    edge.fuzzyTarget = fuzzyTarget.map { ($0.path, $0.byteOffset) }
                    edge.identityTarget = callerSymbol
                        .flatMap { Self.location(for: $0, in: session) }
                        .map { ($0.path, $0.byteOffset) }
                    return edge
                },
                isTruncated: callers.contains { isTruncated($0.completeness) }
            )

        case .calls:
            let result = try session.outgoingCalls(from: symbol, context: context)
            var edges: [LoadedEdge] = []
            for outgoing in result.calls {
                let callSite = location(for: outgoing.callSite, in: session)
                let rows = outgoing.candidates.compactMap { candidate -> LoadedEdge? in
                    guard let location = location(for: candidate.target, in: session) else { return nil }
                    var edge = LoadedEdge(
                        title: outgoing.calleeName,
                        symbol: candidate.target.localKind == .binding ? nil : candidate.target,
                        at: location,
                        candidate: CandidateObservation(candidate)
                    )
                    edge.exactQuery = callSite.map { ($0.path, $0.byteOffset, $0.line) }
                    edge.fuzzyTarget = (location.path, location.byteOffset)
                    return edge
                }
                edges += rows
                if rows.isEmpty, let callSite {
                    let hintKind: UnresolvedSymbolHintKind = switch
                        outgoing.call.syntacticKind
                    {
                    case .methodCall: .member
                    case .qualifiedCall: .qualified
                    default: .unqualified
                    }
                    edges.append(LoadedEdge(
                        title: outgoing.calleeName,
                        symbol: nil,
                        at: callSite,
                        candidate: CandidateObservation(
                            target: .unresolved(UnresolvedSymbolRef(
                                nameID: outgoing.call.nameID,
                                hintKind: hintKind
                            )),
                            certainty: .unresolved,
                            dispatch: .direct,
                            provenance: .fuzzyResolver,
                            completeness: result.completeness,
                            evidence: []
                        )
                    ))
                }
            }
            return LoadResult(
                edges: edges,
                isTruncated: isTruncated(result.completeness)
            )

        case .implementations:
            guard let (index, facet) = facet(for: symbol, in: session) else {
                return LoadResult(edges: [], isTruncated: false)
            }
            func candidateEdges(_ candidates: [ResolutionCandidate]) -> [LoadedEdge] {
                candidates.compactMap { candidate in
                    guard let location = location(for: candidate.target, in: session) else { return nil }
                    return LoadedEdge(
                        title: symbolTitle(candidate.target, in: session) ?? location.path,
                        symbol: candidate.target,
                        at: location,
                        candidate: CandidateObservation(candidate)
                    )
                }
            }
            let subtypes = candidateEdges(try session.subtypes(of: symbol, context: context))
            if facet.kind != .rustTrait, facet.kind != .rustMethod {
                return LoadResult(edges: subtypes, isTruncated: false)
            }
            if facet.kind == .rustTrait {
                let results = try session.implementations(
                    ofTrait: session.names.resolve(facet.nameID),
                    context: context
                )
                return LoadResult(
                    edges: results.compactMap { implementation in
                        guard let location = location(
                            for: implementation.implementation,
                            in: session
                        ) else { return nil }
                        return LoadedEdge(
                            title: implementation.typeName,
                            symbol: implementation.implementation,
                            at: location,
                            candidate: CandidateObservation(
                                target: .occurrence(implementation.implementation),
                                certainty: implementation.certainty,
                                dispatch: .traitDispatch,
                                provenance: .languageProof,
                                completeness: .complete,
                                evidence: implementation.traitDefinitions.flatMap(\.evidence)
                            )
                        )
                    } + subtypes,
                    isTruncated: false
                )
            }
            guard isTraitMethod(facet, in: index) else { return LoadResult(edges: [], isTruncated: false) }
            return LoadResult(
                edges: candidateEdges(try session.overrides(
                    ofTraitMethod: symbol,
                    context: context
                )),
                isTruncated: false
            )
        case .references:
            guard let (_, facet) = facet(for: symbol, in: session) else {
                return LoadResult(edges: [], isTruncated: false)
            }
            let stream = try session.searchReferences(
                ContentSearchQuery(
                    pattern: session.names.resolve(facet.nameID),
                    caseSensitive: true
                ),
                excludingPathID: symbol.pathID,
                excludingRange: facet.nameRange,
                context: context
            )
            var edges: [LoadedEdge] = []
            var isTruncated = false
            for try await batch in stream {
                try Task.checkCancellation()
                isTruncated = isTruncated || batch.completeness == .truncated
                for (pathID, matches) in batch.matchesByPath {
                    let path = session.paths.resolve(pathID)
                    edges += matches.map {
                        LoadedEdge(
                            title: "\(URL(fileURLWithPath: path).lastPathComponent):"
                                + "\($0.line):\($0.column)",
                            symbol: nil,
                            at: (path, $0.byteRange.lowerBound, $0.line),
                            candidate: CandidateObservation(
                                target: .unresolved(UnresolvedSymbolRef(
                                    nameID: facet.nameID,
                                    hintKind: .unqualified
                                )),
                                certainty: .possible,
                                dispatch: .direct,
                                provenance: .fuzzyResolver,
                                completeness: batch.completeness,
                                evidence: [.nameOnly(nameID: facet.nameID)]
                            )
                        )
                    }
                }
            }
            edges.sort {
                $0.path == $1.path
                    ? $0.byteOffset < $1.byteOffset
                    : $0.path < $1.path
            }
            return LoadResult(edges: edges, isTruncated: isTruncated)
        }
    }

    private nonisolated static func canExpand(
        _ symbol: SymbolOccurrenceID,
        direction: Direction,
        session: EngineSession
    ) -> Bool {
        guard let (index, facet) = facet(for: symbol, in: session) else { return false }
        return switch direction {
        case .callers, .calls, .references: true
        // Python and TypeScript have no syntactic implementations; the
        // language server answers or reports that it can't.
        case .implementations:
            session.analysisProfile.language != .rust || facet.kind == .rustTrait
                || isTraitMethod(facet, in: index)
        }
    }

    private nonisolated static func isTraitMethod(_ facet: DeclarationFacet, in index: ContentIndex) -> Bool {
        facet.kind == .rustMethod && index.facet(facet.parentFacetIndex)?.kind == .rustTrait
    }

    private nonisolated static func bindingTitle(
        _ binding: BindingRecord,
        in document: ReaderDocument
    ) -> String? {
        let lower = Int(binding.declarationRange.lowerBound)
        let upper = Int(binding.declarationRange.upperBound)
        guard lower >= 0, lower < upper, upper <= document.bytes.count else {
            return nil
        }
        return String(decoding: document.bytes[lower..<upper], as: UTF8.self)
    }

    private nonisolated static func symbolTitle(
        _ symbol: SymbolOccurrenceID,
        in session: EngineSession
    ) -> String? {
        facet(for: symbol, in: session).map {
            session.names.resolve($0.1.nameID)
        }
    }

    private nonisolated static func facet(
        for symbol: SymbolOccurrenceID,
        in session: EngineSession
    ) -> (ContentIndex, DeclarationFacet)? {
        guard symbol.snapshotID == session.snapshotID,
              let index = contentIndex(at: symbol.pathID, in: session),
              let facet = index.facet(for: symbol)
        else { return nil }
        return (index, facet)
    }

    private nonisolated static func location(
        for symbol: SymbolOccurrenceID,
        in session: EngineSession
    ) -> LoadedEdge.Place? {
        guard symbol.snapshotID == session.snapshotID,
              let index = contentIndex(at: symbol.pathID, in: session),
              let offset = index.range(of: symbol)?.lowerBound,
              let line = index.lineTable.lineColumn(at: offset)?.line
        else { return nil }
        return (session.paths.resolve(symbol.pathID), offset, line)
    }

    private nonisolated static func contentIndex(
        at pathID: PathID,
        in session: EngineSession
    ) -> ContentIndex? {
        session.content(at: pathID)?.1
    }

    private nonisolated static func isTruncated(_ completeness: Completeness) -> Bool {
        if case .truncated = completeness { return true }
        return false
    }

    private static func containsTruncatedNode(_ node: Node) -> Bool {
        (node.kind == .truncated && !node.isVerificationStatus)
            || node.children?.contains(where: containsTruncatedNode) == true
    }

    private nonisolated static func evidenceLabel(
        _ evidence: ResolutionEvidence
    ) -> String {
        switch evidence {
        case .sameFile: localized("model.relation.sameFile")
        case .uniqueImport: localized("model.relation.import")
        case .lexicalBinding: localized("model.relation.lexical")
        case .nameOnly: localized("model.relation.nameMatch")
        case .methodNameOnly: localized("model.relation.methodMatch")
        case .receiverType: localized("model.relation.receiverType")
        case .memberBinding: localized("model.relation.member")
        }
    }

    fileprivate struct CycleKey: Hashable {
        let path: String
        let byteOffset: Int
    }
}

extension RelationTreeModel.LoadedEdge {
    typealias Place = (path: String, byteOffset: UInt32, line: UInt32)

    /// A row the static index proposes, before the language server is asked.
    init(title: String, symbol: SymbolOccurrenceID?, at place: Place, candidate: CandidateObservation) {
        self.init(
            title: title,
            certainty: candidate.certainty,
            dispatch: candidate.dispatch,
            symbol: symbol,
            path: place.path,
            byteOffset: place.byteOffset,
            line: place.line,
            evidence: candidate.evidence,
            candidate: candidate
        )
    }
}
