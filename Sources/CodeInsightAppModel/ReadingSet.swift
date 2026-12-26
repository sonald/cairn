import CodeInsightCore
import CodeInsightExact
import CodeInsightReaderCore
import Foundation

package enum TabContent: Sendable {
    case file(URL)
    case readingSet(title: String, excerpts: [ReadingSetExcerpt])

    package var fileURL: URL? {
        guard case .file(let file) = self else { return nil }
        return file
    }

    package var title: String {
        switch self {
        case .file(let file): file.lastPathComponent
        case .readingSet(let title, _): title
        }
    }
}

package func makeInspectorDisplay(
    node: RelationTreeModel.Node,
    context: RelationQueryContext,
    correctedTitles: [String],
    readiness: ExactCoordinator.Readiness,
    sourceKind: ReadingSetExcerpt.SourceKind,
    revision: String?,
    contentID: ContentID,
    capturedAt: Date,
    atCapture: Bool = true
) -> ReadingSetExcerpt.FrozenInspectorDisplay? {
    typealias Display = ReadingSetExcerpt.FrozenInspectorDisplay
    guard let explanation = node.explanation else { return nil }
    let clauses = narrativeClauses(for: explanation, context: context)
    let badge: Display.Badge = switch node.certainty {
    case .exact: .verified
    case .unresolved: .unresolved
    default: .inferred
    }
    func display(in language: String?) -> Display {
        func localized(_ key: String) -> String { CodeInsightAppModel.localized(key, language: language) }
        func localizedFormat(_ key: String, _ argument: String) -> String {
            CodeInsightAppModel.localizedFormat(key, language: language, argument)
        }
        func text(isSource: Bool) -> [String] {
            clauses.filter { $0.isSource == isSource }.map { renderLocalized($0, language: language) }
        }
        let source = text(isSource: true), verification = text(isSource: false)
        let why = source.first ?? verification.first ?? localized("model.inspector.noExplanation")
        let provenance = switch sourceKind {
        case .projectCommit:
            revision.map { localizedFormat("model.inspector.projectCommit", $0) } ?? localized("model.inspector.projectCaptured")
        case .worktreeCaptured: localized("model.inspector.worktreeCaptured")
        case .aiAnswer: "AI"
        case .dependencyCaptured: localized("model.inspector.dependencyCaptured")
        }
        func reason(_ text: String) -> String { frozenReadinessReason(text, language: language) }
        let availability = switch (readiness, atCapture) {
        case (.preparing, true): localized("model.inspector.preparingCaptured")
        case (.preparing, false): localized("model.inspector.preparing")
        case (.ready, true): localized("model.inspector.readyCaptured")
        case (.ready, false): localized("model.inspector.ready")
        case (.unavailable(let text), true): localizedFormat("model.inspector.unavailableCaptured", reason(text))
        case (.unavailable(let text), false): localizedFormat("model.inspector.unavailable", reason(text))
        case (.off(let text), true): localizedFormat("model.inspector.offCaptured", reason(text))
        case (.off(let text), false): localizedFormat("model.inspector.off", reason(text))
        }
        let environment = inspectorEnvironment(explanation.primaryTrace, context: context).map { value in
            let trust = switch value.trustMode {
            case .safe: localized("model.inspector.safe")
            case .trusted: localized("model.inspector.trusted")
            }
            let limitations = value.limitations.sorted { $0.rawValue < $1.rawValue }.map {
                switch $0 {
                case .buildScriptsDisabled: localized("model.limitation.buildScripts")
                case .procMacrosDisabled: localized("model.limitation.procMacros")
                case .dependenciesUnavailableOffline: localized("model.limitation.offline")
                case .dependenciesBorrowedFromWorkspace: localized("model.limitation.borrowed")
                }
            }
            return ([trust] + limitations).joined(separator: " · ")
        }
        let isConflict = clauses.contains { if case .conflict = $0 { true } else { false } }
        return Display(
            nodeTitle: node.title,
            badge: badge,
            why: why,
            sourceBody: source.joined(separator: " "),
            verificationTitle: isConflict
                ? localized("model.inspector.conflict") : localized("model.inspector.verification"),
            verificationBody: verification.joined(separator: " "),
            correctionBody: correctedTitles.isEmpty
                ? "" : localizedFormat("model.inspector.replaced", correctedTitles.joined(separator: ", ")),
            availabilityBody: availability,
            environmentBody: !atCapture ? environment ?? ""
                : environment.map { localizedFormat("model.inspector.environmentCaptured", $0) }
                    ?? localized("model.inspector.noEnvironment"),
            auditRows: [
                .init(label: localized("model.inspector.source"), value: provenance),
                .init(label: localized("model.inspector.content"), value: contentID.bytes.prefix(8).hex),
                .init(label: localized("model.inspector.capturedAt"), value: ISO8601DateFormatter().string(from: capturedAt)),
            ],
            accessibilityValue: ([localized("model.relation." + badge.rawValue), why]
                + clauses.map { renderLocalized($0, language: language) }).joined(separator: ", "),
            capturedAt: capturedAt,
            formerCandidateAvailable: node.isCorrectedCandidate
        )
    }
    guard atCapture else { return display(in: nil) }
    let displays = ["en": display(in: "en"), "zh-Hans": display(in: "zh-Hans")]
    var current = displays[modelDisplayLanguage] ?? displays["en"]
    current?.localizedDisplays = displays
    return current
}

