@testable import CodeInsightAI
import Foundation
import Testing

/// The real helper against a local endpoint replaying recorded DeepSeek
/// streams (Fixtures, recorded 2026-11-18 from deepseek-v4-pro, thinking on).
@MainActor
@Suite(.serialized)
struct AIConversationTests {
    nonisolated static let helperURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent(".build/cairn-ai/release/cairn-ai")

    /// Starts a helper when there is none or the last one stopped, as the app does.
    final class Helpers {
        var current: AIHelper?
        func get() throws -> AIHelper? {
            if let current, current.isRunning { return current }
            current = try AIHelper(executable: AIConversationTests.helperURL)
            return current
        }
    }

    struct Fixture {
        let model: AIConversationModel
        let snapshot: AISnapshot
        let helpers: Helpers
    }

    func fixture(provider: FakeProvider, wire: AIProviderSettings.WireProtocol) throws -> Fixture? {
        guard FileManager.default.isExecutableFile(atPath: Self.helperURL.path) else {
            Issue.record("Build the helper first: bash scripts/build-ai-helper.sh")
            return nil
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "alpha\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try "beta\n".write(to: root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let base = wire == .openAI ? "http://127.0.0.1:\(provider.port)/v1" : "http://127.0.0.1:\(provider.port)"
        let helpers = Helpers()
        let model = AIConversationModel(
            helper: { try helpers.get() },
            settings: { AIProviderSettings(wireProtocol: wire, baseURL: base, model: "deepseek-v4-pro") },
            apiKey: { "test-key" }
        )
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: ["a.txt", "b.txt"], source: nil, sessions: [])
        return Fixture(model: model, snapshot: snapshot, helpers: helpers)
    }

    func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test(arguments: [AIProviderSettings.WireProtocol.openAI, .anthropic])
    func parallelToolCallsRoundTripWithReasoningAndOneResultMessage(wire: AIProviderSettings.WireProtocol) async throws {
        let name = wire == .openAI ? "openai" : "anthropic"
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("\(name)-1-tools")),
            .init(body: FakeProvider.fixture("\(name)-2-answer")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: wire) else { return }
        f.model.ask("What do a.txt and b.txt contain?", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }

        let turn = try #require(f.model.turns.last)
        #expect(turn.state == .done)
        #expect(turn.answer.contains("alpha") && turn.answer.contains("beta"))
        #expect(turn.steps.map(\.kind) == [.read, .read])
        #expect(Set(turn.evidence.map(\.path)) == ["a.txt", "b.txt"])

