import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import CodeInsightReaderUI
import CoreText
import Darwin
import os
import PDFKit
import SwiftUI
import WebKit

extension AppDelegate {
    func runProjectSelfTest(root: URL) {
        launch(offscreen: true)
        guard let controller = windowController else {
            Self.failSelfTest("project", "window unavailable")
        }
        let sidebar = controller.sidebarController
        let check = SelfTestChecks()
        let startedAt = ContinuousClock.now
        controller.openProject(root: root)
        check(
            "filesLoadingPlaceholderVisibleDuringIndexing",
            sidebar.filePlaceholder.selfTestIsVisibleInWindow
                && sidebar.filePlaceholderLabel.stringValue == "Loading files…"
        )
        check("filesSpinnerVisibleDuringIndexing", sidebar.fileLoadingIndicator.selfTestIsVisibleInWindow)
        var indexStatusText = ""
        func waitWhileIndexing(until condition: () -> Bool) {
            _ = waitUntil(timeout: 30) {
                if controller.selfTestIndexStatusVisible,
                   controller.selfTestIndexStatusText.contains("Files")
                {
                    indexStatusText = controller.selfTestIndexStatusText
                }
                if case .failed = model.projectState { return true }
                return condition()
            }
        }
        waitWhileIndexing { model.fileTree != nil }
        let treeVisibleMS = milliseconds(since: startedAt)
        let fileCount = model.fileTree?.fileCount ?? 0
        waitWhileIndexing {
            if case .ready = model.projectState { return true }
            return false
        }
        let indexReadyMS = milliseconds(since: startedAt)
        let stats: IndexStats? = if case let .ready(session, _) = model.projectState {
            session.stats
        } else {
            nil
        }
        check("indexStatusVisibleDuringIndexing", !indexStatusText.isEmpty)
        _ = waitUntil { !model.commitPicker.isLoading }
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        check("emptyStateRemoved", controller.readerController.emptyStateView == nil)
        check("readerDocumentVisible", controller.readerController.selfTestReaderDocumentVisibleInWindow)
        check("statusBarVisibleAfterReady", waitUntil { controller.selfTestStatusBarVisible })
        check("indexStatusHiddenAfterFullReady", waitUntil { !controller.selfTestIndexStatusVisible })
        check(
            "filesPlaceholderHiddenAfterReady",
            !sidebar.filePlaceholder.selfTestIsVisibleInWindow && sidebar.fileScrollView.selfTestIsVisibleInWindow
        )
        check(
            "outlinePlaceholderVisibleWithoutFile",
            sidebar.outlinePlaceholder.selfTestIsVisibleInWindow
                && sidebar.outlinePlaceholder.stringValue == "No file open"
        )

        let loader = DocumentLoader()
        func firstFile(
            where matches: ((document: ReaderDocument, tier: FileTier)) -> Bool
        ) -> URL? {
            rustFiles(in: model.fileTree?.children ?? []).first {
                (try? loader.load(file: $0)).map(matches) == true
            }
        }
        func opens(_ file: URL) -> Bool {
            controller.selectFileInSidebar(file) && waitUntil { controller.selfTestShows(file) }
        }
        if let file = firstFile(where: { $0.tier == .regular && $0.document.outlineFacets.isEmpty }),
           opens(file)
        {
            check("outlineNoSymbolsPlaceholderVisible", waitUntil {
                sidebar.outlinePlaceholder.selfTestIsVisibleInWindow
                    && sidebar.outlinePlaceholder.stringValue == "No symbols in this file"
            })
        }
        let outlined = firstFile { !$0.document.outlineFacets.isEmpty }
        check("outlinePlaceholderHiddenWithContent", outlined.map(opens) == true && waitUntil {
            !sidebar.outlinePlaceholder.selfTestIsVisibleInWindow && sidebar.symbolScrollView.selfTestIsVisibleInWindow
        })
        let geometry = checkEnlargedWindowLayout(controller, statusBarHeight: 24, check)
        let branchName = currentBranchName(repositoryURL: root)
        let commitTitle = controller.selfTestCommitButtonTitle
        let titleMatchesRepository = if (try? GitRepository(url: root)) != nil {
            branchName.map {
                $0 == "HEAD" ? commitTitle == "⎇ detached"
                    : commitTitle.hasPrefix("⎇ ") && commitTitle.contains($0)
            } == true
        } else {
            commitTitle == "Working Tree"
        }
        check(
            "commitPickerShowsCurrentBranch",
            titleMatchesRepository && controller.selfTestCommitToolbarItemExistsAndVisible
        )
        model.flushPersistentIndexCache()
        let checks = check.results
        Self.writeJSON([
            "treeVisibleMS": treeVisibleMS,
            "indexReadyMS": indexReadyMS,
            "fileCount": fileCount,
            "reused": stats?.reusedCount ?? 0,
            "extracted": stats?.extractedCount ?? 0,
            "projectIndexReadyWithinBudget": indexReadyMS < SelfTestBudgets.projectIndexReadyMS,
            "projectTreeVisibleWithinBudget": treeVisibleMS < SelfTestBudgets.projectTreeVisibleMS,
            "branchName": branchName ?? "",
            "commitTitle": commitTitle,
            "indexStatusTextDuringIndexing": indexStatusText,
            "enlargedWindowGeometry": geometry,
        ].merging(checks) { _, new in new })
        Self.exitSelfTest(
            channel: "project",
            status: stats != nil && !checks.values.contains(false) ? 0 : 1
        )
    }

