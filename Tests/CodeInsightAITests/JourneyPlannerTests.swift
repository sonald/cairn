#if os(macOS)
@testable import CodeInsightAI
import Foundation
import Testing

@MainActor
struct JourneyPlannerTests {
    @Test func fencedQualifiedTermsStayLiteral() throws {
        let plan = try parseJourneyPlan("""
        ```json
        [{"claim":"dispatch","terms":["Request::Cancel","helper.send()","--strict"]}]
        ```
        """)
        #expect(plan.first?.terms == ["Request", "Cancel", "helper", "send"])
    }

    @Test func noisyPlanIsolatesUnsafePathsWithoutLosingProtocolTerms() {
        let plan = fastJourneyQueries(#"""
            ```json
            ../secrets \host /var/log src/handler.rs C:\local.go
            feed/notify Worker::handle() foo.decode --dry-run
            worker.send ../../bad ./README --verbose
            ```
            """#, hints: #"let tag = "feed/notify""#)
        #expect(plan.map(\.terms) == [
            ["feed/notify", "Worker::handle", "foo.decode", "--dry-run"],
            ["worker.send", "--verbose"]
        ])
    }

    @Test func groundedSymbolsBypassTheRemotePlanner() async throws {
        let provider = try FakeProvider(replies: [])
        defer { provider.stop() }
        let fixture = try #require(try AIConversationTests().fixture(provider: provider, wire: .openAI))
        let root = fixture.snapshot.root
        defer { try? FileManager.default.removeItem(at: root) }
        try "func dispatchEvent() { receive_event() }".write(
            to: root.appendingPathComponent("worker.swift"), atomically: true, encoding: .utf8)
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: ["worker.swift"], source: nil, sessions: [])
        let access = AIAccess(settings: {
            AIProviderSettings(baseURL: "http://127.0.0.1:\(provider.port)/v1", model: "fixture")
        }, apiKey: { nil }, hasKey: { false })
        let result = try await fastJourneyPlan(
            question: "How does dispatchEvent() reach receive_event?", snapshot: snapshot,
            helper: try #require(try fixture.helpers.get()), access: access)
        #expect(result.local && result.inputTokens == 0 && result.outputBytes == 0)
        #expect(result.queries.flatMap(\.terms).contains("receive_event"))
        #expect(provider.requests.isEmpty)
    }

    @Test func cancellationWhileStreamingCannotLeakTermsIntoTheNextPlan() async throws {
        let queries = [
            JourneyQuery(claim: "入口", terms: ["send", "dispatch"]),
            JourneyQuery(claim: "接收", terms: ["receive", "dispatch"]),
            JourneyQuery(claim: "分支", terms: ["decode", "--strict"]),
            JourneyQuery(claim: "行为", terms: ["testDispatch", "assert"]),
        ]
        let plan = try JSONEncoder().encode(queries)
        let encoded = String(decoding: try JSONEncoder().encode(String(decoding: plan, as: UTF8.self)), as: UTF8.self)
        let body = """
        data: {"id":"p","object":"chat.completion.chunk","created":1,"model":"fixture","choices":[{"index":0,"delta":{"role":"assistant","content":\(encoded)},"finish_reason":null}]}

        data: {"id":"p","object":"chat.completion.chunk","created":1,"model":"fixture","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":51,"completion_tokens":17,"total_tokens":68}}

        data: [DONE]

        """
        let provider = try FakeProvider(replies: [
            .init(body: FakeProvider.fixture("openai-2-answer"), hangAfterEvents: 8),
            .init(body: body),
            .init(body: body.replacingOccurrences(of: "testDispatch", with: "../unexpected")),
        ])
        defer { provider.stop() }
        let harness = AIConversationTests()
        let fixture = try #require(try harness.fixture(provider: provider, wire: .openAI))
        defer { try? FileManager.default.removeItem(at: fixture.snapshot.root) }
        let helper = try #require(try fixture.helpers.get())
        let access = AIAccess(settings: {
            AIProviderSettings(baseURL: "http://127.0.0.1:\(provider.port)/v1", model: "fixture")
        }, apiKey: { nil }, hasKey: { false })
        let interrupted = Task {
            try await planJourney(question: "previous-question", snapshot: fixture.snapshot, helper: helper, access: access)
        }
        try await harness.waitUntil { !provider.requests.isEmpty }
        interrupted.cancel()
        do {
            _ = try await interrupted.value
            Issue.record("A cancelled plan must not complete")
        } catch is CancellationError {}

        let result = try await planJourney(question: "next", snapshot: fixture.snapshot, helper: helper, access: access)
        #expect(result.queries.map(\.terms) == queries.map(\.terms))
        #expect(result.inputTokens == 51)
        #expect(result.outputBytes == plan.count)
        #expect(provider.requests.count == 2)
        let request = try #require(provider.requests.last)
        #expect(!String(decoding: request.body, as: UTF8.self).contains("previous-question"))
        do {
            _ = try await planJourney(question: "invalid", snapshot: fixture.snapshot, helper: helper, access: access)
            Issue.record("Path traversal cannot be a search identifier")
        } catch is AIToolError {}
    }
}
#endif
