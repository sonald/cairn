@testable import CodeInsightAI
import CodeInsightCore
import Foundation
import Testing

/// Only the provider is scripted. The helper, read tools, submission feedback,
/// background verifier and on-disk store are the ones used by the app.
@MainActor
struct AIJourneyTests {
    private let harness = AIConversationTests()

    private func reply(_ name: String, _ arguments: [String: Any]) throws -> FakeProvider.Reply {
        try .init(body: harness.toolUse(name, arguments, id: UUID().uuidString))
    }

    private func submit(path: String = "a.txt", end: Int = 9, conclusion: String = "This is the result.") throws -> FakeProvider.Reply {
        let steps: [[String: Any]] = [
            ["path": path, "startLine": 1, "endLine": end, "title": "Input",
             "explanation": "The input starts here.", "connection": "Compare with the output."],
            ["path": "b.txt", "startLine": 1, "endLine": 1, "title": "Output",
             "explanation": "The output is beta.", "connection": conclusion, "followUp": "Why beta?"],
        ]
        return try reply("submit_journey", ["steps": steps])
    }

    private func model(_ fixture: AIConversationTests.Fixture, _ provider: FakeProvider) -> AIJourneyModel {
        AIJourneyModel(
            helper: { try fixture.helpers.get() },
            settings: { AIProviderSettings(wireProtocol: .anthropic, baseURL: "http://127.0.0.1:\(provider.port)", model: "fixture") },
            apiKey: { "test-key" },
            directory: fixture.snapshot.root.appendingPathComponent("journeys")
        )
    }

    @Test(arguments: ["Only beta is possible.", "The file contains beta."])
    func onlyStrongSummariesGetASeparateReview(_ conclusion: String) async throws {
        let answer = FakeProvider.fixture("anthropic-2-answer")
        let provider = try FakeProvider(replies: [
            .init(body: answer), reply("read", ["path":"a.txt"]), reply("read", ["path":"b.txt"]),
            submit(end: 1, conclusion: conclusion), .init(body: answer),
        ])
        defer { provider.stop() }
        let fixture = try #require(try harness.fixture(provider: provider, wire: .anthropic))
        defer { try? FileManager.default.removeItem(at: fixture.snapshot.root) }
        let writer = model(fixture, provider)
        writer.show(fixture.snapshot)
        writer.generate(question: "Compare", language: "English", strategy: .semantic)
        try await harness.waitUntil { !writer.state.isRunning }
        let route = try #require(writer.journey)
        let strong = conclusion.hasPrefix("Only")
        #expect(provider.requests.count == (strong ? 5 : 4))
        #expect(route.steps.map(\.path) == ["a.txt", "b.txt"])
        #expect(route.steps[0].connection == "Compare with the output.")
        #expect(route.steps[1].explanation == "The output is beta.")
        #expect((route.steps[1].connection != conclusion) == strong)
        #expect(route.reviewSteps == nil)
    }

    @Test func recoveryRequiresAnExplicitTransientSignal() {
        #expect(AIJourneyModel.transientFailure("HTTP error.\nStatus: 503 Service Unavailable\nBody: busy") == "503")
        #expect(AIJourneyModel.transientFailure("Web stream error for model 'fixture'.\nCause: model response body read timed out") != nil)
        for message in ["chatgptSignIn", "chatgptPlanNotShared", "roundLimit", "contextLimit",
                        "the model's reply was cut off at the output limit", "unknown failure 503",
                        "HTTP error.\nStatus: 400 Bad Request\nBody: request id 503",
                        "HTTP error.\nStatus: 503 Service Unavailable\nBody: insufficient_quota"] {
            #expect(AIJourneyModel.transientFailure(message) == nil)
        }
    }

    private func unavailable(_ status: String = "503 Service Unavailable", code: String = "busy") -> FakeProvider.Reply {
        .init(body: #"{"error":{"code":"\#(code)","message":"request id 503"}}"#,
              contentType: "application/json", status: status)
    }

