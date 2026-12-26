import CodeInsightCore
import CodeInsightGoExtractor
import CodeInsightPythonExtractor
import CodeInsightRustExtractor
import CodeInsightTypeScriptExtractor
import Foundation

public struct DiffCore: Sendable {
    public static let maximumLineCount = 20_000
    public static let maximumChangeCount = 5_000

    public enum MarkerKind: UInt8, Sendable {
        case added
        case removed
        case changed
    }

    public struct Line: Equatable, Sendable {
        public enum Kind: UInt8, Sendable {
            case added
            case removed
            case context
        }

        public let kind: Kind
        public let leftLine: Int?
        public let rightLine: Int?
        public let leftByteRange: Range<Int>?
        public let rightByteRange: Range<Int>?
    }

    public struct Hunk: Equatable, Sendable {
        public let lines: [Line]
    }

    public struct Result: Equatable, Sendable {
        public let hunks: [Hunk]
        public let leftMarkers: [Int: MarkerKind]
        public let rightMarkers: [Int: MarkerKind]
        public let leftLineCount: Int
        public let rightLineCount: Int
        public let changeCount: Int
        public let truncated: Bool

        public var gutterCounts: [MarkerKind: Int] {
            Dictionary(grouping: Array(leftMarkers.values) + rightMarkers.values, by: { $0 })
                .mapValues(\.count)
        }
    }

    public struct FunctionChange: Equatable, Sendable {
        public enum Kind: UInt8, Sendable {
            case added
            case removed
            case signatureChanged
            case bodyChanged
        }

        public let kind: Kind
        public let nameChain: [String]
        public let declarationKind: DeclarationKind
        public let leftRange: CodeInsightCore.ByteRange?
        public let rightRange: CodeInsightCore.ByteRange?

        package let signatureFingerprint: ContentID?
        package let bodyFingerprint: ContentID?

        public var displayName: String {
            nameChain.joined(separator: declarationKind.qualifiedNameSeparator)
        }
    }

    public init() {}

    public func compare(left: [UInt8], right: [UInt8], languageMode: LanguageMode) throws -> Result {
        try requireSupported(languageMode.parsed)
        return compare(left: left, right: right)
    }

    public func compare(left: [UInt8], right: [UInt8]) -> Result {
        let (leftLines, leftCount) = splitLines(left)
        let (rightLines, rightCount) = splitLines(right)
        func result(_ hunks: [Hunk] = [], changes: Int = 0, truncated: Bool = false) -> Result {
            let (left, right) = makeMarkers(hunks)
            return Result(
                hunks: hunks, leftMarkers: left, rightMarkers: right,
                leftLineCount: leftCount, rightLineCount: rightCount, changeCount: changes, truncated: truncated
            )
        }
        guard max(leftCount, rightCount) <= Self.maximumLineCount else { return result(truncated: true) }

        let difference = rightLines.difference(from: leftLines) {
            $0.hash == $1.hash && $0.bytes.elementsEqual($1.bytes)
        }
        guard difference.count <= Self.maximumChangeCount else {
            return result(changes: difference.count, truncated: true)
        }

        var removals: Set<Int> = []
        var insertions: Set<Int> = []
        for change in difference {
            switch change {
            case let .remove(offset, _, _): removals.insert(offset)
            case let .insert(offset, _, _): insertions.insert(offset)
            }
        }

        var lines: [Line] = []
        var leftIndex = 0
        var rightIndex = 0
        func append(_ kind: Line.Kind) {
            let left = kind == .added ? nil : leftIndex
            let right = kind == .removed ? nil : rightIndex
            lines.append(Line(
                kind: kind, leftLine: left.map { $0 + 1 }, rightLine: right.map { $0 + 1 },
                leftByteRange: left.map { leftLines[$0].range }, rightByteRange: right.map { rightLines[$0].range }
            ))
            if left != nil { leftIndex += 1 }
            if right != nil { rightIndex += 1 }
        }
        while leftIndex < leftLines.count || rightIndex < rightLines.count {
            if removals.contains(leftIndex) {
                append(.removed)
            } else if insertions.contains(rightIndex) {
                append(.added)
            } else if leftIndex < leftLines.count, rightIndex < rightLines.count {
                append(.context)
            } else {
                break
            }
        }
        return result(makeHunks(lines), changes: difference.count)
    }

