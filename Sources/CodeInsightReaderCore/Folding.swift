import CodeInsightCore
import Foundation
import TreeSitterKit

package struct FoldID: Hashable, Sendable {
    package let rawValue: UInt32

    package init(rawValue: UInt32) {
        self.rawValue = rawValue
    }
}

package enum FoldKind: UInt8, Sendable {
    case cfgTest = 0
    case container = 1
    case declaration = 2
    case block = 3
    case comment = 4
    case imports = 5
    case attributes = 6
}

package struct FoldSummary: Equatable, Sendable {
    package let hiddenLineCount: Int
    package let memberCounts: [OutlineKind: Int]
    package let itemCount: Int?
    package let leadingText: String?

    package init(
        hiddenLineCount: Int,
        memberCounts: [OutlineKind: Int] = [:],
        itemCount: Int? = nil,
        leadingText: String? = nil
    ) {
        self.hiddenLineCount = hiddenLineCount
        self.memberCounts = memberCounts
        self.itemCount = itemCount
        self.leadingText = leadingText
    }
}

package struct FoldRegion: Equatable, Sendable {
    package let id: FoldID
    package let kind: FoldKind
    package let headerRange: CodeInsightCore.ByteRange
    package let bodyRange: CodeInsightCore.ByteRange
    package let outlineDepth: Int
    package let summary: FoldSummary

    package init(
        id: FoldID,
        kind: FoldKind,
        headerRange: CodeInsightCore.ByteRange,
        bodyRange: CodeInsightCore.ByteRange,
        outlineDepth: Int,
        summary: FoldSummary
    ) {
        self.id = id
        self.kind = kind
        self.headerRange = headerRange
        self.bodyRange = bodyRange
        self.outlineDepth = outlineDepth
        self.summary = summary
    }
}

internal struct FoldCandidate: Equatable, Sendable {
    internal let kind: FoldKind
    internal let headerRange: CodeInsightCore.ByteRange
    internal let bodyRange: CodeInsightCore.ByteRange
    internal let outlineDepth: Int
    internal let summary: FoldSummary
}

internal struct FoldCandidateAccumulator {
    let bytes: [UInt8]
    private var candidates: [FoldCandidate] = []

    init(bytes: [UInt8]) { self.bytes = bytes }

    /// The folds a Rust node opens.
    internal mutating func visit(node: Node, foldDepth: Int) {
        appendStructuralCandidate(node: node, foldDepth: foldDepth)
        appendSiblingRunCandidates(parent: node, foldDepth: foldDepth)
    }

    /// `headerOwner` is the declaration with its decorators.
    internal mutating func visitPython(node: Node, foldDepth: Int, headerOwner: Node? = nil) {
        let kind: FoldKind? = switch node.kind {
        case "function_definition": .declaration
        case "class_definition": .container
        case "if_statement", "for_statement", "while_statement", "try_statement",
             "with_statement", "match_statement", "case_clause",
             "elif_clause", "else_clause", "except_clause", "finally_clause": .block
        default: nil
        }
        if let kind, let body = node.namedChildren.first(where: { $0.kind == "block" }) {
            let start = (headerOwner ?? node).byteRange.lowerBound
            if start < body.byteRange.lowerBound {
                append(
                    kind, from: start, split: body.byteRange.lowerBound, to: body.byteRange.upperBound,
                    foldDepth: foldDepth
                )
            }
        }
        let children = node.namedChildren
        appendRuns(in: children, of: ["import_statement", "import_from_statement"], kind: .imports, foldDepth: foldDepth)
        appendRuns(in: children, of: ["comment"], kind: .comment, foldDepth: foldDepth)
    }

