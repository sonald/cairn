import CodeInsightCore
import Foundation

package enum SessionCodec {
    /// Decode failures that callers must handle differently: future
    /// schema versions must be preserved untouched, while invalid data
    /// may be quarantined and re-recorded.
    package enum DecodeError: Error, Equatable {
        case unsupportedSchemaVersion(Int)
        case invalid
    }

    /// What a saved session holds; its properties are the stored fields.
    package struct Snapshot: Codable, Sendable {
        private var schemaVersion = 5
        package let projectRoot: String
        package let languages: [LanguageID]
        package let revision: String?
        package let activeTabOrdinal: Int?
        package let panelPreset: String
        package fileprivate(set) var tabs: [Tab]
        package let navigationHistory: NavigationHistory.State?
        package let readingTrail: TrailState?
        /// R6.3: the lens tracking mode per window; the pin never persists.
        package let contextTracking: String?
        /// Schema 4: names highlighted in fixed colors across the window.
        package var highlights: [HighlightedNames.Entry] { storedHighlights ?? [] }
        private let storedHighlights: [HighlightedNames.Entry]?
        /// Schema 4: the split reference pane, a project-relative file and offset.
        package let referencePane: ReferencePane?
        package var queryHistory: [QueryState] { storedQueryHistory ?? [] }
        private let storedQueryHistory: [QueryState]?
        package let lastQuery: QueryState?

        // An empty list is left out of the file.
        private enum CodingKeys: String, CodingKey {
            case schemaVersion, projectRoot, languages, revision, activeTabOrdinal, panelPreset, tabs
            case navigationHistory, readingTrail, contextTracking, referencePane, lastQuery
            case storedHighlights = "highlights", storedQueryHistory = "queryHistory"
        }

        package init(
            projectRoot: String,
            language: LanguageID = .rust,
            languages: [LanguageID]? = nil,
            revision: String?,
            activeTabOrdinal: Int?,
            panelPreset: String,
            tabs: [Tab],
            navigationHistory: NavigationHistory.State? = nil,
            readingTrail: TrailState? = nil,
            contextTracking: String? = nil,
            highlights: [HighlightedNames.Entry] = [],
            referencePane: ReferencePane? = nil,
            queryHistory: [QueryState] = [],
            lastQuery: QueryState? = nil
        ) {
            self.contextTracking = contextTracking
            storedHighlights = highlights.isEmpty ? nil : highlights
            self.referencePane = referencePane
            storedQueryHistory = queryHistory.isEmpty ? nil : Array(queryHistory.prefix(20))
            self.lastQuery = lastQuery
            self.projectRoot = projectRoot
            self.languages = languages ?? [language]
            self.revision = revision
            self.activeTabOrdinal = activeTabOrdinal
            self.panelPreset = panelPreset
            // A tab without a rank was saved in its rank's order.
            self.tabs = tabs.enumerated().map { ordinal, tab in
                switch tab {
                case .file(var file):
                    file.activationRank = file.activationRank ?? ordinal
                    return .file(file)
                case .readingSet(var readingSet):
                    readingSet.activationRank = readingSet.activationRank ?? ordinal
                    return .readingSet(readingSet)
                }
            }
            self.navigationHistory = navigationHistory
            self.readingTrail = readingTrail
        }

        private enum LegacyKey: CodingKey { case language }

        package init(from decoder: any Decoder) throws {
            let stored = try decoder.container(keyedBy: CodingKeys.self)
            // First, so a newer Cairn's session is kept even when this
            // version cannot decode its other fields.
            let version = try stored.decode(Int.self, forKey: .schemaVersion)
            guard (1...5).contains(version) else { throw DecodeError.unsupportedSchemaVersion(version) }
            func value<Value: Decodable>(_ key: CodingKeys, since introduced: Int = 1) throws -> Value? {
                version < introduced ? nil : try stored.decodeIfPresent(Value.self, forKey: key)
            }
            let single = try decoder.container(keyedBy: LegacyKey.self)
                .decodeIfPresent(LanguageID.self, forKey: .language)
            let several: [LanguageID]? = try value(.languages)
            guard version == 1 ? several == nil : several != nil && single == nil else { throw CodecError.invalid }
            // A bad edge or dangling reference degrades the navigation
            // blocks instead of failing the whole snapshot.
            let trail = try (value(.readingTrail, since: 3) as TrailState?).map(sanitized)
            let history: NavigationHistory.State? = try value(.navigationHistory, since: 3)
            let pane: ReferencePane? = try value(.referencePane)
            self.init(
                projectRoot: try stored.decode(String.self, forKey: .projectRoot),
                language: single ?? .rust,
                languages: several,
                revision: try value(.revision),
                activeTabOrdinal: try value(.activeTabOrdinal),
                panelPreset: try stored.decode(String.self, forKey: .panelPreset),
                tabs: try stored.decode([Tab].self, forKey: .tabs),
                navigationHistory: history.map {
                    sanitized($0, trailNodeIDs: Set(trail?.nodes.map(\.id) ?? []))
                },
                readingTrail: trail,
                contextTracking: try value(.contextTracking, since: 3),
                // Invalid or duplicate entries degrade to omission.
                highlights: HighlightedNames(restoring: try value(.storedHighlights) ?? []).entries,
                // A bad pane degrades to no split instead of failing the session.
                referencePane: pane.flatMap { (try? validateProjectPath($0.path)) == nil ? nil : $0 },
                queryHistory: (try value(.storedQueryHistory) as [QueryState]? ?? []).filter { $0.text.utf8.count <= 16_384 },
                lastQuery: (try value(.lastQuery) as QueryState?).flatMap { $0.text.utf8.count <= 16_384 ? $0 : nil }
            )
        }
    }

    package enum Tab: Sendable {
        case file(FileTab)
        case readingSet(ReadingSetTab)
    }

    package struct FileTab: Codable, Sendable {
        package let path: String
        package let anchorContentID: ContentID?
        package let scrollAnchor: Anchor?
        package let selectionAnchor: Anchor?
        /// Preview tabs are transient single-visit tabs; at most one may
        /// exist in a snapshot. Missing in v1/v2 data (always false).
        package var isPreview: Bool = false
        /// Relative LRU rank (0 = least recently activated). The runtime
        /// activation clock is never persisted; nil means unknown (v1/v2),
        /// in which case the saved tab order is the rank.
        package var activationRank: Int? = nil
    }

    package struct ReferencePane: Codable, Equatable, Sendable {
        package let path: String
        package let byteOffset: UInt32
    }

    package struct ReadingSetTab: Codable, Sendable {
        package let title: String
        package fileprivate(set) var excerpts: [ReadingSetExcerpt]
        package let scrollOffset: Double?
        package var skippedReasons: [String] = []
        package var collectionID: UUID? = nil
        package var collectionNote: String? = nil
        package var activationRank: Int? = nil
    }

    package struct Anchor: Codable, Sendable {
        package let byteOffset: UInt32
        package let line: UInt32
        package let column: UInt32
        package let symbolAnchor: String?

        package init(
            byteOffset: UInt32,
            line: UInt32,
            column: UInt32,
            symbolAnchor: String?
        ) {
            self.byteOffset = byteOffset
            self.line = line
            self.column = column
            self.symbolAnchor = symbolAnchor
        }
    }

    package struct TrailState: Codable, Sendable {
        package struct Edge: Codable, Sendable {
            package let from: TrailNodeID
            package let to: TrailNodeID
            /// A `NavigationCause`; one this version does not know drops the edge.
            package let cause: String
            /// Evidence frozen at navigation time; restored edges carry
            /// no live explanation reference.
            package fileprivate(set) var frozenInspectorDisplay: ReadingSetExcerpt.FrozenInspectorDisplay?
            package let readingSetRole: String?
        }

        package let nodes: [TrailNode]
        package let edges: [Edge]
        package let activeNodeID: TrailNodeID?
    }

    package static func encode(
        _ snapshot: Snapshot,
        maximumTabCount: Int,
        dependencyAllowed: (String) -> Bool
    ) throws -> Data {
        try validate(
            snapshot,
            maximumTabCount: maximumTabCount,
            dependencyAllowed: dependencyAllowed
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(snapshot)
    }

    package static func decode(
        _ data: Data,
        maximumTabCount: Int,
        dependencyAllowed: (String) -> Bool
    ) throws -> Snapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        var snapshot = try decoder.decode(Snapshot.self, from: data)
        // Validate stored fields before language selection can replace the outer copy.
        try validate(
            snapshot,
            maximumTabCount: maximumTabCount,
            dependencyAllowed: dependencyAllowed
        )
        snapshot.tabs = snapshot.tabs.map { tab in
            guard case .readingSet(var readingSet) = tab else { return tab }
            for index in readingSet.excerpts.indices {
                readingSet.excerpts[index].inspector = readingSet.excerpts[index].inspector.display()
            }
            return .readingSet(readingSet)
        }
        return snapshot
    }

    private static func validate(
        _ snapshot: Snapshot,
        maximumTabCount: Int,
        dependencyAllowed: (String) -> Bool
    ) throws {
        guard maximumTabCount > 0,
              !snapshot.projectRoot.isEmpty,
              snapshot.projectRoot.hasPrefix("/"),
              byteCount(snapshot.projectRoot) <= 4_096,
              !snapshot.languages.isEmpty,
              // Sorted, unique and supported: what detection produces.
              LanguageMode.supported.filter(snapshot.languages.contains) == snapshot.languages,
              snapshot.tabs.count <= maximumTabCount,
              snapshot.activeTabOrdinal.map({ $0 >= 0 }) ?? true,
              PanelPresetModel(rawValue: snapshot.panelPreset) != nil,
              snapshot.revision.map({ byteCount($0) <= 4_096 }) ?? true
        else { throw CodecError.invalid }

        var previewCount = 0
        for tab in snapshot.tabs {
            switch tab {
            case .file(let file):
                try validateFilePath(
                    file.path,
                    dependencyAllowed: dependencyAllowed
                )
                try validateContentID(file.anchorContentID)
                try validateAnchor(file.scrollAnchor)
                try validateAnchor(file.selectionAnchor)
                try validateActivation(file.activationRank)
                if file.isPreview { previewCount += 1 }
            case .readingSet(let readingSet):
                guard byteCount(readingSet.title) <= 4_096,
                      readingSet.excerpts.count <= 50,
                      byteCount(readingSet.collectionNote ?? "") <= 4096,
                      readingSet.scrollOffset.map({ $0.isFinite && $0 >= 0 }) ?? true,
                      readingSet.skippedReasons.allSatisfy({ byteCount($0) <= 4_096 })
                else { throw CodecError.invalid }
                try validateActivation(readingSet.activationRank)
                for excerpt in readingSet.excerpts {
                    try validate(excerpt)
                }
            }
        }
        guard previewCount <= 1 else { throw CodecError.invalid }
    }

    private static func validateActivation(_ rank: Int?) throws {
        guard rank.map({ $0 >= 0 }) ?? true else { throw CodecError.invalid }
    }

    private static func validateFilePath(
        _ path: String,
        dependencyAllowed: (String) -> Bool
    ) throws {
        guard !path.isEmpty, byteCount(path) <= 4_096 else {
            throw CodecError.invalid
        }
        if path.hasPrefix("/") {
            guard dependencyAllowed(path) else { throw CodecError.invalid }
        } else {
            try validateProjectPath(path)
        }
    }

    /// Bounded, loss-tolerant normalization of a decoded trail: unknown
    /// data degrades to less navigation instead of failing the whole
    /// snapshot, per the validation layering contract.
    package static func sanitized(_ trail: TrailState) -> TrailState {
        var knownIDs = Set<TrailNodeID>()
        var nodes: [TrailNode] = []
        for node in trail.nodes where !knownIDs.contains(node.id) {
            guard byteCount(node.jump.path) <= 4_096,
                  node.jump.symbolAnchor.map({ byteCount($0) <= 4_096 }) ?? true,
                  node.jump.revision.map({ byteCount($0) <= 4_096 }) ?? true
            else { continue }
            knownIDs.insert(node.id)
            nodes.append(node)
        }
        var parent: [TrailNodeID: TrailNodeID] = [:]
        var edges: [TrailState.Edge] = []
        for var edge in trail.edges {
            guard knownIDs.contains(edge.from),
                  knownIDs.contains(edge.to),
                  NavigationCause(rawValue: edge.cause) != nil,
                  parent[edge.to] == nil,
                  byteCount(edge.readingSetRole ?? "") <= 4_096,
                  // A new edge must not close a cycle: walking up from `from`
                  // must not reach `to` (each node has at most one parent, so
                  // the walk is linear).
                  !sequence(first: edge.from, next: { parent[$0] }).contains(edge.to)
            else { continue }
            edge.frozenInspectorDisplay = edge.frozenInspectorDisplay.flatMap { stored in
                (try? validate(stored)) == nil ? nil : stored.display()
            }
            parent[edge.to] = edge.from
            edges.append(edge)
        }
        let kept = ReadingTrail.kept(nodes.map(\.id), active: trail.activeNodeID) { parent[$0] }
        return TrailState(
            nodes: nodes.filter { kept.contains($0.id) },
            edges: edges.filter { kept.contains($0.from) && kept.contains($0.to) },
            activeNodeID: trail.activeNodeID.flatMap { kept.contains($0) ? $0 : nil }
        )
    }

    /// Bounded normalization of a decoded history: dangling trail
    /// references are nulled (the jump itself stays navigable), the cursor
    /// is clamped into its legal range, and the record limit keeps the
    /// most recent entries.
    package static func sanitized(
        _ history: NavigationHistory.State,
        trailNodeIDs: Set<TrailNodeID>
    ) -> NavigationHistory.State {
        func sanitized(_ record: NavigationRecord) -> NavigationRecord {
            NavigationRecord(
                jump: record.jump,
                trailNodeID: record.trailNodeID.flatMap { trailNodeIDs.contains($0) ? $0 : nil }
            )
        }
        let records = history.records
            .filter { byteCount($0.jump.path) <= 4_096 }
            .map(sanitized)
        let kept = Array(records.suffix(NavigationHistory.limit))
        let shift = records.count - kept.count
        return NavigationHistory.State(
            records: kept,
            cursor: max(min(max(history.cursor, 0), records.count) - shift, 0),
            forwardRecord: history.forwardRecord.map(sanitized)
        )
    }

    fileprivate static func validateProjectPath(_ path: String) throws {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.hasPrefix("/"),
              !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw CodecError.invalid }
    }

    private static func validateAnchor(_ anchor: Anchor?) throws {
        guard let anchor else { return }
        guard anchor.symbolAnchor.map({ byteCount($0) <= 4_096 }) ?? true
        else { throw CodecError.invalid }
    }

    private static func validate(_ excerpt: ReadingSetExcerpt) throws {
        guard byteCount(excerpt.role) <= 4_096,
              byteCount(excerpt.symbol) <= 4_096,
              byteCount(excerpt.path) <= 4_096,
              byteCount(excerpt.sourceText) <= (excerpt.sourceKind == .aiAnswer ? 65_536 : 16_384),
              excerpt.byteRange.lowerBound <= excerpt.byteRange.upperBound,
              excerpt.caveat.map({ byteCount($0) <= 4_096 }) ?? true,
              excerpt.revision.map({ byteCount($0) <= 4_096 }) ?? true
        else { throw CodecError.invalid }
        switch excerpt.sourceKind {
        case .projectCommit:
            guard excerpt.revision != nil else { throw CodecError.invalid }
            try validateProjectPath(excerpt.path)
        case .worktreeCaptured:
            try validateProjectPath(excerpt.path)
        case .aiAnswer:
            guard excerpt.path.isEmpty, excerpt.revision == nil else { throw CodecError.invalid }
        case .dependencyCaptured:
            guard excerpt.path.hasPrefix("/") else { throw CodecError.invalid }
        }
        try validateContentID(excerpt.contentID)
        try validate(excerpt.inspector)
    }

    private static func validate(
        _ display: ReadingSetExcerpt.FrozenInspectorDisplay
    ) throws {
        guard display.auditRows.count <= 32 else { throw CodecError.invalid }
        let strings = [
            display.nodeTitle,
            display.why,
            display.sourceBody,
            display.verificationTitle,
            display.verificationBody,
            display.correctionBody,
            display.availabilityBody,
            display.environmentBody,
            display.accessibilityValue,
        ] + display.auditRows.flatMap { [$0.label, $0.value] }
        guard strings.reduce(0, { $0 + byteCount($1) }) <= 16_384
        else { throw CodecError.invalid }
        if let localizedDisplays = display.localizedDisplays {
            guard Set(localizedDisplays.keys).isSubset(of: ["en", "zh-Hans"]),
                  localizedDisplays.values.allSatisfy({ $0.localizedDisplays == nil })
            else { throw CodecError.invalid }
            for variant in localizedDisplays.values { try validate(variant) }
        }
    }

    private static func validateContentID(_ contentID: ContentID?) throws {
        guard let contentID else { return }
        guard contentID.algorithm == 1, contentID.bytes.count == 32
        else { throw CodecError.invalid }
    }

    private static func byteCount(_ string: String) -> Int {
        string.utf8.count
    }

    fileprivate enum CodecError: Error {
        case invalid
    }
}