    func runHistorySelfTest(root: URL) -> Never {
        launch(offscreen: true)
        var selectionSynchronized = true
        var switchEnteredHistory = false
        var navigationSequence = false
        func finish(error: String? = nil) -> Never {
            let passed = error == nil
                && selectionSynchronized && switchEnteredHistory && navigationSequence
            var summary: [String: Any] = [
                "step": "summary",
                "selectionSynchronized": selectionSynchronized,
                "switchEnteredHistory": switchEnteredHistory,
                "navigationSequence": navigationSequence,
                "passed": passed,
            ]
            if let error { summary["error"] = error }
            Self.writeJSON(summary)
            Self.exitSelfTest(channel: "history", status: passed ? 0 : 1)
        }
        guard let controller = windowController else { finish(error: "window unavailable") }
        let history = model.navigationHistory
        func report(_ step: String) {
            let readerFile = controller.displayedReaderFile
            let treeFile = controller.selectedSidebarFile
            Self.writeJSON([
                "step": step,
                "snapshotShort": model.currentRevision.map { String($0.prefix(7)) } ?? "worktree",
                "readerFile": orNull(readerFile?.lastPathComponent),
                "treeSelectedFile": orNull(treeFile?.lastPathComponent),
                "canGoBack": history.canGoBack,
                "canGoForward": history.canGoForward,
                "historyCount": history.records.count,
                "readerHasReadingPosition": controller.readerHasReadingPosition,
            ])
            if readerFile?.standardizedFileURL != treeFile?.standardizedFileURL {
                selectionSynchronized = false
            }
        }
        func opens(_ file: URL) -> Bool {
            controller.selfTestOpen(file) && waitUntil { model.selectedFile == file }
        }

        guard controller.selfTestOpenProject(root),
              waitUntil(timeout: 30, condition: {
                  model.isFullyReadyForSelfTest && !model.commitPicker.isLoading
              }),
              model.commitPicker.errorMessage == nil
        else { finish(error: "project or commit history unavailable") }
        report("openProject")
        guard let fileA = rustFiles(in: model.fileTree?.children ?? []).first, opens(fileA) else {
            finish(error: "could not open file A through the sidebar")
        }
        report("openA")
        guard model.commitPicker.commits.indices.contains(1) else { finish(error: "HEAD~1 unavailable") }
        let previousRevision = model.commitPicker.commits[1].fullSHA
        guard controller.selectCommit(previousRevision), waitUntil(timeout: 30, condition: {
            model.currentRevision == previousRevision && model.snapshotPhase == .fullReady
        }) else { finish(error: "commit switch did not complete") }
        pumpRunLoop()
        switchEnteredHistory = history.canGoBack
        report("switchHEAD~1")
        guard let fileB = rustFiles(in: model.fileTree?.children ?? []).first(where: {
            $0.standardizedFileURL != fileA.standardizedFileURL
        }), opens(fileB) else {
            finish(error: "could not open file B through the sidebar")
        }
        report("openB")

        let back = { controller.goBack(nil) }
        let forward = { controller.goForward(nil) }
        let moves: [(String, () -> Void, String?, URL)] = [
            ("back1", back, previousRevision, fileA),
            ("back2", back, nil, fileA),
            ("forward1", forward, previousRevision, fileA),
            ("forward2", forward, previousRevision, fileB),
        ]
        navigationSequence = model.currentRevision == previousRevision && controller.selfTestShows(fileB)
        for (step, move, revision, file) in moves {
            let cursor = history.cursor
            move()
            pumpRunLoop()
            let moved = waitUntil(timeout: 30) {
                history.cursor != cursor
                    && model.currentRevision == revision
                    && model.selectedFile == file
                    && model.snapshotPhase == .fullReady
            }
            pumpRunLoop()
            if !moved || model.currentRevision != revision || !controller.selfTestShows(file) {
                navigationSequence = false
            }
            report(step)
        }
        finish()
    }

    func runPinSelfTest(root: URL) -> Never {
        launch(offscreen: true)
        let check = SelfTestChecks()
        func contextSummary() -> String? {
            model.contextWindow.displayedCandidate.map { "\($0.path):\($0.line)" }
        }
        func relationSummary() -> String? {
            guard let root = model.relationTree.root else { return nil }
            return root.target.map { "\(root.title) \($0.path):\(root.line ?? 0)" } ?? root.title
        }
        func report(_ step: String, _ extra: [String: Any]) {
            Self.writeJSON([
                "step": step,
                "readerFile": orNull(windowController?.displayedReaderFile?.lastPathComponent),
                "contextSummary": orNull(contextSummary()),
                "relationRootSummary": orNull(relationSummary()),
                "pinned": model.contextWindow.mode == .pinned,
            ].merging(extra) { _, new in new })
        }
        func finish(error: String? = nil) -> Never {
            let passed = error == nil && !check.results.values.contains(false)
            var summary: [String: Any] = error == nil ? check.results : [:]
            summary["passed"] = passed
            if let error { summary["error"] = error }
            report("summary", summary)
            Self.exitSelfTest(channel: "pin", status: passed ? 0 : 1)
        }
        guard let controller = windowController else { finish(error: "window unavailable") }
        let context = controller.contextController
        let relations = controller.relationController
        guard controller.selfTestOpenProject(root),
              waitUntil(timeout: 30, condition: { model.isFullyReadyForSelfTest })
        else { finish(error: "project unavailable") }

        let fixture = root.standardizedFileURL.appendingPathComponent(
            "Tests/RustExtractorTests/Fixtures/alias_cross_file_negative",
            isDirectory: true
        )
        let files = ["a.rs", "b.rs", "main.rs"].map {
            fixture.appendingPathComponent($0).standardizedFileURL
        }
        guard Set(rustFiles(in: model.fileTree?.children ?? [])).isSuperset(of: files),
              let realOffset = selfTestOffset(of: "real", in: files[0]),
              let localCallOffset = selfTestOffset(of: "y();", in: files[1]),
              let callerOffset = selfTestOffset(of: "call_local", in: files[1]),
              let mainCallOffset = selfTestOffset(of: "y();", in: files[2])
        else { finish(error: "expected a.rs, b.rs, and main.rs fixture symbols") }

        func contextIsShown() -> Bool {
            !context.selfTestPlaceholderVisible && context.selfTestReaderVisible
        }
        guard controller.selfTestOpen(files[1]) else { finish(error: "could not open b.rs") }
        controller.selfTestReaderClick(offset: localCallOffset, commandClick: false)
        guard waitUntil(condition: { contextSummary() != nil && contextIsShown() }) else {
            finish(error: "initial context did not load")
        }
        let initialContext = contextSummary()
        check("initialContextLoaded", true)
        report("contextLoaded", [
            "contextPlaceholderHiddenWithContent": check(
                "contextPlaceholderHiddenWithContent", contextIsShown()
            ),
        ])

        /// Shows callers and waits for the tree to have another root.
        func showCallers(at offset: UInt32) -> Bool {
            let before = relationSummary()
            controller.selfTestReaderRelation(offset: offset, direction: .callers)
            let changed = waitUntil { relationSummary() != before && relationSummary() != nil }
            pumpRunLoop()
            return changed
        }
        let followRelationSet = check("followRelationSet", showCallers(at: callerOffset))
        controller.applyPanelPreset(.relations)
        let placeholderHidden = check("relationsPlaceholderHiddenWithRoot", waitUntil {
            !relations.selfTestPlaceholderVisible && relations.selfTestTreeVisible
        })
        controller.applyPanelPreset(.reading)
        pumpRunLoop()
        report("followShowCallers", [
            "relationRootSet": followRelationSet,
            "contextPreserved": check(
                "followRelationPreservedContext", contextSummary() == initialContext
            ),
            "relationsPlaceholderHiddenWithRoot": placeholderHidden,
        ])

        guard controller.selfTestOpen(files[2]) else { finish(error: "could not open main.rs") }
        context.selfTestSetPinned(true)
        let pinnedContext = contextSummary()
        controller.selfTestReaderClick(offset: mainCallOffset, commandClick: true)
        let navigated = check("commandClickNavigated", waitUntil { controller.selfTestShows(files[0]) })
        pumpRunLoop()
        report("pinnedCommandClick", [
            "readerChanged": navigated,
            "contextPreserved": check("commandClickPreservedContext", contextSummary() == pinnedContext),
        ])
        report("pinnedShowCallers", [
            "relationRootChanged": check("pinnedRelationChanged", showCallers(at: realOffset)),
            "contextPreserved": check("pinnedRelationPreservedContext", contextSummary() == pinnedContext),
        ])
        context.selfTestSetPinned(false)
        controller.selfTestReaderClick(offset: realOffset, commandClick: false)
        let followed = check("followUpdatedContext", waitUntil {
            contextSummary() != nil && contextSummary() != pinnedContext
        })
        pumpRunLoop()
        report("followClick", ["contextChanged": followed])
        finish()
    }

