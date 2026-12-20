@testable import CodeInsightAI
import CodeInsightCore
import CodeInsightReaderCore
import Foundation
import Testing

/// The one scoring call against a stubbed URL loader: what is sent, how busy
/// and failed connections are retried, and that the key never shows.
@Suite(.serialized) struct ScoringClientTests {
    static let key = "test-only-jev-key-5c1e"

    let questions = SkeletonQuestions(bytes: Array("""
        fn main() {
            let config = load();
            let name = config.name.clone();
            run(config);
        }
        fn load() -> Config { Config::default() }
        fn run(config: Config) { config.apply(); }
        """.utf8), language: .rust)!

    func client(
        _ replies: [StubLoader.Reply], key: String? = ScoringClientTests.key, account: String = "0a1b2c3d"
    ) -> (ScoringClient, Pauses) {
        StubLoader.start(replies)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubLoader.self]
        let pauses = Pauses()
        let client = ScoringClient(session: URLSession(configuration: configuration), key: { _ in key }, account: { account }) { seconds in
            pauses.append(seconds)
        }
        return (client, pauses)
    }

    func answers(_ score: Double = 0.7) -> StubLoader.Reply {
        let body = ["answers": Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, ["noul": score]) }),
                    "usage": ["input_tokens": 120]]
        return .status(200, try! JSONSerialization.data(withJSONObject: body))
    }

    /// Fails when the key shows in what an error says about itself.
    func expectNoKey(_ error: any Error) {
        let leaks = String(reflecting: error).contains(Self.key) || "\(error)".contains(Self.key)
            || error.localizedDescription.contains(Self.key)
        #expect(!leaks, "an error description carries the key")
    }

    @Test func sendsOnePostWithTheKeyAndEveryQuestion() async throws {
        let (client, pauses) = client([answers()])
        let scores = try await client.scores(for: questions)
        #expect(scores == Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, 0.7) }))
        let requests = StubLoader.requests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url == URL(string: "https://api.typesafe.ai/v1/systemone"))
        #expect(request.method == "POST" && request.contentType == "application/json")
        // Compared into a Bool, so a failure never prints the header.
        let authorized = request.authorization == "Bearer " + Self.key
        #expect(authorized, "Authorization is not the bearer key")
        #expect(request.timeout == 30)
        #expect([request.body] == questions.requestBodies)
        let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        #expect(body["model"] as? String == "jev-latest" && body["state"] as? String == questions.state)
        let asked = try #require(body["questions"] as? [String: [String: String]])
        #expect(Set(asked.keys) == Set(questions.questions.map(\.id)))
        #expect(asked.values.allSatisfy { $0["type"] == "noul" && !($0["instructions"] ?? "").isEmpty })
        #expect(pauses.values.isEmpty)
    }

    #if os(macOS)
    @Test func journeyRiskIsASeparateDecisionNotInvertedSupport() async throws {
        let reply = Data(#"{"answers":{"p1":{"noul":0.96},"p0":{"noul":0.07}}}"#.utf8)
        let (client, _) = client([.echo(0.1), .status(200, reply)])
        let pairs = [
            (claim: "Inspect the handler next.", evidence: "send(event)"),
            (claim: "The test passed.", evidence: "assert(result == 1)"),
        ]
        let support = try await client.journeySupport(pairs)
        let risks = try await client.journeyRisks(pairs)
        #expect(support == [0.1, 0.1])
        #expect(risks == [0.07, 0.96])
        let requests = StubLoader.requests()
        try #require(requests.count == 2)
        let payloads = try requests.map { request in
            try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        }
        #expect(payloads[0]["state"] as? String == payloads[1]["state"] as? String)
        let questions = try payloads.map { body in
            try #require(body["questions"] as? [String: [String: String]])
        }
        for id in ["p0", "p1"] {
            let instruction = try #require(questions[1][id]?["instructions"])
            #expect(instruction != questions[0][id]?["instructions"])
            #expect(instruction.contains(id))
        }
    }

    @Test func journeySupportKeepsEachAssertionWithItsOwnEvidence() async throws {
        let reply = Data(#"{"answers":{"p1":{"noul":0.15},"p0":{"noul":0.95}}}"#.utf8)
        let (client, _) = client([.status(200, reply)])
        let pairs = [
            (claim: "调用 cancel()", evidence: "if busy { cancel() }"),
            (claim: "cancel directly calls restart", evidence: "func cancel() {}\nfunc restart() {}"),
        ]
        let scores = try await client.journeySupport(pairs)
        #expect(scores == [0.95, 0.15])
        let requests = StubLoader.requests()
        try #require(requests.count == 1)
        let request = requests[0]
        #expect(request.url == URL(string: "https://api.typesafe.ai/v1/systemone"))
        #expect(!String(decoding: request.body, as: UTF8.self).contains(Self.key))
        let body = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        let state = try #require(body["state"] as? String)
        let entries = try JSONDecoder().decode([String: [String: String]].self, from: Data(state.utf8))
        for (index, pair) in pairs.enumerated() {
            #expect(entries["p\(index)"] == ["claim": pair.claim, "evidence": pair.evidence])
        }
    }

    @Test func journeySupportSplitsByEncodedBytesAndRejectsInvalidPairsBeforeSending() async throws {
        let (client, _) = client([.echo(0.8), .echo(0.8)])
        let pair = (claim: "checks input", evidence: String(repeating: "\n", count: 30_000) + "check()")
        // JSON within state within the request expands each newline to three bytes.
        let scores = try await client.journeySupport([pair, pair])
        #expect(scores == [0.8, 0.8])
        let requests = StubLoader.requests()
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.body.count <= SkeletonQuestions.Service.jev.maxRequestBytes })

        StubLoader.start([])
        await #expect(throws: ScoringClient.Failure.invalidEvidence) {
            try await client.journeySupport([pair, ("unsupported", String(repeating: "界", count: 50_001))])
        }
        await #expect(throws: ScoringClient.Failure.invalidEvidence) {
            try await client.journeySupport(Array(repeating: pair, count: 9))
        }
        #expect(StubLoader.requests().isEmpty)
    }
    #endif

    #if os(macOS) && (JOURNEY_EVAL || DEBUG)
    @Test func journeyDecisionsAreBatchedAndPairedByID() async throws {
        let reply = Data(#"{"answers":{"s1":{"noul":0.91},"s0":{"noul":0.08}}}"#.utf8)
        let (client, _) = client([.status(200, reply)])
        let values = try await client.journeyScores(
            question: "Where is the request cancelled?",
            excerpts: ["init()", "request.cancel()"])
        #expect(values == [0.08, 0.91])
        let requests = StubLoader.requests()
        try #require(requests.count == 1)
        let body = try #require(JSONSerialization.jsonObject(with: requests[0].body) as? [String: Any])
        let state = try #require(body["state"] as? String)
        #expect(state.contains("[s1] request.cancel()"))
        #expect(state.contains("Where is the request cancelled?"))
        #expect(!state.contains(Self.key))
    }

    @Test func journeyHintsRespectSnapshotAndKeepLineNumbersAcrossParallelReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = (0..<28).map { "source\($0).swift" }
        for file in files {
            let line = file == "source5.swift" ? "func cancelTool() {}" : "func cancel() {}"
            try (String(repeating: "// 文本\r\n", count: 30) + line + "\r\n")
                .write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        try "func cancelToolAndStop() {}".write(
            to: root.appendingPathComponent("excluded.swift"), atomically: true, encoding: .utf8)
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: files, source: nil, sessions: [])
        let first = try await rankJourney(question: "如何取消工具", snapshot: snapshot, useJev: false)
        let second = try await rankJourney(question: "如何取消工具", snapshot: snapshot, useJev: false)
        #expect(first.candidates == 24)
        #expect(first.ranges.count == 8)
        #expect(first.ranges.first?.path == "source5.swift")
        #expect(first.ranges.map(\.path) == second.ranges.map(\.path))
        #expect(first.ranges.allSatisfy { files.contains($0.path) && $0.first <= 31 && $0.last == 31 })
        let empty = try await rankJourney(question: "noSuchIdentifier", snapshot: snapshot, useJev: true)
        #expect(empty.candidates == 0 && empty.elapsedJev == 0)
    }
    #endif

    @Test func aBusyServiceIsTriedAgainAfterOneThenTwoSeconds() async throws {
        let (client, pauses) = client([.status(429, Data()), .status(529, Data()), answers(0.2)])
        let scores = try await client.scores(for: questions)
        #expect(scores.values.allSatisfy { $0 == 0.2 })
        #expect(StubLoader.requests().count == 3)
        #expect(pauses.values == [1, 2])
    }

    @Test func aServiceStillBusyAfterThreeRetriesFails() async throws {
        let (client, pauses) = client(Array(repeating: .status(529, Data()), count: 5))
        let error = await #expect(throws: ScoringClient.Failure.status(529)) { try await client.scores(for: questions) }
        #expect(StubLoader.requests().count == 4)
        #expect(pauses.values == [1, 2, 4])
        if let error { expectNoKey(error) }
    }

    @Test func aDroppedConnectionIsTriedAgainAndThenFailsAsTransport() async throws {
        let (client, pauses) = client([.drop, answers()])
        _ = try await client.scores(for: questions)
        #expect(StubLoader.requests().count == 2 && pauses.values == [1])

        let (failing, failingPauses) = self.client(Array(repeating: .drop, count: 5))
        let error = await #expect(throws: ScoringClient.Failure.transport) { try await failing.scores(for: questions) }
        #expect(StubLoader.requests().count == 4 && failingPauses.values == [1, 2, 4])
        if let error { expectNoKey(error) }
    }

    @Test func otherStatusesFailAtOnce() async throws {
        let (client, pauses) = client([.status(401, Data("{\"error\":\"bad key\"}".utf8))])
        let error = await #expect(throws: ScoringClient.Failure.status(401)) { try await client.scores(for: questions) }
        #expect(StubLoader.requests().count == 1 && pauses.values.isEmpty)
        if let error { expectNoKey(error) }
    }

    @Test func cancellingStopsTheRequestWithoutARetry() async throws {
        let (client, pauses) = client([.hang])
        let task = Task { try await client.scores(for: questions) }
        while StubLoader.requests().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(StubLoader.requests().count == 1 && pauses.values.isEmpty)
    }

    @Test func missingOrMalformedAnswersAreRejected() async throws {
        let first = try #require(questions.questions.first?.id)
        var partial = Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, ["noul": 0.5]) })
        partial[first] = [:]
        var outOfRange = Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, ["noul": 0.5]) })
        outOfRange[first] = ["noul": 1.5]
        let boolean = Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, ["noul": true]) })
        for body in [Data("not json".utf8), Data("{\"usage\":{}}".utf8),
                     try JSONSerialization.data(withJSONObject: ["answers": boolean]),
                     try JSONSerialization.data(withJSONObject: ["answers": partial]),
                     try JSONSerialization.data(withJSONObject: ["answers": outOfRange])] {
            let (client, _) = client([.status(200, body)])
            let error = await #expect(throws: ScoringClient.Failure.malformedResponse) { try await client.scores(for: questions) }
            if let error { expectNoKey(error) }
        }
    }

    /// Enough statements the rules drop that the questions need several requests.
    static let split: SkeletonQuestions = {
        var source = "fn main() {\n"
        for index in 0..<600 { source += "    let value_\(index) = other::load(\(index));\n" }
        return SkeletonQuestions(bytes: Array((source + "    finish();\n}\nfn finish() {}\n").utf8), language: .rust)!
    }()

    @Test func questionsInSeveralRequestsAreSentTogetherAndScoredAsOne() async throws {
        let split = Self.split
        #expect(split.requestBodies.count > 1)
        let (client, _) = client(Array(repeating: .echo(0.6), count: split.requestBodies.count))
        let scores = try await client.scores(for: split)
        #expect(scores == Dictionary(uniqueKeysWithValues: split.questions.map { ($0.id, 0.6) }))
        #expect(Set(StubLoader.requests().map(\.body)) == Set(split.requestBodies))
    }

    @Test func oneRequestFailingOrUnansweredFailsThemAll() async throws {
        let split = Self.split
        let others = Array(repeating: StubLoader.Reply.echo(0.6), count: split.requestBodies.count - 1)
        let (refused, _) = client([.status(401, Data())] + others)
        await #expect(throws: ScoringClient.Failure.status(401)) { try await refused.scores(for: split) }
        let (unanswered, _) = client([.status(200, Data("{\"answers\":{}}".utf8))] + others)
        await #expect(throws: ScoringClient.Failure.malformedResponse) { try await unanswered.scores(for: split) }
    }

    func asked(_ service: SkeletonQuestions.Service) -> SkeletonQuestions {
        SkeletonQuestions(bytes: Array("""
            fn main() {
                let config = load();
                let name = config.name.clone();
                run(config);
            }
            fn load() -> Config { Config::default() }
            fn run(config: Config) { config.apply(); }
            """.utf8), language: .rust, service: service)!
    }

    @Test func openAIIsAskedAtItsEndpointAndARefusedQuestionGetsNoScore() async throws {
        let questions = asked(.openAI)
        let ids = questions.questions.map(\.id)
        #expect(ids.count >= 2)
        // Answers match by name, whatever their order.
        var list: [[String: Any]] = ids.dropFirst().reversed().map { ["type": "predicate", "name": $0, "probability": 0.8] }
        list.append(["type": "refusal", "name": ids[0]])
        let (answering, _) = client([.status(200, try JSONSerialization.data(withJSONObject: ["model": "gpt-6-luna", "answers": list]))])
        let scores = try await answering.scores(for: questions)
        #expect(scores == Dictionary(uniqueKeysWithValues: ids.dropFirst().map { ($0, 0.8) }))
        let request = try #require(StubLoader.requests().first)
        #expect(request.url == URL(string: "https://api.openai.com/v1/decisions"))
        let authorized = request.authorization == "Bearer " + Self.key
        #expect(authorized, "Authorization is not the bearer key")
        #expect([request.body] == questions.requestBodies)

        // A Jev-shaped reply, an answer without a name and a missing one are no answer.
        let noul = ["answers": Dictionary(uniqueKeysWithValues: ids.map { ($0, ["noul": 0.8]) })]
        let unnamed: [String: Any] = ["answers": ids.map { _ in ["type": "predicate", "probability": 0.8] }]
        let short: [String: Any] = ["answers": ids.dropFirst().map { ["type": "predicate", "name": $0, "probability": 0.8] }]
        for body in [noul, unnamed, short] as [[String: Any]] {
            let (client, _) = client([.status(200, try JSONSerialization.data(withJSONObject: body))])
            await #expect(throws: ScoringClient.Failure.malformedResponse) { try await client.scores(for: questions) }
        }
    }

    @Test func cloudflareIsAskedUnderItsAccountAndAnswersBareOrWrapped() async throws {
        let questions = asked(.cloudflare)
        let answers = ["answers": Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, ["type": "noul", "noul": 0.3]) })]
        for body in [answers, ["result": answers, "success": true]] as [[String: Any]] {
            let (client, _) = client([.status(200, try JSONSerialization.data(withJSONObject: body))])
            let scores = try await client.scores(for: questions)
            #expect(scores == Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, 0.3) }))
            let request = try #require(StubLoader.requests().first)
            #expect(request.url?.absoluteString == "https://api.cloudflare.com/client/v4/accounts/0a1b2c3d/ai/run/@cf/cloudflare/clef")
            #expect([request.body] == questions.requestBodies)
        }
        // No account, or one that would change the address: nothing is sent.
        for account in ["", "0a1b/../x", "a b"] {
            let (client, _) = client([.status(200, Data())], account: account)
            await #expect(throws: ScoringClient.Failure.notConfigured) { try await client.scores(for: questions) }
            #expect(StubLoader.requests().isEmpty)
        }
    }

    @Test func withoutAKeyNothingIsSent() async throws {
        for key in [nil, "  "] {
            let (client, _) = client([answers()], key: key)
            await #expect(throws: ScoringClient.Failure.notConfigured) { try await client.scores(for: questions) }
            #expect(StubLoader.requests().isEmpty)
        }
    }

    @Test func cachedScoresComeBackOnlyForTheSameContentLanguageAndRuleVersion() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jev-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ScoreCache(directory: directory)
        let scores = Dictionary(uniqueKeysWithValues: questions.questions.map { ($0.id, 0.25) })
        #expect(cache.scores(contentHash: "abc", language: .rust) == nil)
        cache.save(scores, contentHash: "abc", language: .rust)
        #expect(cache.scores(contentHash: "abc", language: .rust) == scores)
        #expect(ScoreCache(directory: directory).scores(contentHash: "abc", language: .rust) == scores)
        #expect(cache.scores(contentHash: "abd", language: .rust) == nil)
        #expect(cache.scores(contentHash: "abc", language: .python) == nil)
        // `.tsx` parses the same bytes with another grammar, so its scores are its own.
        #expect(cache.scores(contentHash: "abc", language: .rust, variant: "tsx") == nil)
        #expect(ScoreCache(directory: directory, ruleVersion: SkeletonQuestions.ruleVersion + 1)
            .scores(contentHash: "abc", language: .rust) == nil)
        // Another service's model scored other things.
        #expect(cache.scores(contentHash: "abc", language: .rust, service: .openAI) == nil)
        #expect(cache.scores(contentHash: "abc", language: .rust, service: .cloudflare) == nil)

        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let stored = try String(contentsOf: try #require(files.first), encoding: .utf8)
        for code in ["fn ", "main", "config", "load", "run(", "noul"] {
            #expect(!stored.contains(code), "the cache file holds `\(code)`")
        }
        #expect(try JSONDecoder().decode([String: Double].self, from: Data(stored.utf8)) == scores)
    }
}