    public func functionChanges(
        left: [UInt8],
        right: [UInt8],
        languageMode: LanguageMode = LanguageMode(language: .rust)
    ) throws -> [FunctionChange] {
        let old = try extractFunctions(left, in: languageMode)
        let new = try extractFunctions(right, in: languageMode)
        let keys = Set(old.keys).union(new.keys).sorted()
        var changes: [FunctionChange] = []

        for key in keys {
            let leftFunctions = old[key] ?? []
            let rightFunctions = new[key] ?? []
            for (left, right) in zip(leftFunctions, rightFunctions) {
                if left.signatureFingerprint != right.signatureFingerprint {
                    changes.append(change(.signatureChanged, key, left, right))
                }
                if left.bodyFingerprint != right.bodyFingerprint {
                    changes.append(change(.bodyChanged, key, left, right))
                }
            }
            changes += leftFunctions.dropFirst(rightFunctions.count).map { change(.removed, key, $0, nil) }
            changes += rightFunctions.dropFirst(leftFunctions.count).map { change(.added, key, nil, $0) }
        }
        return changes
    }

    /// Return every plausible match. Even identical function bodies can be
    /// boilerplate, so callers must never treat these as an automatic rename.
    package func candidates(
        for origin: FunctionChange, in bytes: [UInt8], languageMode: LanguageMode
    ) throws -> [FunctionChange] {
        func same(_ fingerprint: ContentID?, _ other: ContentID?) -> Bool { fingerprint != nil && fingerprint == other }
        return try extractFunctions(bytes, in: languageMode).flatMap { key, facets in
            key.kind != origin.declarationKind.rawValue ? [] : facets.filter {
                same($0.signatureFingerprint, origin.signatureFingerprint)
                    || same($0.bodyFingerprint, origin.bodyFingerprint)
            }.map { change(.added, key, nil, $0) }
        }.sorted { ($0.rightRange?.lowerBound ?? 0) < ($1.rightRange?.lowerBound ?? 0) }
    }

    private struct HashedLine {
        let bytes: ArraySlice<UInt8>
        let range: Range<Int>
        let hash: Int
    }

    private struct FunctionKey: Hashable, Comparable {
        let names: [String]
        let kind: UInt8

        static func < (lhs: FunctionKey, rhs: FunctionKey) -> Bool {
            let left = lhs.names.joined(separator: "\u{0}")
            let right = rhs.names.joined(separator: "\u{0}")
            return left == right ? lhs.kind < rhs.kind : left < right
        }
    }

    private func splitLines(_ bytes: [UInt8]) -> (lines: [HashedLine], count: Int) {
        var result: [HashedLine] = []
        var count = 0
        var start = 0
        func append(to end: Int) {
            count += 1
            guard count <= Self.maximumLineCount else { return }
            let line = bytes[start..<end]
            var hasher = Hasher()
            for byte in line { hasher.combine(byte) }
            result.append(HashedLine(bytes: line, range: start..<end, hash: hasher.finalize()))
        }
        for index in bytes.indices where bytes[index] == 0x0A {
            append(to: index + 1)
            start = index + 1
        }
        if start < bytes.count { append(to: bytes.count) }
        return (result, count)
    }

    private func makeHunks(_ lines: [Line]) -> [Hunk] {
        let changed = lines.indices.filter { lines[$0].kind != .context }
        guard let first = changed.first else { return [] }
        var ranges: [ClosedRange<Int>] = []
        var current = max(0, first - 3)...min(lines.count - 1, first + 3)
        for index in changed.dropFirst() {
            let next = max(0, index - 3)...min(lines.count - 1, index + 3)
            if next.lowerBound <= current.upperBound + 1 {
                current = current.lowerBound...max(current.upperBound, next.upperBound)
            } else {
                ranges.append(current)
                current = next
            }
        }
        ranges.append(current)
        return ranges.map { Hunk(lines: Array(lines[$0])) }
    }

