#if os(macOS)
import CodeInsightCore
import CodeInsightEngine
import Foundation

struct JourneyQuery: Codable, Sendable {
    let claim: String
    let terms: [String]
}

// Ranking is speculative. Never turn an SSH cache miss into a per-file
// request. Only AITools.read may promote a selected range to evidence, after
// re-reading the remote file and checking it against the snapshot digest.
private func candidateBytes(_ path: String, in snapshot: AISnapshot) -> [UInt8]? {
    if let remote = snapshot.journeySource as? RemoteSnapshot {
        guard snapshot.contains(path) else { return nil }
        return remote.capturedBytes(path: path)
    }
    return try? snapshot.bytes(of: path)
}

private typealias Location = (path: String, first: Int, last: Int)
private struct Hit: Sendable {
    let goal: Int
    let score: Int
    let location: Location
    let bytes: Int
    let hint: String
    let role: String
}

func journeyRanges(
    in snapshot: AISnapshot, queries: [JourneyQuery],
    excluding: [(path: String, first: Int, last: Int)]
) async throws -> [(path: String, first: Int, last: Int)] {
    var goals = queries.prefix(10).map { query in
        var weights = [String: Int]()
        for raw in query.terms.prefix(8) {
            let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard (2...90).contains(key.utf8.count), !key.contains("\n") else { continue }
            weights[key] = 10 + min(10, key.count)
            // Also resolve a qualified reference to its bare definition.
            for name in key.split(whereSeparator: { ".:() ".contains($0) }) where name.count >= 4 {
                weights[String(name)] = max(8, weights[String(name)] ?? 0)
            }
        }
        return weights
    }
    let supplement = !excluding.isEmpty
    let limit = supplement ? 6 : 16
    if supplement {
        // Follow actual names from the first pass, including helpers not
        // predicted by the planner. These are search keys, never call proofs.
        var calls = [String: Int]()
        for (path, first, last) in excluding.prefix(16) {
            try Task.checkCancellation()
            guard let bytes = candidateBytes(path, in: snapshot.forJourney()) else { continue }
            let starts = LineTable(bytes: bytes).lineStarts
            guard first > 0, first <= last, last <= starts.count else { continue }
            let end = last < starts.count ? Int(starts[last]) : bytes.count
            let source = String(decoding: bytes[Int(starts[first-1])..<end].prefix(3072), as: UTF8.self)
            for m in source.matches(of: #/([a-zA-Z_][a-zA-Z_0-9]{5,64})\s*\(/#) {
                let name = m.1.lowercased()
                calls[name] = min(name.count, 20)
            }
        }
        let sorted = calls.keys.sorted { (-calls[$0]!, $0) < (-calls[$1]!, $1) }
        if !sorted.isEmpty { goals.insert(Dictionary(uniqueKeysWithValues: sorted.prefix(12).map { ($0, calls[$0]!) }), at: 0) }
    }
    let hits = try await searchGoals(goals, in: snapshot, excluding: excluding)
    var budget = supplement ? 10_240 : 28_672
    var picked: [Location] = []
    // First serve every goal; subsequent passes prefer a different role
    // (definition, trigger, test, protocol handler) for the same goal.
    var pools = Dictionary(grouping: hits, by: \.goal)
    var roles = [Int: Set<String>]()
    while picked.count < limit {
        let previous = picked.count
        for goal in goals.indices {
            guard var pool = pools[goal] else { continue }
            pool.removeAll { hit in
                hit.bytes > budget || picked.contains { overlaps(hit.location, $0) }
            }
            guard let best = pool.first else { continue }
            let hit = pool.first {
                $0.score * 2 >= best.score && !(roles[goal]?.contains($0.role) ?? false)
            } ?? best
            picked.append(hit.location)
            roles[goal, default: []].insert(hit.role)
            budget -= hit.bytes
            pools[goal] = pool
            if picked.count >= limit { break }
        }
        if previous == picked.count { break }
    }
    return picked
}

