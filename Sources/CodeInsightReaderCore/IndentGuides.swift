import CodeInsightCore
import Foundation

/// A dotted line down a block's body at the column where its header line starts.
package struct IndentGuide: Equatable, Sendable {
    /// Display column of the header line's first non-blank character, tabs expanded.
    package let column: Int
    /// 1-based line of the block header.
    package let headerLine: Int
    /// 1-based last body line with content; the guide runs headerLine+1...lastLine.
    package let lastLine: Int
    /// The block header without its trailing `{` or `:`; clicking the guide
    /// navigates to its start, hovering shows it.
    package let headerRange: CodeInsightCore.ByteRange
}

package enum IndentGuides {
    /// Guides sorted by header line, from structure rather than whitespace:
    /// fold regions say where a block's body is, so the indent unit never has
    /// to be guessed and Python gets the same lines as brace languages.
    package static func compute(for document: ReaderDocument, tabWidth: Int) -> [IndentGuide] {
        let bytes = document.bytes
        let starts = document.lineTable.lineStarts
        var seen = Set<[Int]>()
        var result: [IndentGuide] = []
        for region in document.foldRegions {
            switch region.kind {
            case .container, .declaration, .block: break
            default: continue
            }
            guard let headerLine = document.lineTable.lineColumn(at: region.headerRange.lowerBound)?.line,
                  let lastByte = lastContentByte(before: region.bodyRange.upperBound, after: region.bodyRange.lowerBound, in: bytes),
                  let lastLine = document.lineTable.lineColumn(at: lastByte)?.line,
                  lastLine > headerLine,
                  let column = indent(ofLine: Int(headerLine), starts: starts, bytes: bytes, tabWidth: tabWidth),
                  seen.insert([column, Int(headerLine), Int(lastLine)]).inserted
            else { continue }
            let headerEnd = lastContentByte(
                before: min(region.headerRange.upperBound, region.bodyRange.lowerBound),
                after: region.headerRange.lowerBound, in: bytes, dropping: [UInt8(ascii: "{"), UInt8(ascii: ":")]
            ).map { $0 + 1 } ?? region.headerRange.lowerBound
            result.append(IndentGuide(
                column: column, headerLine: Int(headerLine), lastLine: Int(lastLine),
                headerRange: CodeInsightCore.ByteRange(lowerBound: region.headerRange.lowerBound, upperBound: headerEnd)
            ))
        }
        return result.sorted { ($0.headerLine, $0.column) < ($1.headerLine, $1.column) }
    }

    /// The innermost guide whose block holds `line`, header line included.
    package static func active(in guides: [IndentGuide], line: Int) -> IndentGuide? {
        guides.last { $0.headerLine <= line && line <= $0.lastLine }
    }

    /// Whether a guide at `column` passes through a line with this indent:
    /// blank lines (nil) keep it going; a line at or left of the column (a
    /// raw string or docstring at column 0) breaks it.
    package static func passes(column: Int, lineIndent: Int?) -> Bool {
        lineIndent.map { $0 > column } ?? true
    }

    /// Leading whitespace of a 1-based line in columns, or nil for a blank line.
    package static func indent(ofLine line: Int, starts: [UInt32], bytes: [UInt8], tabWidth: Int) -> Int? {
        guard line >= 1, line <= starts.count else { return nil }
        var offset = Int(starts[line - 1])
        var column = 0
        while offset < bytes.count {
            switch bytes[offset] {
            case UInt8(ascii: " "): column += 1
            case UInt8(ascii: "\t"): column += tabWidth - column % tabWidth
            case UInt8(ascii: "\n"), UInt8(ascii: "\r"): return nil
            default: return column
            }
            offset += 1
        }
        return nil
    }

    /// The last byte before `upper` (and at or after `lower`) that is not
    /// whitespace or one of `dropping`.
    private static func lastContentByte(
        before upper: UInt32, after lower: UInt32, in bytes: [UInt8], dropping: Set<UInt8> = []
    ) -> UInt32? {
        var offset = Int(min(upper, UInt32(bytes.count)))
        var dropped = false
        while offset > Int(lower) {
            offset -= 1
            let byte = bytes[offset]
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { continue }
            // Only the one trailing `{` or `:` goes, not `::` or `{{`.
            if !dropped, dropping.contains(byte) { dropped = true; continue }
            return UInt32(offset)
        }
        return nil
    }
}
