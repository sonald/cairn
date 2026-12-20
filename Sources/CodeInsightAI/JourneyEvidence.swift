#if os(macOS)
import Foundation

// A search hit or a planner hypothesis never confers citation rights.
// Reopen only bounded ranges via the same read tool as the interactive run.
func journeyReads(
    in snapshot: AISnapshot, queries: [JourneyQuery], excluding seen: [AIEvidence]
) async throws -> [AITools.Outcome] {
    let ranges = try await journeyRanges(in: snapshot, queries: queries,
                                         excluding: seen.map { ($0.path, $0.startLine, $0.endLine) })
    var results: [AITools.Outcome] = []
    for range in ranges {
        try Task.checkCancellation()
        guard let read = try? AITools.read(range.path, from: range.first, to: range.last,
                                          step: -(seen.count + results.count + 1), in: snapshot),
              read.evidence.first?.readContentID != nil else { continue }
        results.append(read)
    }
    return results
}

func journeyGapReads(
    in snapshot: AISnapshot, queries: [JourneyQuery], initial: [AITools.Outcome]
) async throws -> [AITools.Outcome] {
    let source = snapshot.forJourney()
    let seen = initial.flatMap(\.evidence).filter { $0.readContentID != nil }
    guard !seen.isEmpty else { return [] }
    let ranges = try await journeyGapRanges(in: source, queries: queries, seen: seen)
    var results: [AITools.Outcome] = []
    var remaining = 12 * 1024
    for range in ranges.prefix(8) {
        try Task.checkCancellation()
        guard let read = try? AITools.read(range.path, from: range.first, to: range.last,
                                          step: -(seen.count + results.count + 1), in: source),
              let item = read.evidence.first, let id = item.readContentID,
              item.startLine == range.first, item.endLine == range.last,
              !seen.contains(where: { $0.path == item.path && $0.readContentID != id }),
              read.output.utf8.count + 1 <= remaining else { continue }
        remaining -= read.output.utf8.count + 1
        results.append(read)
    }
    try Task.checkCancellation()
    return results
}

// Supplement missing search goals, plus identifiers discovered by the
// retriever in the actual first-pass source.
func missingJourneyQueries(_ plan: [JourneyQuery], _ reads: [AITools.Outcome]) -> [JourneyQuery] {
    let text = reads.map(\.output).joined(separator: "\n")
    return plan.filter { query in
        !query.terms.contains { text.localizedCaseInsensitiveContains($0) }
    }
}

func journeySupportInputs(_ route: Journey, in snapshot: AISnapshot) async throws
    -> (pairs: [(claim: String, evidence: String)], excerpts: [String]) {
    var excerpts = [String]()
    for step in route.steps {
        try Task.checkCancellation()
        let read = try AITools.read(step.path, from: step.startLine, to: step.endLine, step: 0, in: snapshot)
        guard let evidence = read.evidence.first, evidence.readContentID == route.contentIDs[step.path],
              evidence.startLine == step.startLine, evidence.endLine == step.endLine else {
            throw AIToolError("stale")
        }
        // Exclude surrounding symbol hints and tool navigation instructions.
        let body = read.output.split(separator: "\n", omittingEmptySubsequences: false)
            .dropFirst().prefix(step.endLine - step.startLine + 1).joined(separator: "\n")
        excerpts.append(step.path + "\n" + body)
    }
    var pairs: [(String, String)] = []
    for (i, step) in route.steps.enumerated() {
        pairs.append((step.title + "\n" + step.explanation, excerpts[i]))
        let context = i + 1 < excerpts.count ? excerpts[i] + "\n" + excerpts[i+1] : excerpts.joined(separator: "\n")
        pairs.append((step.connection, context))
    }
    return (pairs, excerpts)
}

func journeyRepairQueries(_ route: Journey, indices: [Int]) -> [JourneyQuery] {
    indices.prefix(7).map { i in
        let step = route.steps[i]
        let claim = step.title + " " + step.explanation + " " + step.connection
        let terms = claim.matches(of: #/[A-Za-z_][A-Za-z_0-9]{3,}/#).map { String($0.output) }
        return JourneyQuery(claim: claim, terms: Array(terms.prefix(4)))
    }
}

func rereadJourneyWindows(_ previous: [AIEvidence], in snapshot: AISnapshot) async throws -> [AITools.Outcome] {
    var captured: [AITools.Outcome] = []
    var remaining = 32_768
    for item in previous.prefix(20) {
        try Task.checkCancellation()
        guard let expected = item.readContentID else { continue }
        let read = try AITools.read(item.path, from: item.startLine, to: min(item.startLine + 63, item.endLine),
                                   step: -1 - captured.count, in: snapshot)
        guard read.evidence.first?.readContentID == expected else { throw AIToolError("stale") }
        guard read.output.utf8.count + 1 <= remaining else { continue }
        remaining -= read.output.utf8.count + 1
        captured.append(read)
    }
    return captured
}
#endif
