import CodeInsightCore

func swiftReaderSyntax(bytes: [UInt8], shouldCancel: (() -> Bool)?) throws -> (
    spans: [HighlightSpan], outlineFacets: [OutlineFacet], folds: [FoldRegion],
    bindings: [BindingRecord], referencesByBinding: [[CodeInsightCore.ByteRange]]
) {
    if shouldCancel?() == true { throw CancellationError() }
    let extractor = SwiftExtractor()
    let names = Interner<NameID>()
    let index = try extractor.extract(
        bytes: bytes, key: ContentIndexKey(
            contentID: ContentID.sha256(of: bytes), languageMode: LanguageMode(language: .swift),
            grammarVersion: extractor.grammarVersion, extractorVersion: extractor.extractorVersion
        ), interner: ExtractionInterners(names: names, strings: Interner<StringID>())
    )
    var outline: [OutlineFacet] = []
    for facet in index.symbols {
        let depth = facet.parentFacetIndex.map { outline[Int($0)].depth + 1 } ?? 0
        outline.append(OutlineFacet(
            kind: OutlineKind(facet.kind, isMethod: depth > 0), name: names.resolve(facet.nameID),
            range: facet.range, nameRange: facet.nameRange, depth: depth
        ))
    }
    if shouldCancel?() == true { throw CancellationError() }
    let map = ByteUTF16Map(validUTF8: bytes)
    let spans = TextFormat.code(.swift).highlight(String(decoding: bytes, as: UTF8.self)).compactMap {
        span -> HighlightSpan? in
        guard let lower = map.byteOffset(forUTF16: span.range.lowerBound),
              let upper = map.byteOffset(forUTF16: span.range.upperBound) else { return nil }
        return HighlightSpan(range: ByteRange(lowerBound: UInt32(lower), upperBound: UInt32(upper)), kind: span.kind)
    }
    return (spans, outline, [], [], [])
}
