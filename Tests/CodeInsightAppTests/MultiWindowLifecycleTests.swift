import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import Foundation
import Testing

@testable import CodeInsightApp

// Review 2026-09-17 F1–F8: behavior tests that can fail. Each test drives
// the production AppDelegate/MainWindowController lifecycle with isolated
// storage and scripted decision points.

// MARK: - Local fixtures

private func lifecycleTemporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("MultiWindowLifecycle-\(UUID().uuidString)")
}

private func lifecycleMakeProject(_ files: [String: String]) throws -> URL {
    let root = lifecycleTemporaryDirectory()
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true
    )
    for (path, contents) in files {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: file, atomically: true, encoding: .utf8)
    }
    return root
}

@MainActor
private func lifecycleWaitUntil(
    timeout: TimeInterval = 30,
    _ condition: @autoclosure () -> Bool
) async -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
/// Fully indexed, so a session checkpoint can be written.
private func lifecycleProjectIsReady(_ model: AppModel) -> Bool {
    guard case .ready = model.projectState else { return false }
    return model.snapshotPhase == .fullReady
}

/// Isolated AppDelegate with temp storage for every shared service.
@MainActor
private func lifecycleAppDelegate(
    sessionURL: URL,
    defaults: UserDefaults
) -> AppDelegate {
    let storageRoot = sessionURL.deletingLastPathComponent()
    let store = RecentProjectsStore(defaults: defaults)
    return AppDelegate(
        startedAt: .now,
        model: AppModel(
            sessionURL: sessionURL,
            indexService: ExactSelfTestIndexService()
        ),
        recentProjectsStore: store,
        windowSessionURL: sessionURL,
        sharedTrustRegistry: TrustRegistry(
            fileURL: storageRoot.appendingPathComponent("trust.json")
        ),
        sharedCheckoutStore: CheckoutStore(
            parentURL: storageRoot.appendingPathComponent("checkouts")
        )
    )
}

// MARK: - F1: a first open loads directly in the blank window

@MainActor
@Test
func firstOpenLoadsDirectlyInTheBlankLaunchWindow() async throws {
    let storageRoot = lifecycleTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: storageRoot) }
    let project = try lifecycleMakeProject([
        "src/lib.rs": "pub fn alpha() {}\n",
        "tools/run.py": "def run():\n    pass\n",
    ])
    defer { try? FileManager.default.removeItem(at: project) }
    let defaults = UserDefaults(
        suiteName: NSTemporaryDirectory() + "MWLifecycle-\(UUID().uuidString)"
    )!
    let delegate = lifecycleAppDelegate(
        sessionURL: storageRoot.appendingPathComponent("session.json"),
        defaults: defaults
    )
    delegate.launch(offscreen: true)
    let blank = try #require(delegate.projectWindows.first)

    // No language choice: the request loads with what the worktree has.
    delegate.enqueueOpenRequest(root: project)
    #expect(
        await lifecycleWaitUntil(
            lifecycleProjectIsReady(blank.model)
                && blank.projectURL?.standardizedFileURL
                    == project.standardizedFileURL
        )
    )
    #expect(blank.model.projectLanguages == [.rust, .python])
    #expect(delegate.projectWindows.count == 1)
}

// MARK: - F2: closing keeps the claim until teardown finishes