extension SessionCodec.FileTab {
    package init(from decoder: any Decoder) throws {
        let stored = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            path: try stored.decode(String.self, forKey: .path),
            anchorContentID: try stored.decodeIfPresent(ContentID.self, forKey: .anchorContentID),
            scrollAnchor: try stored.decodeIfPresent(SessionCodec.Anchor.self, forKey: .scrollAnchor),
            selectionAnchor: try stored.decodeIfPresent(SessionCodec.Anchor.self, forKey: .selectionAnchor),
            isPreview: try stored.decodeIfPresent(Bool.self, forKey: .isPreview) ?? false,
            activationRank: try stored.decodeIfPresent(Int.self, forKey: .activationRank)
        )
    }
}

/// One flat object: the tab's own fields beside its kind.
extension SessionCodec.Tab: Codable {
    private enum Kind: String, Codable { case file, readingSet }

    private enum Field: CodingKey {
        case kind, path, anchorContentID, scrollAnchor, selectionAnchor, isPreview
        case title, excerpts, scrollOffset, skippedReasons, collectionID, collectionNote
    }

    package init(from decoder: any Decoder) throws {
        let stored = try decoder.container(keyedBy: Field.self)
        let kind = try stored.decode(Kind.self, forKey: .kind)
        let foreign: [Field] = switch kind {
        case .file: [.title, .excerpts, .scrollOffset, .skippedReasons, .collectionID, .collectionNote]
        case .readingSet: [.path, .anchorContentID, .scrollAnchor, .selectionAnchor, .isPreview]
        }
        guard !foreign.contains(where: stored.contains) else { throw SessionCodec.CodecError.invalid }
        self = switch kind {
        case .file: .file(try SessionCodec.FileTab(from: decoder))
        case .readingSet: .readingSet(try SessionCodec.ReadingSetTab(from: decoder))
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: Field.self)
        switch self {
        case .file(let tab):
            try fields.encode(Kind.file, forKey: .kind)
            try tab.encode(to: encoder)
        case .readingSet(let tab):
            try fields.encode(Kind.readingSet, forKey: .kind)
            try tab.encode(to: encoder)
        }
    }
}

extension SessionCodec.TrailState {
    @MainActor
    init(_ trail: ReadingTrail) {
        self.init(
            nodes: trail.orderedNodes(),
            edges: trail.edges.map { edge in
                Edge(
                    from: edge.from, to: edge.to, cause: edge.cause.rawValue,
                    frozenInspectorDisplay: edge.frozenInspectorDisplay, readingSetRole: edge.readingSetRole
                )
            },
            activeNodeID: trail.activeNodeID
        )
    }
}