private extension NarrativeClause {
    var isSource: Bool {
        switch self {
        case .sourceEvidence, .candidateCompleteness, .candidateRelationSet: true
        default: false
        }
    }
}

private func inspectorEnvironment(
    _ trace: ResolutionTrace,
    context: RelationQueryContext
) -> ExactAnalysisEnvironment? {
    switch trace {
    case .verificationOnly(let observation), .corroborated(_, let observation):
        return observation.attribution.environment
    case .candidateOnly, .conflict:
        guard case .completed(.completed(let value, _, _)) = context.exactQuery else { return nil }
        return value.environment
    }
}

package func makeReadingSetExcerpt(
    role: String,
    symbol: String,
    path: String,
    targetByte: UInt32,
    languageMode: LanguageMode,
    bytes: [UInt8],
    contentID: ContentID,
    revision: String?,
    sourceKind: ReadingSetExcerpt.SourceKind,
    inspector: ReadingSetExcerpt.FrozenInspectorDisplay
) -> ReadingSetExcerpt? {
    guard ContentID.sha256(of: bytes) == contentID,
          let document = try? DocumentLoader(source: { _ in bytes }).load(
              file: URL(fileURLWithPath: path), languageMode: languageMode
          ).document,
          let coordinate = document.lineTable.lineColumn(at: targetByte),
          let frozen = frozenReadingSetSource(
              bytes: bytes,
              targetByte: targetByte,
              enclosingRange: document.outlineFacets.map(\.range).filter { $0.contains(targetByte) }
                  .min { $0.length < $1.length }
          )
    else { return nil }
    return ReadingSetExcerpt(
        role: role,
        symbol: symbol,
        path: path,
        line: coordinate.line,
        column: coordinate.column,
        firstLine: frozen.firstLine,
        byteRange: frozen.byteRange,
        sourceText: frozen.sourceText,
        contentID: contentID,
        revision: revision,
        capturedAt: inspector.capturedAt,
        sourceKind: sourceKind,
        inspector: inspector,
        caveat: inspector.badge == .inferred ? "Name-only match" : nil,
        partialLine: frozen.partialLine
    )
}

