import CodeInsightCore
import CodeInsightExact
import Foundation

public struct ResolutionExplanationID: Hashable, Sendable {
    public var rawValue: UUID = UUID()
}

public struct RelationQueryContextID: Hashable, Sendable {
    public var rawValue: UUID = UUID()
}

public struct ReconciliationID: Hashable, Sendable {
    public var rawValue: UUID = UUID()
}

public enum ObservedTarget: Sendable {
    case candidate(CandidateEndpoint)
    case verification(ExactTarget)
}

public struct VerificationObservation: Sendable {
    public let target: ExactTarget
    public let attribution: ExactAttribution
    public let origin: ExactOrigin
}

public enum RelationQueryObservation: Sendable {
    case completed(
        attribution: ExactAttribution,
        origin: ExactOrigin,
        exhaustiveness: QueryExhaustiveness
    )
    case unsupported
    case notApplicable
}

public struct RelationSetObservation: Sendable {
    public let completeness: Completeness
    public let returnedCount: Int
    public var totalCount: Int? = nil
}

public enum ReconciliationRole: Hashable, Sendable {
    case corroborated(candidateIndex: Int, targetIndex: Int)
    case correctedCandidate(candidateIndex: Int)
    case inconclusiveCandidate(candidateIndex: Int)
    case notCorroboratedCandidate(candidateIndex: Int)
    case providerOnly(targetIndex: Int)
}

public struct CallSiteReconciliation: Sendable {
    public var id: ReconciliationID = ReconciliationID()
    public let querySite: SourceLocation
    public let candidates: [CandidateObservation]
    public let providerTargets: [VerificationObservation]
    public let roles: [ReconciliationRole]
}

public struct ReconciliationRef: Hashable, Sendable {
    public let contextID: RelationQueryContextID
    public let reconciliationID: ReconciliationID
    public let role: ReconciliationRole
}

public enum ResolutionTrace: Sendable {
    case candidateOnly(CandidateObservation)
    case verificationOnly(VerificationObservation)
    case corroborated(
        candidate: CandidateObservation,
        verification: VerificationObservation
    )
    case conflict(
        candidate: CandidateObservation,
        reconciliation: ReconciliationRef
    )
}

public enum CandidateRelationQueryState: Sendable {
    case pending
    case completed(RelationSetObservation)
    case failed
}

public enum ExactRelationQueryState: Sendable {
    case notStarted
    case pending
    case completed(RelationQueryObservation)
}

public struct RelationQueryContext: Sendable {
    public var candidateQuery: CandidateRelationQueryState = .pending
    public var exactQuery: ExactRelationQueryState = .notStarted
    public var reconciliations: [ReconciliationID: CallSiteReconciliation] = [:]
}

public struct RelationRowExplanation: Sendable {
    public let primaryTrace: ResolutionTrace
    public let contextID: RelationQueryContextID
    public var reconciliationRefs: [ReconciliationRef] = []

    var correctedCandidateCount: Int {
        reconciliationRefs.count { if case .correctedCandidate = $0.role { true } else { false } }
    }
}

public enum NarrativeClause: Sendable {
    case sourceEvidence([ResolutionEvidence])
    case candidateCompleteness(Completeness)
    case candidateRelationSet(RelationSetObservation)
    case verified(origin: ExactOrigin)
    case corroborated
    case exactNotStarted
    case exactPending
    case notCorroborated(
        exhaustiveness: QueryExhaustiveness,
        origin: ExactOrigin
    )
    case exactUnsupported
    case exactNotApplicable
    case conflict
    case inconclusive
}

public func narrativeClauses(
    for explanation: RelationRowExplanation,
    context: RelationQueryContext
) -> [NarrativeClause] {
    let trace = explanation.primaryTrace
    var clauses: [NarrativeClause] = []
    let candidate: CandidateObservation? = switch trace {
    case .candidateOnly(let candidate), .conflict(let candidate, _), .corroborated(let candidate, _): candidate
    case .verificationOnly: nil
    }
    if let candidate {
        if !candidate.evidence.isEmpty {
            clauses.append(.sourceEvidence(candidate.evidence))
        }
        clauses.append(.candidateCompleteness(candidate.completeness))
        if case .completed(let observation) = context.candidateQuery {
            clauses.append(.candidateRelationSet(observation))
        }
    }

    switch trace {
    case .verificationOnly(let verification):
        clauses.append(.verified(origin: verification.origin))
    case .corroborated(_, let verification):
        clauses.append(.verified(origin: verification.origin))
        clauses.append(.corroborated)
    case .conflict:
        clauses.append(.conflict)
    case .candidateOnly:
        if explanation.reconciliationRefs.contains(where: {
            if case .inconclusiveCandidate = $0.role { return true }
            return false
        }) {
            clauses.append(.inconclusive)
            return clauses
        }
        switch context.exactQuery {
        case .notStarted:
            clauses.append(.exactNotStarted)
        case .pending:
            clauses.append(.exactPending)
        case .completed(.completed(
            _, let origin, let exhaustiveness
        )):
            clauses.append(.notCorroborated(
                exhaustiveness: exhaustiveness,
                origin: origin
            ))
        case .completed(.unsupported):
            clauses.append(.exactUnsupported)
        case .completed(.notApplicable):
            clauses.append(.exactNotApplicable)
        }
    }
    return clauses
}

