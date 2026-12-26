import CodeInsightCore
import TreeSitterKit

/// What one syntax pass over a file gives the reader.
package typealias ReaderSyntax = (
    spans: [HighlightSpan],
    outlineFacets: [OutlineFacet],
    folds: [FoldRegion],
    bindings: [BindingRecord],
    referencesByBinding: [[CodeInsightCore.ByteRange]]
)

/// Parses `bytes`, or throws what the reader reports for a file it cannot
/// parse; with `shouldCancel`, parsing halts early with `CancellationError`.
func readerTree(_ language: OpaquePointer?, _ bytes: [UInt8], shouldCancel: (() -> Bool)?) throws -> Tree {
    guard let language, let parser = Parser(language: language) else { throw ReaderSyntaxError.parserUnavailable }
    let tree = if let shouldCancel { parser.parse(bytes, shouldCancel: shouldCancel) } else { parser.parse(bytes) }
    if let tree { return tree }
    try checkReaderCancellation(shouldCancel)
    throw ReaderSyntaxError.parseFailed
}

/// What a language's walk collects. The Python, TypeScript and Go walks extend it.
struct ReaderWalk {
    let bytes: [UInt8]
    var spans: [HighlightSpan] = []
    var facets: [OutlineFacet] = []
    var candidates: FoldCandidateAccumulator

    init(bytes: [UInt8]) {
        self.bytes = bytes
        candidates = FoldCandidateAccumulator(bytes: bytes)
    }

    mutating func mark(_ node: Node, _ kind: HighlightKind) {
        spans.append(HighlightSpan(range: coreRange(node), kind: kind))
    }

    /// `node`'s source, each run of white space as one space.
    func flatText(_ node: Node) -> String {
        (text(node, in: bytes) ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Adds the names bound inside functions, and resolves the folds.
    func finish(
        _ local: (bindings: [BindingRecord], referencesByBinding: [[CodeInsightCore.ByteRange]]),
        observer: (@Sendable (Double, Int, Int) -> Void)? = nil,
        shouldCancel: (() -> Bool)?
    ) throws -> ReaderSyntax {
        try checkReaderCancellation(shouldCancel)
        var spans = spans
        appendLocalBindingHighlights(
            bindings: local.bindings, referencesByBinding: local.referencesByBinding, spans: &spans
        )
        spans.sort {
            ($0.range.lowerBound, $0.range.upperBound, $0.kind.rawValue)
                < ($1.range.lowerBound, $1.range.upperBound, $1.kind.rawValue)
        }
        let folds = candidates.resolve(outlineFacets: facets, observer: observer)
        return (spans, facets, folds, local.bindings, local.referencesByBinding)
    }
}

/// The names a walk has declared in the scopes it is inside, and where each
/// is used.
struct LocalScopes {
    let bytes: [UInt8]
    private let names = Interner<NameID>()
    private(set) var bindings: [BindingRecord] = []
    private(set) var referencesByBinding: [[CodeInsightCore.ByteRange]] = []
    private var scopes: [(id: UInt32, indices: [String: Int])] = [(0, [:])]
    private var nextID: UInt32 = 1

    init(bytes: [UInt8]) { self.bytes = bytes }

    var isInsideScope: Bool { scopes.count > 1 }

    mutating func enter() {
        scopes.append((nextID, [:]))
        nextID += 1
    }

    mutating func leave() { scopes.removeLast() }

    func isDeclaredHere(_ node: Node) -> Bool {
        text(node, in: bytes).map { scopes[scopes.count - 1].indices[$0] != nil } ?? false
    }

    mutating func declare(_ node: Node, kind: BindingKind) {
        guard let name = text(node, in: bytes) else { return }
        scopes[scopes.count - 1].indices[name] = bindings.count
        bindings.append(BindingRecord(
            scopeID: ScopeID(rawValue: scopes[scopes.count - 1].id),
            localNameID: names.intern(name),
            space: .value,
            kind: kind,
            declarationRange: coreRange(node),
            targetHint: nil
        ))
        referencesByBinding.append([])
    }

    mutating func reference(_ node: Node) {
        guard let name = text(node, in: bytes) else { return }
        let range = coreRange(node)
        for scope in scopes.reversed() {
            guard let index = scope.indices[name], bindings[index].declarationRange != range else { continue }
            referencesByBinding[index].append(range)
            return
        }
    }
}
