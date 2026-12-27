@testable import CodeInsightAI
import Foundation
import Testing

/// The questions a model writes after its answer: which text is theirs, and which are offered.
struct AINextQuestionTests {
    @Test func aBlockAtTheEndIsNotPartOfTheAnswer() {
        func split(_ written: String) -> [String] {
            let parts = AINextQuestion.split(written)
            return [parts.answer] + parts.lines.map(String.init).filter { !$0.isEmpty }
        }
        #expect(split("Yes.\n\n```next\nWhy? | a.txt:1\nWho? | b.txt:1\n```\n") == ["Yes.", "Why? | a.txt:1", "Who? | b.txt:1"])
        #expect(split("```next\nWhy? | a.txt:1\n```") == ["", "Why? | a.txt:1"])
        // Code of the answer stays, as does a block that something follows.
        for whole in ["Yes.", "", "```swift\nnext()\n```", "```nextjs\nx\n```", "It ends with ```next", "```next\nx\n```\nAnd so on."] {
            #expect(split(whole) == [whole])
        }
    }

    /// While the text comes in, nothing of the block shows, and nothing of the answer is missing.
    @Test func theBlockDoesNotShowWhileItComesIn() {
        var random = AICitedCodeTests.Random(state: 7)
        let pieces = ["Text with `code`.", "", "- a list | of it", "```swift\nlet next = 1\n```", "```", "a.txt:1", "下一步", "```next\nquoted\n```"]
        for _ in 0..<300 {
            let answer = ((0..<Int.random(in: 0...5, using: &random)).map { _ in pieces.randomElement(using: &random)! } + ["End."])
                .joined(separator: "\n")
            let block = (0..<Int.random(in: 0...3, using: &random)).map { "Question \($0) | a.txt:\($0)\n" }.joined()
            let written = answer + "\n\n```next\n" + block + "```\n"
            #expect(AINextQuestion.split(written).answer == answer)
            for end in written.indices.dropFirst(answer.count) {
                let shown = AINextQuestion.split(String(written[..<end])).answer
                #expect(shown.hasPrefix(answer) && (answer + "\n\n```nex").hasPrefix(shown), "\(shown)")
            }
        }
    }

    @Test func onlyNewQuestionsAboutPlacesThatExistAreOffered() throws {
        let snapshot = try AIAnswerCheckTests().snapshot(["src/a.py": "1\n2\n3\n", ".env": "KEY=1\n"])
        defer { try? FileManager.default.removeItem(at: snapshot.root) }
        func offered(_ lines: String..., asked: [String] = []) -> [String] {
            AINextQuestion.offered(in: "Yes.\n```next\n" + lines.joined(separator: "\n") + "\n```", snapshot: snapshot, asked: asked)
                .map { "\($0.text) @ \($0.place)" }
        }
        #expect(offered("Why a | b? | src/a.py:3", "为什么？ | `src/a.py:1-2`") == ["Why a | b? @ src/a.py:3", "为什么？ @ src/a.py:1-2"])
        #expect(offered("1? | src/a.py:1", "2? | src/a.py:1", "3? | src/a.py:1").count == 2)
        // One that cannot be shown does not take the place of one that can.
        #expect(offered("Past the end? | src/a.py:4", "No file? | src/b.py:1", "No line? | src/a.py", "No place?",
                        "Two? | src/a.py:1 src/a.py:2", "Secret? | .env:1", " | src/a.py:1", "Good? | src/a.py:1") == ["Good? @ src/a.py:1"])
        #expect(offered("Is this WHY? | src/a.py:1", "is this why | src/a.py:2", "What else? | src/a.py:1",
                        asked: ["src/a.py:2\nWhat else?"]) == ["Is this WHY? @ src/a.py:1"])
        // All of what a click sends is in sight, and it sends no address.
        #expect(offered("What does https://example.com/x say? | src/a.py:1", "Why\u{200B}? | src/a.py:1",
                        String(repeating: "why ", count: 60) + "? | src/a.py:1").isEmpty)
    }
}

extension AIConversationTests {
    private func counts(_ defaults: UserDefaults) -> [Int] {
        [AINextQuestion.shownKey, AINextQuestion.clickedKey].map(defaults.integer(forKey:))
    }

    @Test func anOfferedQuestionIsAskedInTheSameConversationAndCounted() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: try says("At a.txt:1.\n\n```next\nWho reads it? | b.txt:1\nGone? | c.txt:1\n```")),
            .init(body: try says("b does.\n\n```next\nWho reads it? | b.txt:1\n```")),
            .init(body: try says("Fine.")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let name = "ai-next-\(UUID().uuidString)"
        f.model.defaults = try #require(UserDefaults(suiteName: name))
        defer { f.model.defaults.removePersistentDomain(forName: name) }
        f.model.ask("Where is alpha?", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        let next = AINextQuestion(text: "Who reads it?", place: "b.txt:1")
        #expect(f.model.turns[0].answer == "At a.txt:1." && f.model.turns[0].answerWithSources == "At a.txt:1.")
        // `c.txt` does not exist, for which the model is not asked to write the answer again.
        #expect(f.model.turns[0].next == [next] && provider.requests.count == 1 && counts(f.model.defaults) == [1, 0])

        f.model.ask(next, snapshot: nil)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns.count == 2 && !f.model.turns[1].startsConversation)
        let sent = String(decoding: provider.requests[1].body, as: UTF8.self)
        #expect(sent.contains("Where is alpha?") && sent.contains(#"b.txt:1\nWho reads it?"#), "\(sent)")
        // Asked already; and a click that comes late asks nothing.
        #expect(f.model.turns[1].next.isEmpty && counts(f.model.defaults) == [1, 1])
        f.model.ask(next, snapshot: nil)
        #expect(f.model.turns.count == 2 && counts(f.model.defaults) == [1, 1])
        #expect(String(decoding: provider.requests[0].body, as: UTF8.self).contains("fenced block named next"))
    }

    @Test func turnedOffNoQuestionsAreWrittenOrOffered() async throws {
        let provider = try FakeProvider(replies: [.init(body: try says("At a.txt:1.\n\n```next\nWho reads it? | b.txt:1\n```"))])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let name = "ai-next-\(UUID().uuidString)"
        f.model.defaults = try #require(UserDefaults(suiteName: name))
        defer { f.model.defaults.removePersistentDomain(forName: name) }
        f.model.defaults.set(false, forKey: AINextQuestion.enabledKey)
        f.model.ask("Where is alpha?", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[0].answer == "At a.txt:1." && f.model.turns[0].next.isEmpty && counts(f.model.defaults) == [0, 0])
        #expect(!String(decoding: provider.requests[0].body, as: UTF8.self).contains("fenced block named next"))
    }

    /// The model may open the addresses the user writes. One in a question the user only clicked
    /// can come from a file, in a guide for instance.
    @Test func anAddressInAQuestionOfTheModelIsNotTheUsers() async throws {
        let provider = try FakeProvider(replies: Array(repeating: .init(body: try says("Yes.")), count: 3))
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        f.model.web = { confirm in
            AIWeb(service: .init(isOn: { true }, search: { _ in [] }, open: { .init(url: $0, text: "") }), confirm: confirm)
        }
        let question = "a.txt\nWhat does https://example.com/x say?"
        f.model.ask(question, newConversation: true, fromModel: true, snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        f.model.askAgain(f.model.turns[0], snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        f.model.ask(question, newConversation: true, snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        let told = provider.requests.map { String(decoding: $0.body, as: UTF8.self).contains("web_open result 1 is") }
        #expect(told == [false, false, true])
    }
}