// Only chase gaps anchored in successful first-pass reads. A nearby guard
// or assertion may have no search term in common with its call site.
func journeyGapRanges(
    in snapshot: AISnapshot, queries: [JourneyQuery], seen: [AIEvidence]
) async throws -> [(path: String, first: Int, last: Int)] {
    let previous: [Location] = seen.map { ($0.path, $0.startLine, $0.endLine) }
    var adjacent: [(priority: Int, location: Location)] = []
    var definitions = Set<String>(), calls = Set<String>(), names = Set<String>()
    let declaration = #/\b(?:func|fn|function|def)\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z_0-9]*)/#
    let decision = #/\b(?:guard|if|unless|case|switch|match|return|throw|raise|assert\w*|expect|require|default|config\w*|options?)\b|=>/#
    let grouped = Dictionary(grouping: seen, by: \.path)
    for path in grouped.keys.sorted() {
        try Task.checkCancellation()
        guard let bytes = candidateBytes(path, in: snapshot), bytes.count <= 1_048_576,
              let available = grouped[path], ContentID.sha256(of: bytes) == available.first?.readContentID else { continue }
        let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\n")
        for item in available {
            let start = item.startLine - 1, end = item.endLine - 1
            guard start >= 0, start <= end, end < lines.count else { continue }
            for line in lines[start...end] where line.utf8.count <= 1024 {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), !code.hasPrefix("# ") else { continue }
                let defined = code.firstMatch(of: declaration).map { $0.1.lowercased() }
                if let defined { definitions.insert(defined) }
                for word in code.matches(of: #/[A-Za-z_][A-Za-z_0-9]*/#) { names.insert(word.output.lowercased()) }
                for call in code.matches(of: #/\b([A-Za-z_][A-Za-z_0-9]{4,64})\s*\(/#) {
                    let name = call.1.lowercased()
                    if name != defined { calls.insert(name) }
                }
            }
            // Stop at sibling declarations or an already cited line. Prefer
            // a narrow hole between known ranges over speculative extension.
            for delta in [-1, 1] {
                let edge = delta == -1 ? start : end
                if delta == -1 && lines[start].contains(declaration) { continue }
                var priority = 0, bound = edge, size = 0
                var hasCode = false, continuation = false
                for distance in 1...16 {
                    let i = edge + distance * delta
                    guard lines.indices.contains(i) else { break }
                    if available.contains(where: { $0.startLine <= i + 1 && i + 1 <= $0.endLine }) {
                        if hasCode { priority = 4; bound = i - delta }
                        break
                    }
                    let line = lines[i].trimmingCharacters(in: .whitespacesAndNewlines)
                    let header = line.contains(declaration)
                    if delta == 1 && header { break }
                    if delta == -1 && line == "}" && distance == 1 { break }
                    size += lines[i].utf8.count + 8
                    if size > 1900 { break }
                    if line.isEmpty || line.hasPrefix("//") || line.hasPrefix("# ") { continue }
                    hasCode = true
                    if header || continuation || line.contains(decision) {
                        priority = max(priority, distance <= 5 ? 3 : 2)
                        bound = i
                        continuation = delta == 1 && [",", "(", "&&", "||", "="].contains(where: line.hasSuffix)
                    }
                    if delta == 1 && line == "}" && priority > 0 { bound = i }
                    if header || (delta == 1 && lines[i].hasPrefix("}")) { break }
                }
                guard priority > 0, bound != edge else { continue }
                adjacent.append((priority, (path, min(edge + delta, bound) + 1, max(edge + delta, bound) + 1)))
            }
        }
    }

    // Missing planner terms, plus the other side of a call or definition.
    // Exact tokens avoid e.g. reading every 'reset' for a call to 'set'.
    let wanted = Set(queries.flatMap(\.terms).map { $0.lowercased() }.filter { $0.count >= 4 })
    let ignore: Set<String> = ["assert", "require", "expect", "print", "string", "error", "append", "unwrap", "clone"]
    func weights(_ terms: Set<String>) -> [String: Int] {
        let keys = terms.subtracting(ignore).sorted {
            let a = wanted.contains($0), b = wanted.contains($1)
            if a != b { return a }
            return (-$0.count, $0) < (-$1.count, $1)
        }.prefix(12)
        return Dictionary(uniqueKeysWithValues: keys.map { ($0, wanted.contains($0) ? 20 : 10) })
    }
    let goals = [weights(wanted.subtracting(names)), weights(definitions.subtracting(calls)),
                 weights(calls.subtracting(definitions))]
    let hits = try await searchGoals(goals, in: snapshot, excluding: previous, exact: true)
    var ranges: [Location] = []
    func add(_ location: Location) {
        if !ranges.contains(where: { overlaps($0, location) }) { ranges.append(location) }
    }
    for gap in adjacent.sorted(by: { $0.priority > $1.priority }) where ranges.count < 4 {
        add(gap.location)
    }
    // Reserve space for caller, callee and test evidence when available.
    if let missing = hits.first(where: { $0.goal == 0 }) { add(missing.location) }
    if let caller = hits.first(where: { $0.goal == 1 && ($0.role == "use" || $0.role == "branch") }) {
        add(caller.location)
    }
    if let callee = hits.first(where: { $0.goal == 2 && $0.role == "definition" }) { add(callee.location) }
    if let test = hits.first(where: { $0.role == "test" }) { add(test.location) }
    for hit in hits where ranges.count < 8 && hit.score >= 60 { add(hit.location) }
    for gap in adjacent where ranges.count < 8 { add(gap.location) }
    return ranges
}

