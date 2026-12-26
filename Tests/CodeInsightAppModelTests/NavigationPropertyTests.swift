import CodeInsightCore
import Foundation
import Testing
@testable import CodeInsightAppModel

private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Back and Forward as a browser keeps them: two stacks around the place
/// being shown. A place that was left with Back but never recorded is pending.
private struct BrowserHistory {
    var back: [NavigationRecord] = []
    var here: NavigationRecord?
    var forward: [(record: NavigationRecord, isPending: Bool)] = []
    /// Showing something newer than every recorded place.
    var isLive = true

    var recorded: [NavigationRecord] {
        back + (isLive ? [] : [here!]) + forward.filter { !$0.isPending }.map(\.record)
    }

    mutating func push(_ record: NavigationRecord) {
        // A new place on the page being shown replaces it; anything ahead is dropped.
        if !isLive, let here, here.jump.path != record.jump.path { back.append(here) }
        if back.last != record || (!isLive && here?.jump.path == record.jump.path) { back.append(record) }
        back = back.suffix(200)
        here = nil
        forward = []
        isLive = true
    }

    mutating func goBack(from current: NavigationRecord?) -> NavigationRecord? {
        guard let previous = back.popLast() else { return nil }
        if isLive {
            forward = (current ?? here).map { [($0, true)] } ?? []
        } else {
            forward.insert((here!, false), at: 0)
        }
        here = previous
        isLive = false
        return previous
    }

    mutating func goForward() -> NavigationRecord? {
        guard !forward.isEmpty else { return nil }
        back.append(here!)
        let next = forward.removeFirst()
        here = next.record
        isLive = next.isPending
        return next.record
    }
}

@MainActor
@Test
func navigationHistoryMatchesTwoBrowserStacks() {
    let trailNodes: [TrailNodeID?] = [nil, TrailNodeID(), TrailNodeID()]
    for seed in UInt64(0)..<40 {
        var rng = SplitMix64(state: seed)
        // Some runs mostly push, to pass the 200-record limit.
        let pushes = seed.isMultiple(of: 4) ? 12 : 3
        func place(_ rng: inout SplitMix64) -> NavigationRecord {
            NavigationRecord(
                jump: JumpRecord(
                    path: ["a.rs", "b.rs", "c.rs"].randomElement(using: &rng)!,
                    contentID: nil, byteOffset: .random(in: 0...1, using: &rng),
                    line: 1, column: 1, symbolAnchor: nil, snapshotID: nil
                ),
                trailNodeID: trailNodes.randomElement(using: &rng)!
            )
        }
        var history = NavigationHistory()
        var model = BrowserHistory()
        for step in 0..<500 {
            switch Int.random(in: 0..<pushes + 6, using: &rng) {
            case 0, 1, 2:
                let current = Int.random(in: 0..<4, using: &rng) == 0 ? nil : place(&rng)
                #expect(history.goBack(from: current) == model.goBack(from: current), "seed \(seed) step \(step)")
            case 3, 4:
                #expect(history.goForwardRecord() == model.goForward(), "seed \(seed) step \(step)")
            case 5:
                // A relaunch in the middle changes nothing.
                let saved = history.exportState()
                history = NavigationHistory()
                history.restore(records: saved.records, cursor: saved.cursor, forwardRecord: saved.forwardRecord)
            default:
                let record = place(&rng)
                history.push(record)
                model.push(record)
            }
            #expect(history.navigationRecords == model.recorded, "seed \(seed) step \(step)")
            #expect(history.canGoBack == !model.back.isEmpty, "seed \(seed) step \(step)")
            #expect(history.canGoForward == !model.forward.isEmpty, "seed \(seed) step \(step)")
        }
        history.reset()
        #expect(history.records.isEmpty && !history.canGoBack && !history.canGoForward)
    }
}

