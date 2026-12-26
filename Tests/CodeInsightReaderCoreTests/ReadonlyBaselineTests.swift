import CodeInsightCore
import CodeInsightReaderCore
import Foundation
import Testing
@testable import CodeInsightReaderUI

// Seed and generator are frozen with the oracle; no system random state is used.
private func readonlyFixture(seed: UInt64, count: Int) -> String {
    var state = seed
    return (0..<count).map { _ in
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return "value\(state % 13)"
    }.joined(separator: " ")
}

@Test
func readonlyIdentifierOracleMatchesEveryByteInMultilingualFixtures() throws {
    let fixtures: [(String, LanguageMode)] = [
        ("fn f() { let café = 1; let cafe\u{301} = café; /* café */ let 中文 = \"中文🚀\"; r#value; }", .init(language: .rust)),
        ("def f(value):\r\n    # value\r\n    return value + value\r\n", .init(language: .python)),
        ("function f($value: number) { return $value; } // $value", .init(language: .typescript)),
        ("const C = () => <div title=\"value\">{value}</div>;", .init(language: .typescript, variant: "tsx")),
        ("package p\n// café\nfunc f(café int) (r int) { r, ok := café, true; _ = `café` + \"中文🚀\"; return r }", .init(language: .go)),
        (readonlyFixture(seed: 0xCA17, count: 100), .init(language: .rust)),
        ("", .init(language: .rust)),
    ]
    for (source, mode) in fixtures {
        let document = try DocumentLoader(source: { _ in Array(source.utf8) })
            .load(file: URL(fileURLWithPath: "/readonly-fixture"), languageMode: mode).document
        let oracle = ReadonlyIdentifierOracle(document)
        for offset in 0...document.bytes.count {
            #expect(document.identifierOccurrences(at: UInt32(offset))
                == oracle.occurrences(at: UInt32(offset)))
        }
        #expect(oracle.occurrences(at: .max).isEmpty)
    }
}

@Test
func readonlyProjectionOraclePreservesUnicodeMappingAndCopy() throws {
    let source = "head\r\n中文 🚀 e\u{301}\r\ntail\n"
    let bytes = Array(source.utf8)
    let lines = LineTable(bytes: bytes)
    let fold = FoldRegion(
        id: FoldID(rawValue: 901), kind: .declaration,
        headerRange: ByteRange(lowerBound: 0, upperBound: 4),
        bodyRange: ByteRange(lowerBound: lines.lineStarts[1], upperBound: lines.lineStarts[2]),
        outlineDepth: 0, summary: FoldSummary(hiddenLineCount: 1)
    )
    let document = ReaderDocument(
        bytes: bytes, lineTable: lines, byteUTF16Map: ByteUTF16Map(validUTF8: bytes),
        highlightSpans: [], outlineFacets: [], foldRegions: [fold]
    )
    for ids: Set<FoldID> in [[], [fold.id]] {
        let actual = try #require(ReaderProjection(document: document, renderedFoldIDs: ids))
        let oracle = try #require(ReadonlyDisplayMapOracle(document: document, renderedFoldIDs: ids))
        #expect(actual.materialize() == oracle.projectedString)
        #expect(actual.projectedUTF16Length == oracle.projectedUTF16Length)
        for byte in 0...bytes.count {
            switch (actual.displayPosition(ofByte: UInt32(byte)), oracle.displayPosition(ofByte: UInt32(byte))) {
            case (.visible(let a), .visible(let b)): #expect(a == b)
            case (.hidden(let a), .hidden(let b)): #expect(a == b)
            case (nil, nil): break
            default: Issue.record("Source mapping differs at byte \(byte)")
            }
        }
        for lower in 0...actual.projectedUTF16Length {
            for upper in lower...actual.projectedUTF16Length {
                let selection = NSRange(location: lower, length: upper - lower)
                #expect(actual.sourceRanges(forDisplay: selection) == oracle.sourceRanges(forDisplay: selection))
                #expect(actual.visibleSourceRanges(forDisplay: selection) == oracle.visibleSourceRanges(forDisplay: selection))
            }
        }
    }
}