    /// Reading-session acceptance, first process: builds a real reading
    /// scene (tabs, preview-free strip, semantic trail with a sibling
    /// branch, back/forward state, reading position) against the real
    /// project-open entry, checkpoints it, and records expectations for
    /// the restart process. All state goes through the env-provided
    /// isolated session URL and defaults suite.
    func runSessionSelfTest(root: URL) -> Never {
        let channel = "session"
        launch(offscreen: false)
        guard let controller = windowController, let window = controller.window else {
            Self.failSelfTest(channel, "window unavailable")
        }
        window.setContentSize(NSSize(width: 1_200, height: 800))
        window.orderFrontRegardless()
        controller.openProject(root: root)
        guard waitUntil(timeout: 90, condition: { model.isFullyReadyForSelfTest }),
              model.projectRoot?.standardizedFileURL == root.standardizedFileURL
        else { Self.failSelfTest(channel, "project not ready") }
        let files = ["main.rs", "other.rs", "third.rs"].map { root.appendingPathComponent($0) }
        let (main, other, third) = (files[0], files[1], files[2])
        for file in files { controller.openFileInNewTabForSelfTest(file) }
        guard waitUntil(timeout: 15, condition: { model.tabStrip.tabs.count == 3 }) else {
            Self.failSelfTest(channel, "tabs unavailable")
        }
        // Trail with a sibling branch: main → other, back to main, main →
        // third. Explicit semantic requests so the shared pipeline records
        // both history and trail.
        func start(of file: URL) -> JumpRecord {
            JumpRecord(
                path: file.lastPathComponent,
                contentID: nil,
                byteOffset: 0,
                line: 1,
                column: 1,
                symbolAnchor: nil,
                snapshotID: model.currentSnapshotID,
                revision: model.currentRevision
            )
        }
        func follow(to file: URL) {
            model.navigate(
                NavigationRequest(
                    destination: SourceDestination(file: file, byteOffset: 0),
                    cause: .relation,
                    policy: .explicitSemantic
                ),
                leaving: start(of: main)
            )
        }
        follow(to: other)
        model.goBack(from: start(of: other))
        guard waitUntil(timeout: 10, condition: {
            model.readingTrail.edges.count == 1
                && model.navigationHistory.canGoForward
                // Wait for the back's replay to publish before the next
                // navigation, so the two never race for the active tab.
                && model.activeNavigationRequest?.destination.file
                    .standardizedFileURL == main.standardizedFileURL
        }) else { Self.failSelfTest(channel, "back unavailable") }
        follow(to: third)
        guard waitUntil(timeout: 15, condition: {
            controller.selfTestShows(third) && model.tabStrip.activeDocument != nil
        }) else {
            Self.failSelfTest(channel, "reader unavailable", [
                "displayed": controller.displayedReaderFile?.path ?? "",
                "activeTab": controller.selfTestActiveTabFile?.path ?? "",
                "activeDocument": model.tabStrip.activeDocument == nil,
                "lastRequest": model.activeNavigationRequest?.destination.file.lastPathComponent ?? "",
                "tabs": model.tabStrip.tabs.map { $0.fileURL?.lastPathComponent ?? "" },
                "activeIndex": model.tabStrip.activeIndex ?? -1,
                "trailEdges": model.readingTrail.edges.count,
            ])
        }
        // Choose a real line in the middle of the fixture, far from the
        // top of the viewport. Do not checkpoint here: normal termination
        // must capture the final Reader position before debounce fires.
        let bytes = (try? Data(contentsOf: third)).map(Array.init) ?? []
        let lineStart = bytes.indices.first { $0 > bytes.count / 2 && bytes[$0 - 1] == 10 } ?? 0
        let selection = UInt32(min(lineStart + 4, max(0, bytes.count - 1)))
        controller.setReadingPositionForSelfTest(
            scrollByteOffset: UInt32(lineStart), selectionByteOffset: selection
        )
        guard waitUntil(timeout: 10, condition: {
            controller.readerController.textView.selectedByteOffset == selection
                && controller.readerController.currentReadingPosition()?.byteOffset != nil
        }) else { Self.failSelfTest(channel, "reading position unavailable") }

        var expectations = sessionSelfTestScene(controller)
        expectations["root"] = root.standardizedFileURL.path
        if let path = Self.sessionSelfTestExpectationsPath,
           let data = try? JSONSerialization.data(withJSONObject: expectations, options: [.sortedKeys])
        {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        guard model.tabStrip.tabs.count == 3, model.readingTrail.edges.count == 2 else {
            Self.failSelfTest(channel, "tabs or trail incomplete")
        }
        Self.writeJSON(["channel": channel, "passed": true, "expectations": expectations])
        NSApplication.shared.terminate(nil)
        fatalError("Session self-test termination was cancelled")
    }

    private static var sessionSelfTestExpectationsPath: String? {
        ProcessInfo.processInfo.environment["CAIRN_SESSION_SELFTEST_EXPECTATIONS"]
    }

    /// The reading scene a restart must bring back.
    private func sessionSelfTestScene(_ controller: MainWindowController) -> [String: Any] {
        let reader = controller.readerController
        return [
            "tabPaths": model.tabStrip.tabs.map { $0.fileURL?.lastPathComponent ?? "" },
            "activeIndex": model.tabStrip.activeIndex ?? -1,
            "scrollAnchor": Int(reader.currentReadingPosition()?.byteOffset ?? .max),
            "selectionAnchor": Int(reader.textView.selectedByteOffset ?? .max),
            "trailNodeIDs": model.readingTrail.orderedNodes().map(\.id.rawValue.uuidString),
            "trailEdges": model.readingTrail.edges.map {
                [$0.from.rawValue.uuidString, $0.to.rawValue.uuidString]
            },
            "trailActiveID": model.readingTrail.activeNodeID?.rawValue.uuidString ?? "",
            "historyCursor": model.navigationHistory.cursor,
            "historyRecords": model.navigationHistory.records.count,
            "canGoBack": model.navigationHistory.canGoBack,
            "canGoForward": model.navigationHistory.canGoForward,
        ]
    }

    /// Multi-window acceptance (§3.1/§3.2/§7.1): two isolated projects in
    /// two windows with two models; duplicate and alias requests activate
    /// instead of duplicating; closing one window keeps the other working.
    /// Runs entirely offscreen against an isolated session store wired by
    /// the `--self-test-multiwindow` entry point.
    func runMultiWindowSelfTest() -> Never {
        let channel = "multiwindow"
        func fail(_ error: String) -> Never { Self.failSelfTest(channel, error) }
        func makeProject(_ files: [String: String]) -> URL {
            do {
                return try makeSelfTestRepository("CodeInsightMultiWindow", commits: [("fixture", files)])
            } catch {
                fail("project fixture unavailable: \(error)")
            }
        }
        func shows(_ window: MainWindowController?, _ project: URL) -> Bool {
            window?.projectURL?.standardizedFileURL == project.standardizedFileURL
        }
        func lastWindowIsReady(count: Int) -> Bool {
            projectWindows.count == count && projectWindows.last?.model.isFullyReadyForSelfTest == true
        }

        let projectA = makeProject([
            "src/lib.rs": "pub fn alpha() {}\n",
            "src/main.rs": "fn main() { crate::alpha(); }\n",
        ])
        let projectB = makeProject(["src/lib.rs": "pub fn beta() {}\n"])
        launch(offscreen: true)
        enqueueOpenRequest(root: projectA, sourceWindow: nil)
        guard waitUntil(timeout: 60, condition: { lastWindowIsReady(count: 1) }) else {
            fail("project A never became ready")
        }

        // A second request plus an alias of the first, submitted together:
        // the alias activates A's window; B gets a new one (§3.1).
        let alias = URL(fileURLWithPath: projectA.path + "/.", isDirectory: true)
        enqueueOpenRequest(root: alias, sourceWindow: nil)
        enqueueOpenRequest(root: projectB, sourceWindow: nil)
        guard waitUntil(timeout: 60, condition: { lastWindowIsReady(count: 2) }) else {
            fail("project B never became ready in a new window")
        }
        let windowA = projectWindows[0]
        let windowB = projectWindows[1]
        guard windowA.model !== windowB.model, shows(windowA, projectA), shows(windowB, projectB) else {
            fail("window claiming or model isolation broken")
        }
        guard windowA.window?.title == "\(projectA.lastPathComponent) — Cairn",
              windowB.window?.title == "\(projectB.lastPathComponent) — Cairn"
        else { fail("window titles not project-scoped") }

        // Reading state is per-window: tabs opened in A never appear in B.
        windowA.openFileInNewTabForSelfTest(projectA.appendingPathComponent("src/main.rs"))
        guard waitUntil(timeout: 15, condition: { windowA.model.tabStrip.tabs.count == 1 }) else {
            fail("tab never opened in A")
        }
        guard windowB.model.tabStrip.tabs.isEmpty else { fail("A's tab leaked into B's model") }
        // A later alias-only request activates A's window without
        // resetting it and without creating a window (§3.1).
        guard windowA.model.projectRoot?.standardizedFileURL == projectA.standardizedFileURL else {
            fail("alias activation reset A")
        }
        enqueueOpenRequest(root: alias, sourceWindow: nil)
        guard waitUntil(timeout: 15, condition: { activeWindowOrder.last === windowA }) else {
            fail("alias request did not activate A's window")
        }
        guard projectWindows.count == 2 else { fail("alias request duplicated a window") }

        // Closing B (approved close through AppKit) removes it from the
        // collection and leaves A working (§7.1).
        windowB.window?.performClose(nil)
        // Immediately re-request B while its teardown is still running:
        // the pipeline must wait for the old session writer to finish
        // instead of racing a second model for the same project (review
        // F2). Exactly one B window exists afterwards.
        enqueueOpenRequest(root: projectB, sourceWindow: nil)
        // The old B window keeps its ready state until its asynchronous
        // teardown runs, so the reopened B is identified by NOT closing.
        guard waitUntil(timeout: 30, condition: {
            lastWindowIsReady(count: 2)
                && projectWindows.last?.isClosing == false
                && shows(projectWindows.last, projectB)
                && projectWindows.first === windowA
        }) else { fail("immediate reopen of B did not serialize with its close") }
        guard windowA.model.isFullyReadyForSelfTest, windowA.model.tabStrip.tabs.count == 1 else {
            fail("A disturbed by B's close")
        }

        // A first open needs no choice: C opens directly in a new window
        // with the language its worktree contains.
        let projectC = makeProject(["src/lib.rs": "pub fn gamma() {}\n"])
        enqueueOpenRequest(root: projectC, sourceWindow: nil)
        guard waitUntil(timeout: 60, condition: { lastWindowIsReady(count: 3) }) else {
            fail("first open of C did not load directly")
        }
        guard projectWindows.last?.model.projectLanguages == [.rust] else { fail("C did not detect Rust") }
        guard shows(projectWindows.last, projectC) else { fail("C loaded into the wrong window") }

        // Projects left per-project snapshots behind (§7.3).
        windowA.checkpointSessionSynchronously()
        let sessionsDirectory = (windowSessionURL ?? AppModel.defaultSessionURL)
            .deletingLastPathComponent()
            .appendingPathComponent("sessions", isDirectory: true)
        let persisted = (try? FileManager.default.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: nil
        ))?.count ?? 0
        guard persisted >= 2 else { fail("per-project snapshots missing on disk") }

        for project in [projectA, projectB, projectC] { try? FileManager.default.removeItem(at: project) }
        Self.writeJSON([
            "channel": channel,
            "passed": true,
            "windows": projectWindows.count,
            "persistedSnapshots": persisted,
            "titleA": windowA.window?.title ?? "",
        ])
        Self.exitSelfTest(channel: channel, status: 0)
    }

