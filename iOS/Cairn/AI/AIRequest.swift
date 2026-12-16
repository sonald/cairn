import Foundation

private typealias Object = [String: Any]

// Do not forward either project data or credentials to a redirect target.
private final class ProviderSession: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct AIRequest {
    private(set) var outputTokens: Int?
    var onText: @MainActor (String) -> Void = { _ in }
    private let settings: AIProviderSettings
    private let system: String
    private let tools: [Object]
    private var messages: [Object]
    private let key: String
    private let cacheID = UUID().uuidString
    private let session: URLSession

    init(settings: AIProviderSettings, system: String, guide: Bool, history: [AITurn], prompt: String,
         testKey: String? = nil) async throws {
        self.settings = settings
        self.system = system
        self.key = settings.wireProtocol == .chatGPT ? try await ChatGPTAccount.accessToken() : testKey ?? AIKeychain.read() ?? ""
        guard !key.isEmpty || settings.isLocal else { throw URLError(.userAuthenticationRequired) }
        session = URLSession(configuration: .ephemeral, delegate: ProviderSession(), delegateQueue: nil)
        let ping: Object = ["name": "ping", "description": "Check tool support",
                            "schema": ["type": "object", "properties": Object()] as Object]
        let specs = testKey != nil ? [ping] : AITools.specs + (guide ? [AIGuide.submitTool] : [])
        tools = specs.map { tool in
            var result = tool
            let schema = result.removeValue(forKey: "schema")
            if settings.wireProtocol == .anthropic {
                result["input_schema"] = schema
            } else {
                result["parameters"] = schema
                if settings.wireProtocol == .openAI { return ["type": "function", "function": result] }
                result["type"] = "function"
                result["strict"] = false
            }
            return result
        }
        messages = []
        if settings.wireProtocol == .openAI { messages.append(["role": "system", "content": system]) }
        // Keep recent question/answer pairs intact. Reserve space for the
        // current task and subsequent tool calls instead of clipping each turn.
        var remaining = 240_000 - system.utf8.count - prompt.utf8.count
        var recent: [(String, String)] = []
        for turn in history.reversed() {
            let context = turn.selection.map { "\nSelected code:\n" + $0 } ?? ""
            let question = turn.path + context + "\n" + turn.question
            remaining -= question.utf8.count + turn.answer.utf8.count
            guard remaining >= 0 else { break }
            recent.append((question, turn.answer))
        }
        for (question, answer) in recent.reversed() {
            messages.append(["role": "user", "content": question])
            messages.append(["role": "assistant", "content": answer])
        }
        messages.append(["role": "user", "content": prompt])
    }

    func finish() { session.invalidateAndCancel() }

    mutating func requestGuideSubmission() {
        messages.append(["role": "user", "content": AIGuide.submissionReminder])
    }