        let requests = provider.requests
        try #require(requests.count == 2)
        #expect(requests[0].head.hasPrefix(wire == .openAI ? "POST /v1/chat/completions" : "POST /v1/messages"))
        #expect(requests[0].head.lowercased().contains(wire == .openAI ? "authorization: bearer test-key" : "x-api-key: test-key"))
        let messages = try #require(requests[1].json["messages"] as? [[String: Any]])
        if wire == .openAI {
            let assistant = try #require(messages.first { $0["role"] as? String == "assistant" })
            #expect((assistant["tool_calls"] as? [Any])?.count == 2)
            #expect(!((assistant["reasoning_content"] as? String) ?? "").isEmpty)
            let results = messages.filter { $0["role"] as? String == "tool" }.compactMap { $0["content"] as? String }
            #expect(results.count == 2 && results.allSatisfy { $0.contains("alpha") || $0.contains("beta") })
        } else {
            let assistant = try #require(messages.first { $0["role"] as? String == "assistant" })
            let blocks = try #require(assistant["content"] as? [[String: Any]])
            #expect(blocks.contains { $0["type"] as? String == "thinking" && !(($0["signature"] as? String) ?? "").isEmpty })
            #expect(blocks.filter { $0["type"] as? String == "tool_use" }.count == 2)
            let last = try #require(messages.last)
            let results = try #require(last["content"] as? [[String: Any]])
            #expect(results.filter { $0["type"] as? String == "tool_result" }.count == 2)
        }
    }

    /// An answered question is on disk for the next conversation, which is told how much there is.
    @Test func anAnsweredQuestionIsKeptForLaterConversations() async throws {
        let answer = FakeProvider.fixture("openai-2-answer")
        let provider = try FakeProvider(replies: [.init(body: FakeProvider.fixture("openai-1-tools"))] + Array(repeating: .init(body: answer), count: 3))
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        let folder = try AIMemoryTests.Folder()
        f.model.memory = { folder.memory(of: $0) }
        for (question, isNew) in [("What do a.txt and b.txt contain?", true), ("And together?", false), ("Another matter", true)] {
            f.model.ask(question, newConversation: isNew, snapshot: f.snapshot)
            try await waitUntil { !f.model.isRunning }
            await f.model.keeping?.value
        }
        let kept = folder.memory(of: f.snapshot.root).records().map { record -> (String, AIMemory.Turn)? in
            if case .turn(let turn) = record.content { (record.id, turn) } else { nil }
        }.compactMap { $0 }
        #expect(kept.map(\.1.question) == ["What do a.txt and b.txt contain?", "And together?", "Another matter"])
        #expect(kept.map(\.1.conversation) == [kept[0].0, kept[0].0, kept[2].0])
        let first = kept[0].1
        #expect(first.answer == f.model.turns[0].answer && first.steps.map(\.kind) == ["read", "read"] && first.model == "deepseek-v4-pro")
        #expect(first.cites == AIMemory.cites(in: first.answer, f.snapshot) && first.cites != nil)
        #expect(first.input == 380 + 506 && first.output > 0 && first.at == .init())

        func sent(_ request: FakeProvider.Received) -> (system: String, tools: [String]) {
            let messages = request.json["messages"] as? [[String: Any]] ?? [], tools = request.json["tools"] as? [[String: Any]] ?? []
            return (messages.first?["content"] as? String ?? "", tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        }
        let requests = provider.requests.map(sent)
        #expect(requests.count == 4 && requests.allSatisfy { Set($0.tools).isSuperset(of: ["recall", "remember"]) })
        #expect(requests[0].system.contains("earlier questions: 0.") && requests[3].system.contains("earlier questions: 2."))
        #expect(!requests[3].system.contains("And together?"), "only numbers go in the system prompt")
    }

    /// Nothing is kept of a question without an answer, of one about a file that may hold secrets,
    /// or while the user has it off; and one that could not be written says so and keeps its answer.
    @Test func whatIsNotKept() async throws {
        let answer = FakeProvider.fixture("openai-2-answer")
        let provider = try FakeProvider(replies: [.init(body: "", hangAfterEvents: 0)] + Array(repeating: .init(body: answer), count: 4))
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        let folder = try AIMemoryTests.Folder(), memory = folder.memory(of: f.snapshot.root)
        func ask(_ question: String, about selection: AIConversationModel.Selection? = nil, isNew: Bool = true) async throws {
            f.model.ask(question, about: selection, newConversation: isNew, snapshot: f.snapshot)
            try await waitUntil { !f.model.isRunning }
            await f.model.keeping?.value
        }
        f.model.memory = { folder.memory(of: $0) }
        f.model.ask("stopped", snapshot: f.snapshot)
        try await waitUntil { provider.requests.count == 1 }
        f.model.cancel()
        try await ask("secret", about: .init(path: ".env", startLine: 1, endLine: 1, text: "TOKEN=1"))
        try await ask("and then?", isNew: false)
        #expect(f.model.turns.suffix(2).allSatisfy { $0.state == .done && $0.snapshot.memory == nil })
        f.model.memory = { _ in nil }
        try await ask("off")
        #expect(memory.records().isEmpty)
        for request in provider.requests.dropFirst() {
            #expect(!String(decoding: request.body, as: UTF8.self).contains("\"recall\""))
        }

        let blocked = folder.url.appendingPathComponent("file")
        try Data().write(to: blocked)
        f.model.memory = { AIMemory(root: $0, in: blocked) }
        try await ask("unwritable")
        let last = try #require(f.model.turns.last)
        #expect(last.state == .done && !last.answer.isEmpty && last.memoryError != nil)
        #expect(f.model.turns.dropLast().allSatisfy { $0.memoryError == nil })
    }

    /// The recorded answer, cut off at the output limit.
    func cutOffAnswer(_ wire: AIProviderSettings.WireProtocol) -> String {
        wire == .openAI
            ? FakeProvider.fixture("openai-2-answer").replacingOccurrences(
                of: #""finish_reason":"stop""#, with: #""finish_reason":"length""#)
            : FakeProvider.fixture("anthropic-2-answer").replacingOccurrences(
                of: #""stop_reason":"end_turn""#, with: #""stop_reason":"max_tokens""#)
    }

    /// The cut-off reply was paid for, so it counts with the rounds before
    /// it; the next question starts from nothing.
    @Test(arguments: [AIProviderSettings.WireProtocol.openAI, .anthropic])
    func aTruncatedAnswerKeepsTheTextReportsTheOutputLimitAndCounts(wire: AIProviderSettings.WireProtocol) async throws {
        let name = wire == .openAI ? "openai" : "anthropic"
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("\(name)-1-tools")),
            .init(body: cutOffAnswer(wire)),
            .init(body: FakeProvider.fixture("\(name)-2-answer")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: wire) else { return }
        f.model.ask("one answer", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        let turn = try #require(f.model.turns.last)
        #expect(!turn.answer.isEmpty)
        #expect(turn.state == .failed("the model's reply was cut off at the output limit"))
        #expect(f.model.run.used == (wire == .openAI
            ? AIRoundUsage(input: 380 + 506, cached: 0 + 256, output: 104 + 13)
            : AIRoundUsage(input: 380 + 554, cached: 256 + 512, output: 152 + 21)))

        f.model.ask("again", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns.last?.state == .done)
        #expect(f.model.run.used == (wire == .openAI
            ? AIRoundUsage(input: 506, cached: 256, output: 13) : AIRoundUsage(input: 554, cached: 512, output: 21)))
    }

    /// What a round reports after it was cancelled or replaced belongs to no
    /// request, and a failure without usage adds nothing.
    @Test func onlyTheCurrentRoundsFailureCounts() async throws {
        let provider = try FakeProvider(replies: [.init(body: "", hangAfterEvents: 0), .init(body: "", hangAfterEvents: 0)])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        let usage = AIRoundUsage(input: 900, cached: 640, output: 50)
        f.model.ask("first", snapshot: f.snapshot)
        let first = f.model.run.round
        f.model.cancel()
        f.model.run.handle(.failed("late", usage: usage), round: first)
        #expect(f.model.run.used == AIRoundUsage())
        #expect(f.model.turns[0].state == .cancelled)

        f.model.ask("second", snapshot: f.snapshot)
        f.model.run.handle(.failed("late", usage: usage), round: first)
        #expect(f.model.run.used == AIRoundUsage() && f.model.isRunning)
        f.model.run.handle(.failed("cut off", usage: usage), round: f.model.run.round)
        #expect(f.model.run.used == usage && f.model.turns[1].state == .failed("cut off"))
        // The same event twice is counted once.
        f.model.run.handle(.failed("cut off", usage: usage), round: f.model.run.round)
        #expect(f.model.run.used == usage)
        f.model.run.reset()
    }

    @Test func cancelledRoundLeavesItsAnswerAndTheNextQuestionWorks() async throws {
        let provider = try FakeProvider(replies: [.init(body: FakeProvider.fixture("openai-2-answer"), hangAfterEvents: 8)])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        f.model.ask("first", snapshot: f.snapshot)
        try await waitUntil { f.model.turns.last?.state == .answering }
        f.model.cancel()
        let partial = f.model.turns[0].answer
        #expect(f.model.turns[0].state == .cancelled)

        provider.enqueue(.init(body: FakeProvider.fixture("openai-2-answer")))
        f.model.ask("second", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[1].state == .done)
        #expect(f.model.turns[1].answer.contains("beta"))
        #expect(f.model.turns[0].answer == partial)
        // The cancelled turn was rolled back so the follow-up sends no consecutive
        // user messages on the same conversation.
        let messages = try #require(provider.requests.last?.json["messages"] as? [[String: Any]])
        #expect(messages.filter { $0["role"] as? String == "user" }.count == 1)
    }

    /// A question from the code: the answer so far stays to be read, the
    /// model starts without it, and each turn keeps the snapshot it read.
    @Test func aNewConversationKeepsTheEarlierTurnsButNotTheirContext() async throws {
        let provider = try FakeProvider(replies: [.init(body: FakeProvider.fixture("openai-2-answer"), hangAfterEvents: 8)])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        f.model.ask("first question", snapshot: f.snapshot)
        try await waitUntil { f.model.turns.last?.state == .answering }
        let partial = f.model.turns[0].answer
        let earlierRound = f.model.run.round
        #expect(!partial.isEmpty)

        provider.enqueue(.init(body: FakeProvider.fixture("openai-2-answer")))
        let commit = AISnapshot(root: f.snapshot.root, revision: "abc1234", id: nil, files: ["a.txt"], source: nil, sessions: [])
        f.model.ask("second question", about: .init(path: "a.txt", startLine: 1, endLine: 1, text: "alpha"),
                    newConversation: true, snapshot: commit)
        f.model.run.handle(.text("late"), round: earlierRound)
        try await waitUntil { !f.model.isRunning }

        #expect(f.model.turns.map(\.state) == [.cancelled, .done])
        #expect(f.model.turns[0].answer == partial)
        #expect(!f.model.turns[1].answer.contains("late"))
        #expect(f.model.turns.map(\.startsConversation) == [true, true])
        #expect(f.model.turns.map(\.snapshot.revision) == [nil, "abc1234"])
        #expect(f.model.snapshot?.revision == "abc1234")
        let sent = String(describing: try #require(provider.requests.last?.json["messages"]))
        #expect(sent.contains("second question") && !sent.contains("first question"))

        // Typing in the panel goes on with the newer one.
        provider.enqueue(.init(body: FakeProvider.fixture("openai-2-answer")))
        f.model.ask("third question", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns.last?.startsConversation == false)
        #expect(f.model.turns.last?.snapshot.revision == "abc1234")
        let followUp = String(describing: try #require(provider.requests.last?.json["messages"]))
        #expect(followUp.contains("second question") && !followUp.contains("first question"))

        f.model.reset()
        #expect(f.model.turns.isEmpty && f.model.snapshot == nil)
    }

    @Test func helperExitFailsTheRoundAndTheNextQuestionStartsAnotherHelper() async throws {
        let provider = try FakeProvider(replies: [.init(body: FakeProvider.fixture("openai-2-answer"), hangAfterEvents: 8)])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        f.model.ask("first", snapshot: f.snapshot)
        try await waitUntil { f.model.turns.last?.state == .answering }
        let first = try #require(f.helpers.current)
        kill(first.processIdentifier, SIGKILL)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[0].state == .failed(AIHelper.exitedMessage))

        provider.enqueue(.init(body: FakeProvider.fixture("openai-2-answer")))
        f.model.ask("second", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[1].state == .done)
        #expect(f.helpers.current !== first)
    }

    /// A model that never stops calling tools must not run up a bill: past
    /// the budget its lookups are refused, and after the closing rounds the
    /// turn stops.
    @Test func aModelThatKeepsCallingToolsIsStoppedAfterTheBudget() async throws {
        let rounds = AIConversationModel.maxRounds + 1 + AIRun.closingRounds
        let provider = try FakeProvider(replies: Array(repeating: .init(body: FakeProvider.fixture("openai-1-tools")), count: rounds + 3))
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        f.model.ask("loop", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }

        let turn = try #require(f.model.turns.last)
        #expect(turn.state == .failed("roundLimit"))
        #expect(turn.steps.count == AIConversationModel.maxRounds * 2)
        try await Task.sleep(for: .milliseconds(300))
        let requests = provider.requests
        #expect(requests.count == rounds)
        let lastResults = (requests.last?.json["messages"] as? [[String: Any]] ?? [])
            .suffix(2).compactMap { $0["content"] as? String }
        #expect(lastResults.count == 2 && lastResults.allSatisfy { $0.hasPrefix("not run: the tool budget is used up") })
        #expect(lastResults.last?.hasSuffix("| closing, rounds left: 1") == true)
    }

    /// The model sees what it used after each round, once, as the last line
    /// of the round's last result, and nothing there tells it what to do.
    @Test(arguments: [AIProviderSettings.WireProtocol.openAI, .anthropic])
    func eachRoundEndsWithWhatItUsed(wire: AIProviderSettings.WireProtocol) async throws {
        let name = wire == .openAI ? "openai" : "anthropic"
        let provider = try FakeProvider(replies: [
            .init(body: reporting(29_800, "\(name)-1-tools")),
            .init(body: reporting(40_000, "\(name)-1-tools")),
            .init(body: FakeProvider.fixture("\(name)-2-answer")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: wire) else { return }
        f.model.ask("q", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns.last?.state == .done)

        let results = sentResults(try #require(provider.requests.last), wire: wire).results
        try #require(results.count == 4)
        #expect(!results[0].contains("[usage]") && !results[2].contains("[usage]"))
        let lines = [results[1], results[3]].map { $0.split(separator: "\n").last.map(String.init) ?? "" }
        #expect(lines[0].hasPrefix("[usage] round 1 | context 30k/80k | total in 30k (cached \(wire == .openAI ? "0), out 104" : "256), out 152") | 0."), "\(lines)")
        #expect(lines[1].hasPrefix("[usage] round 2 | context 40k/80k | total in 70k (cached \(wire == .openAI ? "0), out 208" : "512), out 304") | 0."), "\(lines)")
        #expect(lines.allSatisfy { $0.hasSuffix(" min") }, "\(lines)")
    }

    /// Some providers report no usage; the line then leaves the tokens out.
    @Test func aRoundWithoutReportedUsageShowsNoTokens() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("openai-1-tools").replacingOccurrences(of: "\"usage\":{", with: "\"unknown\":{")),
            .init(body: FakeProvider.fixture("openai-2-answer")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        f.model.ask("q", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        let answered = sentResults(try #require(provider.requests.last), wire: .openAI)
        let last = try #require(answered.results.last)
        #expect(last.contains(#/\n\[usage\] round 1 \| 0\.\d min$/#), "\(last)")
    }

    /// A recorded stream reporting `tokens` of input instead of what it used.
    func reporting(_ tokens: Int, _ fixture: String) -> String {
        FakeProvider.fixture(fixture).replacingOccurrences(
            of: #""(input|prompt)_tokens":\d+"#, with: "\"$1_tokens\":\(tokens)", options: .regularExpression)
    }

    /// The tool results the last request sent, and whether it sent reasoning back.
    func sentResults(_ request: FakeProvider.Received, wire: AIProviderSettings.WireProtocol) -> (results: [String], reasoning: Bool) {
        let messages = request.json["messages"] as? [[String: Any]] ?? []
        if wire == .openAI {
            return (messages.filter { $0["role"] as? String == "tool" }.compactMap { $0["content"] as? String },
                    messages.contains { !(($0["reasoning_content"] as? String) ?? "").isEmpty })
        }
        let blocks = messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }
        return (blocks.filter { $0["type"] as? String == "tool_result" }.compactMap { $0["content"] as? String },
                blocks.contains { $0["type"] as? String == "thinking" })
    }

    /// A round whose input is over the budget gets refusals instead of
    /// results; the next question goes out with the old results cleared and,
    /// on Anthropic, without the earlier thinking, which Claude would reject
    /// once an earlier message changed (a 400, measured 2026-11-21).
    @Test(arguments: [AIProviderSettings.WireProtocol.openAI, .anthropic])
    func aLongConversationIsToldToAnswerAndTheNextQuestionClearsOldResults(wire: AIProviderSettings.WireProtocol) async throws {
        let name = wire == .openAI ? "openai" : "anthropic"
        let provider = try FakeProvider(replies: [
            .init(body: reporting(AIConversationModel.answerAbove + 1, "\(name)-1-tools")),
            .init(body: reporting(AIConversationModel.trimAbove + 1, "\(name)-2-answer")),
            .init(body: FakeProvider.fixture("\(name)-2-answer")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: wire) else { return }
        f.model.ask("first", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[0].state == .done)
        #expect(f.model.turns[0].steps.isEmpty)
        let answered = sentResults(try #require(provider.requests.last), wire: wire)
        #expect(answered.results.count == 2 && answered.results.allSatisfy { $0.contains("budget") })

        f.model.ask("second", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(f.model.turns[1].state == .done)
        let trimmed = sentResults(try #require(provider.requests.last), wire: wire)
        #expect(trimmed.results.count == 2 && trimmed.results.allSatisfy { $0.contains("cleared") })
        // OpenAI-compatible providers do not bind reasoning to the history, so it stays.
        #expect(trimmed.reasoning == (wire == .openAI))
    }

    /// A question the provider rejects as longer than the model's context is
    /// sent once more with the earlier tool results cleared.
    @Test func aQuestionRejectedAsTooLongIsRetriedWithOldResultsCleared() async throws {
        let tooLong = #"{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 1048577 tokens > 1048576 maximum"}}"#
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("anthropic-1-tools")),
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
            .init(body: tooLong, contentType: "application/json", status: "400 Bad Request"),
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        f.model.ask("first", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        f.model.ask("second", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }

        #expect(f.model.turns[1].state == .done)
        // The rejected request used nothing; the one sent again counts once.
        #expect(f.model.run.used == AIRoundUsage(input: 554, cached: 512, output: 21))
        let requests = provider.requests
        try #require(requests.count == 4)
        #expect(sentResults(requests[2], wire: .anthropic).results.allSatisfy { $0.contains("alpha") || $0.contains("beta") })
        let retried = sentResults(requests[3], wire: .anthropic)
        #expect(retried.results.count == 2 && retried.results.allSatisfy { $0.contains("cleared") })
        #expect(!retried.reasoning)
    }

    /// An Anthropic stream with one tool call.
    func toolUse(_ name: String, _ input: [String: Any], id: String, inputTokens: Int = 10) throws -> String {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
        let events: [[String: Any]] = [
            ["type": "message_start", "message": ["id": "m", "type": "message", "role": "assistant", "model": "m",
                                                  "content": [Any](), "usage": ["input_tokens": inputTokens, "output_tokens": 1]]],
            ["type": "content_block_start", "index": 0, "content_block": ["type": "tool_use", "id": id, "name": name, "input": [String: Any]()]],
            ["type": "content_block_delta", "index": 0, "delta": ["type": "input_json_delta", "partial_json": json]],
            ["type": "content_block_stop", "index": 0],
            ["type": "message_delta", "delta": ["stop_reason": "tool_use"], "usage": ["output_tokens": 5]],
            ["type": "message_stop"],
        ]
        return try events.map { event in
            "event: \(event["type"]!)\ndata: " + String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self) + "\n\n"
        }.joined()
    }

    /// Scripts are one more tool next to the direct ones, offered where the
    /// helper can run them. The trace keeps the code and what it called.
    @Test func aQuestionCanMixDirectCallsAndScripts() async throws {
        let code = "for path in files():\n    print(path, read(path).strip())"
        let provider = try FakeProvider(replies: [
            .init(body: try toolUse("read", ["path": "a.txt"], id: "t1")),
            .init(body: try toolUse("python", ["code": code], id: "t2")),
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        f.model.script = { AIScript(executable: Self.helperURL) }
        f.model.ask("What is in these files?", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }

        let turn = try #require(f.model.turns.last)
        #expect(turn.state == .done)
        #expect(turn.steps.map(\.kind) == [.read, .script])
        #expect(turn.steps.last?.script?.code == code)
        #expect(turn.steps.last?.script?.calls == ["files()", #"read("a.txt")"#, #"read("b.txt")"#])
        func offered(_ request: FakeProvider.Received) -> [String] {
            (request.json["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        }
        #expect(offered(provider.requests[0]) == ["read", "search", "symbol", "history", "outline", "changes", "python"])
        let messages = try #require(provider.requests[2].json["messages"] as? [[String: Any]])
        let result = try #require((messages.last?["content"] as? [[String: Any]])?.first?["content"] as? String)
        #expect(result.hasPrefix("a.txt alpha\nb.txt beta\n(3 function calls returned "), "\(result)")

        // Without the helper to run them there is nothing to offer.
        f.model.script = { nil }
        f.model.ask("And now?", newConversation: true, snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        #expect(!offered(try #require(provider.requests.last)).contains("python"))
    }

    /// A guide is written through the shared loop: the model reads, hands in
    /// a draft, gets the checker's errors back, fixes them, and the accepted
    /// guide is saved by file content (out of date once the file changes).
    @Test func aGuideIsCheckedFixedSavedAndMarkedStaleWhenTheFileChanges() async throws {
        let bad = "---\ntitle: a.txt\n---\nAlpha at `L9`.\n```ask\nWhy?\n```\n"
        let good = "---\ntitle: a.txt\n---\nAlpha at `L1` and `b.txt:1`.\n```ask\nWhy?\n```\n"
        let provider = try FakeProvider(replies: [
            .init(body: try toolUse("read", ["path": "a.txt"], id: "t1")),
            .init(body: try toolUse("submit_guide", ["draft": bad], id: "t2", inputTokens: AIConversationModel.answerAbove + 1)),
            .init(body: try toolUse("submit_guide", ["draft": good], id: "t3", inputTokens: AIConversationModel.answerAbove + 1)),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("guides-\(UUID().uuidString)")
        let model = AIGuideModel(
            helper: { try f.helpers.get() },
            settings: { AIProviderSettings(wireProtocol: .anthropic, baseURL: "http://127.0.0.1:\(provider.port)", model: "m") },
            apiKey: { "k" },
            directory: directory)
        model.show(path: "a.txt", in: f.snapshot)
        #expect(model.guide == nil)
        model.generate(language: "English")
        try await waitUntil { !model.state.isRunning }

        #expect(model.state == .done)
        #expect(model.steps.map(\.kind) == [.read])
        try await waitUntil { !model.isStale }
        #expect(model.guide?.draft == good && model.isStale == false)
        let fixRequest = try #require(provider.requests.last?.json["messages"] as? [[String: Any]])
        let returned = fixRequest.flatMap { $0["content"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "tool_result" }.compactMap { $0["content"] as? String }
        #expect(returned.last?.contains("L4: 9-9 is not inside the file (1-1)") == true, "\(returned)")

        model.show(path: "b.txt", in: f.snapshot)
        #expect(model.guide == nil)
        model.show(path: "a.txt", in: f.snapshot)
        try await waitUntil { !model.isStale }
        #expect(model.guide?.draft == good && model.isStale == false)
        let reference = f.snapshot.root.appendingPathComponent("b.txt")
        try "edited".write(to: reference, atomically: true, encoding: .utf8)
        model.show(path: "a.txt", in: f.snapshot)
        await model.verification?.value
        #expect(model.isStale)
        try "beta\n".write(to: reference, atomically: true, encoding: .utf8)
        try "alpha changed\n".write(to: f.snapshot.root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        model.show(path: "a.txt", in: f.snapshot)
        #expect(model.guide?.draft == good && model.isStale)
    }

    /// Out of budget, a draft can still be fixed until the closing rounds are
    /// used up; then the last one is kept to look at, not saved.
    @Test func aGuideThatRunsOutOfBudgetKeepsItsLastDraftUnsaved() async throws {
        let bad = "---\ntitle: a.txt\n---\nAlpha at `L9`.\n```ask\nWhy?\n```\n"
        let over = AIConversationModel.answerAbove + 1
        let provider = try FakeProvider(replies: try (1...AIRun.closingRounds + 2).map {
            .init(body: try toolUse("submit_guide", ["draft": bad], id: "t\($0)", inputTokens: over))
        })
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let directory = f.snapshot.root.appendingPathComponent("guides")
        let model = AIGuideModel(
            helper: { try f.helpers.get() },
            settings: { AIProviderSettings(wireProtocol: .anthropic, baseURL: "http://127.0.0.1:\(provider.port)", model: "m") },
            apiKey: { "k" }, directory: directory)
        model.show(path: "a.txt", in: f.snapshot)
        model.generate(language: "English")
        #expect(model.rejectedDraft == nil)
        try await waitUntil { !model.state.isRunning }

        #expect(model.state == .failed("contextLimit"))
        #expect(provider.requests.count == 1 + AIRun.closingRounds)
        #expect(model.rejectedDraft?.draft == bad)
        #expect(model.rejectedDraft?.problems.count == 1)
        #expect(model.guide == nil && !FileManager.default.fileExists(atPath: directory.path))
        model.show(path: "b.txt", in: f.snapshot)
        #expect(model.rejectedDraft == nil)
        model.show(path: "a.txt", in: f.snapshot)
        #expect(model.rejectedDraft?.draft == bad)
        try "changed\n".write(to: f.snapshot.root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        model.show(path: "a.txt", in: f.snapshot)
        #expect(model.rejectedDraft == nil)
    }

    /// A round that ends with text counts as well: over the limit, the
    /// reminder goes on in closing.
    @Test func aTextRoundOverTheLimitClosesTheRemindedRun() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: reporting(AIConversationModel.answerAbove + 1, "anthropic-2-answer")),
            .init(body: try toolUse("read", ["path": "a.txt"], id: "t1")),
            .init(body: try toolUse("submit_guide", ["draft": "Alpha at `L1`.\n```ask\nWhy?\n```"], id: "t2")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let model = AIGuideModel(
            helper: { try f.helpers.get() },
            settings: { AIProviderSettings(wireProtocol: .anthropic, baseURL: "http://127.0.0.1:\(provider.port)", model: "m") },
            apiKey: { "k" }, directory: f.snapshot.root.appendingPathComponent("guides"))
        model.show(path: "a.txt", in: f.snapshot)
        model.generate(language: "English")
        try await waitUntil { !model.state.isRunning }
        #expect(model.state == .done && model.steps.isEmpty)
        let sent = sentResults(try #require(provider.requests.last), wire: .anthropic).results
        #expect(sent.count == 1 && sent[0].hasPrefix("not run:") && sent[0].contains("total in 81k"), "\(sent)")
    }

    /// The reminder to hand in the guide continues the task: it does not
    /// give the model a fresh budget.
    @Test func theReminderToHandInAGuideDoesNotRestartTheBudget() async throws {
        let over = AIConversationModel.answerAbove + 1
        let provider = try FakeProvider(replies: [
            .init(body: try toolUse("read", ["path": "a.txt"], id: "t1", inputTokens: over)),
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
            .init(body: try toolUse("read", ["path": "a.txt"], id: "t2")),
            .init(body: try toolUse("submit_guide", ["draft": "Alpha at `L1`.\n```ask\nWhy?\n```"], id: "t3")),
        ])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let model = AIGuideModel(
            helper: { try f.helpers.get() },
            settings: { AIProviderSettings(wireProtocol: .anthropic, baseURL: "http://127.0.0.1:\(provider.port)", model: "m") },
            apiKey: { "k" }, directory: f.snapshot.root.appendingPathComponent("guides"))
        model.show(path: "a.txt", in: f.snapshot)
        model.generate(language: "English")
        try await waitUntil { !model.state.isRunning }
        #expect(model.state == .done && model.steps.isEmpty)
        let results = sentResults(try #require(provider.requests.last), wire: .anthropic).results
        #expect(results.count == 2 && results.allSatisfy { $0.hasPrefix("not run:") })
        #expect(results.last?.hasSuffix("rounds left: 3") == true)
    }

    @Test func aGuideFinishesInItsOriginalProjectAfterSwitchingProjects() async throws {
        let draft = "Alpha at `L1`.\n```ask\nWhy?\n```"
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
            .init(body: try toolUse("submit_guide", ["draft": draft], id: "guide")),
        ])
        defer { provider.stop() }
        guard let original = try fixture(provider: provider, wire: .anthropic),
              let other = try fixture(provider: provider, wire: .anthropic) else { return }
        let directory = original.snapshot.root.appendingPathComponent("guides")
        let model = AIGuideModel(
            helper: { try original.helpers.get() },
            settings: { AIProviderSettings(wireProtocol: .anthropic, baseURL: "http://127.0.0.1:\(provider.port)", model: "m") },
            apiKey: { "k" }, directory: directory)
        model.show(path: "a.txt", in: original.snapshot)
        model.generate(language: "English")
        model.show(path: "a.txt", in: other.snapshot)
        #expect(!model.isRunningHere)
        try await waitUntil { !model.state.isRunning }
        #expect(model.state == .done && model.guide == nil)
        model.show(path: "a.txt", in: other.snapshot)
        #expect(model.guide == nil)
        model.show(path: "a.txt", in: original.snapshot)
        #expect(model.guide?.draft == draft && !model.isStale)
    }

    /// Settings offers the endpoint's own model list; each protocol has its
    /// own path and key header.
    @Test(arguments: [AIProviderSettings.WireProtocol.openAI, .anthropic])
    func modelListComesFromTheConfiguredEndpoint(wire: AIProviderSettings.WireProtocol) async throws {
        let provider = try FakeProvider(replies: [
            .init(body: #"{"data":[{"id":"m-b"},{"id":"m-a"}]}"#, contentType: "application/json"),
        ])
        defer { provider.stop() }
        guard FileManager.default.isExecutableFile(atPath: Self.helperURL.path) else {
            Issue.record("Build the helper first: bash scripts/build-ai-helper.sh"); return
        }
        let helper = try AIHelper(executable: Self.helperURL)
        let base = wire == .openAI ? "http://127.0.0.1:\(provider.port)/v1" : "http://127.0.0.1:\(provider.port)"
        let result = await AIConversationModel.listModels(
            AIProviderSettings(wireProtocol: wire, baseURL: base), apiKey: "test-key", helper: helper)
        #expect(result == .models(["m-a", "m-b"]))
        let head = try #require(provider.requests.first?.head)
        #expect(head.hasPrefix("GET /v1/models"))
        #expect(head.lowercased().contains(wire == .openAI ? "authorization: bearer test-key" : "x-api-key: test-key"))
    }

    /// Code from Compare's other side is not in the snapshot the tools read.
    @Test func aSelectionFromAnotherCommitNamesIt() {
        typealias Selection = AIConversationModel.Selection
        let current = Selection(path: "a.rs", startLine: 3, endLine: 4, text: "x\ny\n")
        #expect(current.prompt == "The user selected a.rs lines 3-4:\n```\nx\ny\n```")
        let long = String(repeating: "x\n", count: AITools.maxSelectionLines + 1)
        let old = Selection(path: "a.rs", startLine: 1, endLine: 1000, text: long, revision: "abc1234").prompt
        #expect(old.hasPrefix("The user selected a.rs lines 1-1000 as of commit abc1234."))
        #expect(old.contains("not the snapshot your tools read"))
        #expect(!old.contains("read the file for the rest"))
    }

    @Test func eventsOfAnEarlierRoundDoNotReachTheCurrentTurn() async throws {
        let provider = try FakeProvider(replies: [.init(body: "", hangAfterEvents: 0)])
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .openAI) else { return }
        f.model.ask("q", snapshot: f.snapshot)
        let current = f.model.run.round
        f.model.run.handle(.text("stale"), round: current - 1)
        #expect(f.model.turns.last?.answer == "")
        f.model.run.handle(.text("fresh"), round: current)
        #expect(f.model.turns.last?.answer == "fresh")
        f.model.cancel()
    }

    /// Asking again while the last round's tool calls have no results (the
    /// user cancelled while tools ran) must not send those calls unanswered.
    @Test(arguments: [AIProviderSettings.WireProtocol.openAI, .anthropic])
    func askingAfterACancelDuringToolsDropsTheUnansweredCalls(wire: AIProviderSettings.WireProtocol) async throws {
        let name = wire == .openAI ? "openai" : "anthropic"
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("\(name)-1-tools")),
            .init(body: FakeProvider.fixture("\(name)-2-answer")),
        ])
        defer { provider.stop() }
        guard FileManager.default.isExecutableFile(atPath: Self.helperURL.path) else {
            Issue.record("Build the helper first: bash scripts/build-ai-helper.sh"); return
        }
        let helper = try AIHelper(executable: Self.helperURL)
        final class Events: @unchecked Sendable { let lock = NSLock(); var list: [AIHelperEvent] = [] }
        let events = Events()
        helper.observe("c") { _, event in events.lock.withLock { events.list.append(event) } }
        let base = wire == .openAI ? "http://127.0.0.1:\(provider.port)/v1" : "http://127.0.0.1:\(provider.port)"
        let config: [String: Any] = ["protocol": wire.rawValue, "base_url": base, "model": "m", "api_key": "k"]
        func last() -> AIHelperEvent? { events.lock.withLock { events.list.last } }
        helper.send(["type": "ask", "conversation": "c", "config": config, "text": "first", "round": 1,
                     "tools": AITools.specs, "system": "s"])
        try await waitUntil { if case .toolCalls = last() { true } else { false } }
        helper.send(["type": "cancel", "conversation": "c"])
        helper.send(["type": "ask", "conversation": "c", "config": config, "text": "second", "round": 2])
        try await waitUntil { if case .done = last() { true } else { false } }

        let messages = try #require(provider.requests.last?.json["messages"] as? [[String: Any]])
        let roles = messages.map { $0["role"] as? String ?? "" }
        #expect(roles.filter { $0 == "assistant" }.isEmpty, "\(roles)")
        #expect(roles.filter { $0 == "user" }.count == 1)
    }

    /// Orphan tool results without matching pending assistant tool calls must be
    /// rejected without corrupting the conversation history.
    @Test func orphanToolResultsAreRejectedWithoutCorruptingHistory() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("openai-2-answer")),
        ])
        defer { provider.stop() }
        guard FileManager.default.isExecutableFile(atPath: Self.helperURL.path) else {
            Issue.record("Build the helper first: bash scripts/build-ai-helper.sh"); return
        }
        let helper = try AIHelper(executable: Self.helperURL)
        final class Events: @unchecked Sendable { let lock = NSLock(); var list: [AIHelperEvent] = [] }
        let events = Events()
        helper.observe("c-orphan") { _, event in events.lock.withLock { events.list.append(event) } }
        let base = "http://127.0.0.1:\(provider.port)/v1"
        let config: [String: Any] = ["protocol": "openai", "base_url": base, "model": "m", "api_key": "k"]
        func last() -> AIHelperEvent? { events.lock.withLock { events.list.last } }

        helper.send(["type": "ask", "conversation": "c-orphan", "config": config, "text": "hi", "round": 1,
                     "tools": AITools.specs, "system": "s"])
        try await waitUntil { if case .done = last() { true } else { false } }

        helper.send([
            "type": "tool_results",
            "conversation": "c-orphan",
            "round": 2,
            "results": [["call_id": "missing-id", "content": "bogus"]],
        ])
        try await waitUntil { if case .failed = last() { true } else { false } }
        #expect(provider.requests.count == 1)
    }

    /// Accepting a terminal tool submission must close the helper conversation
    /// so no dangling assistant tool-call turn is left behind at idle.
    @Test func acceptedTerminalSubmissionClosesTheHelperConversation() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("openai-1-tools")),
        ])
        defer { provider.stop() }
        guard FileManager.default.isExecutableFile(atPath: Self.helperURL.path) else {
            Issue.record("Build the helper first: bash scripts/build-ai-helper.sh"); return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-term-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "alpha\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: ["a.txt"], source: nil, sessions: [])
        let helper = try AIHelper(executable: Self.helperURL)
        let run = AIRun(
            helper: { helper },
            tools: AITools.specs,
            maxRounds: 4,
            answerAbove: 50_000,
            trimAbove: 40_000,
            terminal: AIRun.Terminal(name: "read") { _ in nil }
        )
        var submitted = false
        run.update = { update in
            if case .submitted = update { submitted = true }
        }
        let base = "http://127.0.0.1:\(provider.port)/v1"
        run.ask("submit", in: snapshot, system: "s") {
            ["protocol": "openai", "base_url": base, "model": "m", "api_key": "k"]
        }
        try await waitUntil { submitted }
        #expect(!run.isRunning)
        #expect(!run.hasConversation)
    }

    /// Code words must not decide the language: "hooks.after_tool_use 返回什么"
    /// read as English and would have asked for an English answer.
    @Test func theLanguageNoteFollowsTheProseNotTheCode() {
        #expect(AIConversationModel.languageNote(for: "Who can change the result?")?.contains("English") == true)
        #expect(AIConversationModel.languageNote(for: "hooks.after_tool_use 返回什么")?.contains("Chinese") == true)
        #expect(AIConversationModel.languageNote(for: "`run()` 谁调用")?.contains("Chinese") == true)
        #expect(AIConversationModel.languageNote(for: "AgentActor handle_tool_finished") == nil)
    }
}