    /// Reading-session acceptance, second process: relaunches the same
    /// build against the isolated store; the normal launch path (pointer
    /// → per-project snapshot → restoreSession) must rebuild the scene the
    /// first process recorded.
    func runSessionSelfTestRestart() -> Never {
        let channel = "session-restart"
        launch(offscreen: false)
        guard let controller = windowController else {
            Self.failSelfTest(channel, "window unavailable")
        }
        guard let path = Self.sessionSelfTestExpectationsPath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let expected = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tabPaths = expected["tabPaths"] as? [String],
              let activeIndex = expected["activeIndex"] as? Int
        else { Self.failSelfTest(channel, "expectations unavailable") }
        func isRestored(_ key: String) -> Bool {
            (sessionSelfTestScene(controller)[key] as? NSObject)?.isEqual(expected[key]) == true
        }
        func shows(_ name: String) -> Bool {
            controller.displayedReaderFile?.lastPathComponent == name
        }
        guard waitUntil(timeout: 120, condition: {
            model.projectRoot?.standardizedFileURL.path == expected["root"] as? String
                && model.snapshotPhase == .fullReady
                && model.tabStrip.tabs.count == tabPaths.count
        }), tabPaths.indices.contains(activeIndex), waitUntil(timeout: 15, condition: {
            shows(tabPaths[activeIndex]) && isRestored("scrollAnchor") && isRestored("selectionAnchor")
        }) else {
            Self.failSelfTest(
                channel, "Reader restoration did not complete", ["tabs": model.tabStrip.tabs.count]
            )
        }
        let check = SelfTestChecks()
        let restored = sessionSelfTestScene(controller)
        for (name, key) in [
            ("tabOrder", "tabPaths"), ("activeTab", "activeIndex"), ("scrollAnchor", "scrollAnchor"),
            ("selectionAnchor", "selectionAnchor"), ("trailNodes", "trailNodeIDs"),
            ("trailEdges", "trailEdges"), ("trailActive", "trailActiveID"),
            ("historyCursor", "historyCursor"), ("historyRecords", "historyRecords"),
            ("canGoBack", "canGoBack"), ("canGoForward", "canGoForward"),
        ] { check(name, isRestored(key)) }
        check("readerDisplaysActiveTab", shows(tabPaths[activeIndex]))
        controller.goBack(nil)
        check("backAfterRestart", waitUntil(timeout: 10) { shows("main.rs") })
        controller.goForward(nil)
        check("forwardAfterRestart", waitUntil(timeout: 10) { shows("third.rs") })
        let passed = !check.results.values.contains(false)
        Self.writeJSON([
            "channel": channel,
            "passed": passed,
            "processRestart": true,
            "checks": check.results,
            "tabPaths": orNull(restored["tabPaths"]),
            "trailEdges": orNull(restored["trailEdges"]),
            "historyCursor": orNull(restored["historyCursor"]),
        ])
        Darwin.exit(passed ? 0 : 1)
    }

