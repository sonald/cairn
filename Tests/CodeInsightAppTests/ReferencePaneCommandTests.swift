import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightGit
import CodeInsightReaderCore
import Foundation
import Testing
@testable import CodeInsightApp

@MainActor
private func referenceCommandWindow(
    _ files: [String: String]
) async throws -> (URL, AppModel, MainWindowController) {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ReferencePaneCommandTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for (path, contents) in files {
        try contents.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }
    let model = AppModel(indexService: ProjectIndexService())
    let controller = MainWindowController(model: model, settings: ReaderSettings(), offscreen: true)
    controller.openProject(root: root)
    try #require(await referenceCommandWaitUntil(model.snapshotPhase == .fullReady))
    return (root, model, controller)
}

@MainActor
private func referenceCommandWaitUntil(_ condition: @autoclosure () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(20)
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// Caret commands read the pane that has the focus: with the reference pane
/// focused, the fold command folds there, not in the primary reader.
@MainActor
@Test(.timeLimit(.minutes(1)))
func foldCommandActsOnTheFocusedReferencePane() async throws {
    let (root, _, controller) = try await referenceCommandWindow([
        "main.rs": "// nothing to fold here\n",
        "other.rs": "fn other() {\n    let x = 1;\n}\n",
    ])
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    controller.openFileForSelfTest(root.appendingPathComponent("main.rs"))
    controller.openReference(root.appendingPathComponent("other.rs"), byteOffset: 0)
    try #require(controller.isReferenceActive)
    controller.secondaryReaderController.focusText()
    #expect(await referenceCommandWaitUntil(controller.canToggleFoldAtSelection))
    #expect(controller.toggleFoldAtSelection())
}

/// A Focus notice raised while render() navigates stays on the status bar
/// after that pass's own status refresh.
@MainActor
@Test(.timeLimit(.minutes(1)))
func focusNoticeRaisedDuringRenderStaysVisible() async throws {
    let source = "// top\nfn a() {\n    let x = 1;\n}\n"
    let (root, model, controller) = try await referenceCommandWindow(["main.rs": source])
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    controller.openFileForSelfTest(root.appendingPathComponent("main.rs"))
    let inside = UInt32(source.utf8.count - 8)
    controller.setReadingPositionForSelfTest(scrollByteOffset: 0, selectionByteOffset: inside)
    #expect(await referenceCommandWaitUntil(controller.toggleFocusCurrentScope()))
    let contentID = try #require(model.tabStrip.activeDocument?.contentID)
    // Navigates to the top comment, outside any scope: Focus ends.
    controller.openProjectSymbol(
        path: "main.rs", nameRange: ByteRange(lowerBound: 0, upperBound: 2),
        contentID: contentID, focusReader: false
    )
    #expect(controller.selfTestIndexStatusText.contains(localized("main.focus.ended.no.enclosing.scope")))
}

/// Jump to Type Definition reads the focused reference pane's caret, not the
/// primary tab's, and opens the type there.
@MainActor
@Test(.timeLimit(.minutes(1)))
func typeDefinitionCommandReadsTheFocusedReferenceCaret() async throws {
    let prefix = "pub struct S { pub n: u32 }\nfn f() {\n    let "
    let other = prefix + "s: S = S { n: 1 };\n    let _ = s;\n}\n"
    let (root, model, controller) = try await referenceCommandWindow([
        "main.rs": "// primary\n",
        "other.rs": other,
    ])
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    controller.openFileForSelfTest(root.appendingPathComponent("main.rs"))
    controller.openReference(root.appendingPathComponent("other.rs"), byteOffset: UInt32(prefix.utf8.count))
    try #require(controller.isReferenceActive)
    controller.secondaryReaderController.focusText()
    controller.jumpToTypeDefinitionAtCaret()
    let declaration = UInt32("pub struct ".utf8.count)
    #expect(await referenceCommandWaitUntil(model.referencePane?.byteOffset == declaration))
}

@MainActor
private func referenceCommandReaders(_ controller: MainWindowController) -> [ReaderViewController] {
    func all(_ controller: NSViewController) -> [NSViewController] {
        [controller] + controller.children.flatMap(all)
    }
    return (controller.window?.contentViewController).map(all)?.compactMap { $0 as? ReaderViewController } ?? []
}

/// The reference pane follows the shown version: a refresh or a commit switch
/// reloads it at the same symbol, and a version without the file says so.
@MainActor
@Test(.timeLimit(.minutes(1)))
func referencePaneFollowsRefreshAndCommitSwitches() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ReferencePaneCommandTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let main = root.appendingPathComponent("main.rs")
    let other = root.appendingPathComponent("other.rs")
    func git(_ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = hermeticGitEnvironment
        process.arguments = ["-C", root.path, "-c", "user.name=Test", "-c", "user.email=test@example.org"] + arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
    let committed = "fn first() {}\nfn target() {}\n"
    try git("init", "-q")
    try "fn main() {}\n".write(to: main, atomically: true, encoding: .utf8)
    try git("add", "main.rs")
    try git("commit", "-qm", "without other")
    try committed.write(to: other, atomically: true, encoding: .utf8)
    try git("add", "other.rs")
    try git("commit", "-qm", "with other")

    let model = AppModel(indexService: ProjectIndexService())
    let controller = MainWindowController(model: model, settings: ReaderSettings(), offscreen: true)
    defer { controller.close() }
    controller.openProject(root: root)
    try #require(await referenceCommandWaitUntil(
        model.snapshotPhase == .fullReady && model.commitPicker.commits.count == 2))
    controller.openFileForSelfTest(main)
    let target = UInt32("fn first() {}\nfn ".utf8.count)
    controller.openReference(other, byteOffset: target)
    try #require(controller.isReferenceActive)
    #expect(controller.secondaryReaderController.displayedBytes == Array(committed.utf8))

    let added = "// one\n// two\n"
    let edited = added + committed
    try edited.write(to: other, atomically: true, encoding: .utf8)
    controller.refreshIndex()
    #expect(await referenceCommandWaitUntil(
        controller.secondaryReaderController.displayedBytes == Array(edited.utf8)
            && model.referencePane?.byteOffset == target + UInt32(added.utf8.count)))

    let commits = model.commitPicker.commits
    try #require(controller.selectCommit(commits[0].fullSHA))
    #expect(await referenceCommandWaitUntil(
        controller.secondaryReaderController.displayedBytes == Array(committed.utf8)
            && model.referencePane?.byteOffset == target))

    try #require(controller.selectCommit(commits[1].fullSHA))
    let reader = try #require(referenceCommandReaders(controller).last)
    #expect(await referenceCommandWaitUntil(
        reader.selfTestPlaceholderText == localizedFormat("main.split.missing", "other.rs")))
    #expect(controller.isReferenceActive)

    try #require(controller.selectCommit(commits[0].fullSHA))
    #expect(await referenceCommandWaitUntil(
        controller.secondaryReaderController.displayedBytes == Array(committed.utf8)
            && model.referencePane?.byteOffset == target))

    // Compare says the same about a commit without the file.
    controller.closeReference()
    controller.openFileForSelfTest(other)
    controller.applyPanelPreset(.compare)
    try #require(controller.selectCompareCommit(commits[1].fullSHA))
    #expect(await referenceCommandWaitUntil(
        model.compare.rightSnapshotID != nil
            && reader.selfTestPlaceholderText == localizedFormat("main.split.missing", "other.rs")))
}