@MainActor
@Test
func closedWindowReleasesClaimOnlyAfterTeardownFinishes() async throws {
    let storageRoot = lifecycleTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: storageRoot) }
    let project = try lifecycleMakeProject([
        "src/lib.rs": "pub fn alpha() {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: project) }
    let defaults = UserDefaults(
        suiteName: NSTemporaryDirectory() + "MWLifecycle-\(UUID().uuidString)"
    )!
    let delegate = lifecycleAppDelegate(
        sessionURL: storageRoot.appendingPathComponent("session.json"),
        defaults: defaults
    )
    delegate.launch(offscreen: true)
    guard let window = delegate.projectWindows.first else {
        Issue.record("launch window missing")
        return
    }
    delegate.enqueueOpenRequest(root: project)
    #expect(await lifecycleWaitUntil(lifecycleProjectIsReady(window.model)))

    window.window?.performClose(nil)

    // Immediately after the close: the controller is marked closing and
    // still claims its project so a repeat request can find and wait for
    // it (§4.1); it is NOT yet dropped from the collection.
    #expect(window.isClosing)
    #expect(window.projectURL != nil, "claim must survive until teardown ends")
    #expect(
        await lifecycleWaitUntil(delegate.projectWindows.count == 0),
        "controller leaves the collection only after teardown finished"
    )
    #expect(window.projectURL == nil)
}

// MARK: - W05: a pending destructive sheet stays with its closing owner

@MainActor
@Test(arguments: [false, true])
func closingWindowWithPendingClearSessionSheetPreservesBothSessions(
    deletingBookmark: Bool
) async throws {
    let storageRoot = lifecycleTemporaryDirectory()
    let projectA = try lifecycleMakeProject(["src/a.rs": "fn a() {}\n"])
    let projectB = try lifecycleMakeProject(["src/b.rs": "fn b() {}\n"])
    defer {
        for root in [storageRoot, projectA, projectB] {
            try? FileManager.default.removeItem(at: root)
        }
    }
    let defaults = UserDefaults(suiteName: NSTemporaryDirectory() + "MWLifecycle-\(UUID().uuidString)")!
    let delegate = lifecycleAppDelegate(
        sessionURL: storageRoot.appendingPathComponent("session.json"),
        defaults: defaults
    )
    delegate.launch(offscreen: true)
    let controllerA = try #require(delegate.projectWindows.first)
    delegate.enqueueOpenRequest(root: projectA)
    try #require(await lifecycleWaitUntil(controllerA.model.snapshotPhase == .fullReady))
    delegate.enqueueOpenRequest(root: projectB)
    try #require(await lifecycleWaitUntil(delegate.projectWindows.count == 2))
    let controllerB = try #require(delegate.projectWindows.dropFirst().first)
    try #require(await lifecycleWaitUntil(controllerB.model.snapshotPhase == .fullReady))
    defer { controllerB.window?.close() }
    controllerA.navigate(to: projectA.appendingPathComponent("src/a.rs"))
    controllerB.navigate(to: projectB.appendingPathComponent("src/b.rs"))
    try #require(await lifecycleWaitUntil(
        controllerA.model.selectedFile != nil && controllerB.model.selectedFile != nil
    ))
    var bookmarkID: UUID?
    if deletingBookmark {
        controllerA.setReadingPositionForSelfTest(
            scrollByteOffset: 0, selectionByteOffset: 0
        )
        try #require(await lifecycleWaitUntil(controllerA.canToggleBookmark))
        let record = try #require(controllerA.model.captureCurrentBookmark())
        try #require(controllerA.model.bookmarkModel.toggle(record) == .added)
        try #require(controllerA.model.bookmarkModel.updateNote(
            id: record.id, text: "Keep this note when its owner closes"
        ))
        bookmarkID = record.id
    }
    try controllerA.checkpointSessionSynchronouslyReportingFailure()
    try controllerB.checkpointSessionSynchronouslyReportingFailure()
    let savedA = storageRoot.appendingPathComponent("sessions")
        .appendingPathComponent(AppModel.sessionProjectKey(for: projectA) + ".json")
    let savedB = storageRoot.appendingPathComponent("sessions")
        .appendingPathComponent(AppModel.sessionProjectKey(for: projectB) + ".json")
    let beforeB = try Data(contentsOf: savedB)
    let selectedB = controllerB.model.selectedFile
    let tabsB = controllerB.model.tabStrip.tabs.map(\.fileURL)
    let windowA = try #require(controllerA.window)
    if deletingBookmark {
        controllerA.toggleBookmark()
    } else {
        controllerA.confirmClearReadingSession()
    }
    let sheet = try #require(windowA.attachedSheet)

    // Close the actual parent while its real NSAlert is pending. Some
    // AppKit versions end it on close; otherwise deliver the late response
    // through AppKit itself, without substituting the production callback.
    windowA.close()
    try #require(controllerA.isClosing)
    let afterCloseA = try Data(contentsOf: savedA)
    controllerB.window?.makeKeyAndOrderFront(nil)
    if sheet.sheetParent === windowA {
        windowA.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    }
    try #require(await lifecycleWaitUntil(
        delegate.projectWindows.count == 1 && sheet.sheetParent == nil
    ))
    await controllerA.teardownTask?.value
    await Task.yield()

    #expect(try Data(contentsOf: savedA) == afterCloseA)
    #expect(try Data(contentsOf: savedB) == beforeB)
    #expect(controllerB.model.selectedFile == selectedB)
    #expect(controllerB.model.tabStrip.tabs.map(\.fileURL) == tabsB)
    #expect(lifecycleProjectIsReady(controllerB.model))
    #expect(delegate.projectWindows.first === controllerB)
    #expect(controllerA.projectURL == nil && controllerA.model.projectRoot == nil)
    #expect(!windowA.isVisible)
    if let bookmarkID {
        #expect(controllerA.model.bookmarkModel.records.first {
            $0.id == bookmarkID
        }?.note == "Keep this note when its owner closes")
    }
}