    func runBookmarkSelfTest(root: URL) -> Never {
        let channel = "bookmarks"
        func fail(_ error: String) -> Never { Self.failSelfTest(channel, error) }
        let languages = bookmarkSelfTestLanguages()
        let languageFiles = bookmarkSelfTestFiles(in: root, languages: languages)
        launch(offscreen: false)
        guard let controller = windowController,
              let window = controller.window,
              let file = languageFiles.first?.file
        else { fail("fixture unavailable") }
        let reader = controller.readerController
        let history = model.navigationHistory
        let projectPath = root.standardizedFileURL.path
        let sessionURL = bookmarkSelfTestSessionURL()
        let bookmarksURL = sessionURL.deletingLastPathComponent().appendingPathComponent("bookmarks.json")
        let environment = ProcessInfo.processInfo.environment
        let check = SelfTestChecks()
        func press(_ characters: String, _ modifiers: NSEvent.ModifierFlags) -> Bool {
            performMenuShortcut(characters: characters, modifiers: modifiers, window: window)
        }
        func opens(_ file: URL) -> Bool {
            controller.openFileForSelfTest(file)
            return waitUntil(timeout: 15) {
                controller.selfTestShows(file) && model.tabStrip.activeDocument != nil
            }
        }
        func isAt(_ revision: String?) -> Bool {
            waitUntil(timeout: 60) {
                model.snapshotPhase == .fullReady && model.currentRevision == revision
            }
        }
        window.setContentSize(NSSize(width: 1_200, height: 800))
        window.setFrameOrigin(NSPoint(x: 80, y: 80))
        window.orderFrontRegardless()
        NSApplication.shared.activate(ignoringOtherApps: true)
        controller.openProject(root: root)
        guard waitUntil(timeout: 60, condition: { model.isFullyReadyForSelfTest }) else {
            fail("project not ready")
        }
        guard opens(file) else { fail("reader unavailable") }
        controller.setReadingPositionForSelfTest(scrollByteOffset: 0, selectionByteOffset: 0)
        pumpRunLoop()
        guard let toggle = selfTestMenuItem("View ▸ Toggle Bookmark"),
              let show = selfTestMenuItem("View ▸ Show Bookmarks")
        else { fail("menu unavailable") }
        let toggleEnabled = check("toggleEnabled", validateMenuItem(toggle))
        check("toggleShortcut", toggleEnabled && press("m", [.command, .shift]))
        guard waitUntil(condition: { model.bookmarkModel.records.count == 1 }),
              let record = model.bookmarkModel.records.first
        else { fail("bookmark toggle failed") }
        let gutterLines = reader.bookmarkMarkerLines
        let gutterLabel = reader.bookmarkMarkerAccessibilityLabel ?? ""
        check("gutterMarker", gutterLines.contains(Int(record.line)) && !gutterLabel.isEmpty)
        check("panelShortcut", press("b", [.command, .option]))
        check(
            "panelShortcutUnique",
            show.keyEquivalent == "b" && show.keyEquivalentModifierMask == [.command, .option]
        )
        guard waitUntil(condition: {
            controller.selfTestBookmarkPanel?.window?.isVisible == true
        }), let panel = controller.selfTestBookmarkPanel else { fail("panel unavailable") }
        let shownIDs = panel.rows.map(\.id.uuidString)
        let panelLabel = panel.tableView.accessibilityLabel() ?? ""
        check("panelAX", panelLabel == "Bookmarks")
        panel.selfTestSetFilter("no-bookmark-match")
        let filteredOut = panel.rows.isEmpty
        panel.selfTestSetFilter(record.path)
        check("filter", filteredOut && panel.rows.map(\.id) == [record.id])
        let statusToolTip = panel.rows.first.flatMap { panel.selfTestRowToolTip(id: $0.id) }
        check("statusToolTip", statusToolTip == "Exact content")

        func storedRecord() -> BookmarkRecord? {
            BookmarkModel(store: BookmarkStore(fileURL: bookmarksURL)).records.first { $0.id == record.id }
        }
        let noteText = "* _ [ ] # > | \\ ` { } ( ) + - . !\nnext"
        let noteSelected = panel.selfTestSelect(row: 0)
        let noteUpdatedAt = storedRecord()?.updatedAt ?? record.updatedAt
        panel.selfTestTypeNote(noteText)
        let typedNote = storedRecord()
        check(
            "noteWriteThrough",
            noteSelected && typedNote?.note == noteText && typedNote?.updatedAt == noteUpdatedAt
        )
        panel.finalizeNote()
        let finalizedNote = storedRecord()
        check(
            "noteRestart",
            finalizedNote?.note == noteText && (finalizedNote?.updatedAt ?? noteUpdatedAt) > noteUpdatedAt
        )

        let rawBookmarksBefore = try? Data(contentsOf: bookmarksURL)
        panel.selfTestPress(panel.copyButton)
        let copiedMarkdown = panel.lastCopiedMarkdown
        let pasteboardReadback = NSPasteboard.general.string(forType: .string) == copiedMarkdown
        check(
            "copyMarkdown",
            copiedMarkdown.contains("### Note") && copiedMarkdown.contains(
                "\\* \\_ \\[ \\] \\# \\> \\| \\\\ \\` \\{ \\} \\( \\) \\+ \\- \\. \\!\nnext"
            )
        )
        panel.selfTestPress(panel.markdownExportButton)
        let markdownPath = environment["CAIRN_BOOKMARK_MARKDOWN_EXPORT_PATH"] ?? ""
        check(
            "markdownExport",
            (try? String(contentsOfFile: markdownPath, encoding: .utf8)) == copiedMarkdown
        )
        let rawBookmarksAfter = try? Data(contentsOf: bookmarksURL)
        check("exportZeroMutation", rawBookmarksBefore == rawBookmarksAfter)
        let normalAX = panel.selfTestAXTree()
        check("normalAX", ["Filter bookmarks", "Bookmarks", "Open bookmark", "Delete bookmark"].allSatisfy {
            axContains(normalAX, $0)
        })
        panel.window?.contentView?.layoutSubtreeIfNeeded()
        let content = panel.window?.contentView?.bounds ?? .zero
        let tableFrame = panel.tableView.visibleRect
        let rowFrame = panel.tableView.numberOfRows > 0 ? panel.tableView.rect(ofRow: 0) : .zero
        let buttons = [panel.copyButton, panel.markdownExportButton]
        let frames = buttons.map { $0.alignmentRect(forFrame: $0.frame) }
        check(
            "panelGeometry",
            content.width >= 500 && content.height >= 400
                && tableFrame.height > 200 && rowFrame.height > 0
                && buttons.allSatisfy { !$0.isHidden && $0.alphaValue > 0 }
                && !frames[0].intersects(frames[1]) && frames.allSatisfy(content.contains)
        )

        let historyBefore = history.records.count
        let rowPressed = panel.rows.first.map { panel.selfTestPress(localized("panel.bookmark.open"), id: $0.id) } == true
        let rowOpened = check("rowOpen", rowPressed && waitUntil {
            history.records.count == historyBefore + 1
                && model.tabStrip.activeDocument?.contentID == record.contentID
        })
        let contentIDExactAtOpen = check(
            "contentIDExactAtOpen", model.tabStrip.activeDocument?.contentID == record.contentID
        )
        check("goBack", rowOpened && press("[", [.command]) && waitUntil { history.canGoForward })

        let gitHEAD = bookmarkSelfTestGitHEAD(in: root)
        let git = SelfTestChecks()
        if let gitHEAD {
            func isHead(_ record: BookmarkRecord) -> Bool { record.snapshot == .commit(fullOID: gitHEAD) }
            model.switchToCommit(gitHEAD)
            let commitReady = git("switchToCommit", isAt(gitHEAD))
            let commitReader = opens(file)
            controller.setReadingPositionForSelfTest(scrollByteOffset: 0, selectionByteOffset: 0)
            let commitToggled = commitReady && commitReader && press("m", [.command, .shift])
            let commitRecord = model.bookmarkModel.records.last(where: isHead)
            git("commitCaptureFullOID", commitToggled && commitRecord != nil)
            model.switchToWorktree()
            let worktreeReady = isAt(nil)
            panel.refresh()
            git("commitNotEvaluated", worktreeReady && commitRecord.map {
                panel.selfTestRowToolTip(id: $0.id) == "Not evaluated"
            } == true)
            let historyBeforeCommitOpen = history.records.count
            let commitOpened = commitRecord.map { panel.selfTestPress(localized("panel.bookmark.open"), id: $0.id) } == true
            let commitExact = git("commitOpenExact", commitOpened && waitUntil(timeout: 60) {
                model.currentRevision == gitHEAD
                    && model.tabStrip.activeDocument?.contentID == commitRecord?.contentID
                    && history.records.count == historyBeforeCommitOpen + 1
            })
            git("commitGoBack", commitExact && press("[", [.command]) && isAt(nil))
            let missing = BookmarkRecord(
                id: UUID(), projectPath: projectPath,
                snapshot: .commit(fullOID: String(repeating: "a", count: 40)),
                path: record.path, contentID: record.contentID, byteOffset: record.byteOffset,
                line: record.line, symbolName: nil, symbolKind: nil, note: "", updatedAt: .now
            )
            let missingAdded = model.bookmarkModel.toggle(missing) == .added
            panel.refresh()
            let missingHistory = history.records.count
            let missingRevision = model.currentRevision
            let missingOpened = missingAdded && panel.selfTestPress(localized("panel.bookmark.open"), id: missing.id)
            let attempted = git("missingObjectAttempt", missingOpened && waitUntil(timeout: 15) {
                let attempt = model.bookmarkModel.lastAttemptMessage
                return attempt?.id == missing.id
                    && attempt?.message == "Bookmark revision is unavailable."
            })
            git(
                "missingObjectNoWorkspaceMutation",
                attempted && model.currentRevision == missingRevision
                    && history.records.count == missingHistory
            )
        }
        check("gitMatrix", !git.results.values.contains(false))

        let driftContext = model.bookmarkPreview(record).flatMap { document in
            document.lineTable.lineStarts.indices.lazy.compactMap { index -> [String]? in
                guard index + 1 != Int(record.line) else { return nil }
                let context = BookmarkRecord.context(in: document, line: UInt32(index + 1))
                return context[1].count >= 4 ? context : nil
            }.first
        }
        let drift = BookmarkRecord(
            id: UUID(), projectPath: projectPath, snapshot: .worktree,
            path: record.path, contentID: ContentID.sha256(of: Data("bookmark drift\n".utf8)),
            byteOffset: 0, line: 999, symbolName: nil, symbolKind: nil,
            context: driftContext, note: "drift note", updatedAt: .now
        )
        func driftRecord() -> BookmarkRecord? {
            model.bookmarkModel.records.first { $0.id == drift.id }
        }
        let driftAdded = model.currentRevision == nil && model.bookmarkModel.toggle(drift) == .added
        panel.refresh()
        let driftBefore = driftRecord()
        let driftTarget = model.explicitBookmarkLineOpen(drift, line: drift.line)
        let driftOpened = check(
            "driftLineOpen",
            driftAdded && panel.selfTestPress(localized("panel.bookmark.openLine"), id: drift.id) && waitUntil(timeout: 15) {
                model.selectedByteOffset == driftTarget?.byteOffset
            }
        )
        let driftReanchored = driftOpened && panel.selfTestPressReanchor(id: drift.id)
            && waitUntil { driftRecord()?.contentID != drift.contentID }
        let driftAfter = driftRecord()
        let driftExact = driftReanchored
            && driftAfter.map { model.bookmarkStatus(for: $0) == .exactContent } == true
        check(
            "driftReanchor",
            driftExact
                && driftBefore?.note == driftAfter?.note
                && driftBefore?.contentID != driftAfter?.contentID
                && driftBefore?.line != driftAfter?.line
        )
        model.bookmarkModel = BookmarkModel(store: BookmarkStore(fileURL: bookmarksURL))
        panel.refresh()
        let modelReload = check(
            "modelReload",
            model.bookmarkModel.records.contains { $0.id == record.id }
                && driftRecord()?.note == "drift note"
        )

        var languageChecks: [String: Bool] = [:]
        if gitHEAD != nil {
            panel.selfTestSetFilter("")
            for (language, file) in languageFiles {
                func worktreeRecord() -> BookmarkRecord? {
                    model.bookmarkModel.records.last {
                        $0.projectPath == projectPath && $0.snapshot == .worktree
                            && $0.path == file.path.replacingOccurrences(of: projectPath + "/", with: "")
                    }
                }
                controller.openFileForSelfTest(file)
                let readerReady = waitUntil(timeout: 15) { controller.selfTestShows(file) }
                let existing = worktreeRecord()
                controller.setReadingPositionForSelfTest(scrollByteOffset: 1, selectionByteOffset: 1)
                let toggled = existing != nil || (readerReady && press("m", [.command, .shift]))
                let languageRecord = worktreeRecord()
                panel.refresh()
                let opened = languageRecord.map { panel.selfTestPress(localized("panel.bookmark.open"), id: $0.id) } == true
                languageChecks[String(describing: language)] = opened && waitUntil(timeout: 15) {
                    model.tabStrip.activeDocument?.contentID == languageRecord?.contentID
                } && toggled
            }
        }
        check(
            "mixedLanguageCoverage",
            gitHEAD == nil || (
                languageFiles.count == languages.count && languageChecks.count == languages.count
                    && !languageChecks.values.contains(false)
            )
        )
        func toggleIsRefused(_ help: String) -> Bool {
            !validateMenuItem(toggle) && toggle.accessibilityHelp() == help
        }
        _ = model.compare.beginLoading(revision: "bookmark-self-test")
        let compareDisabled = check(
            "compareDisabled", toggleIsRefused("Compare views cannot be bookmarked.")
        )
        model.compare.clear()
        let captures = [ReaderSettings.Theme.light, .dark, .siClassic].map { theme in
            var settings = readerSettings
            settings.theme = theme
            controller.applyReaderSettings(settings)
            panel.window?.orderFrontRegardless()
            let capture = bookmarkSelfTestCapture(
                window: window, panelWindow: panel.window, label: theme.rawValue
            )
            return (pass: capture.pass && !reader.bookmarkMarkerLines.isEmpty, json: capture.json)
        }
        check("themeCaptures", captures.allSatisfy(\.pass))
        model.openReadingSet(title: "Bookmark unsupported", excerpts: [])
        pumpRunLoop()
        let readingSetDisabled = check(
            "readingSetDisabled", toggleIsRefused("Reading Sets cannot be bookmarked.")
        )

        let corruptBytes = Data([0x7B, 0xFF, 0x00])
        let corruptURL = selfTestTemporaryURL("CodeInsightBookmarkCorrupt").appendingPathExtension("json")
        try? corruptBytes.write(to: corruptURL)
        model.bookmarkModel = BookmarkModel(store: BookmarkStore(fileURL: corruptURL))
        panel.refresh()
        let errorAX = panel.selfTestAXTree()
        check(
            "errorAX",
            axContains(errorAX, "Bookmark storage error") && axContains(errorAX, "Export Raw Copy…")
        )
        let exportPressed = panel.selfTestPress(panel.exportButton)
        let exported = environment["CAIRN_BOOKMARK_RAW_EXPORT_PATH"].flatMap {
            try? Data(contentsOf: URL(fileURLWithPath: $0))
        } == corruptBytes
        check(
            "corruptExport",
            panel.exportButton.accessibilityLabel() == "Export Raw Copy…" && exportPressed && exported
        )
        try? FileManager.default.removeItem(at: corruptURL)

        let passed = !check.results.values.contains(false)
        Self.writeJSON([
            "channel": channel,
            "passed": passed,
            "checks": check.results,
            "menu": [
                "toggleEnabled": toggleEnabled,
                "toggleHelp": toggle.accessibilityHelp() ?? "",
                "panelShortcut": "⌘⌥B",
                "readingSetDisabled": readingSetDisabled,
                "compareDisabled": compareDisabled,
            ],
            "panel": [
                "rows": shownIDs.count,
                "rowIDs": shownIDs,
                "accessibilityLabel": panelLabel,
                "statusToolTip": statusToolTip ?? "",
            ],
            "matrix": [
                "gitApplicable": gitHEAD != nil,
                "commitApplicable": gitHEAD != nil,
                "gitSkip": gitHEAD == nil ? "commit checks require a repository with HEAD" : "",
                "modelReload": modelReload,
                "secondProcessReload": "not run",
                "processRestart": "run --self-test-bookmarks-restart after this process exits",
                "languages": languages.map { String(describing: $0) },
                "languageFiles": languageFiles.map {
                    ["language": String(describing: $0.language), "path": $0.file.path]
                },
                "languageChecks": languageChecks,
                "gitChecks": git.results,
                "nonGit": [
                    "worktreeOnly": gitHEAD == nil,
                    "commitApplicable": false,
                    "missingObjectApplicable": false,
                ],
                "drift": ["lineOpen": driftOpened, "reanchor": driftExact],
            ],
            "axTreeNormal": normalAX,
            "axTreeError": errorAX,
            "panelGeometry": [
                "content": NSStringFromRect(content),
                "table": NSStringFromRect(tableFrame),
                "row": NSStringFromRect(rowFrame),
                "copy": NSStringFromRect(frames[0]),
                "markdownExport": NSStringFromRect(frames[1]),
                "copyVisible": !buttons[0].isHidden,
                "markdownExportVisible": !buttons[1].isHidden,
            ],
            "copy": ["length": copiedMarkdown.count, "pasteboardReadback": pasteboardReadback],
            "markdownPath": markdownPath,
            "markdownLength": copiedMarkdown.count,
            "pasteboardReadback": pasteboardReadback,
            "rawBookmarks": [
                "beforeLength": rawBookmarksBefore?.count ?? -1,
                "afterLength": rawBookmarksAfter?.count ?? -1,
                "unchanged": rawBookmarksBefore == rawBookmarksAfter,
            ],
            "captures": captures.map(\.json),
            "historyCount": history.records.count,
            "contentIDExactAtOpen": contentIDExactAtOpen,
            "rawExportByteIdentical": exported,
            "gutter": ["lines": gutterLines, "accessibilityLabel": gutterLabel],
            "sessionURL": sessionURL.path,
            "bookmarksURL": bookmarksURL.path,
        ])
        Self.exitSelfTest(channel: channel, status: passed ? 0 : 1)
    }