    internal func resolve(
        outlineFacets: [OutlineFacet],
        observer: (@Sendable (Double, Int, Int) -> Void)? = nil
    ) -> [FoldRegion] {
        let summarized = candidates.map { candidate in
            guard candidate.kind == .container || candidate.kind == .cfgTest else {
                return candidate
            }
            // Members are the shallowest facets in the body: fold depth also
            // counts enclosing functions, which outline depth does not.
            let inside = outlineFacets.filter {
                candidate.bodyRange.lowerBound <= $0.range.lowerBound
                    && $0.range.upperBound <= candidate.bodyRange.upperBound
            }
            let memberDepth = inside.map(\.depth).min()
            var counts: [OutlineKind: Int] = [:]
            for facet in inside where facet.depth == memberDepth {
                counts[facet.kind, default: 0] += 1
            }
            return FoldCandidate(
                kind: candidate.kind,
                headerRange: candidate.headerRange,
                bodyRange: candidate.bodyRange,
                outlineDepth: candidate.outlineDepth,
                summary: FoldSummary(
                    hiddenLineCount: candidate.summary.hiddenLineCount,
                    memberCounts: counts,
                    itemCount: candidate.summary.itemCount,
                    leadingText: candidate.summary.leadingText
                )
            )
        }

        let clock = ContinuousClock()
        let started = clock.now
        let regions = resolveFoldCandidates(summarized)
        let elapsed = started.duration(to: clock.now).components
        let milliseconds = Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
        observer?(milliseconds, summarized.count, regions.count)
        return regions
    }

    private mutating func appendStructuralCandidate(node: Node, foldDepth: Int) {
        let bodyKind: String
        var kind = FoldKind.container
        var itemCount: Int?
        switch node.kind {
        case "function_item":
            (kind, bodyKind) = (.declaration, "block")
        case "impl_item", "trait_item", "mod_item":
            bodyKind = "declaration_list"
        case "struct_item":
            bodyKind = "field_declaration_list"
        case "enum_item":
            bodyKind = "enum_variant_list"
        case "if_expression", "else_clause", "for_expression", "loop_expression",
             "while_expression", "async_block", "unsafe_block", "const_block",
             "try_block", "gen_block", "closure_expression":
            (kind, bodyKind) = (.block, "block")
        case "match_expression":
            (kind, bodyKind) = (.block, "match_block")
            itemCount = node.namedChildren
                .first(where: { $0.kind == "match_block" })?
                .namedChildren.lazy.filter { $0.kind == "match_arm" }.count
        case "match_arm":
            appendMatchArmCandidate(node: node, foldDepth: foldDepth)
            return
        default:
            return
        }
        guard let body = node.namedChildren.last(where: { $0.kind == bodyKind }) else { return }
        appendBraced(
            kind, from: node.byteRange.lowerBound, body: body.byteRange, foldDepth: foldDepth, itemCount: itemCount
        )
    }

    /// Folds what lies between the braces `body` starts and ends with; the
    /// header ends after the `{`. False when there are no such braces.
    @discardableResult
    internal mutating func appendBraced(
        _ kind: FoldKind,
        from start: UInt32,
        body: TreeSitterKit.ByteRange,
        foldDepth: Int,
        itemCount: Int? = nil
    ) -> Bool {
        guard body.upperBound >= body.lowerBound,
              body.upperBound - body.lowerBound >= 2,
              byte(at: body.lowerBound) == UInt8(ascii: "{"),
              byte(at: body.upperBound - 1) == UInt8(ascii: "}")
        else { return false }
        append(
            kind, from: start, split: body.lowerBound + 1, to: body.upperBound - 1,
            foldDepth: foldDepth, itemCount: itemCount
        )
        return true
    }

    private mutating func appendMatchArmCandidate(node: Node, foldDepth: Int) {
        var arrowUpperBound: UInt32?
        var bodyUpperBound = node.byteRange.upperBound
        for index in 0..<node.childCount {
            guard let child = node.child(at: index) else { continue }
            if child.kind == "=>" {
                arrowUpperBound = child.byteRange.upperBound
            } else if child.kind == ",", index + 1 == node.childCount {
                bodyUpperBound = child.byteRange.lowerBound
            }
        }
        guard let arrowUpperBound else { return }
        append(
            .block, from: node.byteRange.lowerBound, split: arrowUpperBound, to: bodyUpperBound, foldDepth: foldDepth
        )
    }

    private mutating func appendSiblingRunCandidates(parent: Node, foldDepth: Int) {
        let children = parent.namedChildren
        appendRuns(in: children, of: ["use_declaration"], kind: .imports, foldDepth: foldDepth)
        appendRuns(in: children, of: ["attribute_item"], kind: .attributes, foldDepth: foldDepth)
        appendRuns(in: children, of: ["line_comment", "block_comment"], kind: .comment, foldDepth: foldDepth)

        for index in children.indices where children[index].kind == "mod_item" {
            let attributes = children[..<index].reversed().prefix { $0.kind == "attribute_item" }
            guard let first = attributes.last,
                  attributes.contains(where: {
                      (text($0, in: bytes) ?? "").filter { !$0.isWhitespace }.contains("#[cfg(test)]")
                  }),
                  let body = children[index].namedChildren.last(where: { $0.kind == "declaration_list" })
            else { continue }
            appendBraced(.cfgTest, from: first.byteRange.lowerBound, body: body.byteRange, foldDepth: foldDepth)
        }
    }

