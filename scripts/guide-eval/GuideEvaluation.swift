#if JOURNEY_EVAL
import AppKit
import CodeInsightAI
import CodeInsightAppModel
import Foundation

/// Benchmark build only: writes file guides for a fixed list of jobs, the
/// same way in the versions before and after the tool-loop change.
///   --guide-eval models
///   --guide-eval <jobs.json> <width> <input tokens already used> <input token limit>
@MainActor
enum GuideEvaluation {
    struct Job: Decodable {
        let project: String
        let file: String
        let model: String
        let output: String
    }

    private static var spent = 0

    static func run(_ arguments: [String]) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            let settings = AIProviderSettings.load()
            guard settings.wireProtocol == .chatGPT, ChatGPTAccount.isSignedIn(), let real = AIHelper.locate() else {
                print("needs Cairn signed in with a ChatGPT plan")
                exit(69)
            }
            if arguments == ["models"] {
                guard let helper = try? AIHelper(executable: real), let token = try? await ChatGPTAccount.accessToken() else { exit(69) }
                print(await AIConversationModel.listModels(settings, apiKey: token, helper: helper))
                exit(0)
            }
            guard arguments.count == 4, let width = Int(arguments[1]), (1...8).contains(width),
                  let used = Int(arguments[2]), let limit = Int(arguments[3]),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[0])),
                  let jobs = try? JSONDecoder().decode([Job].self, from: data) else { exit(64) }
            spent = used
            var models: [AppModel] = []
            var snapshots: [String: AISnapshot] = [:]
            for path in Set(jobs.map(\.project)).sorted() {
                let model = AppModel()
                models.append(model)
                await model.openProject(root: URL(fileURLWithPath: path, isDirectory: true)).value
                let end = ContinuousClock.now + .seconds(240)
                while model.snapshotPhase != .fullReady && ContinuousClock.now < end {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard model.snapshotPhase == .fullReady, let snapshot = AISnapshot(model: model) else {
                    print("not indexed: \(path)")
                    exit(65)
                }
                snapshots[path] = snapshot
            }
            var queue = jobs.makeIterator()
            var stop: String?
            let workers = (0..<width).map { _ in
                Task { @MainActor in
                    while stop == nil {
                        if spent >= limit { stop = "input token limit"; return }
                        guard let job = queue.next() else { return }
                        do {
                            if let reason = try await generate(job, in: snapshots[job.project]!, settings: settings, helper: real) {
                                stop = reason
                            }
                        } catch { stop = "\(error)" }
                    }
                }
            }
            for worker in workers { await worker.value }
            print("input tokens so far: \(spent)" + (stop.map { "; stopped: \($0)" } ?? ""))
            withExtendedLifetime(models) { exit(stop == nil ? 0 : 1) }
        }
        app.run()
    }

    /// Returns why nothing more should be sent, if so.
    private static func generate(_ job: Job, in snapshot: AISnapshot, settings: AIProviderSettings, helper real: URL) async throws -> String? {
        let dir = URL(fileURLWithPath: job.output, isDirectory: true)
        let resultURL = dir.appendingPathComponent("result.json")
        guard !FileManager.default.fileExists(atPath: resultURL.path) else { return nil }
        // An interrupted run starts over; what it used is still counted.
        let events = dir.appendingPathComponent("events-\(Int(Date().timeIntervalSince1970)).jsonl")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Its own helper, whose output is kept: token counts and rejected drafts.
        func quoted(_ url: URL) -> String { "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let wrapper = dir.appendingPathComponent("helper.sh")
        try "#!/bin/sh\n\(quoted(real)) | /usr/bin/tee \(quoted(events))\n".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
        let helper = try AIHelper(executable: wrapper)

        var chosen = settings
        chosen.model = job.model
        let writer = AIGuideModel(helper: { helper }, settings: { chosen }, directory: dir.appendingPathComponent("store"))
        writer.show(path: job.file, in: snapshot)
        let clock = ProcessInfo.processInfo
        let start = clock.systemUptime
        writer.generate(language: "Simplified Chinese")
        while writer.state.isRunning && clock.systemUptime - start < 900 { try await Task.sleep(for: .milliseconds(50)) }
        let seconds = clock.systemUptime - start
        var status = "ok", failure = ""
        switch writer.state {
        case .done: break
        case .working: writer.cancel(); status = "timeout"
        case .failed(let message): status = "failed"; failure = message
        case .idle, .cancelled: status = "failed"; failure = "cancelled"
        }
        // tee has the last line once the answer is here; give the disk a moment.
        try await Task.sleep(for: .milliseconds(200))
        var rounds: [[String: Any]] = [], drafts = 0
        for line in try String(contentsOf: events, encoding: .utf8).split(separator: "\n") {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = event["type"] as? String, ["tool_calls", "done", "error"].contains(type) else { continue }
            let calls = (event["calls"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            drafts += calls.count { $0 == "submit_guide" }
            rounds.append(["type": type, "calls": calls, "input": event["input_tokens"] ?? 0,
                           "cached": event["cached_tokens"] ?? 0, "output": event["output_tokens"] ?? 0])
        }
        func total(_ key: String) -> Int { rounds.reduce(0) { $0 + (($1[key] as? NSNumber)?.intValue ?? 0) } }
        spent += total("input")
        let result: [String: Any] = [
            "project": job.project, "file": job.file, "model": job.model, "status": status, "error": failure,
            "seconds": seconds, "rounds": rounds, "drafts": drafts,
            "input": total("input"), "cached": total("cached"), "output": total("output"),
            "steps": writer.steps.map { ["kind": $0.kind.rawValue, "subject": $0.subject, "count": $0.count ?? -1] as [String: Any] },
            "draft": writer.guide?.draft ?? "", "timestamp": Date().timeIntervalSince1970,
        ]
        try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted]).write(to: resultURL, options: .atomic)
        print("\(status) \(job.model) \(job.file) rounds \(rounds.count) input \(total("input")) \(Int(seconds)) s \(failure)")
        fflush(stdout)
        return ["chatgptSignIn", "chatgptPlanNotShared", "usage_limit", "401", "403", "429", "model_not_found"]
            .first { failure.localizedCaseInsensitiveContains($0) }
    }
}
#endif