func journeyIndexHints(in snapshot: AISnapshot, question: String) async throws -> String {
    let hits = try await searchGoals([journeyTerms(question)], in: snapshot, excluding: [])
    var result = ""
    var counts: [String: Int] = [:]
    for hit in hits {
        let path = hit.location.path
        guard counts[path, default: 0] < 3, result.utf8.count + hit.hint.utf8.count < 4096 else { continue }
        result += hit.hint + "\n"
        counts[path, default: 0] += 1
    }
    return result
}

private func overlaps(_ a: Location, _ b: Location) -> Bool {
    a.path == b.path && a.first <= b.last && b.first <= a.last
}

private func searchGoals(_ goals: [[String: Int]], in snapshot: AISnapshot, excluding: [Location], exact: Bool = false) async throws -> [Hit] {
    let keys = Set(goals.flatMap(\.keys)).filter { (2...90).contains($0.utf8.count) }
    guard !keys.isEmpty else { return [] }
    let pattern = keys.sorted { (-$0.count, $0) < (-$1.count, $1) }.prefix(160)
        .map(NSRegularExpression.escapedPattern).joined(separator: "|")
    let literal = exact ? "(?<![A-Za-z_0-9])(?:\(pattern))(?![A-Za-z_0-9])" : pattern
    let matcher = try NSRegularExpression(pattern: literal, options: .caseInsensitive)
    let source = snapshot.forJourney()
    let ext: Set<String> = ["swift","go","rs","py","js","ts","tsx","jsx","java","kt","h","c","cpp"]
    let paths = Array(source.files.lazy.filter { ext.contains(($0 as NSString).pathExtension.lowercased()) }.prefix(2048))
    let hits = try await withThrowingTaskGroup(of: [Hit].self) { group in
        for lane in 0..<4 {
            group.addTask {
                var result: [Hit] = []
                var budget = 8 * 1024 * 1024
                for i in stride(from: lane, to: paths.count, by: 4) {
                    try Task.checkCancellation()
                    let path = paths[i]
                    guard let bytes = candidateBytes(path, in: source), bytes.count <= min(budget, 1_048_576),
                          !bytes.contains(0), let text = String(bytes: bytes, encoding: .utf8) else { continue }
                    budget -= bytes.count
                    // Scan each file once, grouping the ordered UTF-16 matches
                    // on LF boundaries (the same line numbering as read).
                    let ns = text as NSString
                    var found = [NSRange]()
                    matcher.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { hit, _, stop in
                        if let hit { found.append(hit.range) }
                        if found.count >= 4096 || Task.isCancelled { stop.pointee = true }
                    }
                    guard !found.isEmpty else { continue }
                    let lines = text.components(separatedBy: "\n")
                    var matches: [(Int, Int, Int, String)] = []
                    var pos = 0, cursor = 0
                    for (line, raw) in lines.enumerated() {
                        guard cursor < found.count else { break }
                        if line.isMultiple(of: 256) { try Task.checkCancellation() }
                        pos += raw.utf16.count + 1
                        let start = cursor
                        while cursor < found.count, found[cursor].location < pos { cursor += 1 }
                        guard start < cursor, raw.utf8.count <= 1024 else { continue }
                        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        let tokens = Set(found[start..<cursor].map { ns.substring(with: $0).lowercased() })
                        let role: String
                        if path.lowercased().contains("test") || code.hasPrefix("fn test_") { role = "test" }
                        else if code.contains("func ") || code.contains("fn ") || code.contains("def ") || code.contains("function ") { role = "definition" }
                        else if code.contains("=>") || code.hasPrefix("case ") { role = "branch" }
                        else { role = "use" }
                        let comment = code.hasPrefix("//") || code.hasPrefix("# ") || code.hasPrefix("* ")
                        if exact && comment { continue }
                        for (g, weights) in goals.enumerated() {
                            let score = tokens.reduce(0) { $0 + (weights[$1] ?? 0) }
                            guard score > 0 else { continue }
                            matches.append((g, score * 3 + (role == "definition" ? 6 : role == "branch" ? 3 : 0) - (comment ? 10 : 0), line, role))
                        }
                    }
                    guard !matches.isEmpty else { continue }
                    let index = source.indexed(path)?.index
                    let valid = index.map { $0.key.contentID == ContentID.sha256(of: bytes) } ?? false
                    var fileHits = [Hit]()
                    for (goal, score, line, role) in matches.sorted(by: { $0.1 > $1.1 }) {
                        try Task.checkCancellation()
                        guard fileHits.count < 24 else { break }
                        let n = line + 1
                        if fileHits.contains(where: { $0.goal == goal && ($0.location.first...$0.location.last).contains(n) }) { continue }
                        let span = block(line, lines, index: valid ? index : nil)
                        let loc: Location = (path, span.lowerBound + 1, span.upperBound + 1)
                        guard !excluding.contains(where: { overlaps(loc, $0) }) else { continue }
                        let bytes = lines[span].reduce(path.utf8.count + 160) { $0 + $1.utf8.count + 9 }
                        guard bytes <= 4096 else { continue }
                        // A remote capture may no longer match the server. Do
                        // not send its unverified source text to the planner.
                        let hint = source.journeySource is RemoteSnapshot
                            ? "\(path):\(n)"
                            : "\(path):\(n) \(lines[line].trimmingCharacters(in: .whitespaces).prefix(116))"
                        fileHits.append(Hit(goal: goal, score: score, location: loc, bytes: bytes, hint: hint, role: role))
                    }
                    result += fileHits
                }
                return result
            }
        }
        return try await group.reduce(into: [Hit]()) { $0 += $1 }
    }
    return hits.sorted {
        (-$0.score, $0.location.path, $0.location.first) < (-$1.score, $1.location.path, $1.location.first)
    }
}