    /// Two or more siblings in a row of the given node kinds fold to the
    /// first. `trimming` keeps the line breaks around a comment run's body out of it.
    internal mutating func appendRuns(
        in children: [Node], of nodeKinds: [String], kind: FoldKind, foldDepth: Int, trimming: Bool = true
    ) {
        guard children.count >= 2 else { return }
        for run in children.split(whereSeparator: { !nodeKinds.contains($0.kind) }) where run.count >= 2 {
            let first = run[run.startIndex].byteRange
            var split = first.upperBound
            var end = run[run.endIndex - 1].byteRange.upperBound
            if kind == .comment, trimming {
                while split < end, isLineBreak(at: split) { split += 1 }
                while end > first.upperBound, isLineBreak(at: end - 1) { end -= 1 }
            }
            append(kind, from: first.lowerBound, split: split, to: end, foldDepth: foldDepth, itemCount: run.count)
        }
    }

    /// A fold whose body follows its header directly.
    internal mutating func append(
        _ kind: FoldKind,
        from start: UInt32,
        split: UInt32,
        to end: UInt32,
        foldDepth: Int,
        itemCount: Int? = nil
    ) {
        guard split < end else { return }
        appendCandidate(
            kind: kind,
            headerRange: CodeInsightCore.ByteRange(lowerBound: start, upperBound: split),
            bodyRange: CodeInsightCore.ByteRange(lowerBound: split, upperBound: end),
            foldDepth: foldDepth,
            itemCount: itemCount
        )
    }

    internal mutating func appendCandidate(
        kind: FoldKind,
        headerRange: CodeInsightCore.ByteRange,
        bodyRange: CodeInsightCore.ByteRange,
        foldDepth: Int,
        itemCount: Int? = nil
    ) {
        guard bodyRange.lowerBound < bodyRange.upperBound else { return }
        let body = bytes[min(Int(bodyRange.lowerBound), bytes.count)..<min(Int(bodyRange.upperBound), bytes.count)]
        candidates.append(FoldCandidate(
            kind: kind,
            headerRange: headerRange,
            bodyRange: bodyRange,
            outlineDepth: foldDepth,
            summary: FoldSummary(
                hiddenLineCount: body.lazy.filter { $0 == 0x0A }.count + (kind == .comment ? 1 : 0),
                itemCount: itemCount,
                leadingText: kind == .declaration || kind == .comment
                    ? String(bytes: body, encoding: .utf8)?
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .lazy
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                    : nil
            )
        ))
    }

    private func byte(at offset: UInt32) -> UInt8? {
        offset < bytes.count ? bytes[Int(offset)] : nil
    }

    private func isLineBreak(at offset: UInt32) -> Bool {
        [UInt8(ascii: "\n"), UInt8(ascii: "\r")].contains(byte(at: offset))
    }
}

internal func resolveFoldCandidates(_ input: [FoldCandidate]) -> [FoldRegion] {
    let nonempty = input.filter { $0.bodyRange.lowerBound < $0.bodyRange.upperBound }
        .sorted(by: geometryPrecedes)
    var consistent: [FoldCandidate] = []
    var index = 0
    while index < nonempty.count {
        var end = index + 1
        while end < nonempty.count, sameGeometry(nonempty[index], nonempty[end]) {
            end += 1
        }
        let group = nonempty[index..<end]
        if group.dropFirst().allSatisfy({ $0.summary == group.first!.summary }) {
            consistent.append(group.first!)
        } else {
            emitFoldDiagnostic("rejected contradictory summaries for one fold geometry")
        }
        index = end
    }

    // Parser and indentation output is normally laminar already: then the
    // greedy pass below would accept every candidate, so skip its O(n²) scan.
    var accepted = consistent.sorted(by: finalPrecedes)
    if !isLaminarInFinalOrder(accepted) {
        accepted = []
        // ponytail: O(n²) only for candidate sets that really cross or repeat a body.
        for candidate in consistent.sorted(by: winnerPrecedes) {
            guard accepted.allSatisfy({ laminar(candidate.bodyRange, $0.bodyRange) }) else {
                continue
            }
            accepted.append(candidate)
        }
        accepted.sort(by: finalPrecedes)
    }
    assert(isLaminarInFinalOrder(accepted))
    return accepted.enumerated().map { offset, candidate in
        FoldRegion(
            id: FoldID(rawValue: UInt32(offset)),
            kind: candidate.kind,
            headerRange: candidate.headerRange,
            bodyRange: candidate.bodyRange,
            outlineDepth: candidate.outlineDepth,
            summary: candidate.summary
        )
    }
}

