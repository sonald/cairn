#if JOURNEY_EVAL
import AppKit
import CodeInsightAI
import CodeInsightAppModel
import Foundation

/// Explicit benchmark build only. Jobs are prepared from frozen, local project
/// exports. No gold labels enter the generation prompt.
@MainActor
enum JourneyEvaluation {
    struct Job: Decodable {
        let project: String?
        let arm: String?
        let question: String
        let output: String
    }

    static func run(_ arguments: [String]) {
        guard arguments.count == 3, ["generate", "judge"].contains(arguments[0]),
              let width = Int(arguments[2]), (1...16).contains(width) else { exit(64) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task {
            do {
                let jobs = try JSONDecoder().decode([Job].self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
                let settings = AIProviderSettings.load()
                guard settings.wireProtocol == .chatGPT, settings.isComplete, ChatGPTAccount.isSignedIn(),
                      let helper = try AIHelper.shared() else { exit(69) }
                var models: [String: AppModel] = [:]
                var snapshots: [String: AISnapshot] = [:]
                for path in Set(jobs.compactMap(\.project)).sorted() {
                    let model = AppModel()
                    models[path] = model
                    await model.openProject(root: URL(fileURLWithPath: path, isDirectory: true)).value
                    let end = ContinuousClock.now + .seconds(240)
                    while model.snapshotPhase != .fullReady && ContinuousClock.now < end {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    guard model.snapshotPhase == .fullReady, let snapshot = AISnapshot(model: model) else { exit(65) }
                    snapshots[path] = snapshot
                }
                // One process shares the sign-in refresher, helper and warm indexes.
                var running: [Task<Bool, Never>] = []
                var queue = jobs.makeIterator()
                var halted = false
                for _ in 0..<width {
                    running.append(Task { @MainActor in
                        while !halted, let job = queue.next() {
                            do {
                                let dir = URL(fileURLWithPath: job.output, isDirectory: true)
                                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                                if arguments[0] == "judge" {
                                    try await evaluateAnswer(job.question, helper: helper, directory: dir)
                                } else {
                                    guard let path = job.project, let snapshot = snapshots[path],
                                          let arm = job.arm, ["A", "B", "C", "D", "E", "F", "G", "H", "I"].contains(arm) else { exit(64) }
                                    if try await generate(job, arm: arm, in: snapshot, directory: dir, settings: settings) {
                                        halted = true
                                    }
                                }
                            } catch { halted = true }
                        }
                        return !halted
                    })
                }
                for task in running { _ = await task.value }
                withExtendedLifetime(models) { exit(halted ? 1 : 0) }
            } catch { exit(65) }
        }
        app.run()
    }

    static func generate(_ job: Job, arm: String, in snapshot: AISnapshot, directory: URL,
                         settings: AIProviderSettings) async throws -> Bool {
        let url = directory.appendingPathComponent("result.json")
        guard !FileManager.default.fileExists(atPath: url.path) else { return false }
        let writer = AIJourneyModel(settings: { settings }, directory: directory.appendingPathComponent("store"))
        writer.show(snapshot)
        var usage: [[Int]] = []
        writer.measure { usage.append([$0, $1]) }
        let clock = ProcessInfo.processInfo
        let start = clock.systemUptime
        var warm = 0.0, jev = 0.0, count = 0, ranges: [String] = []
        var status = "error", failure = "", halt = false
        do {
            if arm == "B" || arm == "C" {
                (count, jev, ranges) = try await writer.prepareReads(question: job.question, jev: arm == "C")
                warm = clock.systemUptime - start
            }
            let strategy: AIJourneyModel.Strategy = switch arm {
            case "D": .planned
            case "E": .checked
            case "F": .fast
            case "G": .selective
            case "H": .resilient
            case "I": .semantic
            default: .original
            }
            writer.generate(question: job.question, language: "Simplified Chinese", strategy: strategy)
            while writer.state.isRunning && clock.systemUptime - start < 240 {
                try await Task.sleep(for: .milliseconds(50))
            }
            switch writer.state {
            case .done: status = "ok"
            case .working: writer.cancel(); status = "timeout"
            case .failed(let message):
                failure = failureCode(message)
                halt = ["chatgptSignIn", "chatgptPlanNotShared", "subscription_sharing_usage_limit_exceeded", "401", "403"].contains(failure)
            default: failure = "cancelled"
            }
        } catch let error as ScoringClient.Failure {
            warm = clock.systemUptime - start
            failure = "decision-\(error)"
            halt = [.notConfigured, .status(401), .status(403)].contains(error)
        } catch { failure = "prefetch" }
        var result: [String: Any] = [
            "status": status, "error": failure, "seconds": clock.systemUptime - start,
            "tools": writer.steps.count, "rounds": usage.count, "inputTokens": usage.reduce(0) { $0 + $1[0] },
            "outputBytes": usage.reduce(0) { $0 + $1[1] }, "roundUsage": usage,
            "prefetchSeconds": warm, "jevSeconds": jev, "candidates": count, "prefetched": ranges,
            "model": settings.model, "arm": arm, "timestamp": Date().timeIntervalSince1970,
            "trace": writer.steps.map { ["kind": $0.kind.rawValue, "count": $0.count ?? -1] as [String: Any] }
        ]
        result["firstFailure"] = writer.retryCause ?? (status == "ok" ? "" : failure.isEmpty ? status : failure)
        result["retries"] = 0
        result["recovered"] = writer.retryCause != nil && status == "ok"
        result.merge(writer.evaluation) { _, new in new }
        if let duration = writer.evaluation["decisionSeconds"] { result["jevSeconds"] = duration }
        if let route = writer.journey, status == "ok" {
            result["route"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(route))
        }
        try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]).write(to: url, options: .atomic)
        return halt
    }

    static func failureCode(_ message: String) -> String {
        if let code = AIJourneyModel.transientFailure(message) { return code }
        return ["chatgptSignIn", "chatgptPlanNotShared", "subscription_sharing_usage_limit_exceeded",
         "helperMissing", "journeyTimeout", "noDraft", "stale", "roundLimit", "contextLimit",
         "401", "403", "429", "400", "500", "502", "503", "timeout"]
            .first { message.localizedCaseInsensitiveContains($0) } ?? "provider"
    }
}
#endif
