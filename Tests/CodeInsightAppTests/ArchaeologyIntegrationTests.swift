import AppKit
import CodeInsightAppModel
import CodeInsightReaderCore
import Testing
@testable import CodeInsightApp

@MainActor
@Test
func archaeologyReaderPeekCompareAndReturn() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("main.rs")
    func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = hermeticGitEnvironment
        process.currentDirectoryURL = root
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
    try git("init", "-q")
    let source = """
    fn cleanup(messages: &mut Vec<String>) {
        while messages.last().is_some_and(|message| message.is_empty()) {
            messages.pop();
        }
    }

    fn main() {
        let mut pending = vec![String::new()];
        cleanup(&mut pending);
    }

    #[test]
    fn clears_all_empty_messages() {
        let mut messages = vec![String::new(), String::new()];
        cleanup(&mut messages);
        assert!(messages.is_empty());
    }
    """ + String(repeating: "\n// padding", count: 200)
    for (text, title) in [(source.replacingOccurrences(of: "while ", with: "if "), "Remove last empty message"),
                          (source, "Remove all trailing empty messages")] {
        try text.write(to: file, atomically: true, encoding: .utf8)
        try git("add", "main.rs")
        try git("-c", "user.name=Test", "-c", "user.email=test@example.org", "commit", "-qm", title)
    }
    ReaderSettingsWindowController.selfTestEnableAccessibility()
    let model = AppModel(sessionURL: root.appendingPathComponent("state/session.json"))
    let controller = MainWindowController(model: model, settings: ReaderSettings(), offscreen: true)
    defer { controller.close() }
    controller.openProject(root: root)
    try #require(await mainWindowWaitUntil(model.snapshotPhase == .fullReady))
    controller.openFileForSelfTest(file)
    controller.setPanelVisible(.guide, true)
    controller.showWindow(nil)
    let window = try #require(controller.window)
    window.setContentSize(NSSize(width: 1360, height: 860))
    let view = try #require(window.contentView)
    try #require(await mainWindowWaitUntil(controller.readerController.displayedBytes == Array(source.utf8)))
    try #require(await mainWindowWaitUntil(controller.canTraceHistory))
    _ = controller.readerController.textView.activate(atByteOffset: 48)
    let selection = controller.readerController.textView.primarySelectionRange
    func find(_ id: String, in element: AnyObject) -> AnyObject? {
        if element.accessibilityIdentifier?() == id { return element }
        for child in element.accessibilityChildren?() ?? [] {
            if let found = find(id, in: child as AnyObject) { return found }
        }
        return nil
    }
    func wait(_ id: String, visible: Bool = true) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while (find(id, in: view) != nil) != visible {
            try #require(ContinuousClock.now < deadline, "Expected \(id) visible: \(visible)")
            try await Task.sleep(for: .milliseconds(40))
        }
    }
    func press(_ id: String) async throws {
        try await wait(id)
        let control = try #require(find(id, in: view))
        _ = control.accessibilityPerformPress?()
        try await Task.sleep(for: .milliseconds(100))
    }
    func capture(_ name: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["CAIRN_ARCHAEOLOGY_SCREENSHOTS"] else { return }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await Task.sleep(for: .milliseconds(250))
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent(name + ".png"))
    }
    func hoverView(_ view: NSView) -> ArchaeologyHover? {
        if let hit = view as? ArchaeologyHover { return hit }
        return view.subviews.lazy.compactMap { hoverView($0) }.first
    }
    let hover = try #require(hoverView(view))
    try await Task.sleep(for: .milliseconds(250))
    view.layoutSubtreeIfNeeded()
    let row = try #require(hover.context?()?.2.first { $0.line == 2 })
    func move(_ point: NSPoint) throws {
        let event = try #require(NSEvent.mouseEvent(with: .mouseMoved,
            location: hover.convert(point, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        hover.mouseMoved(with: event)
    }
    // The hover's own delays run on the same busy main actor as this test, so
    // wait for what they show rather than for a fixed time a little longer.
    let clock = try #require(hover.subviews.first { $0.accessibilityIdentifier() == "arch.hover.clock" })
    try move(NSPoint(x: 130, y: row.rect.midY))
    try #require(await mainWindowWaitUntil(!clock.isHidden))
    try await capture("clock")
    try move(NSPoint(x: 12, y: row.rect.midY))
    try #require(await mainWindowWaitUntil(hover.subviews.contains { !$0.isHidden && !($0 is NSButton) }))
    try await capture("scope")
    let menu = try #require(hover.subviews.first { !$0.isHidden && !($0 is NSButton) })
    let choices = menu.subviews.compactMap { $0 as? NSButton }
    #expect(choices.map { $0.accessibilityIdentifier() } == ["arch.hover.line", "arch.hover.fn", "arch.hover.file"])
    let fn = try #require(choices.first { $0.accessibilityIdentifier() == "arch.hover.fn" })
    // Not performClick: its highlight spin stops the test runner's main run loop.
    _ = fn.sendAction(fn.action, to: fn.target)
    try await wait("arch.evidence.0")
    // The annotation stays in the reader: a panel beside it keeps working.
    let overlay = try #require(view.subviews.first { $0.accessibilityIdentifier() == "arch.workspace" })
    let guide = controller.guideController.view
    #expect(!overlay.frame.intersects(guide.convert(guide.bounds, to: view)))
    try await capture("annotation")
    try await press("arch.evidence.0")
    try await wait("arch.peek.next")
    #expect(window.attachedSheet == nil)
    try await capture("peek")
    let splitter = try #require(find("arch.peek.resize", in: view))
    let start = try #require(splitter.accessibilityFrame?())
    _ = splitter.accessibilityPerformIncrement?()
    try await Task.sleep(for: .milliseconds(180))
    let resized = try #require(splitter.accessibilityFrame?())
    #expect(resized.minY > start.minY)
    try await press("arch.peek.next")
    try await capture("switched")
    let next = try #require(find("arch.peek.resize", in: view)?.accessibilityFrame?())
    #expect(abs(next.minY - resized.minY) < 2)
    try await press("arch.peek.close")
    try await wait("arch.peek.next", visible: false)
    try await press("arch.evidence.1")
    try await wait("arch.peek.next")
    try await press("arch.replay")
    try await wait("arch.pin")
    try await capture("replay")
    func space(_ type: NSEvent.EventType) throws {
        window.sendEvent(try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: " ",
            charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
    }
    try space(.keyDown)
    try await wait("arch.holding")
    try space(.keyUp)
    try await wait("arch.keys")
    try await press("arch.pin")
    try await press("arch.older")
    try await capture("compare")
    func escape() async throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(120))
    }
    try await escape()
    try await wait("arch.pin")
    try await escape()
    try await wait("arch.replay")
    try await wait("arch.peek.next")
    try await escape()
    try await wait("arch.peek.next", visible: false)
    try await escape()
    try await wait("arch.replay", visible: false)
    #expect(controller.readerController.displayedBytes == Array(source.utf8))
    #expect(controller.readerController.textView.primarySelectionRange == selection)
    #expect(model.currentRevision == nil)

    // The setting and the question icon each keep the clock away.
    func offersClock() -> Bool { hover.context?() != nil }
    #expect(offersClock())
    var hidden = ReaderSettings()
    hidden.historyClock = false
    controller.applyReaderSettings(hidden)
    #expect(!offersClock())
    controller.applyReaderSettings(ReaderSettings())
    try #require(await mainWindowWaitUntil(offersClock()))
    let again = try #require(hover.context?()?.2.first { $0.line == 2 })
    try move(NSPoint(x: 130, y: again.rect.midY))
    try #require(await mainWindowWaitUntil(!clock.isHidden))
    func textViews(_ view: NSView) -> [NSTextView] {
        [view].compactMap { $0 as? NSTextView } + view.subviews.flatMap(textViews)
    }
    let text = try #require(textViews(view).first { !$0.isFieldEditor && $0.string == source })
    text.setSelectedRange(NSRange(location: 0, length: 10))
    text.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.shift],
        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{F703}",
        charactersIgnoringModifiers: "\u{F703}", isARepeat: false, keyCode: 124)))
    #expect(clock.isHidden)
    #expect(!offersClock())

    // A jump inside the same file closes the annotation instead of being undone by it.
    controller.traceHistory()
    try await wait("arch.replay")
    let target = UInt32(source.utf8.count - 3)
    let last = source.utf8.count { $0 == 0x0A } + 1
    controller.selfTestNavigate(to: file, byteOffset: target)
    #expect(!view.subviews.contains { $0.accessibilityIdentifier() == "arch.workspace" })
    #expect(model.selectedByteOffset == target)
    #expect(await mainWindowWaitUntil(hover.context?()?.2.contains { $0.line == last } == true))
}
