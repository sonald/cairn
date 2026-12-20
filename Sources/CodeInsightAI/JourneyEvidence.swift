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
#endif
