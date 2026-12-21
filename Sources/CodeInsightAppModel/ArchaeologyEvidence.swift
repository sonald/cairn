import CodeInsightCore
import CodeInsightGit
import CodeInsightReaderCore
import Foundation

package enum ArchaeologyEvidence {
    package struct Hit: Sendable {
        package let path: String
        package var identity: String { "\(name):\(line)" }
        package let name: String
        package let line: Int
        package let focusLine: Int
        package let source: String
        package let isTest: Bool
    }

    /// Same-file textual candidates, not resolved calls. Parse the whole blob so
    /// methods and nested declarations keep their original language context.
    package static func find(
        root: URL, revision: String, path: String, source: String, mode: LanguageMode, captured: [UInt8]? = nil, selectedLine: Int? = nil
    ) throws -> [Hit] {
        try Task.checkCancellation()
        guard !source.isEmpty,
              let bytes = try captured ?? GitBlame.change(repositoryURL: root, sha: revision, path: path).after,
              bytes.count <= 2 * 1024 * 1024 else { return [] }
        let functions = try DiffCore().functionChanges(left: [], right: bytes, languageMode: mode)
        let target = source.trimmingCharacters(in: .whitespacesAndNewlines)
        var ranges: [(name: String, range: Range<Int>)] = []
        let targetOffset: Int? = selectedLine.map { line in
            var offset = 0
            for _ in 1..<max(1, line) {
                guard let newline = bytes[offset...].firstIndex(of: 10) else { return bytes.count }
                offset = newline + 1
            }
            return offset
        }
        let targetEnd = targetOffset.map { bytes[$0...].firstIndex(of: 10) ?? bytes.count }
        var smallest = Int.max
        var name: String?
        var budget = 8 * 1024 * 1024
        for function in functions {
            try Task.checkCancellation()
            guard let span = function.rightRange, let symbol = function.nameChain.last else { continue }
            let range = Int(span.lowerBound)..<Int(span.upperBound)
            guard range.count <= 128 * 1024 else { continue }
            budget -= range.count
            if budget < 0 { break }
            ranges.append((symbol, range))
            let text = String(decoding: bytes[range], as: UTF8.self)
            if let targetOffset, let targetEnd {
                if range.lowerBound <= targetEnd, range.upperBound > targetOffset, range.count < smallest {
                    name = symbol
                    smallest = range.count
                }
            } else if text.trimmingCharacters(in: .whitespacesAndNewlines) == target {
                name = symbol
            }
        }
        guard let name, !name.isEmpty else { return [] }
        let pattern = #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: name) + #"\s*\("#
        let call = try NSRegularExpression(pattern: pattern)
        var hits: [Hit] = []
        for entry in ranges where entry.name != name {
            try Task.checkCancellation()
            let start = entry.range.lowerBound
            let text = String(decoding: bytes[entry.range], as: UTF8.self)
            guard let match = call.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { continue }
            let prefix = String(decoding: bytes[max(0, start - 128)..<start], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let test = entry.name.lowercased().hasPrefix("test") || prefix.hasSuffix("#[test]")
                || text.hasPrefix("#[test]") || text.hasPrefix("@Test") || prefix.hasSuffix("@Test") || prefix.hasSuffix("#[tokio::test]")
            let line = 1 + bytes[..<start].count(where: { $0 == 10 })
            let focus = line + text.utf16.prefix(match.range.location).count(where: { $0 == 10 })
            hits.append(Hit(path: path, name: entry.name, line: line, focusLine: focus, source: text, isTest: test))
            if hits.count == 16 { break }
        }
        return hits.filter(\.isTest) + hits.filter { !$0.isTest }
    }
}
