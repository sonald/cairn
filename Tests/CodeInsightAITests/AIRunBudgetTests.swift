@testable import CodeInsightAI
import Foundation
import Testing

/// Lets the model look things up, hand in drafts and end with text at random, past every limit,
/// and writes down what each round used, what its results said and how the run ended. After the
/// tests, scripts/check-traces.py asks TLC whether the model in specs/tla/AIRunBudget.tla allows
/// each recorded run.
@MainActor
@Suite(.serialized)
struct AIRunBudgetTests {
    /// The lines in the order they are written, from the main actor and the helper's reader.
    private final class Trace: @unchecked Sendable {
        private let lock = NSLock()
        private let file: FileHandle
        private let answerAbove: Int
        /// The round whose end counts; none once it is over or stopped.
        private var current: Int?

        init(_ name: String, answerAbove: Int) throws {
            self.answerAbove = answerAbove
            // scripts/ci.sh empties it before a run.
            let directory = AITrace.directory.deletingLastPathComponent().appendingPathComponent("budget-traces")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("\(name).jsonl")
            try Data().write(to: url)
            file = try FileHandle(forWritingTo: url)
        }

        func record(_ event: String, _ fields: [String: Any] = [:]) {
            lock.withLock {
                if event == "stop" { current = nil }
                write(event, fields)
            }
        }

        func observe(_ helper: AIHelper) {
            helper.trace = { [self] sent, line in
                guard let line = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      let type = line["type"] as? String else { return }
                lock.withLock { sent ? self.sent(type, line) : received(type, line) }
            }
        }

        private func sent(_ type: String, _ line: [String: Any]) {
            guard type == "ask" || type == "tool_results" else { return }
            current = line["round"] as? Int
            guard type == "tool_results" else { return }
            let results = (line["results"] as? [[String: String]] ?? []).compactMap { $0["content"] }
            let usage = results.last?.components(separatedBy: "\n\n[usage] ").last?.components(separatedBy: " | ") ?? []
            func number(after prefix: String) -> Int? {
                usage.first { $0.hasPrefix(prefix) }.flatMap { Int($0.dropFirst(prefix.count)) }
            }
            write("results", [
                "round": number(after: "round ") ?? 0,
                "left": number(after: "closing, rounds left: ") ?? 99,
                "refused": results.count { $0.hasPrefix("not run") },
                "rejected": results.count { $0.hasPrefix("fix it") },
                "ran": results.count { !$0.hasPrefix("not run") && !$0.hasPrefix("fix it") },
            ])
        }

        private func received(_ type: String, _ line: [String: Any]) {
            guard ["tool_calls", "done", "error"].contains(type), line["round"] as? Int == current else { return }
            current = nil
            let calls = (line["calls"] as? [[String: Any]] ?? []).map { call in
                call["name"] as? String == "read" ? "look"
                    : (call["arguments"] as? [String: Any])?["good"] as? Bool == true ? "good" : "bad"
            }
            write(type, ["over": (line["input_tokens"] as? Int ?? 0) > answerAbove, "calls": calls])
        }

        private func write(_ event: String, _ fields: [String: Any]) {
            guard var data = try? JSONSerialization.data(withJSONObject: fields.merging(["ev": event]) { first, _ in first },
                                                         options: .sortedKeys) else { return }
            data.append(0x0A)
            try? file.write(contentsOf: data)
        }
    }