package func expandedReadingSetExcerpt(
    _ excerpt: ReadingSetExcerpt,
    bytes: [UInt8]
) -> ReadingSetExcerpt? {
    guard ContentID.sha256(of: bytes) == excerpt.contentID,
          let targetByte = LineTable(bytes: bytes).byteOffset(
              line: excerpt.line,
              column: excerpt.column
          ),
          let frozen = frozenReadingSetSource(
              bytes: bytes,
              targetByte: targetByte,
              previousRange: excerpt.byteRange,
              previousWasPartialLine: excerpt.partialLine
          )
    else { return nil }
    var expanded = excerpt
    expanded.firstLine = frozen.firstLine
    expanded.byteRange = frozen.byteRange
    expanded.sourceText = frozen.sourceText
    expanded.partialLine = frozen.partialLine
    return expanded
}

/// Whole lines around a target, or the part of its line that fits when one
/// line alone is too long.
package typealias FrozenSource = (byteRange: ByteRange, sourceText: String, firstLine: UInt32, partialLine: Bool)

package func frozenReadingSetSource(
    bytes: [UInt8],
    targetByte: UInt32,
    enclosingRange: ByteRange? = nil,
    previousRange: ByteRange? = nil,
    previousWasPartialLine: Bool = false
) -> FrozenSource? {
    let table = LineTable(bytes: bytes)
    guard String(bytes: bytes, encoding: .utf8) != nil, let target = table.line(at: targetByte) else { return nil }
    let lineCount = table.lineStarts.count
    let byteLimit = previousRange == nil ? 8 * 1_024 : 16 * 1_024
    let lineLimit = previousRange == nil ? 80 : 200
    func lines(of range: ByteRange) -> ClosedRange<Int>? {
        guard range.upperBound > 0, let first = table.line(at: range.lowerBound),
              let last = table.line(at: max(range.lowerBound, min(UInt32(bytes.count), range.upperBound) &- 1))
        else { return nil }
        return first...last
    }
    func widened(_ lines: ClosedRange<Int>, by margin: Int) -> ClosedRange<Int> {
        max(1, lines.lowerBound - margin)...min(lineCount, lines.upperBound + margin)
    }

    /// What there is to show, and how much of it this step asks for.
    let whole, wanted: ClosedRange<Int>
    if let previous = previousRange.flatMap(lines) {
        whole = 1...lineCount
        wanted = widened(previous, by: 40)
    } else {
        whole = enclosingRange.flatMap(lines) ?? widened(target...target, by: 20)
        wanted = whole
    }
    let earliest = min(wanted.lowerBound, target)
    var first = max(earliest, target - (lineLimit - 1) / 2)
    var last = min(max(wanted.upperBound, target), first + lineLimit - 1)
    first = max(earliest, last - lineLimit + 1)

    var range: ByteRange {
        ByteRange(
            lowerBound: table.lineStarts[first - 1],
            upperBound: last < lineCount ? table.lineStarts[last] : UInt32(bytes.count)
        )
    }
    /// "…" and a line break take four bytes.
    var isTooLong: Bool {
        Int(range.length) + (first > whole.lowerBound ? 4 : 0) + (last < whole.upperBound ? 4 : 0) > byteLimit
    }
    while !previousWasPartialLine, isTooLong, first < last {
        if target - first > last - target { first += 1 } else { last -= 1 }
    }
    if previousWasPartialLine || isTooLong {
        return partialReadingSetLine(bytes: bytes, table: table, targetByte: Int(targetByte), line: target, byteLimit: byteLimit)
    }
    let source = String(decoding: bytes[Int(range.lowerBound)..<Int(range.upperBound)], as: UTF8.self)
    let suffix = last >= whole.upperBound ? "" : source.hasSuffix("\n") ? "…" : "\n…"
    return (range, (first > whole.lowerBound ? "…\n" : "") + source + suffix, UInt32(first), false)
}