    private func makeMarkers(
        _ hunks: [Hunk]
    ) -> (left: [Int: MarkerKind], right: [Int: MarkerKind]) {
        var left: [Int: MarkerKind] = [:]
        var right: [Int: MarkerKind] = [:]
        for hunk in hunks {
            for block in hunk.lines.split(whereSeparator: { $0.kind == .context }) {
                let removed = block.compactMap(\.leftLine)
                let added = block.compactMap(\.rightLine)
                for (index, line) in removed.enumerated() { left[line] = index < added.count ? .changed : .removed }
                for (index, line) in added.enumerated() { right[line] = index < removed.count ? .changed : .added }
            }
        }
        return (left, right)
    }

    private func extractFunctions(
        _ bytes: [UInt8],
        in languageMode: LanguageMode
    ) throws -> [FunctionKey: [DeclarationFacet]] {
        let mode = languageMode.parsed
        try requireSupported(mode)
        let names = Interner<NameID>()
        let extractor = extractor(for: mode)
        let key = ContentIndexKey(
            contentID: ContentID.sha256(of: bytes), languageMode: mode,
            grammarVersion: extractor.grammarVersion, extractorVersion: extractor.extractorVersion
        )
        let contentIndex = try onLargeStack {
            try extractor.extract(
                bytes: bytes, key: key,
                interner: ExtractionInterners(names: names, strings: Interner<StringID>())
            )
        }
        // Go methods have no parent facet; their receiver type comes from the
        // method's own impl relation.
        let receivers = Dictionary(
            contentIndex.implRelations.map { ($0.implFacetIndex, $0.typeNameID) },
            uniquingKeysWith: { first, _ in first }
        )
        var result: [FunctionKey: [DeclarationFacet]] = [:]
        for (index, facet) in contentIndex.symbols.enumerated() where facet.kind.shape == .function {
            var chain = [names.resolve(facet.nameID)]
            if facet.kind == .goMethod, let receiver = receivers[UInt32(index)] {
                chain.append(names.resolve(receiver))
            }
            var parent = facet.parentFacetIndex
            while let index = parent, contentIndex.symbols.indices.contains(Int(index)) {
                let facet = contentIndex.symbols[Int(index)]
                // Python and TypeScript paths name only enclosing functions
                // and classes.
                if ![.python, .typescript].contains(mode.language) || [.function, .class].contains(facet.kind.shape) {
                    chain.append(names.resolve(facet.nameID))
                }
                parent = facet.parentFacetIndex
            }
            result[FunctionKey(names: chain.reversed(), kind: facet.kind.rawValue), default: []].append(facet)
        }
        return result.mapValues { $0.sorted { $0.range.lowerBound < $1.range.lowerBound } }
    }

    private func requireSupported(_ languageMode: LanguageMode) throws {
        let unsupported: String
        switch languageMode.language {
        case .rust, .python, .go, .swift: return
        case .typescript:
            if languageMode.variant == nil || languageMode.variant == "tsx" { return }
            unsupported = "TypeScript variant '\(languageMode.variant ?? "")'"
        case .javascript: unsupported = "\(languageMode.language)"
        }
        throw CocoaError(.featureUnsupported, userInfo: [
            NSLocalizedFailureReasonErrorKey: "DiffCore does not support \(unsupported)",
        ])
    }

    private func extractor(for languageMode: LanguageMode) -> any LanguageExtractor {
        switch languageMode.language {
        case .python:
            PythonExtractor()
        case .rust:
            RustExtractor()
        case .typescript:
            TypeScriptExtractor()
        case .go:
            GoExtractor()
        case .swift:
            SwiftExtractor()
        case .javascript:
            preconditionFailure("DiffCore requireSupported must reject \(languageMode.language)")
        }
    }

    private func change(
        _ kind: FunctionChange.Kind,
        _ key: FunctionKey,
        _ left: DeclarationFacet?,
        _ right: DeclarationFacet?
    ) -> FunctionChange {
        FunctionChange(
            kind: kind,
            nameChain: key.names,
            declarationKind: DeclarationKind(rawValue: key.kind)!,
            leftRange: left?.range,
            rightRange: right?.range,
            signatureFingerprint: (left ?? right)?.signatureFingerprint,
            bodyFingerprint: (left ?? right)?.bodyFingerprint
        )
    }
}