final class Pauses: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Int] = []
    func append(_ seconds: Int) { lock.withLock { recorded.append(seconds) } }
    var values: [Int] { lock.withLock { recorded } }
}

/// Answers each request with the next reply, and records what was sent.
final class StubLoader: URLProtocol, @unchecked Sendable {
    enum Reply {
        case status(Int, Data)
        /// 200, with this score for every question of the request it answers.
        case echo(Double)
        case drop
        case hang
    }

    struct Sent {
        let url: URL?
        let method: String?
        let authorization: String?
        let contentType: String?
        let timeout: TimeInterval
        let body: Data
    }

    nonisolated(unsafe) private static var replies: [Reply] = []
    nonisolated(unsafe) private static var sent: [Sent] = []
    private static let lock = NSLock()

    static func start(_ replies: [Reply]) { lock.withLock { self.replies = replies; sent = [] } }
    static func requests() -> [Sent] { lock.withLock { sent } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // Inside a URL loader the body arrives as a stream.
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(buffer, count: count)
            }
            stream.close()
        } else if let data = request.httpBody {
            body = data
        }
        var reply: Reply = Self.lock.withLock {
            Self.sent.append(Sent(
                url: request.url, method: request.httpMethod,
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                contentType: request.value(forHTTPHeaderField: "Content-Type"),
                timeout: request.timeoutInterval, body: body
            ))
            return Self.replies.isEmpty ? .drop : Self.replies.removeFirst()
        }
        if case .echo(let score) = reply {
            let asked = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["questions"] as? [String: Any] ?? [:]
            reply = .status(200, try! JSONSerialization.data(withJSONObject: ["answers": asked.mapValues { _ in ["noul": score] }]))
        }
        switch reply {
        case .status(let code, let data):
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .drop:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        case .hang, .echo:
            break
        }
    }

    override func stopLoading() {}
}
