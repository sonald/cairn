import CodeInsightCore
import Foundation

public struct GoldSetReport: Codable, Sendable {
    public private(set) var total = 0
    public private(set) var defTop1Passed = 0
    public private(set) var defTop1Total = 0
    public private(set) var def5Top5Passed = 0
    public private(set) var def5Top5Total = 0
    public private(set) var noStrongViolations = 0
    public private(set) var unresolvedPassed = 0
    public private(set) var unresolvedTotal = 0
    public private(set) var noResults = 0
    public private(set) var knownFailures = 0
    public private(set) var failures: [String] = []

    public var unexpectedFailures: Int { failures.count }

    /// Counts `assertion`; `evaluate` says how it came out.
    fileprivate mutating func record(
        _ assertion: GoldAssertion, in file: String, _ evaluate: (GoldAssertion) throws -> GoldOutcome
    ) {
        total += 1
        if assertion.knownFailure { knownFailures += 1 }
        let failure: String?
        do {
            let outcome = try evaluate(assertion)
            if outcome.noResult { noResults += 1 }
            if outcome.noStrongViolation { noStrongViolations += 1 }
            let passed = outcome.passed ? 1 : 0
            switch assertion.operation {
            case "def":
                defTop1Total += 1
                defTop1Passed += passed
            case "def5":
                def5Top5Total += 1
                def5Top5Passed += passed
            case "unresolved":
                unresolvedTotal += 1
                unresolvedPassed += passed
            default:
                break
            }
            failure = outcome.passed ? nil : "\(assertion.text), got \(outcome.actual)"
        } catch {
            failure = "\(error)"
        }
        if let failure, !assertion.knownFailure { failures.append("\(file):\(assertion.line): \(failure)") }
    }
}

public func evaluateGoldSet(
    at goldFile: URL,
    corpus: URL,
    persist: Bool = false,
    language: LanguageID = .rust
) throws -> GoldSetReport {
    let assertions = parseAssertions(try String(contentsOf: goldFile, encoding: .utf8))
    guard !assertions.isEmpty else { throw GoldSetError("no assertions in \(goldFile.path)") }
    let indexer = persist ? ProjectIndexer(persistingProjectAt: corpus) : ProjectIndexer()
    let session = try indexer.index(root: corpus, language: language)
    if persist { indexer.flushPersistentWrites() }
    guard session.stats.fileCount > 0 else {
        throw GoldSetError("no \(language) source files in corpus: \(corpus.path)")
    }
    let evaluator = GoldEvaluator(session: session, context: QueryContext(
        snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1
    ))
    var report = GoldSetReport()
    for assertion in assertions {
        report.record(assertion, in: goldFile.lastPathComponent, evaluator.evaluate)
    }
    return report
}

private struct GoldAssertion {
    let line: Int
    let text: String
    let knownFailure: Bool

    /// The operation and what it is asked of; the text alone when it has no second word.
    private var parts: [Substring] { text.split(maxSplits: 1, whereSeparator: \Character.isWhitespace) }
    var operation: String { parts.first.map(String.init) ?? "" }
    var body: String? { parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : nil }
}

private struct GoldOutcome {
    let passed: Bool
    let noResult: Bool
    var noStrongViolation = false
    let actual: String
}

private struct GoldPosition: Hashable, Comparable, CustomStringConvertible {
    let file: String
    let line: UInt32
    let column: UInt32

    init(file: String, line: UInt32, column: UInt32) {
        (self.file, self.line, self.column) = (file, line, column)
    }

    init(_ text: String) throws {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              let line = UInt32(parts[parts.count - 2]), line > 0,
              let column = UInt32(parts[parts.count - 1]), column > 0
        else { throw GoldSetError("invalid position: \(text)") }
        self.init(file: parts.dropLast(2).joined(separator: ":"), line: line, column: column)
    }

    var description: String { "\(file):\(line):\(column)" }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.file, lhs.line, lhs.column) < (rhs.file, rhs.line, rhs.column)
    }
}

private func parseAssertions(_ contents: String) -> [GoldAssertion] {
    var comments: [String] = []
    var result: [GoldAssertion] = []
    for (offset, rawLine) in contents.components(separatedBy: .newlines).enumerated() {
        let line = rawLine.trimmingCharacters(in: .whitespaces)
        if line.isEmpty {
            comments.removeAll()
        } else if line.hasPrefix("#") {
            comments.append(line)
        } else {
            let parts = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { comments.append(String(parts[1])) }
            result.append(GoldAssertion(
                line: offset + 1,
                text: String(parts[0]).trimmingCharacters(in: .whitespaces),
                knownFailure: comments.contains { $0.contains("KNOWN-FAIL:") }
            ))
            comments.removeAll()
        }
    }
    return result
}

private struct GoldSetError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct GoldEvaluator {
    let session: EngineSession
    let context: QueryContext