    private func performMenuShortcut(
        characters: String,
        modifiers: NSEvent.ModifierFlags,
        window: NSWindow
    ) -> Bool {
        guard let event = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: 0
        ) else { return false }
        return NSApplication.shared.mainMenu?.performKeyEquivalent(with: event) == true
    }

    private func bookmarkSelfTestCapture(
        window: NSWindow,
        panelWindow: NSWindow?,
        label: String
    ) -> (pass: Bool, json: [String: Any]) {
        window.displayIfNeeded()
        panelWindow?.displayIfNeeded()
        pumpRunLoop()
        let directory = ProcessInfo.processInfo.environment[
            "CAIRN_BOOKMARK_CAPTURE_DIR"
        ] ?? "/tmp/cairn-bookmark-captures"
        guard let panelWindow,
              let main = cachedPNG(of: window.contentView, path: "\(directory)/\(label).png"),
              let panel = cachedPNG(of: panelWindow.contentView, path: "\(directory)/\(label)-panel.png")
        else { return (false, ["theme": label, "error": "AppKit capture failed"]) }
        return (main.visiblePixels && panel.visiblePixels, [
            "theme": label, "png": main.path, "width": main.width,
            "height": main.height, "visiblePixels": main.visiblePixels,
            "panelPNG": panel.path, "panelWidth": panel.width, "panelHeight": panel.height,
            "panelVisiblePixels": panel.visiblePixels,
            "capture": "AppKit cache",
            "panelCapture": "AppKit cache",
        ])
    }

    func runOpenSelfTest(file: URL) {
        let textView = ReaderTextView()
        let scrollView = NSScrollView(
            frame: NSRect(x: 0, y: 0, width: 1024, height: 768)
        )
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.documentView = textView.view
        textView.view.frame = scrollView.contentView.bounds
        let window = NSWindow(
            contentRect: scrollView.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView
        let openedAt = ContinuousClock.now
        let loader = DocumentLoader()
        let loaded: (document: ReaderDocument, tier: FileTier)
        do {
            loaded = try loader.load(file: file)
        } catch {
            Self.failSelfTest("open", "\(error)")
        }
        textView.display(document: loaded.document, fileURL: file)
        textView.view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        guard textView.view.textLayoutManager?.textLayoutFragment(for: .zero)?
            .textLineFragments.isEmpty == false
        else { Self.failSelfTest("open", "no visible text") }
        let firstVisibleMS = milliseconds(since: openedAt)
        let firstVisibleOutlineFacets = loaded.document.outlineFacets.count
        let syntax = OpenSelfTestSyntax()
        if loaded.tier == .regular {
            syntax.visible = (firstVisibleMS, firstVisibleOutlineFacets)
        } else {
            loader.loadSyntax(for: loaded.document) { result in
                Task { @MainActor in
                    guard case let .success(document) = result else {
                        syntax.failed = true
                        return
                    }
                    textView.updateSyntax(document: document)
                    try? await Task.sleep(for: .milliseconds(10))
                    textView.view.textLayoutManager?
                        .textViewportLayoutController.layoutViewport()
                    window.displayIfNeeded()
                    syntax.visible = (milliseconds(since: openedAt), document.outlineFacets.count)
                }
            }
        }
        _ = waitUntil(timeout: 30) { syntax.visible != nil || syntax.failed }
        guard let (syntaxVisibleMS, outlineFacets) = syntax.visible else {
            Self.failSelfTest("open", "syntax unavailable")
        }
        let styledFragments = textView.renderingCoordinator.styledFragmentCount
        let firstVisibleBudget = loaded.tier == .regular
            ? SelfTestBudgets.regularFirstVisibleMS : SelfTestBudgets.hugeFirstVisibleMS
        Self.writeJSON([
            "tier": loaded.tier.rawValue,
            "firstVisibleMS": firstVisibleMS,
            "firstVisibleWithinBudget": firstVisibleMS < firstVisibleBudget,
            "syntaxVisibleMS": syntaxVisibleMS,
            "styledFragments": styledFragments,
            "firstVisibleOutlineFacets": firstVisibleOutlineFacets,
            "outlineFacets": outlineFacets,
        ])
        let passed = switch loaded.tier {
        case .regular: styledFragments > 0
        case .huge: firstVisibleOutlineFacets == 0 && styledFragments < SelfTestBudgets.hugeStyledFragments
        default: true
        }
        Self.exitSelfTest(channel: "open", status: passed ? 0 : 1)
    }
}