/// The location actions of the context menu work on both sides of a split.
@MainActor
@Test(.timeLimit(.minutes(1)))
func bothReadersCopyPathLineAndRevealInFinder() async throws {
    let (root, _, controller) = try await referenceCommandWindow(["main.rs": "fn main() {}\n"])
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    let readers = referenceCommandReaders(controller)
    #expect(readers.count == 2)
    #expect(readers.allSatisfy { $0.onCopyPathLine != nil && $0.onRevealInFinder != nil })
}

/// A reading set shows no source position; Back still leaves it.
@MainActor
@Test(.timeLimit(.minutes(1)))
func backLeavesAReadingSet() async throws {
    let (root, model, controller) = try await referenceCommandWindow(["a.rs": "fn a() {}\n", "b.rs": "fn b() {}\n"])
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    let first = root.appendingPathComponent("a.rs").standardizedFileURL
    controller.openFileForSelfTest(first)
    controller.openFileForSelfTest(root.appendingPathComponent("b.rs"))
    controller.openFrozenSet("Set", [], [])
    try #require(model.selectedFile == nil)
    try #require(controller.canGoBack)
    controller.goBack(nil)
    #expect(await referenceCommandWaitUntil(model.selectedFile == first))
    #expect(model.tabStrip.readingSetCount == 1)
}

/// Escape in the project symbols filter is the panel's; elsewhere it closes
/// the reader's find bar.
@MainActor
@Test(.timeLimit(.minutes(1)))
func escapeInTheSymbolsFilterLeavesTheFindBarOpen() async throws {
    let (root, _, controller) = try await referenceCommandWindow(["main.rs": "fn main() {}\n"])
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    controller.openFileForSelfTest(root.appendingPathComponent("main.rs"))
    controller.showWindow(nil)
    let window = try #require(controller.window)
    window.setContentSize(NSSize(width: 1360, height: 860))
    try #require(await referenceCommandWaitUntil(controller.canFindInFile))
    #expect(controller.showFindBar())
    controller.toggleProjectSymbols()
    let escape = try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
        charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
    ))
    #expect(controller.handleEscape(escape) === escape)
    #expect(controller.isFindBarVisible)
    window.makeFirstResponder(nil)
    #expect(controller.handleEscape(escape) == nil)
    #expect(!controller.isFindBarVisible)
}

/// Without an analyzed language nothing can be indexed to compare with, and
/// the session holding a reading set isn't saved.
@MainActor
@Test(.timeLimit(.minutes(1)))
func browseOnlyProjectsOfferNoComparisonAndWarnAboutReadingSets() async throws {
    let (root, model, controller) = try await referenceCommandWindow(["main.c": "int main(void) { return 0; }\n"])
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    try #require(controller.isBrowseOnly)
    controller.applyPanelPreset(.compare)
    #expect(controller.selfTestPanelPreset != .compare)
    controller.openFrozenSet("Set", [], [])
    #expect(model.tabStrip.readingSetCount == 1)
    #expect(controller.selfTestIndexStatusText.contains(localized("readingSet.browseOnly")))

    let (analyzedRoot, _, analyzed) = try await referenceCommandWindow(["main.rs": "fn main() {}\n"])
    defer {
        analyzed.close()
        try? FileManager.default.removeItem(at: analyzedRoot)
    }
    analyzed.applyPanelPreset(.compare)
    #expect(analyzed.selfTestPanelPreset == .compare)
}