/// As many characters of one line as fit, with the target in their middle.
private func partialReadingSetLine(
    bytes: [UInt8], table: LineTable, targetByte: Int, line: Int, byteLimit: Int
) -> FrozenSource? {
    let start = Int(table.lineStarts[line - 1])
    var end = table.start(ofLine: line + 1).map(Int.init) ?? bytes.count
    if end > start, bytes[end - 1] == 0x0A { end -= 1 }
    if end > start, bytes[end - 1] == 0x0D { end -= 1 }
    guard start < end else { return nil }
    /// Where the character that holds `index` begins.
    func characterStart(_ index: Int) -> Int {
        index == end ? end : (start...index).last { bytes[$0] & 0xC0 != 0x80 } ?? start
    }
    let target = characterStart(min(max(targetByte, start), end - 1))
    let targetEnd = (target + 1..<end).first { bytes[$0] & 0xC0 != 0x80 } ?? end
    // "…" takes three bytes.
    let budget = byteLimit - (target > start ? 3 : 0) - (targetEnd < end ? 3 : 0)
    let lower = characterStart(max(start, target - budget / 2))
    let upper = characterStart(min(end, lower + budget))
    return (
        ByteRange(lowerBound: UInt32(lower), upperBound: UInt32(upper)),
        (lower > start ? "…" : "") + String(decoding: bytes[lower..<upper], as: UTF8.self) + (upper < end ? "…" : ""),
        UInt32(line),
        lower > start || upper < end
    )
}

package struct ReadingSetExcerpt: Codable, Sendable {
    package enum SourceKind: String, Codable, Sendable {
        case projectCommit
        case worktreeCaptured
        case dependencyCaptured
        case aiAnswer
    }

    package static func aiAnswer(question: String, answer: String, capturedAt: Date) -> Self? {
        guard !answer.isEmpty, question.utf8.count <= 4096, answer.utf8.count <= 65_536 else { return nil }
        return Self(
            role: "AI", symbol: question, path: "", line: 0, column: 0, firstLine: 0,
            byteRange: ByteRange(lowerBound: 0, upperBound: 0), sourceText: answer,
            contentID: .sha256(of: Array((question + "\n" + answer).utf8)),
            revision: nil, capturedAt: capturedAt, sourceKind: .aiAnswer,
            inspector: .manual(capturedAt: capturedAt)
        )
    }

    package struct FrozenInspectorDisplay: Codable, Sendable {
        package static func manual(capturedAt: Date) -> Self {
            Self(nodeTitle: "", badge: .unresolved, why: "", sourceBody: "",
                 verificationTitle: "", verificationBody: "", correctionBody: "",
                 availabilityBody: "", environmentBody: "", auditRows: [],
                 accessibilityValue: "", capturedAt: capturedAt, formerCandidateAvailable: false)
        }

        // Leaves contain only frozen text; selecting a language retains both snapshots.
        package var localizedDisplays: [String: FrozenInspectorDisplay]? = nil

        package func display(language: String = modelDisplayLanguage) -> Self {
            guard let localizedDisplays,
                  var selected = localizedDisplays[language] ?? localizedDisplays["en"]
            else { return self }
            selected.localizedDisplays = localizedDisplays
            return selected
        }

        package enum Badge: String, Codable, Sendable {
            case verified, inferred, unresolved

            package var displayText: String {
                switch self {
                case .verified: localized("model.relation.verified")
                case .inferred: localized("model.relation.inferred")
                case .unresolved: localized("model.relation.unresolved")
                }
            }
        }

        package struct AuditRow: Codable, Sendable {
            package let label: String
            package let value: String

            package init(label: String, value: String) {
                self.label = label
                self.value = value
            }
        }

        package let nodeTitle: String
        package let badge: Badge
        package let why: String
        package let sourceBody: String
        package let verificationTitle: String
        package let verificationBody: String
        package let correctionBody: String
        package let availabilityBody: String
        package let environmentBody: String
        package let auditRows: [AuditRow]
        package let accessibilityValue: String
        package let capturedAt: Date
        package let formerCandidateAvailable: Bool

        package init(
            nodeTitle: String,
            badge: Badge,
            why: String,
            sourceBody: String,
            verificationTitle: String,
            verificationBody: String,
            correctionBody: String,
            availabilityBody: String,
            environmentBody: String,
            auditRows: [AuditRow],
            accessibilityValue: String,
            capturedAt: Date,
            formerCandidateAvailable: Bool
        ) {
            self.nodeTitle = nodeTitle
            self.badge = badge
            self.why = why
            self.sourceBody = sourceBody
            self.verificationTitle = verificationTitle
            self.verificationBody = verificationBody
            self.correctionBody = correctionBody
            self.availabilityBody = availabilityBody
            self.environmentBody = environmentBody
            self.auditRows = auditRows
            self.accessibilityValue = accessibilityValue
            self.capturedAt = capturedAt
            self.formerCandidateAvailable = formerCandidateAvailable
        }
    }

    package let role: String
    package let symbol: String
    package let path: String
    package let line: UInt32
    package let column: UInt32
    package fileprivate(set) var firstLine: UInt32
    package fileprivate(set) var byteRange: ByteRange
    package fileprivate(set) var sourceText: String
    package let contentID: ContentID
    package let revision: String?
    package let capturedAt: Date
    package let sourceKind: SourceKind
    package internal(set) var inspector: FrozenInspectorDisplay
    package let caveat: String?
    package fileprivate(set) var partialLine: Bool

    package init(
        role: String,
        symbol: String,
        path: String,
        line: UInt32,
        column: UInt32,
        firstLine: UInt32,
        byteRange: ByteRange,
        sourceText: String,
        contentID: ContentID,
        revision: String?,
        capturedAt: Date,
        sourceKind: SourceKind,
        inspector: FrozenInspectorDisplay,
        caveat: String? = nil,
        partialLine: Bool = false
    ) {
        self.role = role
        self.symbol = symbol
        self.path = path
        self.line = line
        self.column = column
        self.firstLine = firstLine
        self.byteRange = byteRange
        self.sourceText = sourceText
        self.contentID = contentID
        self.revision = revision
        self.capturedAt = capturedAt
        self.sourceKind = sourceKind
        self.inspector = inspector
        self.caveat = caveat
        self.partialLine = partialLine
    }
}