@MainActor
private final class OpenSelfTestSyntax {
    var visible: (milliseconds: Double, outlineFacets: Int)?
    var failed = false
}

extension AppModel {
    /// Ready check shared by the session self-tests: fully indexed. `.ready`
    /// alone arrives with the cached session, before the full index, so
    /// clicks, checks of index content and session checkpoints wait for this.
    var isFullyReadyForSelfTest: Bool {
        guard case .ready = projectState else { return false }
        return snapshotPhase == .fullReady
    }
}

private func bookmarkSelfTestLanguages() -> [LanguageID] {
    let raw = ProcessInfo.processInfo.environment["CAIRN_BOOKMARK_LANGUAGES"] ?? "rust"
    let languages = raw.split(separator: ",").compactMap { part -> LanguageID? in
        switch part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "rust": .rust
        case "python": .python
        case "typescript", "ts": .typescript
        default: nil
        }
    }
    return languages.isEmpty ? [.rust] : Array(Set(languages)).sorted { $0.rawValue < $1.rawValue }
}

private func bookmarkSelfTestFiles(
    in root: URL,
    languages: [LanguageID]
) -> [(language: LanguageID, file: URL)] {
    let files = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
    )
    let regular = files?.compactMap { $0 as? URL }.filter {
        (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    } ?? []
    return languages.compactMap { language in
        guard let file = regular.first(where: { LanguageMode.classify(
            path: $0.path, language: language
        ) != nil }) else { return nil }
        return (language, file.standardizedFileURL)
    }
}

