import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightReaderCore
import Foundation
import Testing
@testable import CodeInsightApp

/// Exercises the native guide panel's actions and the actual reader. Only the
/// provider is scripted. No account, live repository edits or saved UI defaults.
@MainActor
@Suite(.serialized)
struct JourneyIntegrationTests {
    private func wait(_ label: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !ready() {
            try #require(ContinuousClock.now < deadline, "Timed out waiting for \(label)")
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test(arguments: ["cairn", "parser"])
    func generateExploreFreezeAndReopen(_ fixture: String) async throws {
        _ = NSApplication.shared
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = scratch.appendingPathComponent("project", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let provider = Process()
        provider.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        provider.arguments = [repo.appendingPathComponent("scripts/journey-provider.py").path,
                              "--fixture", fixture, "--project", root.path]
        let output = Pipe()
        provider.standardOutput = output
        try provider.run()
        defer { provider.terminate() }
        let base = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try #require(base.hasPrefix("http://127.0.0.1:"))
        let helper = try AIHelper(executable: repo.appendingPathComponent(".build/cairn-ai/release/cairn-ai"))
        let origin = root.appendingPathComponent("origin.rs")
        try "fn origin() {}\n".write(to: origin, atomically: true, encoding: .utf8)

        func open() async throws -> (MainWindowController, AppModel, AIJourneyModel) {
            let model = AppModel(indexService: ExactSelfTestIndexService())
            let writer = AIJourneyModel(
                helper: { helper },
                settings: { AIProviderSettings(baseURL: base, model: "journey-" + fixture) },
                apiKey: { nil },
                directory: scratch.appendingPathComponent("journeys")
            )
            let window = MainWindowController(
                model: model, settings: ReaderSettings(), offscreen: true, journeys: writer)
            window.openProject(root: root)
            try await wait("project") { model.snapshotPhase == .fullReady }
            window.openFileForSelfTest(origin)
            try await wait("origin") { model.selectedFile == origin && window.selfTestLeftReaderBytes != nil }
            window.setPanelVisible(.guide, true)
            window.guideController.showJourneys()
            try await wait("guide") { writer.snapshot != nil && !writer.isVerifying }
            return (window, model, writer)
        }

        let (window, model, writer) = try await open()
        var closed = false
        defer { if !closed { window.close() } }
        let panel = window.guideController
        let question = fixture == "cairn" ? "工具执行中点停止，为什么还能继续提问？"
            : "How does main parse command-line arguments?"
        let language = fixture == "cairn" ? "Chinese" : "English"
        writer.generate(question: "[wait] " + question, language: language)
        try await wait("first read") { !writer.steps.isEmpty || !writer.state.isRunning }
        try #require(writer.state.isRunning)
        writer.cancel()
        #expect(writer.state == .cancelled)
        #expect(writer.journeys.isEmpty)
        writer.generate(question: "[fail-once] " + question, language: language)
        try await wait("provider failure") { !writer.state.isRunning }
        guard case .failed = writer.state else { Issue.record("Expected provider failure"); return }
        writer.generate(question: writer.question, language: language)
        try await wait("retry") { !writer.state.isRunning }
        try #require(writer.state == .done)
        let route = try #require(writer.journey)
        let last = route.steps.count - 1
        try #require(last >= 2)

        func visit(_ index: Int) async throws {
            let step = route.steps[index]
            let target = root.appendingPathComponent(step.path)
            let lines = try String(contentsOf: target, encoding: .utf8).components(separatedBy: "\n")
            let source = lines[(step.startLine - 1)..<step.endLine].joined(separator: "\n")
            panel.onJourneyStep?(index)
            try await wait("step \(index) in \(step.path)") {
                writer.isStale || (model.selectedFile == target && writer.journey?.index == index
                    && window.selfTestJourneySelection != nil)
            }
            try #require(!writer.isStale)
            let note = try #require(panel.readerNote)
            #expect(note.rootView.item == step)
            #expect(note.bounds.width > 0 && note.bounds.height > 0)
            let selection = try #require(window.selfTestJourneySelection)
            #expect(panel.journeyContext?() == "\(step.path):\(step.startLine)-\(step.endLine)")
            #expect(selection.trimmingCharacters(in: .newlines) == source.trimmingCharacters(in: .newlines))
        }

        let before = model.navigationHistory.exportState().records.count
        try await visit(0)
        guard case .unavailable = model.exactCoordinator.readiness else {
            Issue.record("Swift should leave the Rust Exact session unavailable")
            return
        }
        try await visit(1)
        try await visit(0)
        for index in 1...last { try await visit(index) }
        #expect(model.navigationHistory.exportState().records.count == before)
        window.openFileForSelfTest(origin)
        try await wait("exploration") { model.selectedFile == origin && panel.readerNote == nil }
        #expect(writer.journey?.index == last)
        try await visit(last)
        panel.onJourneyExit?()
        try await wait("exit") { model.selectedFile == origin && panel.readerNote == nil }
        panel.onFreeze?()
        try await wait("reading set") {
            if case .readingSet = model.tabStrip.activeTab?.content { return true }
            return false
        }
        guard case .readingSet(_, let excerpts) = model.tabStrip.activeTab?.content else { return }
        for step in route.steps {
            let text = try String(contentsOf: root.appendingPathComponent(step.path), encoding: .utf8)
            let lines = text.components(separatedBy: "\n")
            let source = lines[(step.startLine - 1)..<step.endLine].joined(separator: "\n")
            #expect(excerpts.contains { $0.path == step.path && $0.sourceText.contains(source) })
            #expect(excerpts.contains { $0.sourceText.contains(step.explanation) })
        }
        window.close()
        closed = true

        let (reopened, current, restored) = try await open()
        defer { reopened.close() }
        try #require(restored.journey?.id == route.id)
        #expect(restored.journey?.index == last)
        #expect(!restored.isStale)
        let changed = root.appendingPathComponent(route.steps[0].path)
        try "// changed\n".write(to: changed, atomically: true, encoding: .utf8)
        reopened.guideController.onJourneyStep?(0)
        try await wait("stale route") { restored.isStale }
        #expect(current.selectedFile == origin)
        #expect(restored.journey?.id == route.id)
        #expect(restored.journey?.index == last)
    }
}