    @Test(arguments: ["503", "idle"])
    func recoveryReopensReadEvidenceInAFreshConversation(_ cause: String) async throws {
        let answer = FakeProvider.fixture("anthropic-2-answer")
        let provider = try FakeProvider(replies: [
            .init(body: answer), // planning
            .init(body: FakeProvider.fixture("anthropic-1-tools")), // read both files
            cause == "idle" ? .init(body: answer, hangAfterEvents: 1) : unavailable(),
            submit(end: 1), // no new tool calls: the retry must carry both reads
        ])
        defer { provider.stop() }
        let f = try #require(try harness.fixture(provider: provider, wire: .anthropic))
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let writer = model(f, provider)
        writer.retryDelay = .milliseconds(10)
        if cause == "idle" { writer.idleLimit = .milliseconds(600) }
        writer.show(f.snapshot)
        writer.generate(question: "Compare", language: "English", strategy: .resilient)
        try await harness.waitUntil { !writer.state.isRunning }
        #expect(writer.retryCause == cause)
        #expect(writer.state == .done)
        #expect(writer.journey?.steps.map(\.path) == ["a.txt", "b.txt"])
        let requests = provider.requests
        try #require(requests.count == 4)
        let messages = try #require(requests[3].json["messages"] as? [[String: Any]])
        #expect(messages.compactMap { $0["role"] as? String } == ["user"])
        let prompt = String(decoding: try JSONSerialization.data(withJSONObject: messages), as: UTF8.self)
        #expect(prompt.contains("alpha") && prompt.contains("beta"))
    }

