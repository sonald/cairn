import CTreeSitterRust
import CodeInsightCore
import CodeInsightRustExtractor
import Foundation
import TreeSitterKit

public enum HighlightKind: UInt8, Sendable {
    case keyword
    case comment
    case string
    case number
    case functionName
    case typeName
    case declarationTitle
    case declarationEmphasis
    case commentFigure
    case functionCall
    case property
    case macro
    case attribute
    case parameter
    case localBinding
    case enumMember
}

public enum CommentContentKind: Sendable {
    case prose
    case figure

    public static func classify(_ text: String) -> Self {
        if text.unicodeScalars.contains(where: {
            (0x2500...0x259F).contains($0.value)
        }) {
            return .figure
        }

        let lines = text.split(
            separator: "\n",
            omittingEmptySubsequences: false
        ).map(String.init)
        if lines.contains(where: isFigureLine) {
            return .figure
        }

        var alignedColumnCounts: [Int: Int] = [:]
        for line in lines {
            for column in alignedColumnStarts(in: line) {
                alignedColumnCounts[column, default: 0] += 1
            }
        }
        return alignedColumnCounts.values.contains(where: { $0 >= 2 })
            ? .figure
            : .prose
    }

    private static func isFigureLine(_ line: String) -> Bool {
        if line.contains("---") || line.contains("===") {
            return true
        }
        let plusCount = line.lazy.filter { $0 == "+" }.count
        if plusCount >= 2 && (line.contains("--") || line.contains("==")) {
            return true
        }
        return line.lazy.filter { $0 == "|" }.count >= 2
    }

    private static func alignedColumnStarts(in line: String) -> Set<Int> {
        let characters = Array(line)
        var result: Set<Int> = []
        var index = 0
        while index < characters.count {
            guard characters[index].isWhitespace else {
                index += 1
                continue
            }
            let start = index
            while index < characters.count, characters[index].isWhitespace {
                index += 1
            }
            if start > 0, index < characters.count, index - start >= 2 {
                result.insert(start)
            }
        }
        return result
    }
}

public struct HighlightSpan: Equatable, Sendable {
    public let range: CodeInsightCore.ByteRange
    public let kind: HighlightKind

    public init(range: CodeInsightCore.ByteRange, kind: HighlightKind) {
        self.range = range
        self.kind = kind
    }
}

public enum OutlineKind: String, Hashable, Sendable, CaseIterable {
    case fn
    case method
    case `struct`
    case `enum`
    case trait
    case `impl`
    case mod
    case `const`
    case `static`
    case typeAlias
    case `class`
    case field
    case enumMember
    case macro
    case variable

    public var shape: DeclarationShape {
        switch self {
        case .fn, .method: .function
        case .struct: .struct
        case .enum: .enum
        case .class: .class
        case .typeAlias: .typeAlias
        case .trait: .trait
        case .impl: .impl
        case .mod: .module
        case .macro: .macro
        case .const, .static, .field, .enumMember, .variable: .value
        }
    }

    /// The outline's kind for an indexed declaration, so every list shows
    /// the same icon; `isMethod` marks a Python/TypeScript function of a class.
    public init(_ kind: DeclarationKind, isMethod: Bool) {
        self = switch kind {
        case .rustFn, .goFunction: .fn
        case .rustMethod, .goMethod: .method
        case .pythonFunction, .typescriptFunction, .swiftFunction: isMethod ? .method : .fn
        case .rustStruct, .goStruct, .swiftStruct: .struct
        case .rustEnum, .typescriptEnum, .swiftEnum: .enum
        case .rustTrait, .typescriptInterface, .goInterface, .swiftProtocol: .trait
        case .rustImpl, .swiftExtension: .impl
        case .rustMod: .mod
        case .rustConst, .goConst: .const
        case .rustStatic: .static
        case .rustTypeAlias, .typescriptTypeAlias, .goType, .swiftTypeAlias: .typeAlias
        case .rustField, .goField, .swiftProperty: .field
        case .pythonClass, .typescriptClass, .swiftClass: .class
        case .rustEnumVariant, .typescriptEnumMember, .swiftEnumCase: .enumMember
        case .rustMacro: .macro
        case .pythonVariable, .goVar: .variable
        }
    }
}

public struct OutlineFacet: Equatable, Sendable {
    public let kind: OutlineKind
    public let name: String
    public let range: CodeInsightCore.ByteRange
    public let nameRange: CodeInsightCore.ByteRange
    public let depth: Int
    public let detail: String

