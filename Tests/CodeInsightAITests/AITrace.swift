@testable import CodeInsightAI
import Foundation
import Testing

/// Writes down what one test's helper and provider saw, in the order it happened. After the
/// tests, scripts/check-ai-traces.py asks TLC whether the model in
/// specs/tla/AIRunProtocol.tla allows each recorded conversation.
final class AITrace: @unchecked Sendable {
    /// scripts/ci.sh empties it before a run.
    static let directory = AIConversationTests.helperURL
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ai-traces")

    private let lock = NSLock()
    private let file: FileHandle

    /// `oneRun`: a single AIRun uses the helper, so its conversations are checked as one sequence.
    init(oneRun: Bool = false) throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let test = (Test.current?.name ?? "test").prefix { $0 != "(" }
        let url = Self.directory.appendingPathComponent("\(test)-\(UUID().uuidString.prefix(8)).jsonl")
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        if oneRun { write("one run", [:]) }
    }

    func observe(_ helper: AIHelper?) {
        helper?.trace = { [self] sent, line in
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
            // No key, prompt or tool output: the model has only the order of the lines.
            let kept = object.filter { ["type", "conversation", "round", "text"].contains($0.key) }
            write(sent ? "send" : "recv", kept)
        }
    }

    func request(_ body: [String: Any]) {
        write("request", ["messages": body["messages"] ?? []])
    }

    /// An ask that could not get its settings leaves nothing else to see but a gap in the rounds.
    func askFailed() { write("ask failed", [:]) }

    private func write(_ event: String, _ line: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: ["ev": event, "line": line]) else { return }
        data.append(0x0A)
        lock.withLock { try? file.write(contentsOf: data) }
    }
}

/// Asks, cancels and resets at random moments while the provider answers in every way it can,
/// so that the recorded runs reach the orders the written tests do not.
@MainActor
@Suite(.serialized)
struct AITraceTests {
    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// A reply in either wire protocol: `text`, then a call of `tool`, then why it stopped.
    static func reply(_ wire: AIProviderSettings.WireProtocol, text: String?, tool: String?, cutOff: Bool) -> FakeProvider.Reply {
        func line(_ object: [String: Any]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
        }
        guard wire == .anthropic else {
            func chunk(_ delta: [String: Any], finish: Any = NSNull()) -> String {
                "data: " + line(["id": "c", "object": "chat.completion.chunk", "created": 1, "model": "m",
                                 "choices": [["index": 0, "delta": delta, "finish_reason": finish]]]) + "\n\n"
            }
            var body = chunk(["role": "assistant", "content": ""])
            if let text { body += chunk(["content": text]) }
            if let tool {
                body += chunk(["tool_calls": [["index": 0, "id": "call-1", "type": "function",
                                               "function": ["name": tool, "arguments": "{\"path\":\"a.txt\"}"]]]])
            }
            body += chunk([:], finish: cutOff ? "length" : tool == nil ? "stop" : "tool_calls")
            return .init(body: body + "data: [DONE]\n\n")
        }
        func event(_ name: String, _ fields: [String: Any]) -> String {
            "event: \(name)\ndata: " + line(fields.merging(["type": name]) { first, _ in first }) + "\n\n"
        }
        var body = event("message_start", ["message": [
            "id": "m", "type": "message", "role": "assistant", "model": "m", "content": [String](),
            "usage": ["input_tokens": 1, "output_tokens": 1],
        ] as [String: Any]])
        var index = 0
        func block(_ start: [String: Any], _ delta: [String: Any]) {
            body += event("content_block_start", ["index": index, "content_block": start])
            body += event("content_block_delta", ["index": index, "delta": delta])
            body += event("content_block_stop", ["index": index])
            index += 1
        }
        if let text { block(["type": "text", "text": ""], ["type": "text_delta", "text": text]) }
        if let tool {
            block(["type": "tool_use", "id": "call-1", "name": tool, "input": [String: String]()],
                  ["type": "input_json_delta", "partial_json": "{\"path\":\"a.txt\"}"])
        }
        body += event("message_delta", ["delta": ["stop_reason": cutOff ? "max_tokens" : tool == nil ? "end_turn" : "tool_use"],
                                        "usage": ["output_tokens": 1]])
        return .init(body: body + event("message_stop", [:]))
    }

    static func randomReply(_ wire: AIProviderSettings.WireProtocol, using random: inout Random) -> FakeProvider.Reply {
        switch Int.random(in: 0..<20, using: &random) {
        case 0..<7: return reply(wire, text: Bool.random(using: &random) ? "looking" : nil, tool: "read", cutOff: false)
        case 7..<11: return reply(wire, text: "answer", tool: nil, cutOff: false)
        case 11..<14: return reply(wire, text: nil, tool: "submit", cutOff: false)
        case 14: return reply(wire, text: nil, tool: nil, cutOff: false)
        case 15: return reply(wire, text: "half an ans", tool: nil, cutOff: true)
        case 16: return reply(wire, text: "half a call", tool: "read", cutOff: true)
        case 17: return .init(body: "{\"error\":{\"message\":\"no\"}}", contentType: "application/json", status: "400 Bad Request")
        default: return .init(body: "", hangAfterEvents: 0)
        }
    }

    @Test(arguments: [AIProviderSettings.WireProtocol.openAI, .anthropic], 0..<12)
    func aRunCanBeInterruptedAnywhere(wire: AIProviderSettings.WireProtocol, seed: Int) async throws {
        guard FileManager.default.isExecutableFile(atPath: AIConversationTests.helperURL.path) else {
            Issue.record("Build the helper first: bash scripts/build-ai-helper.sh"); return
        }
        var random = Random(state: UInt64(seed))
        let provider = try FakeProvider(replies: (0..<200).map { _ in Self.randomReply(wire, using: &random) })
        defer { provider.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-trace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "alpha\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: ["a.txt"], source: nil, sessions: [])

        let trace = try AITrace(oneRun: true)
        let helper = try AIHelper(executable: AIConversationTests.helperURL)
        trace.observe(helper)
        provider.trace = trace
        var submissions = 0
        let run = AIRun(
            helper: { helper }, tools: AITools.specs, maxRounds: 3, answerAbove: 50_000, trimAbove: 40_000,
            terminal: AIRun.Terminal(name: "submit") { _ in
                submissions += 1
                return submissions.isMultiple(of: 3) ? nil : "fix it"
            }
        )
        let base = wire == .openAI ? "http://127.0.0.1:\(provider.port)/v1" : "http://127.0.0.1:\(provider.port)"
        for step in 0..<12 {
            switch Int.random(in: 0..<10, using: &random) {
            case 0..<6:
                let wait = Bool.random(using: &random) ? 0 : Int.random(in: 1...10, using: &random)
                // Only in some runs: the others can then check that no round number is skipped.
                let fails = seed.isMultiple(of: 3) && Int.random(in: 0..<5, using: &random) == 0
                run.ask("question \(step)", in: snapshot, system: "s", continuing: Bool.random(using: &random)) {
                    if wait > 0 { try await Task.sleep(for: .milliseconds(wait)) }
                    if fails { trace.askFailed(); throw CancellationError() }
                    return ["protocol": wire.rawValue, "base_url": base, "model": "m", "api_key": "k"]
                }
            case 6, 7: run.cancel()
            case 8: run.reset()
            default: break
            }
            // Long enough, half of the time, for a few rounds.
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...(Bool.random(using: &random) ? 5 : 120), using: &random)))
        }
        run.reset()
        #expect(!run.isRunning && !run.hasConversation)
    }
}
