import CodeInsightCore
import CodeInsightReaderCore
import Foundation

/// Whether what a note says holds at the version in front: found by looking for the code it is
/// about, each time and from nothing else, so that coming back to a commit gives the same answer.
package struct AIMemoryCheck {
    /// Where cited code is now.
    package enum Place: Equatable, Sendable {
        /// It reads the same; the lines and even the file may be others.
        case same(path: String, line: Int, endLine: Int)
        /// The declaration is there and reads differently.
        case changed(path: String, line: Int, endLine: Int)
        case gone
    }

    package enum Standing: String, Sendable {
        case holds, changed, gone
    }

    /// Shorter code than this may read the same by chance, so it is looked for in its own file only.
    static let minLines = 3
    static let minCharacters = 40

    private let snapshot: AISnapshot
    private var files: [String: (hash: String, lines: [String])?] = [:]

    init(_ snapshot: AISnapshot) { self.snapshot = snapshot }

    /// A note holds while all it cites reads the same, or when it cites nothing.
    mutating func standing(of note: AIMemory.Note) -> Standing {
        let places = note.cites.map { place(of: $0) }
        if places.allSatisfy({ if case .same = $0 { true } else { false } }) { return .holds }
        return places.allSatisfy { $0 == .gone } ? .gone : .changed
    }

    mutating func place(of cite: AIMemory.Cite) -> Place {
        let own = file(cite.path)
        if let own, own.hash == cite.fileHash { return .same(path: cite.path, line: cite.line, endLine: cite.endLine) }
        let code = Self.lines(Array(cite.code.utf8)), plain = Self.plain(code)
        if let own {
            // The nearest, where it is there more than once.
            let starts = own.lines.indices.filter { start in
                start + code.count <= own.lines.count
                    && own.lines[start].trimmingCharacters(in: .whitespaces) == code[0].trimmingCharacters(in: .whitespaces)
                    && Self.plain(Array(own.lines[start..<start + code.count])) == plain
            }
            if let start = starts.min(by: { abs($0 + 1 - cite.line) < abs($1 + 1 - cite.line) }) {
                return .same(path: cite.path, line: start + 1, endLine: start + code.count)
            }
        }
        guard let symbol = cite.symbol else { return .gone }
        let named = AITools.definitions(named: symbol, in: snapshot).filter { AITools.kindName($0.facet.kind) == cite.kind }
            .map { (path: $0.path, lines: AITools.lines(of: $0.facet, in: $0.index)) }
        if code.count >= Self.minLines, cite.code.count >= Self.minCharacters {
            for (path, lines) in named where path != cite.path && lines.count == code.count {
                if let file = file(path), lines.upperBound <= file.lines.count,
                   Self.plain(Array(file.lines[lines.lowerBound - 1..<lines.upperBound])) == plain {
                    return .same(path: path, line: lines.lowerBound, endLine: lines.upperBound)
                }
            }
        }
        let here = named.filter { $0.path == cite.path }
            .min { abs($0.lines.lowerBound - cite.line) < abs($1.lines.lowerBound - cite.line) }
        return here.map { .changed(path: $0.path, line: $0.lines.lowerBound, endLine: $0.lines.upperBound) } ?? .gone
    }

    /// How the code reads now against how it read, as diff lines; nil where it is not `.changed`.
    mutating func difference(from cite: AIMemory.Cite, limit: Int) -> [String]? {
        guard case .changed(let path, let line, let endLine) = place(of: cite), let file = file(path), endLine <= file.lines.count
        else { return nil }
        let before = Array(cite.code.utf8), after = Array(file.lines[line - 1..<endLine].joined(separator: "\n").utf8)
        func text(_ bytes: [UInt8], _ range: Range<Int>?) -> String {
            range.map { String(decoding: bytes[$0], as: UTF8.self).trimmingCharacters(in: .newlines) } ?? ""
        }
        let lines = DiffCore().compare(left: before, right: after).hunks.flatMap { hunk in
            hunk.lines.map { line in
                switch line.kind {
                case .added: "+" + text(after, line.rightByteRange)
                case .removed: "-" + text(before, line.leftByteRange)
                case .context: " " + text(after, line.rightByteRange)
                }
            }
        }
        return lines.count > limit ? lines.prefix(limit) + ["… \(lines.count - limit) more diff lines"] : lines
    }

    private mutating func file(_ path: String) -> (hash: String, lines: [String])? {
        if let known = files[path] { return known }
        let read = (try? snapshot.bytes(of: path)).map { (AIMemory.hash($0), Self.lines($0)) }
        files[path] = .some(read)
        return read
    }

    /// As the reader numbers them; not one more after a last newline.
    static func lines(_ bytes: [UInt8]) -> [String] {
        var lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        if lines.count > 1, lines.last == "" { lines.removeLast() }
        return lines
    }

    /// Without the indentation all lines share and the space at their ends: moving code into a
    /// block does not change what it does.
    static func plain(_ lines: [String]) -> [String] {
        let lines = lines.map { line in String(line.reversed().drop(while: \.isWhitespace).reversed()) }
        let shared = lines.filter { !$0.isEmpty }.map { $0.prefix(while: \.isWhitespace).count }.min() ?? 0
        return lines.map { String($0.dropFirst(shared)) }
    }
}