package func renderLocalized(_ clause: NarrativeClause, language: String? = nil) -> String {
    switch clause {
    case .sourceEvidence(let evidence):
        return evidence.map { item in
            switch item {
            case .lexicalBinding: localized("model.narrative.lexical", language: language)
            case .uniqueImport: localized("model.narrative.import", language: language)
            case .sameFile: localized("model.narrative.sameFile", language: language)
            case .nameOnly: localized("model.narrative.name", language: language)
            case .methodNameOnly: localized("model.narrative.method", language: language)
            case .receiverType: localized("model.narrative.receiver", language: language)
            case .memberBinding: localized("model.narrative.member", language: language)
            }
        }.joined(separator: " ")
    case .candidateCompleteness(let completeness):
        return localizedFormat("model.narrative.completeness", language: language, completenessLabel(completeness, language: language))
    case .candidateRelationSet(let observation):
        let count = observation.returnedCount
        switch observation.completeness {
        case .complete:
            return localizedFormat("model.narrative.completeResults", language: language, count)
        case .partial:
            return localizedFormat("model.narrative.partialResults", language: language, count)
        case .truncated:
            if let total = observation.totalCount {
                return localizedFormat("model.narrative.truncatedTotal", language: language, count, total)
            }
            return localizedFormat("model.narrative.truncatedResults", language: language, count)
        case .unknown:
            return localizedFormat("model.narrative.unknownResults", language: language, count)
        }
    case .verified(let origin):
        return localizedFormat("model.narrative.verified", language: language, originLabel(origin, language: language))
    case .corroborated:
        return localized("model.narrative.corroborated", language: language)
    case .exactNotStarted:
        return localized("model.narrative.notStarted", language: language)
    case .exactPending:
        return localized("model.narrative.pending", language: language)
    case .notCorroborated(let exhaustiveness, let origin):
        return localizedFormat("model.narrative.notCorroborated", language: language, exhaustivenessLabel(exhaustiveness, language: language), originLabel(origin, language: language))
    case .exactUnsupported:
        return localized("model.narrative.unsupported", language: language)
    case .exactNotApplicable:
        return localized("model.narrative.notApplicable", language: language)
    case .conflict:
        return localized("model.narrative.conflict", language: language)
    case .inconclusive:
        return localized("model.narrative.inconclusive", language: language)
    }
}

private func completenessLabel(_ completeness: Completeness, language: String?) -> String {
    switch completeness {
    case .complete: localized("model.narrative.complete", language: language)
    case .partial: localized("model.narrative.partial", language: language)
    case .truncated: localized("model.narrative.truncated", language: language)
    case .unknown: localized("model.narrative.unknown", language: language)
    }
}

private func exhaustivenessLabel(
    _ exhaustiveness: QueryExhaustiveness, language: String?
) -> String {
    switch exhaustiveness {
    case .guaranteed: localized("model.narrative.exhaustive", language: language)
    case .bestEffort: localized("model.narrative.bestEffort", language: language)
    case .unknown: localized("model.narrative.unknownExhaustiveness", language: language)
    }
}

private func originLabel(_ origin: ExactOrigin, language: String?) -> String {
    switch origin {
    case .worktree: localized("model.narrative.worktree", language: language)
    case .materialized(let commitOID): localizedFormat("model.narrative.materialized", language: language, commitOID)
    }
}

public enum MaterializedResolutionTrace: Sendable {
    case candidateOnly(CandidateObservation)
    case verificationOnly(VerificationObservation)
    case corroborated(
        candidate: CandidateObservation,
        verification: VerificationObservation
    )
    case conflict(
        candidate: CandidateObservation,
        reconciliation: CallSiteReconciliation
    )
}

public struct MaterializedResolutionExplanation: Sendable {
    public var trace: MaterializedResolutionTrace
}

public struct ResolutionExplanationSnapshot: Sendable {
    public let explanation: MaterializedResolutionExplanation
    public var capturedAt: Date = Date()
}

