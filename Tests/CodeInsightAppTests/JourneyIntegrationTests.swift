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

        func open(empty: Bool = false) async throws -> (MainWindowController, AppModel, AIJourneyModel) {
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
            if !empty {
                window.navigate(to: origin)
                try await wait("origin") { model.selectedFile == origin && window.readerController.displayedBytes != nil }
            }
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
                    && window.readerController.selfTestJourneySelection != nil && panel.readerNote != nil)
            }
            try #require(!writer.isStale)
            let note = try #require(panel.readerNote)
            #expect(note.rootView.item == step)
            #expect(note.bounds.width > 0 && note.bounds.height > 0)
            let selection = try #require(window.readerController.selfTestJourneySelection)
            // A Markdown step is shown as source text in the preview, which
            // offers no selection to ask about.
            if target.pathExtension != "md" {
                #expect(panel.journeyContext?() == "\(step.path):\(step.startLine)-\(step.endLine)")
            }
            #expect(selection.trimmingCharacters(in: .newlines) == source.trimmingCharacters(in: .newlines))
        }

        // A route the reader just asked for opens its first step by itself.
        try await wait("first step after generation") {
            model.selectedFile == root.appendingPathComponent(route.steps[0].path) && panel.readerNote != nil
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
        window.navigate(to: origin)
        try await wait("exploration") { model.selectedFile == origin && panel.readerNote == nil }
        #expect(writer.journey?.index == last)
        try await visit(last)
        // Hiding the panel takes the note along but keeps the journey's place.
        window.setPanelVisible(.guide, false)
        #expect(panel.readerNote == nil)
        window.setPanelVisible(.guide, true)
        #expect(panel.readerNote?.rootView.item == route.steps[last])
        window.setPanelVisible(.guide, false)
        window.setPanelVisible(.guide, true)
        panel.onJourneyExit?()
        try await wait("exit") { model.selectedFile == origin && panel.readerNote == nil && !writer.isVerifying }
        // Sharing quotes the same source, and says so when it is not in Git.
        window.journeySharing.isPublic = { _ in Issue.record("Nothing here is on GitHub"); return false }
        panel.onShareJourney?()
        try await wait("share sheet") { window.journeySharing.draft?.origin == .uncommitted }
        let draft = try #require(window.journeySharing.draft)
        let sheet = try #require(window.window?.attachedSheet)
        #expect(draft.journey.checkedCount == 0)
        #expect(draft.journey.answer == route.steps[last].connection)
        for (shared, step) in zip(draft.journey.steps, route.steps) {
            let text = try String(contentsOf: root.appendingPathComponent(step.path), encoding: .utf8)
            let lines = text.components(separatedBy: "\n")
            #expect(shared.source.trimmingCharacters(in: .newlines)
                == lines[(step.startLine - 1)..<step.endLine].joined(separator: "\n").trimmingCharacters(in: .newlines))
        }
        #expect(draft.highlights.contains { !$0.isEmpty })
        let page = try draft.page()
        #expect(!page.contains(scratch.path) && !page.contains(NSUserName() + "/"))
        if let folder = ProcessInfo.processInfo.environment["CAIRN_JOURNEY_SCREENSHOTS"] {
            let content = try #require(sheet.contentView)
            content.layoutSubtreeIfNeeded()
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            let output = URL(fileURLWithPath: folder)
            try bitmap.representation(using: .png, properties: [:])?
                .write(to: output.appendingPathComponent("share-\(fixture).png"))
            try Data(page.utf8).write(to: output.appendingPathComponent("share-\(fixture).html"))
        }
        draft.journey.note = "kept"
        window.window?.endSheet(sheet)
        try await wait("closed sheet") { window.journeySharing.draft == nil }
        #expect(await window.journeySharing.prepare(route, in: try #require(writer.snapshot))?.journey.note == "kept")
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
        try #require(restored.journey?.id == route.id)
        #expect(restored.journey?.index == last)
        #expect(!restored.isStale)
        let changed = root.appendingPathComponent(route.steps[0].path)
        let unchanged = try Data(contentsOf: changed)
        try "// changed\n".write(to: changed, atomically: true, encoding: .utf8)
        reopened.guideController.onJourneyStep?(0)
        try await wait("stale route") { restored.isStale }
        #expect(current.selectedFile == origin)
        #expect(restored.journey?.id == route.id)
        #expect(restored.journey?.index == last)
        reopened.close()

        // With no file in front, the whole card of the current step opens it:
        // a real click on its explanation, below the 54 pt title row.
        ReaderSettingsWindowController.selfTestEnableAccessibility()
        try unchanged.write(to: changed, options: .atomic)
        let (blank, _, saved) = try await open(empty: true)
        defer { blank.close() }
        blank.showWindow(nil)
        let host = try #require(blank.window)
        host.setContentSize(NSSize(width: 1500, height: 900))
        let content = try #require(host.contentView)
        func find(_ id: String, in element: AnyObject) -> AnyObject? {
            if element.accessibilityIdentifier?() == id { return element }
            for child in element.accessibilityChildren?() ?? [] {
                if let found = find(id, in: child as AnyObject) { return found }
            }
            return nil
        }
        let id = "journey.step.\(last)"
        try await wait("route in the panel") { content.layoutSubtreeIfNeeded(); return find(id, in: content) != nil }
        try await Task.sleep(for: .milliseconds(300))
        let card = try #require(find(id, in: content)?.accessibilityFrame?())
        if let folder = ProcessInfo.processInfo.environment["CAIRN_JOURNEY_SCREENSHOTS"] {
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent("card-\(fixture).png"))
        }
        let point = host.convertPoint(fromScreen: NSPoint(x: card.midX, y: card.maxY - 75))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            host.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: host.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        let landing = root.appendingPathComponent(route.steps[last].path)
        try await wait("step from its explanation") {
            saved.isStale || (blank.readerController.displayedFile == landing && blank.guideController.readerNote != nil)
        }
        #expect(!saved.isStale)
    }
}
