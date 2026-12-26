import CodeInsightCore
import Foundation

/// The code an answer cites, kept when the answer ends to tell whether another version of the
/// project still has it. It is looked for anew in each version and from nothing else, so coming
/// back to a version gives the same result.
public struct AICitedCode: Sendable {
    /// What of it reads differently in a version, by the names of the functions or, outside of
    /// one, by the lines as cited (`main.rs:3-9`).
    public struct Difference: Equatable, Sendable {
        /// The version looked at.
        public let snapshot: SnapshotID
        public internal(set) var changed: [String] = []
        /// No longer there, or not yet.
        public internal(set) var missing: [String] = []

        public var isEmpty: Bool { changed.isEmpty && missing.isEmpty }
    }

    /// A line without the space around it. Code reads the same when its lines do and all of them
    /// moved right or left alike: putting it into a block does not change what it does.
    private struct Line: Sendable {
        let indent: Int
        let text: String

        init(_ bytes: ArraySlice<UInt8>) {
            func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0D }
            let start = bytes.firstIndex { !isSpace($0) } ?? bytes.endIndex
            let end = bytes.lastIndex { !isSpace($0) }.map { $0 + 1 } ?? start
            indent = start - bytes.startIndex
            text = String(decoding: bytes[start..<end], as: UTF8.self)
        }
    }

    private struct Piece: Sendable {
        let path: String
        let name: String
        /// Of the declaration `name` is; nil for lines outside of one.
        let kind: String?
        let code: [Line]
    }

    /// Lines of a longer function stand for themselves: most of it is not what the answer is about.
    private static let maxFunction = 200
    /// Lines kept of one answer.
    private static let maxLines = 4_000
    /// Shorter code may be the same in another file by chance.
    private static let minLines = 3

    private var pieces: [Piece] = []

    /// Each place `answer` cites in `snapshot` once, widened to the function around it: a line on
    /// its own says little about whether what was said of it still holds.
    init(in answer: String, _ snapshot: AISnapshot) {
        typealias File = (lines: [Line], declarations: [(name: String, kind: String, lines: ClosedRange<Int>, parent: Int?)])
        var files: [String: File] = [:], taken = Set<String>(), kept = 0
        let text = answer as NSString
        for match in AIAnswerCheck.citation.matches(in: answer, range: NSRange(location: 0, length: text.length)) {
            guard let path = snapshot.resolve(cited: text.substring(with: match.range(at: 1))),
                  let start = Int(text.substring(with: match.range(at: 2)))
            else { continue }
            let end = match.range(at: 3).location == NSNotFound ? start : Int(text.substring(with: match.range(at: 3))) ?? 0
            let file: File
            if let known = files[path] { file = known } else {
                guard let bytes = try? snapshot.bytes(of: path) else { continue }
                // Files without an index have no declarations to widen to.
                file = (Self.lines(bytes), (try? AITools.declarations(in: path, snapshot).items) ?? [])
                files[path] = file
            }
            guard start >= 1, start <= end, end <= file.lines.count else { continue }
            let around = file.declarations.filter {
                $0.lines.contains(start) && $0.lines.contains(end) && $0.lines.upperBound <= file.lines.count
                    && ($0.lines == start...end || $0.lines.count <= Self.maxFunction && ["fn", "function", "method"].contains($0.kind))
            }.min { $0.lines.count < $1.lines.count }
            let lines = around?.lines ?? start...end
            guard kept + lines.count <= Self.maxLines, taken.insert("\(path):\(lines)").inserted else { continue }
            kept += lines.count
            let cited = (path as NSString).lastPathComponent + (start == end ? ":\(start)" : ":\(start)-\(end)")
            pieces.append(Piece(path: path, name: around?.name ?? cited, kind: around?.kind,
                                code: Array(file.lines[(lines.lowerBound - 1)..<lines.upperBound])))
        }
    }

    /// What of it `snapshot` does not have as it was. Code that cannot be read now is left out.
    func difference(in snapshot: AISnapshot, id: SnapshotID) -> Difference {
        var files: [String: [Line]?] = [:]
        func lines(of path: String) -> [Line]? {
            if let known = files[path] { return known }
            let read = (try? snapshot.bytes(of: path)).map(Self.lines)
            files[path] = .some(read)
            return read
        }
        var difference = Difference(snapshot: id)
        for piece in pieces {
            let isThere = snapshot.contains(piece.path)
            if isThere {
                guard let own = lines(of: piece.path) else { continue }
                if own.indices.contains(where: { Self.reads(own[$0...], as: piece.code) }) { continue }
            }
            let named = piece.kind.map { kind in
                AITools.definitions(named: piece.name, in: snapshot).filter { AITools.kindName($0.facet.kind) == kind }
            } ?? []
            // Moved to another file as it was.
            if piece.code.count >= Self.minLines, named.contains(where: { found in
                let range = AITools.lines(of: found.facet, in: found.index)
                guard found.path != piece.path, range.count == piece.code.count, let other = lines(of: found.path) else { return false }
                return Self.reads(other.dropFirst(range.lowerBound - 1), as: piece.code)
            }) { continue }
            // Without its declarations the file cannot say that one is gone.
            let mayHaveIt = isThere && (piece.kind == nil || snapshot.indexed(piece.path) == nil)
            let list = named.isEmpty && !mayHaveIt ? \Difference.missing : \.changed
            if !difference[keyPath: list].contains(piece.name) { difference[keyPath: list].append(piece.name) }
        }
        return difference
    }

    private static func reads(_ lines: ArraySlice<Line>, as code: [Line]) -> Bool {
        guard lines.count >= code.count, lines.first?.text == code.first?.text else { return false }
        var moved: Int?
        return zip(lines, code).allSatisfy { line, before in
            guard line.text == before.text else { return false }
            guard !line.text.isEmpty else { return true }
            defer { moved = line.indent - before.indent }
            return moved == nil || moved == line.indent - before.indent
        }
    }

    /// As the reader numbers them; not one more after a last newline.
    private static func lines(_ bytes: [UInt8]) -> [Line] {
        var lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false)
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        return lines.map(Line.init)
    }
}