@MainActor
public final class ResolutionExplanationStore {
    public private(set) var values: [
        ResolutionExplanationID: MaterializedResolutionExplanation
    ] = [:]

    public init() {}

    public func create(
        _ explanation: MaterializedResolutionExplanation
    ) -> ResolutionExplanationID {
        let id = ResolutionExplanationID()
        values[id] = explanation
        return id
    }

    public func update(
        _ id: ResolutionExplanationID,
        to explanation: MaterializedResolutionExplanation
    ) {
        values[id] = explanation
    }

    public func value(
        for id: ResolutionExplanationID
    ) -> MaterializedResolutionExplanation? {
        values[id]
    }

    public func retain(_ ids: Set<ResolutionExplanationID>) {
        values = values.filter { ids.contains($0.key) }
    }

    public func removeAll() {
        values.removeAll(keepingCapacity: true)
    }
}

public struct NavigationExplanation: Sendable {
    public let explanationID: ResolutionExplanationID
    public let observedAtNavigation: ResolutionExplanationSnapshot
    package var frozenInspectorDisplay: ReadingSetExcerpt.FrozenInspectorDisplay? = nil
    package var readingSetRole: String? = nil
}

public enum TargetComparison: Equatable, Sendable {
    case same
    case different
    case notComparable
}

public struct SourceDestination: Sendable {
    public let file: URL
    public let byteOffset: UInt32?
    public let symbolAnchor: String?
    /// Content identity of the bytes that produced `byteOffset`. Producers of
    /// index-derived positions must supply it so the shared navigation entry
    /// can verify the target content before committing viewport, history, or
    /// Trail changes. Positions produced from the currently displayed
    /// document (outline, in-file find) pass nil.
    public let expectedContentID: ContentID?

    public init(
        file: URL,
        byteOffset: UInt32? = nil,
        symbolAnchor: String? = nil,
        expectedContentID: ContentID? = nil
    ) {
        self.file = file
        self.byteOffset = byteOffset
        self.symbolAnchor = symbolAnchor
        self.expectedContentID = expectedContentID
    }
}

/// The raw value is what a persisted trail edge stores.
public enum NavigationCause: String, Sendable {
    case fileSelection
    case outline
    case relation
    case search
    case historyReplay
    case tabActivation
    case typeDefinition
}

public struct NavigationPolicy: Equatable, Sendable {
    public let blockViewportFollow: Bool
    public let recordInTrail: Bool

    public static let explicitSemantic = NavigationPolicy(
        blockViewportFollow: true,
        recordInTrail: true
    )
    public static let passive = NavigationPolicy(
        blockViewportFollow: false,
        recordInTrail: false
    )
    public static let replay = NavigationPolicy(
        blockViewportFollow: true,
        recordInTrail: false
    )
}

/// The lists that preview each row the arrow keys reach.
public enum BrowsedList: Sendable {
    case files, outline, symbols, searchResults
}

public struct NavigationRequest: Sendable {
    public let destination: SourceDestination
    public let cause: NavigationCause
    public let policy: NavigationPolicy
    public let explanation: NavigationExplanation?
    /// The list the arrow keys are moving through, if any: a run of these in
    /// one list is one step in the history and one node in the Trail.
    public let browsing: BrowsedList?

    public init(
        destination: SourceDestination,
        cause: NavigationCause,
        policy: NavigationPolicy,
        explanation: NavigationExplanation? = nil,
        browsing: BrowsedList? = nil
    ) {
        self.destination = destination
        self.cause = cause
        self.policy = policy
        self.explanation = explanation
        self.browsing = browsing
    }
}

public struct OutlineFollowArbitration: Sendable {
    public var suppressedBy: NavigationCause?

    public init(suppressedBy: NavigationCause? = nil) {
        self.suppressedBy = suppressedBy
    }

    public mutating func apply(_ request: NavigationRequest) {
        suppressedBy = request.policy.blockViewportFollow ? request.cause : nil
    }

    public mutating func didLiveScroll() {
        suppressedBy = nil
    }
}

public struct JumpRecord: Codable, Equatable, Sendable {
    public let path: String
    public let contentID: ContentID?
    public let byteOffset: UInt32
    public let line: UInt32
    public let column: UInt32
    public let symbolAnchor: String?
    public private(set) var snapshotID: SnapshotID?
    /// Full commit SHA, or nil for the worktree.
    public let revision: String?

    /// `snapshotID` is of this run only: a saved jump carries the revision,
    /// and binds again when it is replayed.
    private enum CodingKeys: CodingKey {
        case path, contentID, byteOffset, line, column, symbolAnchor, revision
    }