    public init(
        kind: OutlineKind,
        name: String,
        range: CodeInsightCore.ByteRange,
        nameRange: CodeInsightCore.ByteRange,
        depth: Int,
        detail: String = ""
    ) {
        self.kind = kind
        self.name = name
        self.range = range
        self.nameRange = nameRange
        self.depth = depth
        self.detail = detail
    }
}

public final class ReaderDocument: Sendable {
    public let bytes: [UInt8]
    public let contentID: ContentID
    package let analysisKey: ReaderAnalysisKey
    public let languageMode: LanguageMode
    package let cost: ReaderDocumentCost?
    public let lineTable: LineTable
    public let byteUTF16Map: ByteUTF16Map
    public let highlightSpans: [HighlightSpan]
    public let outlineFacets: [OutlineFacet]
    package let foldRegions: [FoldRegion]
    package let foldTopology: FoldTopology?
    package let foldTopologyFailureReason: String?
    public let localBindings: [BindingRecord]
    public let referencesByBinding: [[CodeInsightCore.ByteRange]]

    private let localReferenceRanges: [CodeInsightCore.ByteRange]
    private let localReferenceBindingIndices: [Int]
    /// Binding indices ordered by declaration start. Extractors emit bindings
    /// in walk order (TypeScript declares a name after visiting its value),
    /// so `localBindings` itself is not sorted.
    private let localBindingIndicesByDeclaration: [Int]

    package init(
        bytes: [UInt8],
        languageMode: LanguageMode = LanguageMode(language: .rust),
        contentID: ContentID? = nil,
        lineTable: LineTable,
        byteUTF16Map: ByteUTF16Map,
        highlightSpans: [HighlightSpan],
        outlineFacets: [OutlineFacet],
        foldRegions: [FoldRegion],
        localBindings: [BindingRecord] = [],
        referencesByBinding: [[CodeInsightCore.ByteRange]] = [],
        analysisPhase: ReaderAnalysisKey.Phase = .custom(UUID())
    ) {
        precondition(localBindings.count == referencesByBinding.count)
        self.bytes = bytes
        self.contentID = contentID ?? ContentID.sha256(of: bytes)
        self.languageMode = languageMode
        self.analysisKey = ReaderAnalysisKey(contentID: self.contentID, languageMode: languageMode, phase: analysisPhase)
        self.cost = ReaderDocumentCost(byteCount: bytes.count, lineStarts: lineTable.lineStarts,
                                       highlightSpanCount: highlightSpans.count, foldRegionCount: foldRegions.count)
        self.lineTable = lineTable
        self.byteUTF16Map = byteUTF16Map
        self.highlightSpans = highlightSpans
        self.outlineFacets = outlineFacets
        self.foldRegions = foldRegions
        foldTopology = FoldTopology(regions: foldRegions, facets: outlineFacets,
                                    lineTable: lineTable, sourceMap: byteUTF16Map)
        foldTopologyFailureReason = foldTopology == nil
            ? FoldTopology.rejectionReason(regions: foldRegions, sourceMap: byteUTF16Map) : nil
        self.localBindings = localBindings
        self.referencesByBinding = referencesByBinding
        localBindingIndicesByDeclaration = localBindings.indices.sorted {
            localBindings[$0].declarationRange.lowerBound
                < localBindings[$1].declarationRange.lowerBound
        }
        let references = referencesByBinding.enumerated().flatMap {
            bindingIndex, ranges in
            ranges.map { (range: $0, bindingIndex: bindingIndex) }
        }.sorted {
            ($0.range.lowerBound, $0.range.upperBound)
                < ($1.range.lowerBound, $1.range.upperBound)
        }
        localReferenceRanges = references.map(\.range)
        localReferenceBindingIndices = references.map(\.bindingIndex)
    }

    public convenience init(
        bytes: [UInt8],
        languageMode: LanguageMode = LanguageMode(language: .rust),
        contentID: ContentID? = nil,
        lineTable: LineTable,
        byteUTF16Map: ByteUTF16Map,
        highlightSpans: [HighlightSpan],
        outlineFacets: [OutlineFacet],
        localBindings: [BindingRecord] = [],
        referencesByBinding: [[CodeInsightCore.ByteRange]] = []
    ) {
        self.init(
            bytes: bytes,
            languageMode: languageMode,
            contentID: contentID,
            lineTable: lineTable,
            byteUTF16Map: byteUTF16Map,
            highlightSpans: highlightSpans,
            outlineFacets: outlineFacets,
            foldRegions: [],
            localBindings: localBindings,
            referencesByBinding: referencesByBinding
        )
    }

