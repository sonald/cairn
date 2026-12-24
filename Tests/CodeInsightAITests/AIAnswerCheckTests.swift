@testable import CodeInsightAI
import CodeInsightCore
import Foundation
import Testing

struct AIAnswerCheckTests {
    func snapshot(_ files: [String: String]) throws -> AISnapshot {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-check-\(UUID().uuidString)")
        for (path, text) in files {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        return AISnapshot(root: root, revision: nil, id: nil, files: Array(files.keys), source: nil, sessions: [])
    }

    @Test func onlyPlacesThatDoNotExistAreProblems() throws {
        let snapshot = try snapshot(["src/a.py": "1\n2\n3\n", "src/x/util.py": "1\n", "test/x/util.py": "1\n"])
        defer { try? FileManager.default.removeItem(at: snapshot.root) }
        func problems(_ answer: String, quoted: String = "") -> [String] {
            AIAnswerCheck.problems(in: answer, snapshot: snapshot, quoted: quoted)
        }
        #expect(problems("See `src/a.py:1-3`, a.py:2 and [a.py:3](src/a.py:3).").isEmpty)
        #expect(problems("It listens on 127.0.0.1:8080, as example.com:443 does; at 12:30.").isEmpty)
        #expect(problems("See a.py:4, a.py:4 and a.py:2-9.") == ["a.py:4: src/a.py has 3 lines", "a.py:2-9: src/a.py has 3 lines"])
        #expect(problems("a.py:3-1").count == 1)
        #expect(problems("See b.py:1.") == ["b.py:1: the snapshot has no file b.py"])
        #expect(problems("x/util.py:1").first?.contains("2 files end in x/util.py") == true)
        // A line of the user's own stack trace is not the model's claim.
        #expect(problems("`b.py:1` in your trace", quoted: "at b.py:1").isEmpty)
        #expect(problems("a.py:99999999999999999999").count == 1)
    }
}

/// What a question carries besides its words, and what happens to an answer
/// that cites places that do not exist.
extension AIConversationTests {
    /// An Anthropic stream that says `text`.
    func says(_ text: String) throws -> String {
        let events: [[String: Any]] = [
            ["type": "message_start", "message": ["id": "m", "type": "message", "role": "assistant", "model": "m",
                                                  "content": [Any](), "usage": ["input_tokens": 10, "output_tokens": 1]]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "end_turn"], "usage": ["output_tokens": 5]],
            ["type": "message_stop"],
        ]
        return try events.map { event in
            "event: \(event["type"]!)\ndata: " + String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self) + "\n\n"
        }.joined()
    }

    @Test func aWrongCitationIsCorrectedOnceWithTheTools() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: try says("Alpha is at a.txt:7.")),
            .init(body: try toolUse("read", ["path": "a.txt"], id: "t1")),
            .init(body: try says("Alpha is at a.txt:1.")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        f.model.ask("Where is alpha?", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }

        #expect(f.model.turns.count == 1)
        #expect(f.model.turns[0].state == .done && f.model.turns[0].answer == "Alpha is at a.txt:1.")
        #expect(f.model.turns[0].steps.map(\.kind) == [.read])
        let asked = String(describing: try #require(provider.requests.dropFirst().first?.json["messages"]))
        #expect(asked.contains("a.txt:7: a.txt has 1 lines"), "\(asked)")
        #expect(f.model.run.used.input == 30, "one task, one budget")
    }

    /// Still wrong, failed or stopped: the reader is left with an answer,
    /// and the model is not asked again.
    @Test func aCorrectionThatDoesNotComeKeepsTheAnswer() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: try says("At a.txt:7.")), .init(body: try says("At a.txt:8.")),
            .init(body: try says("At a.txt:9.")),
            .init(body: #"{"error":"no"}"#, contentType: "application/json", status: "400 Bad Request"),
            .init(body: try says("At b.txt:7.")), .init(body: "", hangAfterEvents: 0),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        f.model.ask("one", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[0].state == .done && f.model.turns[0].answer == "At a.txt:8.")
        #expect(provider.requests.count == 2)

        f.model.ask("two", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[1].state == .done && f.model.turns[1].answer == "At a.txt:9.")

        f.model.ask("three", snapshot: f.snapshot)
        try await waitUntil { provider.requests.count == 6 }
        #expect(f.model.isRunning && f.model.turns[2].answer == "At b.txt:7.", "shown while it is checked")
        f.model.cancel()
        #expect(f.model.turns[2].state == .done && f.model.turns[2].answer == "At b.txt:7.")
    }

    @Test func aTypedQuestionSaysWhatTheReaderShows() async throws {
        typealias Context = AIConversationModel.ReaderContext
        let provider = try FakeProvider(replies: [.init(body: try says("Yes."))])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let context = Context(path: "a.txt", visible: 1...40, caret: 12, revision: nil, snapshot: nil, compared: "0123456789abcdef")
        f.model.ask("What is this file?", reader: context, snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        let sent = String(describing: try #require(provider.requests.last?.json["messages"]))
        #expect(sent.contains("(The reader has a.txt open, lines 1-40 on screen, the caret on line 12; beside it, for comparison, the file at commit 0123456789ab.)"), "\(sent)")
        #expect(f.model.turns[0].question == "What is this file?")

        // Another version's lines are not those the tools read.
        let moved = Context(path: "a.txt", visible: 1...40, caret: 12, revision: "fedcba9876543210",
                            snapshot: SnapshotID(rawValue: UUID()), compared: nil).prompt(in: f.snapshot)
        #expect(moved == "(The reader has a.txt open at commit fedcba987654, not the snapshot your tools read, where the file may differ or be missing.)")
        #expect(Context(path: ".env", visible: nil, caret: nil, revision: nil, snapshot: nil, compared: nil).prompt(in: f.snapshot) == nil)
    }
}