private func sameGeometry(_ lhs: FoldCandidate, _ rhs: FoldCandidate) -> Bool {
    lhs.kind == rhs.kind
        && lhs.headerRange == rhs.headerRange
        && lhs.bodyRange == rhs.bodyRange
        && lhs.outlineDepth == rhs.outlineDepth
}

private func geometryPrecedes(_ lhs: FoldCandidate, _ rhs: FoldCandidate) -> Bool {
    compare(lhs.kind.rawValue, rhs.kind.rawValue)
        ?? compare(lhs.headerRange.lowerBound, rhs.headerRange.lowerBound)
        ?? compare(lhs.headerRange.upperBound, rhs.headerRange.upperBound)
        ?? compare(lhs.bodyRange.lowerBound, rhs.bodyRange.lowerBound)
        ?? compare(lhs.bodyRange.upperBound, rhs.bodyRange.upperBound)
        ?? compare(lhs.outlineDepth, rhs.outlineDepth)
        ?? false
}

private func winnerPrecedes(_ lhs: FoldCandidate, _ rhs: FoldCandidate) -> Bool {
    compare(lhs.kind.rawValue, rhs.kind.rawValue)
        ?? compare(rhs.summary.hiddenLineCount, lhs.summary.hiddenLineCount)
        ?? compare(lhs.headerRange.lowerBound, rhs.headerRange.lowerBound)
        ?? compare(lhs.headerRange.upperBound, rhs.headerRange.upperBound)
        ?? compare(lhs.bodyRange.lowerBound, rhs.bodyRange.lowerBound)
        ?? compare(lhs.bodyRange.upperBound, rhs.bodyRange.upperBound)
        ?? compare(lhs.outlineDepth, rhs.outlineDepth)
        ?? false
}

private func finalPrecedes(_ lhs: FoldCandidate, _ rhs: FoldCandidate) -> Bool {
    compare(lhs.bodyRange.lowerBound, rhs.bodyRange.lowerBound)
        ?? compare(rhs.bodyRange.upperBound, lhs.bodyRange.upperBound)
        ?? compare(lhs.kind.rawValue, rhs.kind.rawValue)
        ?? false
}

/// Whether candidates sorted by start, then longest first, pairwise satisfy
/// `laminar`: each must close inside the innermost still-open body and differ from it.
internal func isLaminarInFinalOrder(_ sorted: [FoldCandidate]) -> Bool {
    var open: [CodeInsightCore.ByteRange] = []
    for candidate in sorted {
        let range = candidate.bodyRange
        while let last = open.last, last.upperBound <= range.lowerBound { open.removeLast() }
        if let last = open.last, range.upperBound > last.upperBound || range == last { return false }
        open.append(range)
    }
    return true
}

private func laminar(
    _ lhs: CodeInsightCore.ByteRange,
    _ rhs: CodeInsightCore.ByteRange
) -> Bool {
    if lhs.upperBound <= rhs.lowerBound || rhs.upperBound <= lhs.lowerBound {
        return true
    }
    let lhsContains = lhs.lowerBound <= rhs.lowerBound
        && rhs.upperBound <= lhs.upperBound
        && lhs != rhs
    let rhsContains = rhs.lowerBound <= lhs.lowerBound
        && lhs.upperBound <= rhs.upperBound
        && lhs != rhs
    return lhsContains || rhsContains
}

private func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> Bool? {
    if lhs < rhs { return true }
    if rhs < lhs { return false }
    return nil
}

private func emitFoldDiagnostic(_ message: String) {
    FileHandle.standardError.write(Data("CodeInsightReaderCore: \(message)\n".utf8))
}