// MARK: - F3: quit saves remaining windows when one fails

@MainActor
@Test
func quitSavesRemainingWindowsWhenOneWindowFails() async throws {
    let storageRoot = lifecycleTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: storageRoot) }
    let projectA = try lifecycleMakeProject(["src/a.rs": "fn a() {}\n"])
    let projectB = try lifecycleMakeProject(["src/b.rs": "fn b() {}\n"])
    defer {
        try? FileManager.default.removeItem(at: projectA)
        try? FileManager.default.removeItem(at: projectB)
    }
    let defaults = UserDefaults(
        suiteName: NSTemporaryDirectory() + "MWLifecycle-\(UUID().uuidString)"
    )!
    let delegate = lifecycleAppDelegate(
        sessionURL: storageRoot.appendingPathComponent("session.json"),
        defaults: defaults
    )
    delegate.launch(offscreen: true)
    guard let windowA = delegate.projectWindows.first else {
        Issue.record("launch window missing")
        return
    }
    delegate.enqueueOpenRequest(root: projectA)
    #expect(await lifecycleWaitUntil(lifecycleProjectIsReady(windowA.model)))
    delegate.enqueueOpenRequest(root: projectB)
    #expect(await lifecycleWaitUntil(delegate.projectWindows.count == 2))
    guard let windowB = delegate.projectWindows.dropFirst().first else {
        Issue.record("second window missing")
        return
    }
    #expect(await lifecycleWaitUntil(lifecycleProjectIsReady(windowB.model)))

    // Make A's session writes fail: a directory where its session file
    // belongs — every atomic write to that path throws. B keeps a
    // writable store.
    let sessionsDirectory = storageRoot.appendingPathComponent("sessions")
    let blockedA = sessionsDirectory.appendingPathComponent(
        AppModel.sessionProjectKey(for: projectA) + ".json"
    )
    if !FileManager.default.fileExists(atPath: blockedA.path) {
        try windowA.checkpointSessionSynchronouslyReportingFailure()
    }
    if FileManager.default.fileExists(atPath: blockedA.path) {
        try FileManager.default.removeItem(at: blockedA)
    }
    try FileManager.default.createDirectory(
        at: blockedA,
        withIntermediateDirectories: false
    )

    // Scripted quit: skip A's failing save. B must still receive its
    // final save (review F3).
    let decisions = LockedDecisions()
    decisions.script = [.skipWindow]
    let proceed = delegate.finalizeQuitSaves { controller, _ in
        decisions.record(controller)
        return decisions.next()
    }
    #expect(proceed)
    #expect(decisions.failedControllers.count == 1)

    // B's final snapshot exists on disk with its project root; A's old
    // data (removed to place the blocker) is not silently rewritten.
    let keyB = AppModel.sessionProjectKey(for: projectB)
    let savedB = sessionsDirectory.appendingPathComponent("\(keyB).json")
    let payload = try Data(contentsOf: savedB)
    let snapshot = try JSONDecoder().decode(
        SessionSnapshotProbe.self, from: payload
    )
    #expect(snapshot.projectRoot == projectB.path)
    var isDirectory: ObjCBool = false
    #expect(
        FileManager.default.fileExists(atPath: blockedA.path, isDirectory: &isDirectory)
            && isDirectory.boolValue,
        "the blocking directory for A is untouched — nothing overwrote it"
    )

    // Cancelling the quit returns false and no window is destroyed.
    decisions.script = [.cancelQuit]
    #expect(!delegate.finalizeQuitSaves { _, _ in decisions.next() })
    #expect(delegate.projectWindows.count == 2)
    #expect(!windowA.isClosing && !windowB.isClosing)
}