    public init(
        path: String,
        contentID: ContentID?,
        byteOffset: UInt32,
        line: UInt32,
        column: UInt32,
        symbolAnchor: String?,
        snapshotID: SnapshotID? = nil,
        revision: String? = nil
    ) {
        self.path = path
        self.contentID = contentID
        self.byteOffset = byteOffset
        self.line = line
        self.column = column
        self.symbolAnchor = symbolAnchor
        self.snapshotID = snapshotID
        self.revision = revision
    }
}

public typealias TrailNodeID = UUID

public struct NavigationRecord: Codable, Equatable, Sendable {
    public let jump: JumpRecord
    public let trailNodeID: TrailNodeID?

    public init(jump: JumpRecord, trailNodeID: TrailNodeID? = nil) {
        self.jump = jump
        self.trailNodeID = trailNodeID
    }
}

public struct TrailNode: Codable, Sendable {
    public var id = TrailNodeID()
    public var jump: JumpRecord
}

public struct TrailEdge: Sendable {
    public let from: TrailNodeID
    public let to: TrailNodeID
    public let cause: NavigationCause
    public var observedAtNavigation: ResolutionExplanationSnapshot? = nil
    public var currentExplanationID: ResolutionExplanationID? = nil
    package var frozenInspectorDisplay: ReadingSetExcerpt.FrozenInspectorDisplay? = nil
    package var readingSetRole: String? = nil
}

@MainActor
public final class ReadingTrail {
    public private(set) var nodes: [TrailNodeID: TrailNode] = [:]
    public private(set) var edges: [TrailEdge] = []
    public private(set) var activeNodeID: TrailNodeID?
    /// Insertion order of node IDs: navigation order must survive export,
    /// so the dictionary's unordered keys are never used for it.
    private var nodeOrder: [TrailNodeID] = []

    /// Upper bound shared by the runtime and the on-disk snapshot so a
    /// trail cannot balloon in memory and only "lose" data at restart.
    nonisolated static let nodeLimit = 500

    public init() {}

    @discardableResult
    public func recordNavigation(
        from current: JumpRecord?,
        to destination: JumpRecord,
        cause: NavigationCause = .relation,
        explanation: NavigationExplanation? = nil
    ) -> TrailNodeID {
        let sourceID = activeNodeID ?? current.map { appendNode($0) }
        if let current, let sourceID,
           nodes[sourceID]?.jump.path == current.path,
           nodes[sourceID]?.jump.snapshotID == current.snapshotID
        {
            nodes[sourceID]?.jump = current
        }
        let destinationID = appendNode(destination)
        if let sourceID {
            edges.append(TrailEdge(
                from: sourceID,
                to: destinationID,
                cause: cause,
                observedAtNavigation: explanation?.observedAtNavigation,
                currentExplanationID: explanation?.explanationID,
                frozenInspectorDisplay: explanation?.frozenInspectorDisplay,
                readingSetRole: explanation?.readingSetRole
            ))
        }
        activeNodeID = destinationID
        trimToNodeLimit()
        return destinationID
    }

    /// Browsing a list went on: the visit it started is now at `jump`.
    func moveActiveNode(to jump: JumpRecord) {
        if let activeNodeID { nodes[activeNodeID]?.jump = jump }
    }

    public func restore(_ id: TrailNodeID?) {
        activeNodeID = id.flatMap { nodes[$0] == nil ? nil : $0 }
    }

    public var referencedExplanationIDs: Set<ResolutionExplanationID> {
        Set(edges.compactMap(\.currentExplanationID))
    }

    public func reset() {
        nodes.removeAll(keepingCapacity: true)
        edges.removeAll(keepingCapacity: true)
        nodeOrder.removeAll(keepingCapacity: true)
        activeNodeID = nil
    }

    /// Nodes in navigation insertion order, for persistence.
    public func orderedNodes() -> [TrailNode] {
        nodeOrder.compactMap { nodes[$0] }
    }

    /// Batch restore: rebuilds the graph without synthesizing navigation
    /// events, preserving node identity (UUIDs), edge order, and the
    /// active node. The saved trail is trusted to satisfy the trail
    /// invariants (the session codec validates them on decode).
    package func restore(_ saved: SessionCodec.TrailState) {
        reset()
        for node in saved.nodes.prefix(Self.nodeLimit) {
            guard nodes[node.id] == nil else { continue }
            nodes[node.id] = node
            nodeOrder.append(node.id)
        }
        let known = Set(nodeOrder)
        edges = saved.edges.compactMap { edge in
            guard known.contains(edge.from), known.contains(edge.to),
                  let cause = NavigationCause(rawValue: edge.cause)
            else { return nil }
            return TrailEdge(
                from: edge.from, to: edge.to, cause: cause,
                frozenInspectorDisplay: edge.frozenInspectorDisplay, readingSetRole: edge.readingSetRole
            )
        }
        restore(saved.activeNodeID)
    }

