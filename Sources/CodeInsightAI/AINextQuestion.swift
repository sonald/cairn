import Foundation

/// A question the model offers with its answer, for the reader to ask next with one click. The
/// model writes them after the answer, in a block of their own; Cairn shows those whose place
/// exists and that were not asked yet.
public struct AINextQuestion: Equatable, Sendable {
    public let text: String
    /// The project-relative `path:line` it is about.
    public let place: String

    /// What is sent, in the form of a guide's questions.
    var question: String { place + "\n" + text }

    public static let enabledKey = "ai.next.enabled"
    /// How many answers offered questions, and of how many one was asked. Nothing else is kept.
    public static let shownKey = "ai.next.shown"
    public static let clickedKey = "ai.next.clicked"

    private static let maxCount = 2
    private static let maxLength = 200

    /// For the system prompt. Tried word for word before it went in: "may offer" instead of
    /// "always give one" got none in ten answers.
    static let rules = """
        End with the one or two questions most worth asking next. Cairn shows them as buttons that ask them \
        in this conversation. Put them last, in a fenced block named next, one per line: the question in the \
        language of the answer, then " | " and the one project-relative path:line it is about.
        Choose questions that grow out of the code you read here and would mean nothing in another project; \
        where a reader who does not ask may misread the code or miss a consequence; that this project's code \
        or history can answer without running anything; and that your answer does not already settle. Always \
        give one; give a second only when it is as good.
        """

    /// What the model wrote as the answer and the lines of the block after it, also while the
    /// block is still coming in. A block with more text after it is part of the answer.
    static func split(_ written: String) -> (answer: String, lines: [Substring]) {
        guard let open = written.range(of: "```next", options: .backwards),
              written[..<open.lowerBound].last?.isNewline ?? true else { return (written, []) }
        var lines = written[open.upperBound...].split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.removeFirst().allSatisfy(\.isWhitespace) else { return (written, []) }
        let block = lines.prefix { !$0.hasPrefix("```") }
        let rest = lines.dropFirst(block.count)
        guard rest.first.map({ $0.dropFirst(3) })?.allSatisfy(\.isWhitespace) ?? true,
              rest.dropFirst().allSatisfy({ $0.allSatisfy(\.isWhitespace) }) else { return (written, []) }
        var answer = written[..<open.lowerBound]
        while answer.last?.isWhitespace == true { answer.removeLast() }
        return (String(answer), Array(block))
    }

    /// The questions of `written` to show. A click sends the model's words as a question, and the
    /// model has read text of strangers: all of a question must be short and in sight.
    static func offered(in written: String, snapshot: AISnapshot, asked: [String]) -> [Self] {
        func words(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let asked = asked.map(words)
        var offered: [Self] = []
        for line in split(written).lines where offered.count < maxCount {
            guard let bar = line.range(of: " | ", options: .backwards) else { continue }
            let text = line[..<bar.lowerBound].trimmingCharacters(in: .whitespaces)
            let place = line[bar.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " `"))
            let key = words(text)
            guard !key.isEmpty, text.count <= maxLength, !text.contains("://"), AIWeb.visible(text) == text,
                  // A guide's questions, and these, are asked with their place in front.
                  !asked.contains(where: { $0.hasSuffix(key) }), !offered.contains(where: { words($0.text) == key }),
                  AIAnswerCheck.isPlace(place, in: snapshot)
            else { continue }
            offered.append(Self(text: text, place: place))
        }
        return offered
    }
}