/// The codec keeps its own list of accepted causes; one missing there would
/// silently drop those trail edges on the next launch.
@Test
func everyNavigationCauseIsAcceptedByTheSessionCodec() throws {
    // Exhaustive on purpose: a new cause fails to compile until it is listed.
    func next(_ cause: NavigationCause) -> NavigationCause? {
        switch cause {
        case .fileSelection: .outline
        case .outline: .relation
        case .relation: .search
        case .search: .historyReplay
        case .historyReplay: .tabActivation
        case .tabActivation: .typeDefinition
        case .typeDefinition: nil
        }
    }
    let nodes = [trailNode(), trailNode()]
    for cause in sequence(first: NavigationCause.fileSelection, next: next) {
        #expect(NavigationCause(persistenceKey: cause.persistenceKey) == cause)
        let restored = try roundTrip(SessionCodec.TrailState(
            nodes: nodes, edges: [trailEdge(nodes[0], nodes[1], cause.persistenceKey)], activeNodeID: nil
        ))
        #expect(restored.edges.map(\.cause) == [cause.persistenceKey])
    }
}

/// Saved trails may be damaged: repeated nodes, unknown ends, loops, two
/// parents. What comes back is a forest that drops no edge it could keep.
@Test
func restoredTrailIsTheLargestForestOfItsSavedEdges() throws {
    for seed in UInt64(0)..<200 {
        var rng = SplitMix64(state: seed)
        let known = (0..<Int.random(in: 1...8, using: &rng)).map { _ in trailNode() }
        let ends = known + [trailNode()]
        let edges = (0..<Int.random(in: 0...16, using: &rng)).map { _ in
            trailEdge(
                ends.randomElement(using: &rng)!, ends.randomElement(using: &rng)!,
                ["relation", "search", "search", "from a newer version"].randomElement(using: &rng)!
            )
        }
        let active = ends.randomElement(using: &rng)!.id
        let restored = try roundTrip(SessionCodec.TrailState(
            nodes: known + known.prefix(2), edges: edges, activeNodeID: active
        ))
        #expect(restored.nodes.map(\.id) == known.map(\.id), "seed \(seed)")
        #expect(restored.activeNodeID == (known.contains { $0.id == active } ? active : nil), "seed \(seed)")

        func key(_ edge: SessionCodec.TrailState.Edge) -> [String] {
            [edge.from.uuidString, edge.to.uuidString, edge.cause]
        }
        var parent: [UUID: UUID] = [:]
        for edge in restored.edges {
            #expect(parent.updateValue(edge.from, forKey: edge.to) == nil, "seed \(seed): two parents")
        }
        func isAtOrAbove(_ node: UUID, _ start: UUID) -> Bool {
            var steps = 0
            var cursor: UUID? = start
            while let current = cursor, steps <= known.count {
                if current == node { return true }
                cursor = parent[current]
                steps += 1
            }
            #expect(steps <= known.count, "seed \(seed): a loop survived")
            return false
        }
        var remaining = restored.edges.map(key)[...]
        for edge in edges {
            if remaining.first == key(edge) {
                remaining = remaining.dropFirst()
                #expect(!isAtOrAbove(edge.to, edge.from), "seed \(seed): a loop survived")
                continue
            }
            let isUsable = edge.cause != "from a newer version"
                && known.contains { $0.id == edge.from } && known.contains { $0.id == edge.to }
                && parent[edge.to] == nil && !isAtOrAbove(edge.to, edge.from)
            #expect(!isUsable, "seed \(seed): dropped \(key(edge))")
        }
        #expect(remaining.isEmpty, "seed \(seed): invented or reordered an edge")
    }
}

private func trailNode() -> SessionCodec.TrailState.Node {
    .init(id: UUID(), jump: SessionCodec.Jump(
        path: "a.rs", contentID: nil, byteOffset: 0, line: 1, column: 1, symbolAnchor: nil, revision: nil
    ))
}

private func trailEdge(
    _ from: SessionCodec.TrailState.Node,
    _ to: SessionCodec.TrailState.Node,
    _ cause: String
) -> SessionCodec.TrailState.Edge {
    .init(from: from.id, to: to.id, cause: cause, frozenInspectorDisplay: nil, readingSetRole: nil)
}

private func roundTrip(_ trail: SessionCodec.TrailState) throws -> SessionCodec.TrailState {
    let data = try SessionCodec.encode(
        SessionCodec.Snapshot(
            projectRoot: "/tmp/project", languages: [.rust], revision: nil, activeTabOrdinal: nil,
            panelPreset: PanelPresetModel.reading.rawValue, tabs: [], readingTrail: trail
        ),
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(data, maximumTabCount: 10, dependencyAllowed: { _ in false })
    return try #require(decoded.readingTrail)
}