    /// The nodes a trail keeps at its limit: the active node and its
    /// ancestor chain, then the most recent navigation nodes; when the chain
    /// alone exceeds the limit, the nodes nearest the active end survive and
    /// the earliest survivor becomes a truncated root.
    nonisolated static func kept(
        _ order: [TrailNodeID],
        active: TrailNodeID?,
        parent: (TrailNodeID) -> TrailNodeID?
    ) -> Set<TrailNodeID> {
        let known = Set(order)
        guard known.count > nodeLimit else { return known }
        var kept = Set<TrailNodeID>()
        var cursor = active
        while let current = cursor, kept.count < nodeLimit {
            if known.contains(current) { kept.insert(current) }
            cursor = parent(current)
        }
        for id in order.reversed() where kept.count < nodeLimit { kept.insert(id) }
        return kept
    }

    private func trimToNodeLimit() {
        guard nodeOrder.count > Self.nodeLimit else { return }
        let keep = Self.kept(nodeOrder, active: activeNodeID) { id in edges.last { $0.to == id }?.from }
        nodes = nodes.filter { keep.contains($0.key) }
        nodeOrder = nodeOrder.filter { keep.contains($0) }
        edges = edges.filter { keep.contains($0.from) && keep.contains($0.to) }
    }

    private func appendNode(_ jump: JumpRecord) -> TrailNodeID {
        let node = TrailNode(jump: jump)
        nodes[node.id] = node
        nodeOrder.append(node.id)
        return node.id
    }
}

@MainActor
public final class NavigationHistory {
    /// The whole navigation state, as a session saves it.
    public struct State: Codable, Sendable {
        public var records: [NavigationRecord] = []
        /// In 0...records.count.
        public var cursor = 0
        public var forwardRecord: NavigationRecord?
    }

    public private(set) var navigationRecords: [NavigationRecord] = []
    public var records: [JumpRecord] { navigationRecords.map(\.jump) }
    public private(set) var cursor = 0

    nonisolated static let limit = 200
    private var forwardRecord: NavigationRecord?

    public init() {}

    /// The private forward record included, for persistence.
    public func exportState() -> State {
        State(records: navigationRecords, cursor: cursor, forwardRecord: forwardRecord)
    }

    /// Installs records, cursor, and forward record verbatim without
    /// replaying pushes, which would truncate the forward branch or
    /// deduplicate entries.
    public func restore(_ state: State) {
        navigationRecords = state.records.suffix(Self.limit)
        cursor = min(max(state.cursor, 0), navigationRecords.count)
        forwardRecord = state.forwardRecord
    }

    public var canGoBack: Bool {
        cursor > 0
    }

    public var canGoForward: Bool {
        cursor + 1 < records.count
            || (cursor + 1 == records.count && forwardRecord != nil)
    }

    public func push(_ record: JumpRecord) {
        push(NavigationRecord(jump: record))
    }

    public func push(_ record: NavigationRecord) {
        if cursor < records.count {
            navigationRecords.removeSubrange((cursor + 1)..<records.count)
            if records.indices.contains(cursor),
               records[cursor].path == record.jump.path
            {
                navigationRecords[cursor] = record
                forwardRecord = nil
                cursor = records.count
                return
            }
        }
        forwardRecord = nil
        if navigationRecords.last?.jump != record.jump
            || navigationRecords.last?.trailNodeID != record.trailNodeID
        {
            navigationRecords.append(record)
        }
        if records.count > Self.limit {
            navigationRecords.removeFirst(records.count - Self.limit)
        }
        cursor = records.count
    }

    /// `current` is nil when the reader shows no source position (a reading
    /// set): it still goes back, and Forward keeps what it had.
    public func goBack(from current: NavigationRecord?) -> NavigationRecord? {
        guard canGoBack else { return nil }
        if let current, cursor == records.count {
            forwardRecord = current
        }
        cursor -= 1
        return navigationRecords[cursor]
    }

    public func goForward() -> NavigationRecord? {
        guard canGoForward else { return nil }
        if cursor + 1 < records.count {
            cursor += 1
            return navigationRecords[cursor]
        }
        cursor += 1
        return forwardRecord
    }

    public func reset() {
        navigationRecords.removeAll(keepingCapacity: true)
        cursor = 0
        forwardRecord = nil
    }
}