private func block(_ hit: Int, _ lines: [String], index: ContentIndex?) -> ClosedRange<Int> {
    if let index, index.lineTable.lineStarts.indices.contains(hit) {
        let start = index.lineTable.lineStarts[hit]
        let end = index.lineTable.lineStarts.indices.contains(hit + 1) ? index.lineTable.lineStarts[hit + 1] : UInt32.max
        let scopes = index.symbols.compactMap { symbol -> ClosedRange<Int>? in
            let r = symbol.range
            guard r.lowerBound < end, start < r.upperBound,
                  let first = index.lineTable.lineColumn(at: r.lowerBound)?.line,
                  let last = index.lineTable.lineColumn(at: r.upperBound - 1)?.line,
                  first < last, last - first < 40 else { return nil }
            return (Int(first)-1)...(Int(last)-1)
        }
        if let scope = scopes.min(by: { $0.count < $1.count }) { return scope }
    }
    // For large functions and unindexed files keep the nearest control
    // block, including its condition and closing brace when available.
    func indent(_ i: Int) -> Int { lines[i].prefix(while: \.isWhitespace).count }
    var first = hit
    while first > 0, hit - first < 8 {
        let line = lines[first].trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasSuffix("{") || line.hasSuffix(":") || lines[first - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
        first -= 1
    }
    var last = hit
    while last + 1 < lines.count, last - first < 32 {
        let next = lines[last + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        if next.isEmpty && (last - hit >= 6 || indent(first) == 0) { break }
        if !next.isEmpty && indent(last + 1) <= indent(first) {
            if next.hasPrefix("func ") || next.hasPrefix("fn ") || next.hasPrefix("def ") { break }
            if next.hasPrefix("}") { last += 1 }
            if last > hit || next.hasPrefix("}") { break }
        }
        last += 1
    }
    return first...last
}
#endif