private func bookmarkSelfTestGitHEAD(in root: URL) -> String? {
    guard let top = try? selfTestGit(root, "rev-parse", "--show-toplevel"),
          URL(fileURLWithPath: top).standardizedFileURL == root.standardizedFileURL,
          let head = try? selfTestGit(root, "rev-parse", "--verify", "HEAD"),
          head.count == 40 || head.count == 64,
          head.allSatisfy(\.isHexDigit)
    else { return nil }
    return head
}

@MainActor
func runBookmarkSelfTestRestart(sessionURL: URL) -> Never {
    let bookmarksURL = sessionURL.standardizedFileURL.deletingLastPathComponent()
        .appendingPathComponent("bookmarks.json")
    let model = BookmarkModel(store: BookmarkStore(fileURL: bookmarksURL))
    let checks: [String: Bool] = [
        "loaded": model.storageError == nil,
        "records": !model.records.isEmpty,
        "note": model.records.contains { !$0.note.isEmpty },
    ]
    AppDelegate.writeJSON([
        "channel": "bookmarks-restart",
        "passed": checks.values.allSatisfy { $0 },
        "processRestart": true,
        "checks": checks,
        "records": model.records.map { [
            "id": $0.id.uuidString,
            "note": $0.note,
            "path": $0.path,
        ] },
        "bookmarksURL": bookmarksURL.path,
    ])
    Darwin.exit(checks.values.allSatisfy { $0 } ? 0 : 1)
}

private func axContains(_ tree: [[String: String]], _ label: String) -> Bool {
    tree.contains { $0["label"] == label }
}

@MainActor
private func bookmarkSelfTestSessionURL() -> URL {
    // Launch refuses to start the bookmark self-test without this variable.
    guard let path = ProcessInfo.processInfo.environment["CAIRN_BOOKMARK_SESSION_URL"]
    else { preconditionFailure("CAIRN_BOOKMARK_SESSION_URL is required") }
    return URL(fileURLWithPath: path)
}
