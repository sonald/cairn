#if os(macOS)
import Foundation
import CodeInsightCore
import CodeInsightEngine

func strongJourneyClaim(_ text: String) -> Bool {
    text.lowercased().contains(#/只有|只要|只能|仅当|只会|唯一|仅有|仅限|无论|任何|不管|一定|必定|必然|绝不|从不|从未|永远|始终|总是|保证|一律|所有|全部|不会|不可能|完全|必须|直接导致|\b(?:always|never|only|sole|solely|exclusively|guarantees?|cannot|must|every|all|none|regardless|necessarily)\b/#)
}

// Read possible exceptions to the conclusion first, then unusually strong
// statements elsewhere. These are candidate counterexamples, not verdicts.
func counterexampleReads(for route: Journey, in snapshot: AISnapshot) async throws -> [AITools.Outcome] {
    try Task.checkCancellation()
    guard route.revision == snapshot.revision,
          route.steps.allSatisfy({ $0.startLine > 0 && $0.endLine >= $0.startLine }) else {
        throw AIToolError("stale")
    }
    let source = snapshot.forJourney()
    var results: [AITools.Outcome] = []
    var remaining = 8192
    var attempts = 0, reads = 0
    // The conclusion often follows a test. Also inspect the implementation
    // it summarizes, even if its own description uses no absolute terms.
    let summary = route.steps.last.map { strongJourneyClaim($0.connection) } == true
    for i in route.steps.indices.reversed() {
        try Task.checkCancellation()
        let step = route.steps[i]
        guard summary || i == route.steps.count - 1 ||
              strongJourneyClaim([step.title, step.explanation, step.connection].joined(separator: " ")) else { continue }
        guard attempts < 6, reads < 6, remaining > 0 else { break }
        attempts += 1
        guard let expected = route.contentIDs[step.path] else { throw AIToolError("stale") }
        let bytes = try source.verifiedBytes(of: step.path, expected: expected)
        let table = LineTable(bytes: bytes)
        let count = AITools.lineCount(bytes, table)
        guard step.startLine > 0, step.startLine <= step.endLine, step.endLine <= count else {
            throw AIToolError("stale")
        }
        let index = source.indexed(step.path)?.index
        let scope = index?.key.contentID == expected ? index?.symbols.compactMap { symbol -> ClosedRange<Int>? in
            switch symbol.kind {
            case .rustFn, .rustMethod, .goFunction, .goMethod, .swiftFunction, .typescriptFunction, .pythonFunction:
                break
            default: return nil
            }
            guard let start = table.lineColumn(at: symbol.range.lowerBound),
                  let end = table.lineColumn(at: max(1, symbol.range.upperBound) - 1),
                  start.line <= step.startLine, step.endLine <= end.line else { return nil }
            return Int(start.line)...Int(end.line)
        }.min(by: { $0.count < $1.count }) : nil
        let cited = route.steps.filter { $0.path == step.path }.map { $0.startLine...$0.endLine }
            + results.flatMap(\.evidence).filter { $0.path == step.path }.map { $0.startLine...$0.endLine }
        let ranges = nearbyBranches(step: step, scope: scope, bytes: bytes, table: table, count: count, cited: cited)
        for range in ranges where reads < 6 {
            reads += 1
            try Task.checkCancellation()
            let read = try AITools.read(step.path, from: range.lowerBound, to: range.upperBound,
                                        step: -100 - results.count, in: source)
            guard let item = read.evidence.first, item.readContentID == expected,
                  item.path == step.path, item.startLine == range.lowerBound, item.endLine == range.upperBound
            else { throw AIToolError("stale") }
            guard read.output.utf8.count + 1 <= remaining else { continue }
            results.append(read)
            remaining -= read.output.utf8.count + 1
        }
    }
    try Task.checkCancellation()
    return results
}

private func nearbyBranches(
    step: Journey.Step, scope: ClosedRange<Int>?, bytes: [UInt8], table: LineTable,
    count: Int, cited: [ClosedRange<Int>]
) -> [ClosedRange<Int>] {
    func line(_ n: Int) -> String {
        AITools.text(ofLine: n, bytes, table)
    }
    func indent(_ code: String) -> Int { code.prefix(while: \.isWhitespace).count }
    let declaration = #/\b(?:func|def|fn|function|class|struct|enum|impl)\s+/#
    let branch = #/\b(?:else|elif|except|catch|throw|raise|return|guard|if|match|case|default|finally|break|continue)\b|=>/#
    // With no matching index, only extend inside an identifiable function.
    // Never traverse a sibling declaration or a dedent past its body.
    guard let first = scope?.lowerBound ?? (max(1, step.startLine - 64)...step.startLine).last(where: {
        line($0).contains(#/\b(?:func|def|fn|function)\s+/#)
    }) else { return [] }
    let base = indent(line(first))
    if scope == nil, first < step.startLine {
        // Do not borrow an earlier declaration after its scope has closed.
        for n in (first + 1)...step.startLine {
            let text = line(n)
            if !text.allSatisfy(\.isWhitespace), indent(text) <= base { return [] }
        }
    }
    let last = min(scope?.upperBound ?? count, step.endLine + 14)
    guard first < last else { return [] }
    var ranges: [ClosedRange<Int>] = []
    for direction in [1, -1] {
        let edge = direction == 1 ? step.endLine : step.startLine
        var found: Int?
        for distance in 1...14 {
            let n = edge + distance * direction
            guard n > first, n <= last, !cited.contains(where: { $0.contains(n) }) else { break }
            let raw = line(n)
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if code.isEmpty { continue }
            if code.contains(declaration) || (scope == nil && indent(raw) <= base) { break }
            if code.hasPrefix("//") || code.hasPrefix("# ") { continue }
            if code.contains(branch) || (direction == 1 && found != nil) { found = n }
        }
        if let n = found { ranges.append(min(n, edge + direction)...max(n, edge + direction)) }
    }
    return ranges
}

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
