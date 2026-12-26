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

/// Runs the requested self-test or performance mode. Returns false when the
/// arguments ask for a normal launch.
@MainActor
func launchSelfTestIfRequested(
    startedAt: ContinuousClock.Instant,
    arguments: [String]
) -> Bool {
    let requested = arguments.filter { $0.hasPrefix("--self-test") || $0.hasPrefix("--fold-perf") }
    guard !requested.isEmpty else { return false }
    func refuse(_ message: String) -> Never {
        FileHandle.standardError.write(Data("\(message)\n".utf8))
        Darwin.exit(2)
    }
    /// What a channel runs on; nil when that channel was not asked for.
    func target(_ flag: String, _ placeholder: String) -> URL? {
        guard arguments.contains(flag) else { return nil }
        guard let path = selfTestArgument(flag, in: arguments) else {
            refuse("usage: codeinsight-app \(flag) \(placeholder)")
        }
        return URL(fileURLWithPath: path)
    }
    /// A setting that keeps a channel out of the user's own data.
    func isolation(_ name: String) -> String {
        guard let value = ProcessInfo.processInfo.environment[name] else {
            refuse("codeinsight-app: \(requested.joined(separator: " ")) needs \(name) to be set")
        }
        return value
    }

    if arguments.contains("--self-test-readonly") {
        _ = NSApplication.shared
        runReadonlyWorkloadSelfTest(arguments: arguments)
    }
    if arguments.contains("--fold-perf-mode") {
        guard let request = FoldPerformanceRequest(arguments: arguments) else {
            refuse(
                "usage: codeinsight-app --fold-perf-mode <control|fold> "
                    + "--fold-perf-fixture <path> --fold-perf-out <json>"
            )
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        runFoldPerformance(request)
    }
    if arguments.contains("--self-test-wrap") {
        guard let request = WrapPerformanceRequest(arguments: arguments) else {
            refuse("usage: codeinsight-app --self-test-wrap --fixture <path> --wrap <on|off> --scenario <initial|toggle|resize|reading-set> --output <json> [--code-sha <sha>] [--warmup N] [--samples N] [--font-postscript NAME] [--ligature-mode fontDefault|enabled|disabled]")
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        runWrapPerformance(request)
    }
    if let root = target("--self-test-switch", "<git-repo>") {
        AppDelegate(startedAt: startedAt).runSwitchSelfTest(root: root)
    }

    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    func run(_ delegate: AppDelegate, _ selfTest: (AppDelegate) -> Void) -> Bool {
        app.delegate = delegate
        withExtendedLifetime(delegate) { selfTest(delegate) }
        return true
    }
    let languageChannels: [(
        flag: String, placeholder: String, run: @MainActor (AppDelegate, URL) async -> Void
    )] = [
        ("--self-test-python", "<python-git-repo>", { await $0.runPythonSelfTest(root: $1) }),
        ("--self-test-mixed", "<mixed-git-repo>", { await $0.runMixedSelfTest(root: $1) }),
        ("--self-test-typescript", "<typescript-git-repo>", {
            await $0.runTypeScriptSelfTest(root: $1)
        }),
    ]
    for channel in languageChannels {
        guard let root = target(channel.flag, channel.placeholder) else { continue }
        let storage = selfTestTemporaryURL("CodeInsightLanguageSelfTest")
        let delegate = AppDelegate(
            startedAt: startedAt,
            model: AppModel(sessionURL: storage.appendingPathExtension("json")),
            recentProjectsStore: RecentProjectsStore(defaults: UserDefaults(suiteName: storage.path)!)
        )
        withExtendedLifetime(delegate) {
            Task { @MainActor in await channel.run(delegate, root) }
            app.run()
        }
        return true
    }
    if let sessionURL = target("--self-test-bookmarks-restart", "<session-url>") {
        runBookmarkSelfTestRestart(sessionURL: sessionURL)
    }
    if let root = target("--self-test-exact", "<rust-project-root>") {
        let state = ExactSelfTestProviderState()
        let provider = InProcessExactProvider(
            fixture: exactSelfTestTarget(root: exactSelfTestFixtureRoot(root: root)), state: state
        )
        return run(AppDelegate(
            startedAt: startedAt,
            model: AppModel(
                indexService: ExactSelfTestIndexService(),
                exactCoordinator: ExactCoordinator(
                    providerFactory: { _ in provider },
                    snapshotFactory: ExactSelfTestDirectorySnapshot.factory,
                    sandboxAvailable: { true },
                    trustRegistry: TrustRegistry(
                        fileURL: FileManager.default.temporaryDirectory
                            .appendingPathComponent("CodeInsightExactSelfTest-trust.json")
                    )
                )
            ),
            exactSelfTestProviderState: state
        )) { $0.runExactSelfTest(root: root) }
    }
    if arguments.contains("--self-test-multiwindow") {
        // Multi-window acceptance: one process, isolated session
        // store, isolated defaults, temp trust and cache (§11).
        let storage = selfTestTemporaryURL("CodeInsightMultiWindowStorage")
        return run(AppDelegate(
            startedAt: startedAt,
            recentProjectsStore: RecentProjectsStore(
                defaults: UserDefaults(suiteName: storage.path + "-defaults")!
            ),
            windowSessionURL: storage.appendingPathComponent("session.json"),
            sharedTrustRegistry: TrustRegistry(fileURL: storage.appendingPathComponent("trust.json")),
            sharedCheckoutStore: CheckoutStore(
                parentURL: storage.appendingPathComponent("checkouts")
            )
        )) { $0.runMultiWindowSelfTest() }
    }

    /// One recent-projects store shared by the model and the delegate: the
    /// model advances the last-session pointer when a project's snapshot is
    /// written, and launch reads the same pointer.
    func delegate(sessionURL: String, defaults: UserDefaults = .standard) -> AppDelegate {
        let store = RecentProjectsStore(defaults: defaults)
        return AppDelegate(
            startedAt: startedAt,
            model: AppModel(
                sessionURL: URL(fileURLWithPath: sessionURL), recentProjectsStore: store
            ),
            recentProjectsStore: store
        )
    }
    // The bookmark self-test writes bookmarks and notes; without an
    // isolated store it would write into the user's real one.
    if let root = target("--self-test-bookmarks", "<rust-project-root>") {
        return run(delegate(sessionURL: isolation("CAIRN_BOOKMARK_SESSION_URL"))) {
            $0.runBookmarkSelfTest(root: root)
        }
    }
    // Two-process reading-session acceptance: the first process builds
    // a real reading state and checkpoints it; the restart process
    // relaunches the same build and verifies the restored scene.
    let sessionRoot = target("--self-test-session", "<rust-project-root>")
    if sessionRoot != nil || arguments.contains("--self-test-session-restart") {
        let suite = isolation("CAIRN_SESSION_SELFTEST_DEFAULTS")
        guard let defaults = UserDefaults(suiteName: suite) else {
            refuse("codeinsight-app: no defaults suite \(suite)")
        }
        return run(delegate(
            sessionURL: isolation("CAIRN_SESSION_SELFTEST_URL"), defaults: defaults
        )) {
            if let sessionRoot {
                $0.runSessionSelfTest(root: sessionRoot)
            } else {
                $0.runSessionSelfTestRestart()
            }
        }
    }

    let plain = AppDelegate(startedAt: startedAt, model: AppModel())
    let channelsWithTarget: [(
        flag: String, placeholder: String, run: (AppDelegate, URL) -> Void
    )] = [
        ("--self-test-diff", "<git-repo>", { $0.runDiffSelfTest(root: $1) }),
        ("--self-test-pin", "<rust-project-root>", { $0.runPinSelfTest(root: $1) }),
        ("--self-test-history", "<git-repo>", { $0.runHistorySelfTest(root: $1) }),
        ("--self-test-open", "<file>", { $0.runOpenSelfTest(file: $1) }),
        ("--self-test-project", "<project-root>", { $0.runProjectSelfTest(root: $1) }),
        ("--self-test-non-source", "<fixture-root>", { delegate, root in
            guard (try? root.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                refuse("usage: codeinsight-app --self-test-non-source <fixture-root>")
            }
            delegate.runNonSourceSelfTest(root: root.standardizedFileURL)
        }),
    ]
    for channel in channelsWithTarget {
        if let target = target(channel.flag, channel.placeholder) {
            return run(plain) { channel.run($0, target) }
        }
    }
    let channels: [String: (AppDelegate) -> Void] = [
        "--self-test": { $0.runSelfTest() },
        "--self-test-search": { $0.runSearchSelfTest() },
        "--self-test-reading": { $0.runReadingSelfTest() },
        "--self-test-projector": {
            $0.runReaderTextSelfTest("projector", checks: ReaderTextView.projectorSelfTestChecks())
        },
        "--self-test-fold": {
            $0.runReaderTextSelfTest("fold", checks: ReaderTextView.foldSelfTestChecks())
        },
        "--self-test-tabs": { $0.runTabsSelfTest() },
    ]
    if let channel = arguments.lazy.compactMap({ channels[$0] }).first { return run(plain, channel) }
    // A self-test argument no channel accepted must not fall through to a
    // normal launch.
    refuse("codeinsight-app: unrecognised self-test arguments: " + requested.joined(separator: " "))
}

/// The value after `flag`; nil when either is missing.
func selfTestArgument(_ flag: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else {
        return nil
    }
    return arguments[index + 1]
}

extension AppDelegate {
    func runSelfTest() {
        launch(offscreen: true, measuresIdleFootprint: true)
        let coldStartMS = milliseconds(since: startedAt)
        guard let controller = windowController, let window = controller.window, window.isVisible else {
            Self.exitSelfTest(channel: "base", status: 1)
        }
        let check = SelfTestChecks()
        let reader = controller.readerController
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.35))
        let idleFootprintMB = physicalFootprintMB()
        check(
            "idleFootprintUnderBudget",
            idleFootprintMB >= 0 && idleFootprintMB < SelfTestBudgets.idleFootprintMB
        )
        controller.prepareTitledWindowForSelfTest()
        pumpRunLoop()
        let geometry = checkEnlargedWindowLayout(controller, statusBarHeight: 0, check)

        var settings = readerSettings
        func appearance(under theme: ReaderSettings.Theme) -> NSAppearance.Name? {
            settings.theme = theme
            controller.applyReaderSettings(settings)
            return window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        }
        check("darkChromeMatchesTheme", appearance(under: .dark) == .darkAqua)
        check("lightChromeMatchesTheme", appearance(under: .light) == .aqua)
        check("siClassicChromeStaysLight", appearance(under: .siClassic) == .aqua)
        _ = appearance(under: .auto)
        check("autoChromeFollowsSystem", window.appearance == nil)
        controller.applyPanelPreset(.reading)
        pumpRunLoop()

        checkMenus(controller, check)

        let emptyState = reader.emptyStateView
        let openButton = emptyState?.openButton
        let mark = emptyState?.markView
        func isVisible(_ view: NSView?) -> Bool { view?.selfTestIsVisibleInWindow == true }
        // §3.1: without a project the sidebar retires around the brand
        // empty state instead of showing its placeholders.
        check("sidebarRetiredWithoutProject", !controller.isPanelShown(.files))
        check("emptyStateExists", emptyState != nil)
        check(
            "emptyStateHasCairn",
            [emptyState?.titleLabel, emptyState?.taglineLabel, emptyState?.reasonLabel]
                .contains { $0?.stringValue == "Cairn" }
        )
        check("emptyStateHasOpenProjectButton", openButton?.title.contains("Open Project…") == true)
        check(
            "emptyStateOpenProjectButtonShowsCommandO",
            isVisible(openButton) && openButton?.title.contains("⌘O") == true
        )
        let opensByDefault = isVisible(openButton) && openButton?.keyEquivalent == "\r"
            && window.defaultButtonCell === openButton?.cell
        check("emptyStateOpenProjectButtonIsVisibleDefaultAction", opensByDefault)
        check("emptyStateCarriesOpenProjectWithoutProject", opensByDefault)
        check("emptyStateAttachedToWindow", emptyState?.window != nil)
        check("emptyStateUnhidden", emptyState?.isHiddenOrHasHiddenAncestor == false)
        check("emptyStateFrameVisibleInWindow", isVisible(emptyState))
        check("emptyStateMarkVisibleInWindow", isVisible(mark))
        check("emptyStateMarkIs48Square", mark.map {
            abs($0.frame.width - 48) < 0.01 && abs($0.frame.height - 48) < 0.01
        } == true)
        check("emptyStateMarkUsesCairnDrawing", mark?.accessibilityIdentifier() == "CairnMark")
        check("emptyStateNotCoveredByReader", reader.emptyStateReplacesReader)
        check("emptyStateTitleVisibleInWindow", isVisible(emptyState?.titleLabel))
        check("emptyStateOpenProjectButtonVisibleInWindow", isVisible(openButton))
        let context = controller.contextController
        check(
            "contextRetiredWithoutProject",
            !controller.isPanelShown(.context) && !context.selfTestPlaceholderVisible
        )
        check(
            "contextPlaceholderTextWithoutCandidate",
            context.selfTestPlaceholderText
                == "Click a symbol to see its definition here. ⌘-click jumps to it."
        )
        check("contextReaderHiddenWithoutCandidate", !context.selfTestReaderVisible)
        check(
            "symbolsToolbarItemExistsAndVisible", controller.selfTestShowsToolbarItem(.symbols)
        )
        check(
            "settingsToolbarItemExistsAndVisible",
            controller.selfTestShowsToolbarItem(.settings)
        )
        check(
            "profileToolbarItemRegisteredAndHiddenWithoutProject",
            controller.selfTestProfileToolbarItemRegisteredAndHidden
        )
        check("statusBarHiddenWithoutProject", !controller.selfTestStatusBarVisible)
        check("readingTrailBarHiddenWithoutProject", !controller.trailView.selfTestIsVisibleInWindow)
        check("windowTitleIsCairn", window.title == "Cairn")
        controller.applyPanelPreset(.relations)
        pumpRunLoop()
        // §3.1: the relations pane retires without a project.
        check("relationsRetiredWithoutRoot", !controller.isPanelShown(.relations))

        let passed = !check.results.values.contains(false)
        Self.writeJSON((check.results as [String: Any]).merging([
            "coldStartMS": coldStartMS,
            "idleFootprintMB": idleFootprintMB,
            "idleFootprintWindowStyle": "borderless",
            "toolbarAssertionsWindowStyle": "titled",
            "enlargedWindowGeometry": geometry,
            "passed": passed,
        ]) { _, new in new })
        Self.exitSelfTest(channel: "base", status: passed ? 0 : 1)
    }

    private func checkMenus(_ controller: MainWindowController, _ check: SelfTestChecks) {
        func has(
            _ title: String, _ key: String, _ modifiers: NSEvent.ModifierFlags,
            _ command: CommandID? = nil
        ) -> Bool {
            selfTestMenuItem(title)?.selfTestHas(key, modifiers, command) == true
        }
        let shortcuts: [(check: String, title: String, key: String, modifiers: NSEvent.ModifierFlags)] = [
            ("quickOpenUsesCommandP", "File ▸ Quick Open…", "p", .command),
            ("commandPaletteUsesShiftCommandP", "Go ▸ Command Palette…", "p", [.command, .shift]),
            ("symbolPaletteUsesCommandT", "Go ▸ Open Symbol…", "t", .command),
            ("linePaletteUsesCommandL", "Go ▸ Go to Line…", "l", .command),
            ("fullHeightUsesPrototypeShortcut", "View ▸ Folding ▸ Full", "0", [.command, .option]),
            (
                "structureHeightUsesPrototypeShortcut", "View ▸ Folding ▸ Structure",
                "1", [.command, .option]
            ),
            (
                "overviewHeightUsesPrototypeShortcut", "View ▸ Folding ▸ Overview",
                "2", [.command, .option]
            ),
            (
                "focusUsesPrototypeShortcut", "View ▸ Folding ▸ Focus Current Scope",
                "f", [.command, .option]
            ),
        ]
        for shortcut in shortcuts {
            check(shortcut.check, has(shortcut.title, shortcut.key, shortcut.modifiers))
        }
        let toggleFold = selfTestMenuItem("View ▸ Folding ▸ Toggle Fold")
        check("toggleFoldUsesResolvedKey", toggleFold?.keyEquivalent == "[")
        check(
            "toggleFoldAvoidsPreviousTabShortcut",
            toggleFold?.keyEquivalentModifierMask == [.command, .control]
        )
        check(
            "foldingMenuHasExactFiveCommands",
            selfTestMenuItem("View ▸ Folding")?.submenu?.items
                .filter { !$0.isSeparatorItem }.map(\.title)
                == ["Toggle Fold", "Full", "Structure", "Overview", "Focus Current Scope"]
        )
        let fileItems = selfTestMenuItem("File")?.submenu?.items ?? []
        check(
            "fileMenuHasOneOpenProjectFirst",
            fileItems.first?.title == "Open Project…" && !fileItems.contains {
                $0.title.hasPrefix("Open Python") || $0.title.hasPrefix("Open TypeScript")
            }
        )
        check("menuHasAboutCairn", Self.menuItems(in: NSApp.mainMenu).contains {
            $0.title == "About Cairn"
        })
        check("menuHasQuitCairn", Self.menuItems(in: NSApp.mainMenu).contains {
            $0.title == "Quit Cairn"
        })
        check(
            "relationsMenuExposesResolutionInspector",
            has(
                "Relations ▸ Show Resolution Inspector", "i", [.command, .option],
                .relationsShowResolutionInspector
            ) && selfTestMenuItem("Relations ▸ Show Resolution Inspector")?.target === self
        )
        check(
            "viewMenuExposesReadingTrail",
            has(
                "View ▸ Show Reading Trail", "t", [.command, .option],
                .viewShowReadingTrail
            ) && selfTestMenuItem("View ▸ Show Reading Trail")?.target === self
        )
        check(
            "bookmarksMenuHasNonConflictingToggleAndPanelCommands",
            has("View ▸ Toggle Bookmark", "m", [.command, .shift], .viewToggleBookmark)
                && has("View ▸ Show Bookmarks", "b", [.command, .option], .viewShowBookmarks)
                && selfTestMenuItem("View ▸ Hide Bookmarks")?.representedObject as? String
                    == CommandID.viewHideBookmarks.rawValue
                && Self.menuItems(in: NSApp.mainMenu)
                    .filter { $0.selfTestHas("b", [.command, .option]) }.count == 1
        )
        let refusal = "Bookmarks require a current project file in the primary reader."
        check(
            "bookmarksToggleIsDisabledWithNamedAccessibilityHelpOutsideReader",
            selfTestMenuItem("View ▸ Toggle Bookmark").map {
                !validateMenuItem($0) && $0.toolTip == refusal && $0.accessibilityHelp() == refusal
            } ?? false
        )
        let palette = PalettePanel.commandRows(in: NSApp.mainMenu)
        check("paletteCollectsOpenProject", palette.contains { $0.title == "File ▸ Open Project…" })
        check("paletteCollectsRuntimeFoldingCommand", palette.contains {
            $0.title == "View ▸ Folding ▸ Overview" && $0.shortcut == "⌥⌘2"
        })
        check("paletteExcludesEditingCommands", !palette.contains {
            ["Cut", "Copy", "Paste", "Select All"]
                .contains($0.title.components(separatedBy: " ▸ ").last)
        })

        let heights = ["Full", "Structure", "Overview"].map {
            selfTestMenuItem("View ▸ Folding ▸ \($0)")
        }
        let structureSent = heights[1]?.selfTestSend() == true
        for item in heights { _ = item.map(validateMenuItem) }
        let header = controller.readerController.selfTestReadingHeightHeader
        check(
            "readingHeightInputsStaySynchronized",
            structureSent && controller.readingHeightLevel == .structure
                && header.level == .structure && heights.map { $0?.state } == [.off, .on, .off]
        )
        check(
            "readingHeightHeaderMatchesPrototypeGeometry",
            header.labels == ["Full", "Structure", "Overview"]
                && header.accessibilityLabel == "Reading height"
                && abs(header.frame.height - 32) <= 1
                && abs(header.controlFrame.width - 196) <= 1
                && abs(header.controlFrame.height - 24) <= 1
                && header.frame.contains(header.controlFrame)
        )
        _ = performCommand(.viewReadingHeightFull)
    }

    /// Checks the main window at its enlarged size and returns what was measured.
    func checkEnlargedWindowLayout(
        _ controller: MainWindowController, statusBarHeight: CGFloat, _ check: SelfTestChecks
    ) -> [String: Double] {
        // Keep the offscreen self-test deterministic when AppKit clamps to the screen.
        controller.selfTestUseLargeWindow()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        controller.window?.displayIfNeeded()
        let content = controller.window?.contentView?.bounds ?? .zero
        let split = controller.selfTestContentSplitFrameInContentView
        let trail = controller.selfTestTrailBarFrameInContentView
        let status = controller.selfTestStatusBarFrameInContentView
        let sidebar = controller.sidebarController.selfTestGeometry
        let sidebarHeight = sidebar.filesPaneHeight + sidebar.outlinePaneHeight
        func near(_ first: CGFloat, _ second: CGFloat) -> Bool { abs(first - second) <= 1 }
        // The trail bar retires on the no-project surface (§3.1); only a
        // visible bar occupies content height.
        let trailHeight = controller.trailView.selfTestIsVisibleInWindow ? trail.height : 0
        check("contentSplitWidthFillsContentView", near(split.width, content.width))
        check(
            "contentSplitHeightFillsAvailableContent",
            near(split.height, content.height - statusBarHeight - trailHeight)
        )
        // Without a project the panels are off screen (zero height).
        check(
            "sidebarFilesPaneNotCollapsedByPlaceholder",
            sidebarHeight == 0 || sidebar.filesPaneHeight > sidebar.filePlaceholderHeight * 3
        )
        check("sidebarFilesPlaceholderCentered", sidebar.filePlaceholderCenterOffset <= 1)
        check("sidebarOutlinePlaceholderCentered", sidebar.outlinePlaceholderCenterOffset <= 1)
        if statusBarHeight > 0 {
            check("statusBarPinnedToContentBottom", near(status.minY, content.minY))
            check("statusBarWidthFillsContentView", near(status.width, content.width))
            check("statusBarHeightIs24", near(status.height, statusBarHeight))
        }
        return [
            "contentHeight": content.height,
            "contentWidth": content.width,
            "sidebarAvailablePaneHeight": sidebarHeight,
            "sidebarFilePlaceholderHeight": sidebar.filePlaceholderHeight,
            "sidebarFilesPaneHeight": sidebar.filesPaneHeight,
            "sidebarOutlinePaneHeight": sidebar.outlinePaneHeight,
            "splitHeight": split.height,
            "splitMinY": split.minY,
            "trailBarHeight": trail.height,
            "splitWidth": split.width,
            "statusBarHeight": status.height,
            "statusBarMinY": status.minY,
            "statusBarOccupancyHeight": statusBarHeight,
            "statusBarWidth": status.width,
        ]
    }
}