    func evaluate(_ assertion: GoldAssertion) throws -> GoldOutcome {
        guard let body = assertion.body else { throw GoldSetError("invalid assertion: \(assertion.text)") }
        func sides(of separator: String) throws -> (String, String) {
            guard let range = body.range(of: separator) else { throw GoldSetError("missing \(separator): \(body)") }
            return (
                body[..<range.lowerBound].trimmingCharacters(in: .whitespaces),
                body[range.upperBound...].trimmingCharacters(in: .whitespaces)
            )
        }

        let operation = assertion.operation
        switch operation {
        case "def", "def5", "bind":
            let (source, target) = try sides(of: "->")
            let sourcePosition = try GoldPosition(source), expected = try GoldPosition(target)
            let candidates = try resolve(sourcePosition)
            let actual = try candidates.prefix(operation == "def5" ? 5 : 1).map(position)
            return GoldOutcome(passed: actual.contains(expected), noResult: candidates.isEmpty, actual: "\(actual)")

        case "callers":
            let (target, sources) = try sides(of: "==")
            let definition = try GoldPosition(target)
            let expected = try sources.split(separator: ",").map { try GoldPosition(String($0)) }.sorted()
            let (index, _, offset) = try locate(definition, orElse: "no definition at \(definition)")
            guard let facet = index.symbols.first(where: { $0.nameRange.contains(offset) })
            else { throw GoldSetError("no definition at \(definition)") }
            let callers = try session.callers(of: session.names.resolve(facet.nameID), context: context)
            let actual = try callers.compactMap { caller -> GoldPosition? in
                let site = caller.callSite
                guard site.localKind == .callSite, let index = session.content(at: site.pathID)?.1,
                      index.calls.indices.contains(Int(site.localIndex))
                else { throw GoldSetError("caller location is unavailable") }
                let call = index.calls[Int(site.localIndex)]
                let source = try position(site.pathID, call.range.lowerBound)
                let name = try position(site.pathID, call.nameRange.lowerBound)
                return try resolve(name).contains { try position($0) == definition } ? source : nil
            }.sorted()
            return GoldOutcome(passed: actual == expected, noResult: actual.isEmpty, actual: "\(actual)")

        case "type":
            // `type <position> -> <position>` — the type hop lands on the type
            // definition; `-> primitive <name>` / `-> generic <name>` / `-> none`
            // assert the stay-put outcomes (R8.1).
            let (source, expected) = try sides(of: "->")
            let (_, pathID, offset) = try locate(GoldPosition(source))
            var actual: String, passed: Bool?
            switch try session.typeHop(file: pathID, offset: offset, context: context) {
            case let .targets(candidates, _):
                let positions = try candidates.map(position)
                actual = positions.map(\.description).joined(separator: ",")
                passed = (try? GoldPosition(expected)).map(positions.contains) ?? false
            case let .primitive(name): actual = "primitive \(name)"
            case let .genericUnbounded(name): actual = "generic \(name)"
            case .none: actual = "none"
            }
            return GoldOutcome(
                passed: passed ?? (expected == actual), noResult: actual == "none" && expected != "none", actual: actual
            )

        case "unresolved", "nostrong", "strong":
            let candidates = try resolve(GoldPosition(body))
            let violation = operation == "nostrong" && candidates.contains { $0.certainty > .possible }
            let passed = switch operation {
            case "unresolved": candidates.allSatisfy { $0.certainty == .unresolved }
            case "strong": candidates.first?.certainty == .strong
            default: !violation
            }
            return GoldOutcome(
                passed: passed,
                noResult: candidates.isEmpty,
                noStrongViolation: violation,
                actual: "\(candidates.map(\.certainty))"
            )

        default:
            throw GoldSetError("unknown assertion: \(operation)")
        }
    }

    private func locate(
        _ position: GoldPosition, orElse message: String? = nil
    ) throws -> (index: ContentIndex, pathID: PathID, offset: UInt32) {
        guard let pathID = session.manifest.files.first(where: { session.paths.resolve($0.pathID) == position.file })?.pathID
        else { throw GoldSetError("file is not indexed: \(position.file)") }
        guard let index = session.content(at: pathID)?.1,
              let offset = index.lineTable.byteOffset(line: position.line, column: position.column)
        else { throw GoldSetError(message ?? "source position is outside file: \(position)") }
        return (index, pathID, offset)
    }

    private func resolve(_ source: GoldPosition) throws -> [ResolutionCandidate] {
        let (_, pathID, offset) = try locate(source)
        return try session.resolve(file: pathID, offset: offset, context: context)
    }

    private func position(_ candidate: ResolutionCandidate) throws -> GoldPosition {
        guard let range = session.content(at: candidate.target.pathID)?.1.range(of: candidate.target)
        else { throw GoldSetError("target range is unavailable") }
        return try position(candidate.target.pathID, range.lowerBound)
    }

    private func position(_ pathID: PathID, _ offset: UInt32) throws -> GoldPosition {
        guard let start = session.content(at: pathID)?.1.lineTable.lineColumn(at: offset)
        else { throw GoldSetError("byte offset is outside target") }
        return GoldPosition(file: session.paths.resolve(pathID), line: start.line, column: start.column)
    }
}