    static func models(_ settings: AIProviderSettings, key: String) async throws -> [String] {
        if settings.wireProtocol == .chatGPT { return try await ChatGPTAccount.models() }
        var profile = settings
        profile.model = "_"
        guard var url = profile.endpoint else { throw URLError(.badURL) }
        url.deleteLastPathComponent()
        if settings.wireProtocol == .openAI { url.deleteLastPathComponent() }
        url.append(path: "models")
        var request = URLRequest(url: url, timeoutInterval: 45)
        if settings.wireProtocol == .anthropic {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if !key.isEmpty {
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        let session = URLSession(configuration: .ephemeral, delegate: ProviderSession(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        try check(response, url: url)
        guard let object = try JSONSerialization.jsonObject(with: data) as? Object,
              let list = object["data"] as? [Object] else { throw URLError(.cannotParseResponse) }
        return Set(list.compactMap { $0["id"] as? String }).sorted()
    }

    private func send() async throws -> Object {
        guard let url = settings.endpoint else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 150)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        var body: Object = ["model": settings.model, "tools": tools, "stream": true]
        switch settings.wireProtocol {
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            body["max_tokens"] = 16000
            body["system"] = system
            body["messages"] = messages
        case .openAI, .chatGPT:
            if !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            if settings.wireProtocol == .chatGPT {
                body["input"] = messages
                body["instructions"] = system
                body["prompt_cache_key"] = cacheID
                body["store"] = false
                body["include"] = ["reasoning.encrypted_content"]
            } else {
                body["messages"] = messages
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        try Task.checkCancellation()
        let (stream, response) = try await session.bytes(for: request)
        try Self.check(response, url: url)
        if response.mimeType == "application/json" {
            // OpenAI-compatible services sometimes ignore the stream flag.
            var data = Data()
            for try await byte in stream { data.append(byte) }
            guard let object = try JSONSerialization.jsonObject(with: data) as? Object else { throw URLError(.cannotParseResponse) }
            return object
        }
        return try await streamedResponse(stream)
    }

    // Reassemble tool arguments by index. A delta may split a JSON token or
    // interleave calls, and no partial object may reach the tool executor.
    private func streamedResponse(_ stream: URLSession.AsyncBytes) async throws -> Object {
        var text = ""
        var blocks = [Int: Object]()
        var arguments = [Int: String]()
        var usage = Object()
        var finished = false
        var reasoning = ""
        for try await line in stream.lines where line.hasPrefix("data:") {
            try Task.checkCancellation()
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            if payload.isEmpty { continue }
            guard let event = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? Object,
                  event["error"] == nil else { throw URLError(.badServerResponse) }
            if let info = event["usage"] as? Object { usage = info }
            switch settings.wireProtocol {
            case .chatGPT:
                switch event["type"] as? String {
                case "response.output_text.delta":
                    if let delta = event["delta"] as? String { await onText(delta) }
                case "response.completed":
                    if let result = event["response"] as? Object { return result }
                case "response.failed", "response.incomplete", "error": throw URLError(.badServerResponse)
                default: break
                }
            case .openAI:
                guard let choice = (event["choices"] as? [Object])?.first else { continue }
                if let reason = choice["finish_reason"] as? String {
                    guard reason != "length", reason != "content_filter" else { throw URLError(.badServerResponse) }
                    finished = true
                }
                guard let delta = choice["delta"] as? Object else { continue }
                if let content = delta["content"] as? String { text += content; await onText(content) }
                reasoning += delta["reasoning_content"] as? String ?? ""
                for call in delta["tool_calls"] as? [Object] ?? [] {
                    let index = call["index"] as? Int ?? 0
                    var block = blocks[index] ?? ["type": "function"]
                    if let id = call["id"] { block["id"] = id }
                    if let fragment = call["function"] as? Object {
                        var function = block["function"] as? Object ?? [:]
                        if let name = fragment["name"] { function["name"] = name }
                        arguments[index, default: ""] += fragment["arguments"] as? String ?? ""
                        function["arguments"] = arguments[index]
                        block["function"] = function
                    }
                    blocks[index] = block
                }
            case .anthropic:
                let index = event["index"] as? Int ?? 0
                switch event["type"] as? String {
                case "content_block_start": blocks[index] = event["content_block"] as? Object
                case "content_block_delta":
                    guard let delta = event["delta"] as? Object, var block = blocks[index] else { continue }
                    if let part = delta["partial_json"] as? String { arguments[index, default: ""] += part }
                    for field in ["text", "thinking", "signature"] {
                        if let part = delta[field] as? String {
                            block[field] = (block[field] as? String ?? "") + part
                            if field == "text" { await onText(part) }
                        }
                    }
                    blocks[index] = block
                case "content_block_stop":
                    if let input = arguments[index], !input.isEmpty {
                        blocks[index]?["input"] = try JSONSerialization.jsonObject(with: Data(input.utf8))
                    }
                case "message_delta":
                    if (event["delta"] as? Object)?["stop_reason"] as? String == "max_tokens" { throw URLError(.badServerResponse) }
                case "message_stop": finished = true
                default: break
                }
            }
        }
        guard finished else { throw URLError(.cannotParseResponse) }
        let ordered = blocks.keys.sorted().compactMap { blocks[$0] }
        if settings.wireProtocol == .anthropic { return ["content": ordered, "usage": usage] }
        var message: Object = ["role": "assistant", "content": text]
        if !ordered.isEmpty { message["tool_calls"] = ordered }
        if !reasoning.isEmpty { message["reasoning_content"] = reasoning }
        return ["choices": [["message": message]], "usage": usage]
    }

    private static func check(_ response: URLResponse, url: URL) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw NSError(domain: "Cairn.AI", code: status, userInfo: [
                NSLocalizedDescriptionKey: "\(url.host ?? "") · HTTP \(status)"
            ])
        }
    }

    mutating func round(call: (String, [String: Any]) async throws -> String) async throws -> String? {
        let response = try await send()
        if let usage = response["usage"] as? Object,
           let count = (usage["output_tokens"] ?? usage["completion_tokens"]) as? Int, count > 0 {
            outputTokens = (outputTokens ?? 0) + min(count, 10_000_000)
        }
        let calls: [Object]
        let text: String
        switch settings.wireProtocol {
        case .openAI:
            guard let message = (response["choices"] as? [Object])?.first?["message"] as? Object else {
                throw URLError(.cannotParseResponse)
            }
            messages.append(message)
            calls = message["tool_calls"] as? [Object] ?? []
            text = message["content"] as? String ?? ""
        case .anthropic:
            guard let content = response["content"] as? [Object] else { throw URLError(.cannotParseResponse) }
            messages.append(["role": "assistant", "content": content])
            calls = content.filter { $0["type"] as? String == "tool_use" }
            text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
        case .chatGPT:
            guard let output = response["output"] as? [Object] else { throw URLError(.cannotParseResponse) }
            messages += output
            calls = output.filter { $0["type"] as? String == "function_call" }
            text = output.flatMap { $0["content"] as? [Object] ?? [] }.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        guard !calls.isEmpty else {
            guard !text.isEmpty else { throw URLError(.cannotParseResponse) }
            return text
        }
        var results: [Object] = []
        for item in calls {
            try Task.checkCancellation()
            let function = item["function"] as? Object ?? item
            guard let name = function["name"] as? String,
                  let id = (item["call_id"] ?? item["id"]) as? String else { throw URLError(.cannotParseResponse) }
            var arguments = function["input"] as? Object ?? [:]
            if let encoded = function["arguments"] as? String {
                arguments = try JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? Object ?? [:]
            }
            let result = try await call(name, arguments)
            switch settings.wireProtocol {
            case .anthropic: results.append(["type": "tool_result", "tool_use_id": id, "content": result])
            case .openAI: messages.append(["role": "tool", "tool_call_id": id, "content": result])
            case .chatGPT: messages.append(["type": "function_call_output", "call_id": id, "output": result])
            }
        }
        if !results.isEmpty { messages.append(["role": "user", "content": results]) }
        return nil
    }
}