package func readingSetDisplayText(_ stored: String) -> String {
    let keys = [
        "model.app.noEvidence", "model.app.noContentID", "model.app.languageUnsupported",
        "model.app.invalidPath", "model.app.revisionUnavailable", "model.app.worktreeUnavailable",
        "model.app.sourceUnreadable", "model.app.sourceChanged", "model.app.languageUnavailable",
        "model.app.excerptFailed", "model.app.nodeUnavailable", "model.app.trailTarget",
    ]
    if stored == "Name-only match" || stored == "name match only" { return localized("model.inspector.nameOnly") }
    for key in keys where stored == localized(key, language: "en") {
        return localized(key)
    }
    return stored
}

private func frozenReadinessReason(_ reason: String, language: String?) -> String {
    // Only application-owned fixed reasons are translated; tool diagnostics stay verbatim.
    let keys = [
        "model.exact.noProject", "model.exact.pyrightMissing", "model.exact.typescriptMissing",
        "model.exact.goplsMissing",
        "model.exact.rustMissing", "model.exact.terminating", "model.exact.revoking",
        "model.exact.maintenance", "model.exact.sandboxMissing", "model.exact.closed",
        "model.exact.revoked", "model.exact.cacheCleared", "model.exact.profileOutdated",
    ]
    for key in keys where ["en", "zh-Hans"].contains(where: {
        localized(key, language: $0) == reason
    }) {
        return localized(key, language: language)
    }
    for key in ["model.exact.safeDisabled", "model.exact.restartExhausted", "model.exact.restartFailed", "model.exact.unsupportedLanguage"] {
        for sourceLanguage in ["en", "zh-Hans"] {
            let parts = localized(key, language: sourceLanguage).components(separatedBy: "%@")
            guard parts.count == 2, reason.hasPrefix(parts[0]), reason.hasSuffix(parts[1]),
                  reason.count >= parts[0].count + parts[1].count else { continue }
            let detail = String(reason.dropFirst(parts[0].count).dropLast(parts[1].count))
            return localizedFormat(key, language: language, detail)
        }
    }
    return reason
}
