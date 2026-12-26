#if JOURNEY_EVAL
import AppKit
import CodeInsightAI
import CodeInsightAppModel
import Foundation

/// Benchmark build only: asks a fixed list of questions in the AI panel's own
/// conversation model, the same way in every version compared.
///   --ask-eval JOBS.json WIDTH INPUT_TOKENS_ALREADY_USED INPUT_TOKEN_LIMIT
/// With a limit of 0 it only opens the projects and asks nothing.
@MainActor
enum AskEvaluation {
    struct Job: Decodable {
        let project: String
        let question: String
        let model: String
        let output: String
        /// Added to the system prompt's rules, to compare a rule with none.
        let hint: String?
    }

    private static var spent = 0
    private static var models: [String: AppModel] = [:]
    private static var opening: [String: Task<AISnapshot?, Never>] = [:]

    /// Each project is opened once, when its first question comes up.
    private static func opened(_ project: String) async -> AISnapshot? {
        if let task = opening[project] { return await task.value }
        let model = AppModel()
        models[project] = model
        let task = Task { @MainActor () -> AISnapshot? in
            let start = ProcessInfo.processInfo.systemUptime
            await model.openProject(root: URL(fileURLWithPath: project, isDirectory: true)).value
            while model.snapshotPhase != .fullReady && ProcessInfo.processInfo.systemUptime - start < 900 {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard model.snapshotPhase == .fullReady else { return nil }
            print("indexed \(project) in \(Int(ProcessInfo.processInfo.systemUptime - start)) s")
            return AISnapshot(model: model)
        }
        opening[project] = task
        return await task.value
    }

    static func run(_ arguments: [String]) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            guard ChatGPTAccount.isSignedIn(), let real = AIHelper.locate() else {
                print("needs Cairn signed in with a ChatGPT plan")
                exit(69)
            }
            guard arguments.count == 4, let width = Int(arguments[1]), (1...8).contains(width),
                  let used = Int(arguments[2]), let limit = Int(arguments[3]),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[0])),
                  let jobs = try? JSONDecoder().decode([Job].self, from: data)
            else { exit(64) }
            spent = used
            var queue = jobs.makeIterator()
            var stop: String?
            let workers = (1...width).map { _ in
                Task { @MainActor in
                    while stop == nil {
                        if limit > 0, spent >= limit { stop = "input token limit"; return }
                        guard let job = queue.next() else { return }
                        guard let project = await opened(job.project) else {
                            print("not indexed: \(job.project)")
                            continue
                        }
                        if limit == 0 { continue }
                        do {
                            if let reason = try await ask(job, in: project, helper: real) { stop = reason }
                        } catch { stop = "\(error)" }
                    }
                }
            }
            for worker in workers { await worker.value }
            print("input tokens so far: \(spent)" + (stop.map { "; stopped: \($0)" } ?? ""))
            exit(stop == nil ? 0 : 1)
        }
        app.run()
    }

    /// Returns why nothing more should be sent, if so.
    private static func ask(_ job: Job, in snapshot: AISnapshot, helper real: URL) async throws -> String? {
        let dir = URL(fileURLWithPath: job.output, isDirectory: true)
        let resultURL = dir.appendingPathComponent("result.json")
        guard !FileManager.default.fileExists(atPath: resultURL.path) else { return nil }
        // An interrupted run starts over; what it used is still counted.
        let events = dir.appendingPathComponent("events-\(Int(Date().timeIntervalSince1970)).jsonl")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Its own helper. Its output is kept: token counts and the scripts the model wrote. Of its input
        // only the tool results are, as the other lines carry the sign-in token.
        let results = dir.appendingPathComponent("tool-results.jsonl")
        func quoted(_ url: URL) -> String { "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let wrapper = dir.appendingPathComponent("helper.sh")
        try ("#!/bin/bash\n/usr/bin/tee >(/usr/bin/grep --line-buffered '\"type\":\"tool_results\"' > \(quoted(results)))"
            + " | \(quoted(real)) | /usr/bin/tee \(quoted(events))\n").write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let helper = try AIHelper(executable: wrapper)

        // The plan whatever provider Settings has chosen, which stays as it is.
        let chosen = AIProviderSettings(wireProtocol: .chatGPT, model: job.model)
        let conversation = AIConversationModel(helper: { helper }, settings: { chosen })
        conversation.evalHint = job.hint ?? ""
        conversation.ask(job.question, snapshot: snapshot)
        let clock = ProcessInfo.processInfo
        let start = clock.systemUptime
        while conversation.isRunning && clock.systemUptime - start < 900 { try await Task.sleep(for: .milliseconds(50)) }
        let seconds = clock.systemUptime - start
        var status = "ok", failure = ""
        if conversation.isRunning { conversation.cancel(); status = "timeout" }
        if case .failed(let message)? = conversation.turns.last?.state { status = "failed"; failure = message }
        // tee has the last line once the answer is here; give the disk a moment.
        try await Task.sleep(for: .milliseconds(200))
        var rounds: [[String: Any]] = []
        for line in try String(contentsOf: events, encoding: .utf8).split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = event["type"] as? String, ["tool_calls", "done", "error"].contains(type) else { continue }
            rounds.append(["type": type, "calls": (event["calls"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String },
                           "input": event["input_tokens"] ?? 0, "cached": event["cached_tokens"] ?? 0,
                           "output": event["output_tokens"] ?? 0])
        }
        func total(_ key: String) -> Int { rounds.reduce(0) { $0 + (($1[key] as? NSNumber)?.intValue ?? 0) } }
        spent += total("input")
        let turn = conversation.turns.last
        let result: [String: Any] = [
            "question": job.question, "model": job.model, "status": status, "error": failure, "seconds": seconds,
            "rounds": rounds, "input": total("input"), "cached": total("cached"), "output": total("output"),
            "steps": (turn?.steps ?? []).map { ["kind": $0.kind.rawValue, "subject": $0.subject, "count": $0.count ?? -1] as [String: Any] },
            "answer": turn?.answer ?? "", "timestamp": Date().timeIntervalSince1970,
        ]
        try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]).write(to: resultURL, options: .atomic)
        print("\(status) \(job.question.prefix(16)) rounds \(rounds.count) input \(total("input")) \(Int(seconds)) s \(failure)")
        fflush(stdout)
        return ["chatgptSignIn", "chatgptPlanNotShared", "usage_limit", "401", "403", "429", "model_not_found"]
            .first { failure.localizedCaseInsensitiveContains($0) }
    }
}
#endif