    private static func reply(calls: [String], text: String?, input: Int?, cutOff: Bool = false) -> FakeProvider.Reply {
        func chunk(_ choices: [[String: Any]], _ more: [String: Any] = [:]) -> String {
            let object = more.merging(["id": "c", "object": "chat.completion.chunk", "created": 1, "model": "m",
                                       "choices": choices]) { first, _ in first }
            return "data: " + String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self) + "\n\n"
        }
        var body = ""
        if let text { body += chunk([["index": 0, "delta": ["content": text], "finish_reason": NSNull()] as [String: Any]]) }
        for (index, call) in calls.enumerated() {
            let function = call == "look" ? ["name": "read", "arguments": "{\"path\":\"a.txt\"}"]
                : ["name": "submit", "arguments": "{\"good\":\(call == "good")}"]
            body += chunk([["index": 0, "delta": ["tool_calls": [
                ["index": index, "id": "call-\(index)", "type": "function", "function": function] as [String: Any],
            ]], "finish_reason": NSNull()] as [String: Any]])
        }
        let reason = cutOff ? "length" : calls.isEmpty ? "stop" : "tool_calls"
        let usage = input.map { ["usage": ["prompt_tokens": $0, "completion_tokens": 1, "total_tokens": $0 + 1]] } ?? [:]
        body += chunk([["index": 0, "delta": [String: String](), "finish_reason": reason] as [String: Any]], usage)
        return .init(body: body + "data: [DONE]\n\n")
    }

    /// `limit`: how often a round passes the context limit, in twentieths; nil when the provider
    /// reports no usage.
    private static func randomReply(terminal: Bool, limit: Int?, using random: inout AITraceTests.Random) -> FakeProvider.Reply {
        let input = limit.map { Int.random(in: 0..<20, using: &random) < $0 ? 1_001 : 1_000 }
        switch Int.random(in: 0..<40, using: &random) {
        case 0..<5: return reply(calls: [], text: "answer", input: input)
        case 5: return reply(calls: ["look"], text: nil, input: input, cutOff: true)
        case 6: return .init(body: "{\"error\":{\"message\":\"no\"}}", contentType: "application/json", status: "400 Bad Request")
        // Until the test stops it, which takes a while
        case 7 where limit == nil: return .init(body: "", hangAfterEvents: 0)
        case 8..<12 where terminal: return reply(calls: ["look", "bad"], text: nil, input: input)
        case 12..<18 where terminal: return reply(calls: ["bad"], text: nil, input: input)
        case 18 where terminal: return reply(calls: ["bad", "look", "good", "look"], text: nil, input: input)
        case 19 where terminal: return reply(calls: ["good"], text: nil, input: input)
        case 20..<28: return reply(calls: ["look", "look"], text: "looking", input: input)
        default: return reply(calls: ["look"], text: nil, input: input)
        }
    }

    @Test(arguments: 0..<40)
    func aRunEndsWithinItsBudget(seed: Int) async throws {
        guard FileManager.default.isExecutableFile(atPath: AIConversationTests.helperURL.path) else {
            Issue.record("Build the helper first: bash scripts/build-ai-helper.sh"); return
        }
        var random = AITraceTests.Random(state: UInt64(seed))
        let terminal = seed.isMultiple(of: 2)
        let limit = [nil, 0, 1, 4][seed / 2 % 4]
        let provider = try FakeProvider(replies: (0..<300).map { _ in
            Self.randomReply(terminal: terminal, limit: limit, using: &random)
        })
        defer { provider.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-budget-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "alpha\n".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: ["a.txt"], source: nil, sessions: [])

        let trace = try Trace("aRunEndsWithinItsBudget-\(seed)", answerAbove: 1_000)
        trace.record("start", ["terminal": terminal])
        let helper = try AIHelper(executable: AIConversationTests.helperURL)
        trace.observe(helper)
        let run = AIRun(
            helper: { helper }, tools: AITools.specs, maxRounds: 3, answerAbove: 1_000, trimAbove: 100_000,
            terminal: !terminal ? nil : AIRun.Terminal(name: "submit") { call in
                let good = (try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any])?["good"] as? Bool
                return good == true ? nil : "fix it"
            }
        )
        let port = provider.port
        func ask(_ text: String, continuing: Bool) {
            trace.record("ask", ["continuing": continuing])
            run.ask(text, in: snapshot, system: "s", continuing: continuing) {
                ["protocol": "openai", "base_url": "http://127.0.0.1:\(port)/v1", "model": "m", "api_key": "k"]
            }
        }
        // As the features do: a run that ends with text is asked once more to hand in its draft, or
        // to correct its answer.
        var reminded = false
        var ends = 0
        run.update = { update in
            switch update {
            case .done:
                if !reminded, terminal || Bool.random(using: &random) {
                    reminded = true
                    return ask("again", continuing: true)
                }
                trace.record("end", ["how": "text"])
            case .submitted: trace.record("end", ["how": "submitted"])
            case .failed(let message):
                trace.record("end", ["how": ["roundLimit", "contextLimit"].contains(message) ? message : "failed"])
            case .text, .tools, .stepStarted, .stepFinished: return
            }
            ends += 1
        }
        for step in 0..<8 {
            reminded = false
            let before = ends
            ask("question \(step)", continuing: false)
            let stopsAfter = Int.random(in: 0..<4, using: &random) == 0 ? Int.random(in: 0..<60, using: &random) : 400
            for _ in 0..<stopsAfter where ends == before { try await Task.sleep(for: .milliseconds(1)) }
            if run.cancel() { trace.record("stop") }
        }
        run.reset()
    }
}