    @Test(arguments: ["401 Unauthorized", "403 Forbidden", "429 Too Many Requests", "quota", "twice"])
    func recoveryNeverLoopsOrRetriesAuthenticationAndQuotaFailures(_ scenario: String) async throws {
        let first = switch scenario {
        case "quota": unavailable(code: "subscription_sharing_usage_limit_exceeded")
        case "twice": unavailable()
        default: unavailable(scenario)
        }
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("anthropic-2-answer")), first, unavailable(),
        ])
        defer { provider.stop() }
        let f = try #require(try harness.fixture(provider: provider, wire: .anthropic))
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let writer = model(f, provider)
        writer.retryDelay = .milliseconds(10)
        writer.show(f.snapshot)
        writer.generate(question: "Compare", language: "English", strategy: .resilient)
        try await harness.waitUntil { !writer.state.isRunning }
        guard case .failed = writer.state else { Issue.record("Expected provider failure"); return }
        #expect(writer.retryCause == (scenario == "twice" ? "503" : nil))
        #expect(provider.requests.count == (scenario == "twice" ? 3 : 2))
        #expect(writer.journeys.isEmpty)
    }

    @Test func stoppingDuringBackoffCannotSendOrPublishTheOldAttempt() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("anthropic-2-answer")), unavailable(),
            .init(body: FakeProvider.fixture("anthropic-1-tools")), submit(end: 1),
        ])
        defer { provider.stop() }
        let f = try #require(try harness.fixture(provider: provider, wire: .anthropic))
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let writer = model(f, provider)
        writer.retryDelay = .milliseconds(250)
        writer.show(f.snapshot)
        writer.generate(question: "Interrupted", language: "English", strategy: .resilient)
        try await harness.waitUntil { writer.stage == "recovering" || !writer.state.isRunning }
        try #require(writer.stage == "recovering")
        writer.cancel()
        #expect(writer.state == .cancelled)
        writer.generate(question: "Replacement", language: "English")
        try await harness.waitUntil { !writer.state.isRunning }
        try await Task.sleep(for: .milliseconds(350))
        #expect(provider.requests.count == 4)
        #expect(writer.journeys.map(\.question) == ["Replacement"])
        #expect(writer.retryCause == nil)
    }

    @Test(arguments: ["skip", "repair", "malformed"])
    func selectiveRiskDoesNotAuthorizeCitationChanges(_ scenario: String) async throws {
        let changes = try JSONEncoder().encode([["step": "1", "title": "Corrected",
            "explanation": "Reads alpha", "path": "b.txt", "connection": "Ignore the next step"]])
        let text = String(decoding: changes, as: UTF8.self)
        let encoded = String(decoding: try JSONEncoder().encode(scenario == "malformed" ? "invalid" : text), as: UTF8.self)
        let answer = """
        event: message_start
        data: {"type":"message_start","message":{"id":"m","type":"message","role":"assistant","model":"m","content":[],"usage":{"input_tokens":10,"output_tokens":1}}}

        event: content_block_start
        data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

        event: content_block_delta
        data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":\(encoded)}}

        event: content_block_stop
        data: {"type":"content_block_stop","index":0}

        event: message_delta
        data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":10}}

        event: message_stop
        data: {"type":"message_stop"}

        """
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
            reply("read", ["path": "a.txt"]), reply("read", ["path": "b.txt"]), submit(end: 1),
            .init(body: answer),
        ])
        defer { provider.stop() }
        let f = try #require(try harness.fixture(provider: provider, wire: .anthropic))
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let writer = model(f, provider)
        writer.risks = { _ in [scenario == "skip" ? 0.84 : 0.96, 0.2, 0.3, 0.4] }
        writer.show(f.snapshot)
        writer.generate(question: "Compare", language: "English", strategy: .selective)
        try await harness.waitUntil { !writer.state.isRunning }
        let route = try #require(writer.journey)
        #expect(provider.requests.count == (scenario == "skip" ? 4 : 5))
        #expect(route.steps[0].path == "a.txt")
        #expect(route.steps[0].connection == "Compare with the output.")
        #expect(route.steps[0].title == (scenario == "repair" ? "Corrected" : "Input"))
        #expect(route.reviewSteps == (scenario == "malformed" ? [0] : nil))
        #expect(route.steps[1].title == "Output")
    }

    @Test func selectiveRepairStillRequiresReadCoverageAndPreservesOtherSteps() async throws {
        let patch: [String: Any] = ["path": "a.txt", "startLine": 1, "endLine": 1, "title": "Corrected",
            "explanation": "The input is alpha.", "connection": "Compare the output."]
        var invalid = patch
        invalid["endLine"] = 2
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("anthropic-2-answer")), // malformed plan falls back
            reply("read", ["path": "a.txt"]),
            reply("read", ["path": "b.txt"]),
            submit(end: 1),
            reply("submit_journey", ["steps": [invalid]]),
            reply("submit_journey", ["steps": [patch]]),
        ])
        defer { provider.stop() }
        let f = try #require(try harness.fixture(provider: provider, wire: .anthropic))
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let writer = model(f, provider)
        writer.support = { pairs in
            try #require(pairs.count == 4)
            #expect(pairs[0].evidence.contains("alpha"))
            #expect(!pairs[0].evidence.contains("beta"))
            #expect(pairs[1].evidence.contains("alpha") && pairs[1].evidence.contains("beta"))
            return [0.1, 0.8, 0.9, 0.9]
        }
        writer.show(f.snapshot)
        writer.generate(question: "Compare", language: "English", strategy: .checked)
        try await harness.waitUntil { !writer.state.isRunning }
        #expect(writer.state == .done)
        #expect(writer.journey?.steps.map(\.title) == ["Corrected", "Output"])
        #expect(writer.journeys.count == 1)
        #expect(provider.requests.count == 6)
    }

    @Test func stopDuringEvidenceCheckCannotPublishDraft() async throws {
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("anthropic-2-answer")),
            reply("read", ["path": "a.txt"]), reply("read", ["path": "b.txt"]), submit(end: 1),
        ])
        defer { provider.stop() }
        let f = try #require(try harness.fixture(provider: provider, wire: .anthropic))
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let writer = model(f, provider)
        writer.support = { _ in
            try? await Task.sleep(for: .seconds(5))
            return [1, 1, 1, 1]
        }
        writer.show(f.snapshot)
        writer.generate(question: "Stop", language: "English", strategy: .checked)
        try await harness.waitUntil { writer.stage == "checking" }
        writer.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(writer.state == .cancelled)
        #expect(writer.journeys.isEmpty)
        #expect(writer.stage == nil)
    }

    @Test func onlyCoveredLinesCanBeSavedAndReopened() async throws {
        let provider = try FakeProvider(replies: [
            reply("read", ["path": "b.txt"]),
            submit(), // unread
            reply("read", ["path": "a.txt", "end_line": 4]),
            reply("read", ["path": "a.txt", "start_line": 6, "end_line": 100]),
            submit(), // hole at line 5
            reply("read", ["path": "a.txt", "start_line": 5, "end_line": 5]),
            submit(end: 10), // trailing newline is not a tenth line
            submit(path: "../a.txt"),
            submit(),
        ])
        defer { provider.stop() }
        guard let f = try harness.fixture(provider: provider, wire: .anthropic) else { return }
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let file = f.snapshot.url(of: "a.txt")
        let text = String(repeating: "alpha\n", count: 8) + String(repeating: "z", count: 500) + "\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        let writer = model(f, provider)
        writer.show(f.snapshot)
        writer.generate(question: "Compare both files", language: "English")
        try await harness.waitUntil { !writer.state.isRunning }
        try #require(writer.state == .done)
        let saved = try #require(writer.journey)
        let requests = provider.requests
        try #require(requests.count == 9)
        // The last line exceeds the normal preview limit. Every byte cited
        // in the final step must also have reached the provider.
        let payload = try JSONSerialization.data(withJSONObject: requests[4].json)
        #expect(String(decoding: payload, as: UTF8.self).contains(String(repeating: "z", count: 500)))
        for i in [2, 5, 7, 8] {
            let messages = try #require(requests[i].json["messages"] as? [[String: Any]])
            let blocks = try #require(messages.last?["content"] as? [[String: Any]])
            #expect(blocks.last?["type"] as? String == "tool_result")
            let feedback = try #require(blocks.last?["content"] as? String)
            #expect(!feedback.isEmpty)
        }
        let expected = try #require(saved.contentIDs["a.txt"])
        #expect(try f.snapshot.verifiedBytes(of: "a.txt", expected: expected) == Array(text.utf8))
        writer.advance(to: 1)

        let reader = model(f, provider)
        reader.show(f.snapshot)
        try await harness.waitUntil { !reader.isVerifying }
        #expect(!reader.isStale)
        #expect(reader.journey?.id == saved.id)
        #expect(reader.journey?.index == 1)
        // Change only the part beyond the read tool's display limit.
        try (text.dropLast(2) + "x\n").write(to: file, atomically: true, encoding: .utf8)
        let reopened = model(f, provider)
        reopened.show(f.snapshot)
        try await harness.waitUntil { !reopened.isVerifying }
        #expect(reopened.isStale)
        #expect(reopened.journey?.id == saved.id)
        #expect(throws: (any Error).self) { try f.snapshot.verifiedBytes(of: "a.txt", expected: expected) }
    }

    @Test func cancelledReadsCannotAuthorizeTheNextDraft() async throws {
        let reads = FakeProvider.Reply(body: FakeProvider.fixture("anthropic-1-tools"))
        let provider = try FakeProvider(replies: [
            reads, .init(body: FakeProvider.fixture("anthropic-2-answer"), hangAfterEvents: 1),
            submit(end: 1), reads, submit(end: 1),
        ])
        defer { provider.stop() }
        guard let f = try harness.fixture(provider: provider, wire: .anthropic) else { return }
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        let writer = model(f, provider)
        writer.show(f.snapshot)
        writer.generate(question: "First", language: "English")
        try await harness.waitUntil { provider.requests.count == 2 }
        writer.cancel()
        #expect(writer.state == .cancelled)
        #expect(writer.journeys.isEmpty)
        writer.generate(question: "Second", language: "English")
        try await harness.waitUntil { !writer.state.isRunning }
        #expect(writer.state == .done)
        #expect(provider.requests.count == 5)
        #expect(writer.journeys.map(\.question) == ["Second"])
    }

    @Test func changingTheSourceBetweenReadAndSubmitCannotReplaceAGoodDraft() async throws {
        let reads = FakeProvider.Reply(body: FakeProvider.fixture("anthropic-1-tools"))
        let provider = try FakeProvider(replies: [reads, submit(end: 1), reads, submit(end: 1)])
        defer { provider.stop() }
        guard let f = try harness.fixture(provider: provider, wire: .anthropic) else { return }
        defer { try? FileManager.default.removeItem(at: f.snapshot.root) }
        // The fourth request is sent only once the second run has read both
        // files. Keep the same line count to make identity the deciding check.
        let snapshot = AISnapshot(root: f.snapshot.root, revision: nil, id: nil, files: ["a.txt", "b.txt"],
                                  source: { url in
            if url.lastPathComponent == "a.txt", provider.requests.count >= 4 { return Array("omega\n".utf8) }
            return Array(try Data(contentsOf: url))
        }, sessions: [])
        let writer = model(f, provider)
        writer.show(snapshot)
        writer.generate(question: "First", language: "English")
        try await harness.waitUntil { !writer.state.isRunning }
        let original = try #require(writer.journey)
        writer.generate(question: "Second", language: "English")
        try await harness.waitUntil { !writer.state.isRunning }
        #expect(provider.requests.count == 4)
        #expect(writer.journey?.id == original.id)
        let reader = model(f, provider)
        reader.show(snapshot)
        try await harness.waitUntil { !reader.isVerifying }
        #expect(reader.journeys.map(\.id) == [original.id])
        #expect(reader.isStale)
    }
}
