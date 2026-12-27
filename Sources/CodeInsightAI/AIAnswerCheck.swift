import CodeInsightCore
import Foundation

/// Whether the places an answer cites exist: a file of the snapshot, a line
/// it has, a source a tool numbered. What the code there says is not judged.
public enum AIAnswerCheck {
    /// `path.ext:line` and `dir/path:line`, with an optional end line.
    public static let citation = try! NSRegularExpression(
        pattern: #"(?<![\w/.-])([\w.\-/]+\.[A-Za-z0-9]+|[\w.\-]+/[\w.\-/]+):(\d+)(?:\s*[-–]\s*(\d+))?"#)

    /// One line per wrong citation, each once. `quoted` is text that is not
    /// the model's, such as a stack trace in the question.
    static func problems(in answer: String, snapshot: AISnapshot, quoted: String) -> [String] {
        var problems: [String] = []
        var counts: [String: Int] = [:]
        let extensions = Set(snapshot.files.map { ($0 as NSString).pathExtension.lowercased() }).subtracting([""])
        let text = answer as NSString
        for match in citation.matches(in: answer, range: NSRange(location: 0, length: text.length)) {
            let whole = text.substring(with: match.range), cited = text.substring(with: match.range(at: 1))
            guard !quoted.contains(cited) else { continue }
            guard let path = snapshot.resolve(cited: cited) else {
                // `127.0.0.1:8080` and `example.com:443` are not files.
                guard extensions.contains((cited as NSString).pathExtension.lowercased()) else { continue }
                let suffix = "/" + AITools.normalized(cited)
                let same = snapshot.files.filter { $0.hasSuffix(suffix) }
                problems.append("\(whole): " + (same.isEmpty ? "the snapshot has no file \(cited)"
                    : "\(same.count) files end in \(cited): " + same.prefix(5).joined(separator: ", ")))
                continue
            }
            let count: Int
            if let known = counts[path] { count = known } else {
                guard let text = try? snapshot.text(of: path) else { continue }
                count = text.count
                counts[path] = count
            }
            let start = Int(text.substring(with: match.range(at: 2))) ?? .max
            let end = match.range(at: 3).location == NSNotFound ? start : Int(text.substring(with: match.range(at: 3))) ?? .max
            if start < 1 || end < start || end > count { problems.append("\(whole): \(path) has \(count) lines") }
        }
        for cited in AISourceCitation.all(in: answer) {
            let whole = text.substring(with: cited.range)
            // Without a line it may be anything, such as a name in a quoted text.
            if let source = snapshot.sources?[cited.number] {
                if cited.lines(in: source) == nil { problems.append("\(whole): @\(cited.number) has \(source.lineCount) lines") }
            } else if cited.start != nil, snapshot.sources != nil, !quoted.contains("@\(cited.number)") {
                problems.append("\(whole): no tool gave the source @\(cited.number)")
            }
        }
        var seen = Set<String>()
        return problems.filter { seen.insert($0).inserted }
    }

    /// Whether `text` is one citation of a snapshot file and nothing else, and its lines exist.
    static func isPlace(_ text: String, in snapshot: AISnapshot) -> Bool {
        let whole = NSRange(location: 0, length: (text as NSString).length)
        guard let match = citation.firstMatch(in: text, range: whole), match.range == whole else { return false }
        return snapshot.resolve(cited: (text as NSString).substring(with: match.range(at: 1))) != nil
            && problems(in: text, snapshot: snapshot, quoted: "").isEmpty
    }

    /// Sent once when there are problems; the answer that follows replaces
    /// the one with them.
    static func request(for problems: [String]) -> String {
        """
        Cairn, not the user, checked the places your answer cites; these do not exist:
        \(problems.prefix(12).map { "- " + $0 }.joined(separator: "\n"))
        Find the right place for each with the tools, or drop the claim if the code does not show it. Then write \
        the complete answer to the user's question again, in the same language. It replaces the one above, so do \
        not mention this check.
        """
    }
}
