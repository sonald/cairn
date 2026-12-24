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

    /// A line without the space around it. Code reads the same when its lines do and all of them
    /// moved right or left alike: putting it into a block does not change what it does.
    private struct Line {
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

    private struct File {
        let bytes: [UInt8]
        let hash: String
        let lines: [Line]
    }

    private let snapshot: AISnapshot
    private var files: [String: File?] = [:]

    init(_ snapshot: AISnapshot) { self.snapshot = snapshot }

    /// A note holds while all it cites reads the same, or when it cites nothing.
    mutating func standing(of note: AIMemory.Note) -> Standing { standing(of: note.cites) }

    mutating func standing(of cites: [AIMemory.Cite]) -> Standing {
        let places = cites.map { place(of: $0) }
        if places.allSatisfy({ if case .same = $0 { true } else { false } }) { return .holds }
        return places.allSatisfy { $0 == .gone } ? .gone : .changed
    }

    mutating func place(of cite: AIMemory.Cite) -> Place {
        let own = file(cite.path)
        if let own, own.hash == cite.fileHash { return .same(path: cite.path, line: cite.line, endLine: cite.endLine) }
        let code = Self.split(Array(cite.code.utf8)).map(Line.init)
        if let own {
            // The nearest, where it is there more than once.
            let starts = own.lines.indices.filter { Self.reads(own.lines[$0...], as: code) }
            if let start = starts.min(by: { abs($0 + 1 - cite.line) < abs($1 + 1 - cite.line) }) {
                return .same(path: cite.path, line: start + 1, endLine: start + code.count)
            }
        }
        guard let symbol = cite.symbol else { return .gone }
        let named = AITools.definitions(named: symbol, in: snapshot).filter { AITools.kindName($0.facet.kind) == cite.kind }
            .map { (path: $0.path, lines: AITools.lines(of: $0.facet, in: $0.index)) }
        if code.count >= Self.minLines, cite.code.count >= Self.minCharacters {
            for (path, lines) in named where path != cite.path && lines.count == code.count {
                if let file = file(path), lines.upperBound <= file.lines.count, Self.reads(file.lines[(lines.lowerBound - 1)...], as: code) {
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
        let before = Array(cite.code.utf8), after = Array(Self.lines(file.bytes)[line - 1..<endLine].joined(separator: "\n").utf8)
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

    private mutating func file(_ path: String) -> File? {
        if let known = files[path] { return known }
        let read = (try? snapshot.bytes(of: path)).map { File(bytes: $0, hash: AIMemory.hash($0), lines: Self.split($0).map(Line.init)) }
        files[path] = .some(read)
        return read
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
    static func lines(_ bytes: [UInt8]) -> [String] { split(bytes).map { String(decoding: $0, as: UTF8.self) } }

    private static func split(_ bytes: [UInt8]) -> [ArraySlice<UInt8>] {
        var lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false)
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }
}