/// Minimal decode probe: only the fields the assertion needs.
private struct SessionSnapshotProbe: Decodable {
    let projectRoot: String
}

@MainActor
private final class LockedDecisions {
    var script: [AppDelegate.QuitSaveFailureDecision] = []
    private var index = 0
    private(set) var failedControllers: [MainWindowController] = []

    func record(_ controller: MainWindowController) {
        failedControllers.append(controller)
    }

    func next() -> AppDelegate.QuitSaveFailureDecision {
        defer { index += 1 }
        return script.indices.contains(index) ? script[index] : .cancelQuit
    }
}

// MARK: - A shared journey opens the project that holds its code

@MainActor
@Test
func aSharedPageOpensItsProjectAtTheStep() async throws {
    let storageRoot = lifecycleTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: storageRoot) }
    let source = "pub fn alpha() {}\npub fn beta() {}\n"
    let project = try lifecycleMakeProject(["src/lib.rs": source])
    defer { try? FileManager.default.removeItem(at: project) }
    let delegate = lifecycleAppDelegate(
        sessionURL: storageRoot.appendingPathComponent("session.json"),
        defaults: UserDefaults(suiteName: NSTemporaryDirectory() + "MWLifecycle-\(UUID().uuidString)")!
    )
    delegate.launch(offscreen: true)
    let window = try #require(delegate.projectWindows.first)
    let step = SharedJourney.Step(
        title: "Beta", path: "src/lib.rs", startLine: 2, endLine: 2, explanation: "Does nothing.", connection: "The end.",
        followUp: nil, source: "pub fn beta() {}", contentID: ContentID.sha256(of: Array(source.utf8)).transferHex, checked: false)
    let journey = SharedJourney(question: "What is here?", steps: [step], note: "", repository: nil, revision: nil,
                                model: "fixture", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    let page = storageRoot.appendingPathComponent("journey.html")
    try FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
    try Data(JourneyPage.html(journey, highlights: []).utf8).write(to: page)

    var asked = 0
    delegate.journeyOpener.ask = { _, destination, _ in
        asked += 1
        #expect(destination == nil)
        return .folder(project)
    }
    delegate.enqueueOpenRequest(root: page)
    try #require(await lifecycleWaitUntil(window.readerController.selfTestJourneySelection?.contains("fn beta()") == true))
    #expect(asked == 1 && delegate.projectWindows.count == 1)
    let route = window.guideController.journeys.journey
    #expect(route?.question == "What is here?" && route?.shared?.checked == [false])
    #expect(window.projectURL?.lastPathComponent == project.lastPathComponent)
}