    public convenience init(
        bytes: [UInt8],
        languageMode: LanguageMode = LanguageMode(language: .rust),
        highlightSpans: [HighlightSpan] = [],
        outlineFacets: [OutlineFacet] = [],
        localBindings: [BindingRecord] = [],
        referencesByBinding: [[CodeInsightCore.ByteRange]] = []
    ) {
        self.init(
            bytes: bytes,
            languageMode: languageMode,
            lineTable: LineTable(bytes: bytes),
            byteUTF16Map: ByteUTF16Map(validUTF8: bytes),
            highlightSpans: highlightSpans,
            outlineFacets: outlineFacets,
            localBindings: localBindings,
            referencesByBinding: referencesByBinding
        )
    }

    public func symbolAnchor(at byteOffset: UInt32) -> String? {
        outlineFacets
            .filter { $0.range.contains(byteOffset) }
            .min { $0.range.length < $1.range.length }?
            .name
    }

    public func localBinding(
        at byteOffset: UInt32
    ) -> (
        bindingIndex: Int,
        binding: BindingRecord,
        references: [CodeInsightCore.ByteRange]
    )? {
        let order = localBindingIndicesByDeclaration
        var low = 0
        var high = order.count
        while low < high {
            let middle = low + (high - low) / 2
            if localBindings[order[middle]].declarationRange.lowerBound <= byteOffset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        if low > 0,
           localBindings[order[low - 1]].declarationRange.contains(byteOffset)
        {
            let index = order[low - 1]
            return (index, localBindings[index], referencesByBinding[index])
        }

        low = 0
        high = localReferenceRanges.count
        while low < high {
            let middle = low + (high - low) / 2
            if localReferenceRanges[middle].lowerBound <= byteOffset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > 0,
              localReferenceRanges[low - 1].contains(byteOffset)
        else { return nil }
        let index = localReferenceBindingIndices[low - 1]
        return (index, localBindings[index], referencesByBinding[index])
    }

    public func localReferences(
        intersectingBytes viewport: Range<UInt32>,
        buffer: UInt32 = 0
    ) -> [(
        range: CodeInsightCore.ByteRange,
        bindingIndex: Int,
        kind: BindingKind
    )] {
        let lower = viewport.lowerBound > buffer
            ? viewport.lowerBound - buffer
            : 0
        let upper = UInt32(min(
            UInt64(UInt32.max),
            UInt64(viewport.upperBound) + UInt64(buffer)
        ))
        guard lower < upper else { return [] }

        var low = 0
        var high = localReferenceRanges.count
        while low < high {
            let middle = low + (high - low) / 2
            if localReferenceRanges[middle].upperBound <= lower {
                low = middle + 1
            } else {
                high = middle
            }
        }

        var result: [(
            range: CodeInsightCore.ByteRange,
            bindingIndex: Int,
            kind: BindingKind
        )] = []
        for referenceIndex in low..<localReferenceRanges.count {
            let range = localReferenceRanges[referenceIndex]
            guard range.lowerBound < upper else { break }
            let bindingIndex = localReferenceBindingIndices[referenceIndex]
            result.append((
                range,
                bindingIndex,
                localBindings[bindingIndex].kind
            ))
        }
        return result
    }

    /// Compatibility entry point: builds synchronously. Interactive readers use prepared data.
    @available(*, deprecated, message: "Build IdentifierIndex off the UI thread and reuse its occurrence slices")
    public func identifierOccurrences(at byteOffset: UInt32) -> [CodeInsightCore.ByteRange] {
        guard let index = try? IdentifierIndex(document: self) else { return [] }
        return Array(index.occurrences(at: byteOffset))
    }

}

public enum FileTier: String, Sendable {
    case regular
    case large
    case huge

    public init(lineCount: Int) {
        if lineCount <= 10_000 {
            self = .regular
        } else if lineCount <= 50_000 {
            self = .large
        } else {
            self = .huge
        }
    }
}

func appendLocalBindingHighlights(
    bindings: [BindingRecord],
    referencesByBinding: [[CodeInsightCore.ByteRange]],
    spans: inout [HighlightSpan]
) {
    let existing = spans.sorted { $0.range.lowerBound < $1.range.lowerBound }
    var candidates: [HighlightSpan] = []
    for (index, binding) in bindings.enumerated() {
        let kind: HighlightKind
        switch binding.kind {
        case .param: kind = .parameter
        case .letBinding, .assignment, .patternBinding: kind = .localBinding
        case .importBinding, .globalDecl, .nonlocalDecl: continue
        }
        candidates.append(HighlightSpan(range: binding.declarationRange, kind: kind))
        for range in referencesByBinding[index] {
            candidates.append(HighlightSpan(range: range, kind: kind))
        }
    }
    candidates.sort { $0.range.lowerBound < $1.range.lowerBound }
    var cursor = 0
    var previousEnd: UInt32 = 0
    for candidate in candidates {
        while cursor < existing.count,
              existing[cursor].range.upperBound <= candidate.range.lowerBound {
            cursor += 1
        }
        guard candidate.range.lowerBound >= previousEnd,
              cursor == existing.count
                || existing[cursor].range.lowerBound >= candidate.range.upperBound
        else { continue }
        spans.append(candidate)
        previousEnd = candidate.range.upperBound
    }
}

public enum ReaderSyntaxError: Error, Sendable {
    case unsupportedLanguage(LanguageID)
    case parserUnavailable
    case parseFailed
}

/// Parses for a Reader syntax pass. With `shouldCancel`, parsing halts early
/// and a cancelled pass throws `CancellationError` instead of `parseFailed`.
func parseReaderTree(
    _ parser: Parser,
    _ bytes: [UInt8],
    shouldCancel: (() -> Bool)?
) throws -> Tree {
    guard let shouldCancel else {
        guard let tree = parser.parse(bytes) else {
            throw ReaderSyntaxError.parseFailed
        }
        return tree
    }
    guard let tree = parser.parse(bytes, shouldCancel: shouldCancel) else {
        if shouldCancel() { throw CancellationError() }
        throw ReaderSyntaxError.parseFailed
    }
    return tree
}

/// Checked between the phases of a Reader syntax pass.
func checkReaderCancellation(_ shouldCancel: (() -> Bool)?) throws {
    if shouldCancel?() == true { throw CancellationError() }
}

public struct RustHighlighter: Sendable {
    private static let keywords: Set<String> = [
        "as", "async", "await", "break", "const", "continue", "crate", "else",
        "enum", "extern", "fn", "for", "if", "impl", "in", "let", "loop",
        "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self",
        "static", "struct", "super", "trait", "type", "unsafe", "use", "where", "while",
    ]
    private static let numbers: Set<String> = [
        "integer_literal", "float_literal", "boolean_literal",
    ]
    private static let types: Set<String> = [
        "type_identifier", "primitive_type",
    ]

    public init() {}

    public static func isKeyword(_ value: String) -> Bool {
        keywords.contains(value)
    }

    public func highlight(
        bytes: [UInt8]
    ) throws -> (
        spans: [HighlightSpan],
        outlineFacets: [OutlineFacet],
        bindings: [BindingRecord],
        referencesByBinding: [[CodeInsightCore.ByteRange]]
    ) {
        let highlighted = try highlightWithFolds(bytes: bytes)
        return (
            highlighted.spans,
            highlighted.outlineFacets,
            highlighted.bindings,
            highlighted.referencesByBinding
        )
    }

    package func highlightWithFolds(
        bytes: [UInt8],
        resolutionObserver: (@Sendable (Double, Int, Int) -> Void)? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> (
        spans: [HighlightSpan],
        outlineFacets: [OutlineFacet],
        folds: [FoldRegion],
        bindings: [BindingRecord],
        referencesByBinding: [[CodeInsightCore.ByteRange]]
    ) {
        guard
            let language = tree_sitter_rust(),
            let parser = Parser(language: language)
        else { throw ReaderSyntaxError.parserUnavailable }
        #if DEBUG
        RustExtractor.parseObserver?()
        #endif
        let tree = try parseReaderTree(parser, bytes, shouldCancel: shouldCancel)

        var spans: [HighlightSpan] = []
        var roles: [Range<UInt32>: HighlightKind] = [:]
        var facets: [OutlineFacet] = []
        var foldCandidates = FoldCandidateAccumulator()
        var stack: [(
            node: Node,
            depth: Int,
            foldDepth: Int,
            parentKind: String?,
            member: OutlineKind?
        )] = [
            (tree.rootNode, 0, 0, nil, nil),
        ]
        while let current = stack.popLast() {
            let node = current.node
            let kind = node.kind
            if kind == "call_expression",
               let function = node.child(namedField: "function"),
               let name = callableName(in: function) {
                roles[name.byteRange.lowerBound..<name.byteRange.upperBound] = .functionCall
            } else if kind == "macro_invocation",
                      let macro = node.child(namedField: "macro"),
                      let name = callableName(in: macro) {
                roles[name.byteRange.lowerBound..<name.byteRange.upperBound] = .macro
            } else if kind == "attribute",
                      let name = node.namedChildren.first.flatMap(callableName) {
                roles[name.byteRange.lowerBound..<name.byteRange.upperBound] = .attribute
            }
            foldCandidates.visit(
                node: node,
                foldDepth: current.foldDepth,
                bytes: bytes
            )
            let highlight: HighlightKind?
            if let role = roles[node.byteRange.lowerBound..<node.byteRange.upperBound] {
                highlight = role
            } else if kind == "field_identifier" {
                highlight = .property
            } else if contentRegionKind(nodeKind: kind, language: .rust) == .comment {
                let range = coreRange(node)
                highlight = text(in: bytes, range: range).map {
                    CommentContentKind.classify($0) == .figure
                        ? .commentFigure
                        : .comment
                } ?? .comment
            } else if contentRegionKind(nodeKind: kind, language: .rust) == .string {
                highlight = .string
            } else if Self.numbers.contains(kind) {
                highlight = .number
            } else if Self.types.contains(kind) {
                highlight = .typeName
            } else if !node.isNamed && Self.keywords.contains(kind) {
                highlight = .keyword
            } else {
                highlight = nil
            }

            if let highlight {
                spans.append(HighlightSpan(range: coreRange(node), kind: highlight))
                continue
            }

            let outline = outlineItem(
                for: node,
                nodeKind: kind,
                parentKind: current.parentKind,
                member: current.member
            )
            var declarationNameRange: CodeInsightCore.ByteRange?
            if let outline {
                let nameRange = coreRange(outline.nameNode)
                if let highlight = declarationHighlightKind(for: outline.kind) {
                    spans.append(HighlightSpan(range: nameRange, kind: highlight))
                    declarationNameRange = nameRange
                }
                // Outline data belongs to this existing highlighter walk. Parsing
                // again through RustExtractor would duplicate the large-file cost.
                if let name = text(in: bytes, range: nameRange) {
                    facets.append(OutlineFacet(
                        kind: outline.kind,
                        name: name,
                        range: coreRange(node),
                        nameRange: nameRange,
                        depth: current.depth,
                        detail: outlineDetail(node: node, kind: outline.kind, bytes: bytes)
                    ))
                }
            }

            let isContainer = kind == "impl_item"
                || kind == "trait_item"
                || kind == "struct_item"
                || kind == "enum_item"
                || kind == "enum_variant"
                || (kind == "mod_item" && node.namedChildren.contains {
                    $0.kind == "declaration_list"
                })
            let childDepth = current.depth + (isContainer ? 1 : 0)
            let createsFoldScope = isContainer
                || kind == "struct_item"
                || kind == "enum_item"
                || kind == "function_item"
                || kind == "if_expression"
                || kind == "else_clause"
                || kind == "for_expression"
                || kind == "loop_expression"
                || kind == "while_expression"
                || kind == "async_block"
                || kind == "unsafe_block"
                || kind == "const_block"
                || kind == "try_block"
                || kind == "gen_block"
                || kind == "closure_expression"
                || kind == "match_expression"
                || kind == "match_arm"
            let childFoldDepth = current.foldDepth + (createsFoldScope ? 1 : 0)
            let childMember: OutlineKind?
            switch kind {
            case "impl_item":
                childMember = .impl
            case "trait_item":
                childMember = .trait
            case "source_file", "mod_item", "function_item", "function_signature_item":
                childMember = nil
            default:
                childMember = current.member
            }
            for index in (0..<node.childCount).reversed() {
                if let child = node.child(at: index) {
                    if let declarationNameRange,
                       coreRange(child) == declarationNameRange
                    {
                        continue
                    }
                    stack.append((child, childDepth, childFoldDepth, kind, childMember))
                }
            }
        }
        try checkReaderCancellation(shouldCancel)
        let references = RustExtractor().localReferences(
            tree: tree,
            bytes: bytes
        )
        try checkReaderCancellation(shouldCancel)
        appendLocalBindingHighlights(
            bindings: references.bindings,
            referencesByBinding: references.referencesByBinding,
            spans: &spans
        )
        spans.sort {
            ($0.range.lowerBound, $0.range.upperBound, $0.kind.rawValue)
                < ($1.range.lowerBound, $1.range.upperBound, $1.kind.rawValue)
        }
        let folds = foldCandidates.resolve(
            outlineFacets: facets,
            observer: resolutionObserver
        )
        return (
            spans,
            facets,
            folds,
            references.bindings,
            references.referencesByBinding
        )
    }

    private func declarationHighlightKind(
        for kind: OutlineKind
    ) -> HighlightKind? {
        switch kind {
        case .fn, .method:
            .functionName
        case .struct, .enum, .trait, .typeAlias, .class:
            .declarationTitle
        case .mod, .const, .static, .variable:
            .declarationEmphasis
        case .macro:
            .macro
        case .impl:
            nil
        case .field:
            .property
        case .enumMember:
            .enumMember
        }
    }

    private func outlineItem(
        for node: Node,
        nodeKind: String,
        parentKind: String?,
        member: OutlineKind?
    ) -> (kind: OutlineKind, nameNode: Node)? {
        let kind: OutlineKind
        let nameNode: Node?
        switch nodeKind {
        case "function_item", "function_signature_item":
            kind = parentKind == "declaration_list"
                && (member == .impl || member == .trait)
                ? .method
                : .fn
            nameNode = node.namedChildren.first {
                $0.kind == "identifier" || $0.kind == "metavariable"
            }
        case "struct_item":
            kind = .struct
            nameNode = node.namedChildren.first { $0.kind == "type_identifier" }
        case "enum_item":
            kind = .enum
            nameNode = node.namedChildren.first { $0.kind == "type_identifier" }
        case "trait_item":
            kind = .trait
            nameNode = node.namedChildren.first { $0.kind == "type_identifier" }
        case "impl_item":
            guard let nameNode = implementedTypeName(in: node) else { return nil }
            return (.impl, nameNode)
        case "mod_item":
            kind = .mod
            nameNode = node.namedChildren.first { $0.kind == "identifier" }
        case "const_item":
            kind = .const
            nameNode = node.namedChildren.first { $0.kind == "identifier" }
        case "static_item":
            kind = .static
            nameNode = node.namedChildren.first { $0.kind == "identifier" }
        case "type_item":
            kind = .typeAlias
            nameNode = node.namedChildren.first { $0.kind == "type_identifier" }
        case "field_declaration":
            kind = .field
            nameNode = node.child(namedField: "name")
        case "enum_variant":
            kind = .enumMember
            nameNode = node.child(namedField: "name")
        default:
            return nil
        }
        guard let nameNode else { return nil }
        return (kind, nameNode)
    }

    private func callableName(in node: Node) -> Node? {
        switch node.kind {
        case "identifier", "field_identifier": return node
        case "scoped_identifier": return node.child(namedField: "name")
        case "field_expression": return node.child(namedField: "field")
        case "generic_function":
            return node.child(namedField: "function").flatMap(callableName)
        default: return nil
        }
    }

    private func outlineDetail(node: Node, kind: OutlineKind, bytes: [UInt8]) -> String {
        func source(_ child: Node?) -> String {
            guard let child else { return "" }
            return text(in: bytes, range: coreRange(child))?
                .split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        }
        let detail: String
        switch kind {
        case .fn, .method:
            let parameters = source(node.child(namedField: "parameters"))
            let returns = source(node.child(namedField: "return_type"))
            detail = parameters + (returns.isEmpty ? "" : " -> " + returns)
        case .field, .const, .static:
            let type = source(node.child(namedField: "type"))
            detail = type.isEmpty ? "" : ": " + type
        case .typeAlias:
            let type = source(node.child(namedField: "type"))
            detail = type.isEmpty ? "" : "= " + type
        case .enumMember:
            detail = source(node.child(namedField: "body"))
        case .struct:
            detail = source(node.namedChildren.first { $0.kind == "ordered_field_declaration_list" })
        default: detail = ""
        }
        return detail.count > 120 ? String(detail.prefix(117)) + "…" : detail
    }

    private func implementedTypeName(in node: Node) -> Node? {
        node.namedChildren.last(where: {
            $0.kind != "type_parameters"
                && $0.kind != "where_clause"
                && $0.kind != "declaration_list"
        }).flatMap(typeName)
    }

    private func typeName(in node: Node) -> Node? {
        switch node.kind {
        case "identifier", "type_identifier", "primitive_type":
            return node
        case "scoped_type_identifier":
            for child in node.namedChildren.reversed() {
                if let name = typeName(in: child) { return name }
            }
        default:
            for child in node.namedChildren {
                if let name = typeName(in: child) { return name }
            }
        }
        return nil
    }

    private func coreRange(_ node: Node) -> CodeInsightCore.ByteRange {
        CodeInsightCore.ByteRange(
            lowerBound: node.byteRange.lowerBound,
            upperBound: node.byteRange.upperBound
        )
    }

    private func text(in bytes: [UInt8], range: CodeInsightCore.ByteRange) -> String? {
        let lower = Int(range.lowerBound)
        let upper = Int(range.upperBound)
        guard upper <= bytes.count else { return nil }
        return String(bytes: bytes[lower..<upper], encoding: .utf8)
    }
}

public enum ViewportGating {
    public static func spans(
        _ spans: [HighlightSpan],
        intersectingBytes viewport: Range<UInt32>,
        buffer: UInt32
    ) -> [HighlightSpan] {
        Self.spans(
            spans,
            intersecting: CodeInsightCore.ByteRange(
                lowerBound: viewport.lowerBound,
                upperBound: viewport.upperBound
            ),
            buffer: buffer
        )
    }

    public static func spans(
        _ spans: [HighlightSpan],
        intersecting viewport: CodeInsightCore.ByteRange,
        buffer: UInt32
    ) -> [HighlightSpan] {
        let lower = viewport.lowerBound > buffer ? viewport.lowerBound - buffer : 0
        let upper = UInt32(min(
            UInt64(UInt32.max),
            UInt64(viewport.upperBound) + UInt64(buffer)
        ))
        let buffered = CodeInsightCore.ByteRange(lowerBound: lower, upperBound: upper)
        guard buffered.lowerBound < buffered.upperBound else { return [] }

        var low = 0
        var high = spans.count
        while low < high {
            let middle = low + (high - low) / 2
            if spans[middle].range.upperBound <= buffered.lowerBound {
                low = middle + 1
            } else {
                high = middle
            }
        }

        var result: [HighlightSpan] = []
        for span in spans[low...] {
            guard span.range.lowerBound < buffered.upperBound else { break }
            if span.range.overlaps(buffered) { result.append(span) }
        }
        return result
    }
}

public struct DocumentLoader: Sendable {
    public typealias ContentSource = @Sendable (URL) throws -> [UInt8]

    private let source: ContentSource
    private let foldResolutionObserver: (@Sendable (Double, Int, Int) -> Void)?

    public init(source: @escaping ContentSource = { file in
        Array(try Data(contentsOf: file, options: .mappedIfSafe))
    }) {
        self.source = source
        foldResolutionObserver = nil
    }

    package init(
        source: @escaping ContentSource,
        foldResolutionObserver: (@Sendable (Double, Int, Int) -> Void)?
    ) {
        self.source = source
        self.foldResolutionObserver = foldResolutionObserver
    }

    public func load(
        file: URL
    ) throws -> (document: ReaderDocument, tier: FileTier) {
        try load(
            file: file,
            languageMode: LanguageMode(language: .rust)
        )
    }

    public func load(
        file: URL,
        languageMode: LanguageMode
    ) throws -> (document: ReaderDocument, tier: FileTier) {
        try Self.requireSupported(languageMode)
        let bytes = try source(file)
        guard String(bytes: bytes, encoding: .utf8) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let lineTable = LineTable(bytes: bytes)
        let map = ByteUTF16Map(validUTF8: bytes)
        let contentID = ContentID.sha256(of: bytes)
        let tier = FileTier(lineCount: lineTable.lineStarts.count)
        let plain = ReaderDocument(
            bytes: bytes,
            languageMode: languageMode,
            contentID: contentID,
            lineTable: lineTable,
            byteUTF16Map: map,
            highlightSpans: [],
            outlineFacets: [],
            foldRegions: [],
            analysisPhase: .plain
        )

        if tier == .regular {
            let highlighted = try Self.highlightWithFolds(
                bytes: bytes,
                languageMode: languageMode,
                resolutionObserver: foldResolutionObserver
            )
            return (ReaderDocument(
                bytes: bytes,
                languageMode: languageMode,
                contentID: contentID,
                lineTable: lineTable,
                byteUTF16Map: map,
                highlightSpans: highlighted.spans,
                outlineFacets: highlighted.outlineFacets,
                foldRegions: highlighted.folds,
                localBindings: highlighted.bindings,
                referencesByBinding: highlighted.referencesByBinding,
                analysisPhase: .syntax
            ), tier)
        }

        return (plain, tier)
    }

    private static func requireSupported(_ languageMode: LanguageMode) throws {
        switch languageMode.language {
        case .rust, .python, .go, .swift:
            return
        case .typescript:
            try requireSupportedTypeScriptReaderMode(languageMode)
        case .javascript:
            return
        }
    }

    package func loadSyntax(
        for document: ReaderDocument,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> ReaderDocument {
        try Self.requireSupported(document.languageMode)
        let highlighted = try Self.highlightWithFolds(
            bytes: document.bytes,
            languageMode: document.languageMode,
            resolutionObserver: foldResolutionObserver,
            shouldCancel: shouldCancel
        )
        return ReaderDocument(
            bytes: document.bytes,
            languageMode: document.languageMode,
            contentID: document.contentID,
            lineTable: document.lineTable,
            byteUTF16Map: document.byteUTF16Map,
            highlightSpans: highlighted.spans,
            outlineFacets: highlighted.outlineFacets,
            foldRegions: highlighted.folds,
            localBindings: highlighted.bindings,
            referencesByBinding: highlighted.referencesByBinding,
            analysisPhase: .syntax
        )
    }

    static func highlightWithFolds(
        bytes: [UInt8],
        languageMode: LanguageMode,
        resolutionObserver: (@Sendable (Double, Int, Int) -> Void)?,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> (
        spans: [HighlightSpan],
        outlineFacets: [OutlineFacet],
        folds: [FoldRegion],
        bindings: [BindingRecord],
        referencesByBinding: [[CodeInsightCore.ByteRange]]
    ) {
        switch languageMode.language {
        case .rust:
            return try RustHighlighter().highlightWithFolds(
                bytes: bytes,
                resolutionObserver: resolutionObserver,
                shouldCancel: shouldCancel
            )
        case .python:
            try Self.requireSupported(languageMode)
            return try onLargeStack {
                try pythonReaderHighlightWithFolds(
                    bytes: bytes,
                    shouldCancel: shouldCancel
                )
            }
        case .typescript:
            try Self.requireSupported(languageMode)
            return try onLargeStack {
                try typeScriptReaderHighlightWithFolds(
                    bytes: bytes,
                    mode: languageMode,
                    shouldCancel: shouldCancel
                )
            }
        case .swift:
            return try swiftReaderSyntax(bytes: bytes, shouldCancel: shouldCancel)
        case .go:
            return try onLargeStack {
                try goReaderHighlightWithFolds(
                    bytes: bytes,
                    shouldCancel: shouldCancel
                )
            }
        case .javascript:
            // Read as TSX for colour, folds and outline; the document keeps
            // `.javascript`, so identifier analysis, the index and Exact stay off.
            return try onLargeStack {
                try typeScriptReaderHighlightWithFolds(
                    bytes: bytes,
                    mode: LanguageMode(language: .typescript, variant: "tsx"),
                    shouldCancel: shouldCancel
                )
            }
        }
    }

    /// The Python, TypeScript and Go walks recurse once per syntax node, and a
    /// long `+` chain nests thousands deep; the Rust highlighter keeps its
    /// own stack. Cooperative and Dispatch threads have 512 KB stacks, so
    /// the walk runs on a thread with a large stack while the caller waits,
    /// and the loader stays synchronous.
    private static func onLargeStack<T>(_ body: @escaping () throws -> T) throws -> T {
        let work = UncheckedSendable(body)
        let outcome = UncheckedSendable<Result<T, Error>?>(nil)
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            outcome.value = Result { try work.value() }
            finished.signal()
        }
        thread.name = "CodeInsight.DocumentLoader.syntax"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 64 << 20
        thread.start()
        finished.wait()
        return try outcome.value!.get()
    }

    /// Builds syntax off the caller's thread. Cancelling the returned task
    /// stops the parse cooperatively and suppresses `completion`; callers
    /// still fence publication by their own load generation.
    @discardableResult
    public func loadSyntax(
        for document: ReaderDocument,
        completion: @escaping @Sendable (
            Result<ReaderDocument, ReaderSyntaxError>
        ) -> Void
    ) -> Task<Void, Never> {
        Task.detached(priority: .userInitiated) {
            let result: Result<ReaderDocument, ReaderSyntaxError>
            do {
                result = .success(try loadSyntax(
                    for: document,
                    shouldCancel: { Task.isCancelled }
                ))
            } catch is CancellationError {
                return
            } catch let error as ReaderSyntaxError {
                result = .failure(error)
            } catch {
                result = .failure(.parseFailed)
            }
            guard !Task.isCancelled else { return }
            completion(result)
        }
    }
}

#if DEBUG
extension DocumentLoader {
    @TaskLocal package static var pythonParseObserver: (@Sendable () -> Void)?
}
#endif

/// Carries a non-Sendable value across the one thread hop in
/// `DocumentLoader.onLargeStack`; the caller blocks until the thread is done,
/// so nothing is shared concurrently.
private final class UncheckedSendable<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}
