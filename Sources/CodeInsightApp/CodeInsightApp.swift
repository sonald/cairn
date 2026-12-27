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

@main
private struct CodeInsightApplication {
    @MainActor
    static func main() {
        let startedAt = ContinuousClock.now
        let arguments = Array(CommandLine.arguments.dropFirst())
        #if JOURNEY_EVAL
        if arguments.first == "--journey-eval" {
            JourneyEvaluation.run(Array(arguments.dropFirst()))
            return
        }
        #endif
        if launchSelfTestIfRequested(startedAt: startedAt, arguments: arguments) {
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate(startedAt: startedAt)
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation,
    NSMenuDelegate
{
    let startedAt: ContinuousClock.Instant
    let exactSelfTestProviderState: ExactSelfTestProviderState?
    /// Shared by the models and the delegate: a model advances the
    /// last-session pointer when it writes a project's snapshot, and launch
    /// reads the same pointer.
    let recentProjectsStore: RecentProjectsStore
    /// Session store anchor for windows the application assembles itself;
    /// self-tests inject an isolated URL so multi-window acceptance never
    /// touches real user data (§11).
    let windowSessionURL: URL
    private(set) var readerSettings: ReaderSettings = {
        // User themes must be known before the stored theme id is validated.
        ThemeCatalog.reloadUserThemes(in: userThemesFolder)
        return ReaderSettings(defaults: .standard)
    }()
    private let readerDerivedDataStore = ReaderDerivedDataStore()
    /// Source bytes of every window's index, within one byte budget.
    private let sharedSourceByteCache = SourceByteCache()
    nonisolated(unsafe) private var wrapKeyMonitor: Any?
    private var appearanceObservation: NSKeyValueObservation?
    // Window collection and routing state (all MainActor, §4.1).
    private(set) var projectWindows: [MainWindowController] = []
    /// Project windows by when they were last active, the latest at the end.
    /// Drives the launch restore target and blank-window choice.
    private(set) var activeWindowOrder: [MainWindowController] = []
    private(set) var settingsWindowController: ReaderSettingsWindowController?
    /// Shared single-instance services owned by the application, injected
    /// into every window's model (§8.2/§8.3).
    private let sharedTrustRegistry: TrustRegistry
    private let sharedCheckoutStore: CheckoutStore
    private var trustFileFollower: Task<Void, Never>?
    /// The latest revoke or trust file change; each waits for the one before,
    /// so the change this app's own revoke made finds its servers stopped.
    private var trustWork: Task<Void, Never>?
    // Launch Services open requests (§5.2): queued until launch finished;
    // processed strictly serially afterwards.
    private(set) var pendingOpenURLs: [URL] = []
    private var receivedExplicitOpenRequest = false
    private var launchFinished = false
    private(set) var isDrainingOpenRequests = false
    /// Set while quitting so no new project work starts (§7.2).
    private var isTerminating = false
    /// Projects whose session checkpoint was successfully written at least
    /// once this run; only those may become the restore target (§7.3).
    private var persistedProjects: Set<String> = []

    init(
        startedAt: ContinuousClock.Instant,
        model: AppModel? = nil,
        exactSelfTestProviderState: ExactSelfTestProviderState? = nil,
        recentProjectsStore: RecentProjectsStore = RecentProjectsStore(),
        windowSessionURL: URL = AppModel.defaultSessionURL,
        sharedTrustRegistry: TrustRegistry = TrustRegistry(),
        sharedCheckoutStore: CheckoutStore = CheckoutStore()
    ) {
        self.startedAt = startedAt
        self.exactSelfTestProviderState = exactSelfTestProviderState
        self.recentProjectsStore = recentProjectsStore
        self.windowSessionURL = windowSessionURL
        self.sharedTrustRegistry = sharedTrustRegistry
        self.sharedCheckoutStore = sharedCheckoutStore
        super.init()
        if let model { self.model = model }
        for (id, bindings) in keyBindingStore.load() { keyBindingTable.setBindings(bindings, for: id) }
        NotificationCenter.default.addObserver(self,
            selector: #selector(readerFontEnvironmentChanged),
            name: .readerFontEnvironmentDidChange, object: ReaderFontResolver.shared)
        // Core Text uses the distributed center for session/persistent registrations.
        for center in [NotificationCenter.default, DistributedNotificationCenter.default()] {
            center.addObserver(self,
                selector: #selector(installedFontsChanged),
                name: Notification.Name(kCTFontManagerRegisteredFontsChangedNotification as String), object: nil)
        }
        appearanceObservation = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            // After the windows have taken it over.
            Task { @MainActor [weak self] in self?.systemAppearanceChanged() }
        }
    }

    /// An Auto theme follows the system, but the colors of layers do not on their own.
    private func systemAppearanceChanged() {
        guard ReaderTheme(settings: readerSettings).variant == nil else { return }
        NSApplication.shared.effectiveAppearance.performAsCurrentDrawingAppearance {
            for controller in projectWindows { controller.applyReaderSettings(readerSettings) }
        }
    }

    @objc nonisolated private func installedFontsChanged(_ notification: Notification) {
        // Core Text can post on its registration thread; UI work stays on main.
        Task { @MainActor in ReaderFontResolver.shared.refresh() }
    }

    @objc private func readerFontEnvironmentChanged(_ notification: Notification) {
        for controller in projectWindows { controller.applyReaderSettings(readerSettings) }
        settingsWindowController?.update(settings: readerSettings)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        ReaderFontResolver.shared.refreshIfNeeded()
        if launchFinished { followTrustFile() }
    }

    /// Model of the first window. A model that a self-test injects keeps its
    /// own singletons; the windows of a production launch share the
    /// application's trust registry, checkout store and bookmark store (§4).
    private(set) lazy var model: AppModel = makeWindowModel()

    /// The one process-wide bookmark authority (§8.1).
    private lazy var sharedBookmarkStore = SharedBookmarkStore(
        fileURL: windowSessionURL.deletingLastPathComponent().appendingPathComponent("bookmarks.json")
    )

    private func makeWindowModel() -> AppModel {
        AppModel(
            sessionURL: windowSessionURL,
            sharedBookmarkStore: sharedBookmarkStore,
            indexService: ProjectIndexService(sourceBytes: sharedSourceByteCache),
            exactCoordinator: ExactCoordinator(
                trustRegistry: sharedTrustRegistry,
                checkoutStore: sharedCheckoutStore
            )
        )
    }

    /// The window self-test helpers inspect; multi-window routing never
    /// relies on this alias.
    var windowController: MainWindowController? { projectWindows.first }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // No window owns a checkout yet, so every directory left by an
        // earlier process is stale.
        sharedCheckoutStore.removeUnowned()
        if wrapKeyMonitor == nil {
            wrapKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                MainActor.assumeIsolated { self?.handleMonitoredKeyEquivalent(event) == true } ? nil : event
            }
        }
        // Menus and shared storage exist before the first open request can
        // arrive; no project is opened here (§5.2).
        if NSApplication.shared.mainMenu == nil {
            NSApplication.shared.mainMenu = makeMainMenu()
        }
        applyApplicationAppearance()
    }

    deinit {
        trustFileFollower?.cancel()
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        if let wrapKeyMonitor { NSEvent.removeMonitor(wrapKeyMonitor) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        receivedExplicitOpenRequest = true
        pendingOpenURLs.append(contentsOf: urls)
        if launchFinished { drainOpenRequests() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        followTrustFile()
        if !receivedExplicitOpenRequest {
            launch(offscreen: false)
        } else {
            NSApplication.shared.mainMenu = makeMainMenu()
            applyApplicationAppearance()
            drainOpenRequests()
            // All explicit requests failed or were cancelled: keep exactly
            // one welcome window instead of restoring an unrelated project
            // (§5.2 step 4).
            if projectWindows.isEmpty {
                makeWindowWithModel(model, offscreen: false)?.showWindow(nil)
            }
        }
        launchFinished = true
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Idempotent final fallback: checkpoints already ran during the
        // terminate reply; this only catches paths that bypassed approval.
        for controller in projectWindows { controller.checkpointSessionSynchronously() }
        for controller in projectWindows { controller.model.exactCoordinator.shutdown() }
        if ProcessInfo.processInfo.arguments.contains("--self-test-session") {
            Self.writeJSON(["channel": "session-termination", "willTerminate": true])
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        for controller in projectWindows { controller.scheduleSessionCheckpointForApplicationLifecycle() }
    }

    // MARK: - Quit (§7.2)

    /// Decision offered for a failed final save during quit.
    enum QuitSaveFailureDecision: Equatable {
        case retry
        case skipWindow
        case cancelQuit
    }

    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        // Closing the last project window with Settings still open routes
        // through the same termination path (§7.2).
        guard !isTerminating else { return .terminateNow }
        isTerminating = true
        // Final capture/save per window. A failure is handled per window:
        // retry re-runs that window's save, skip proceeds without it while
        // the OTHER windows still get their final save, and cancelling
        // aborts the quit with every window intact (§7.2).
        let proceed = finalizeQuitSaves { controller, error in
            let alert = NSAlert(
                localized("app.save.failed"),
                detail: localizedFormat(
                    "app.save.failureDetail",
                    controller.projectURL.map(RemoteOrigin.displayName(for:)) ?? localized("app.save.project"),
                    String(describing: error)),
                buttons: localized("app.save.retry"), localized("app.save.quit"), localized("app.save.cancel"))
            return switch alert.runModal() {
            case .alertFirstButtonReturn: .retry
            case .alertSecondButtonReturn: .skipWindow
            default: .cancelQuit
            }
        }
        guard proceed else {
            isTerminating = false
            return .terminateCancel
        }
        let closing = projectWindows
        Task { @MainActor in
            for controller in closing { controller.beginTeardown(runFinalCheckpoint: false) }
            // Await every window's teardown, including windows whose close
            // was already running when the quit started: their providers
            // must exit before the process may end (§7.2).
            for controller in closing { await controller.teardownTask?.value }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Runs the final per-window save loop. `prompt` decides what a failed
    /// save means; tests inject scripted decisions. Windows that are
    /// already closing had their final save (or approved skip) in their
    /// own approval stage and are not asked again. Returns false when the
    /// quit was cancelled.
    func finalizeQuitSaves(
        prompt: (MainWindowController, any Error) -> QuitSaveFailureDecision
    ) -> Bool {
        for controller in projectWindows {
            while !controller.isClosing {
                do {
                    controller.model.projectSearch.commitQuery()
                    try controller.checkpointSessionSynchronouslyReportingFailure()
                } catch {
                    switch prompt(controller, error) {
                    case .retry: continue
                    case .skipWindow: break
                    case .cancelQuit: return false
                    }
                }
                break
            }
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        // Project windows alone decide termination; the global Settings
        // window must not keep the app (or block quit) on its own, and a
        // window whose teardown is still finishing no longer counts as
        // open (§7.2).
        projectWindows.allSatisfy(\.isClosing)
    }

    func launch(offscreen: Bool, measuresIdleFootprint: Bool = false) {
        NSApplication.shared.mainMenu = makeMainMenu()
        applyApplicationAppearance()
        // The launch restore target is known before the window exists, so
        // its frame autosave can be project-scoped from the start (§6.4).
        let snapshot = offscreen ? nil : launchSessionSnapshot()
        let windowController = makeWindowWithModel(
            model,
            offscreen: offscreen,
            measuresIdleFootprint: measuresIdleFootprint,
            frameAutosaveName: snapshot.map {
                "CodeInsightMainWindow-"
                    + AppModel.sessionProjectKey(for: URL(fileURLWithPath: $0.projectRoot, isDirectory: true))
            }
        )
        windowController?.showWindow(nil)
        if let snapshot { windowController?.restoreSession(snapshot) }
    }

    /// Shared assembly for every main window: fresh model (or the injected
    /// self-test model for the first window), shared singletons, routing
    /// callbacks. Production and self-tests use the same path (§4).
    private func makeWindowWithModel(
        _ windowModel: AppModel,
        offscreen: Bool,
        measuresIdleFootprint: Bool = false,
        frameAutosaveName: NSWindow.FrameAutosaveName? = nil
    ) -> MainWindowController? {
        guard !isTerminating else { return nil }
        windowModel.onSessionCheckpointWritten = { [weak self] projectRoot in
            self?.handleSessionCheckpointWritten(projectRoot)
        }
        let windowController = MainWindowController(
            model: windowModel,
            settings: readerSettings,
            offscreen: offscreen,
            derivedDataStore: readerDerivedDataStore,
            measuresIdleFootprint: measuresIdleFootprint,
            recentProjectsStore: recentProjectsStore,
            recordsRecentProjects: !offscreen,
            frameAutosaveName: frameAutosaveName,
            onChooseProject: { [weak self] in self?.openProject(nil) },
            onOpenProject: { [weak self] root, source in
                self?.enqueueOpenRequest(root: root, sourceWindow: source)
            },
            onShowSettings: { [weak self] in self?.showSettings(nil) }
        )
        registerProjectWindow(windowController)
        // Cascade fresh windows away from the previous one while staying
        // inside the visible screen area (§6.4).
        if !offscreen, let previous = activeWindowOrder.last?.window,
           previous !== windowController.window,
           let screen = NSScreen.main?.visibleFrame
        {
            let origin = NSPoint(
                x: previous.frame.minX + 28, y: max(screen.minY, previous.frame.minY - 28))
            if screen.contains(origin) { windowController.window?.setFrameOrigin(origin) }
        }
        // Track creation order as initial activity order even offscreen:
        // it is application-internal bookkeeping and lets programmatic
        // dispatch find the window while no key window exists.
        handleProjectWindowBecameActive(windowController)
        return windowController
    }

    /// Routing registration shared by production assembly and tests that
    /// build their own windows (§4: one assembly path, isolated storage).
    func registerProjectWindow(_ windowController: MainWindowController) {
        windowController.onProjectWindowClosing = { [weak self] controller in
            self?.handleProjectWindowStartedClosing(controller)
        }
        windowController.onProjectWindowClosed = { [weak self] controller in
            self?.handleProjectWindowFinishedTeardown(controller)
        }
        windowController.onProjectWindowBecameActive = { [weak self] controller in
            self?.handleProjectWindowBecameActive(controller)
        }
        windowController.model.bookmarkModel.onSharedRecordsChanged = { [weak windowController] in
            windowController?.render()
        }
        projectWindows.append(windowController)
    }

    /// Creates a blank welcome window (⌘N / fallback surface).
    @discardableResult
    private func createBlankWindow() -> MainWindowController? {
        let controller = makeWindowWithModel(makeWindowModel(), offscreen: false)
        controller?.showWindow(nil)
        return controller
    }

    private func handleProjectWindowBecameActive(_ controller: MainWindowController) {
        activeWindowOrder.removeAll { $0 === controller }
        activeWindowOrder.append(controller)
    }

    /// A window started closing: it stays in the collection (still
    /// claiming its project, so a repeat open can find and wait for it)
    /// until its asynchronous teardown finishes; routing skips closing
    /// windows through `isClosing` (§7.1).
    private func handleProjectWindowStartedClosing(_ controller: MainWindowController) {
        // A successfully saved project stays a valid restore target
        // even after its window closed (§7.3).
        if let root = controller.projectURL?.path, persistedProjects.contains(root) {
            updateLaunchRestorePointer()
        }
        refreshWindowTitles()
        // Closing the last project window quits (Settings stays out of
        // the decision); closing windows no longer count as open (§7.2).
        if projectWindows.allSatisfy(\.isClosing), launchFinished, !isTerminating {
            NSApplication.shared.terminate(nil)
        }
    }

    /// A window finished its teardown: its project claim was released and
    /// its provider exited, so the controller leaves the collection only
    /// now (§7.1).
    private func handleProjectWindowFinishedTeardown(_ controller: MainWindowController) {
        projectWindows.removeAll { $0 === controller }
        activeWindowOrder.removeAll { $0 === controller }
    }

    /// Window titles distinguish sibling projects sharing a name (§6.3).
    private func refreshWindowTitles() {
        // Closing windows still claim their project until teardown ends;
        // they no longer count as siblings.
        let identities = projectWindows.filter { !$0.isClosing }.compactMap(\.projectURL)
        for controller in projectWindows { controller.updateWindowTitle(among: identities) }
    }

    private func handleSessionCheckpointWritten(_ projectRoot: String) {
        persistedProjects.insert(projectRoot)
        if activeWindowOrder.last?.model.projectRoot?.path == projectRoot {
            updateLaunchRestorePointer()
        }
    }

    /// The restore target follows the most recently active project that
    /// has persisted a session this run (§7.3).
    private func updateLaunchRestorePointer() {
        let roots = activeWindowOrder.compactMap(\.projectURL?.path)
        guard let root = roots.last(where: persistedProjects.contains) else { return }
        recentProjectsStore.lastSessionProjectPath = root
    }

    /// The snapshot to reopen at launch: the last project's per-project
    /// file, or — before that pointer ever exists — the legacy single-file
    /// session, migrated once. A missing or unreadable snapshot shows the
    /// welcome surface; recoverable problems surface through the window's
    /// status bar instead of a modal.
    private func launchSessionSnapshot() -> SessionCodec.Snapshot? {
        if let lastPath = recentProjectsStore.lastSessionProjectPath {
            return model.loadSessionSnapshot(
                forProject: URL(fileURLWithPath: lastPath, isDirectory: true)
            ).snapshot
        }
        return model.loadLegacySessionSnapshot().snapshot
    }

    @objc private func openProject(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = localized("app.open.action")
        guard panel.runModal() == .OK, let root = panel.url else { return }
        enqueueOpenRequest(root: root, sourceWindow: projectCommandTarget())
    }

    /// Asks for `host:/absolute/path` (keyboard only: the field has focus
    /// and Return opens) and opens its placeholder like any folder, so a
    /// second open of the same directory activates its window.
    @objc private func openRemoteProject(_ sender: Any?) {
        let sourceWindow = projectCommandTarget()
        var text = ""
        var problem: String?
        while true {
            let alert = NSAlert(
                localized("app.remote.title"), detail: problem ?? localized("app.remote.detail"),
                buttons: localized("app.open.action"), localized("app.cancel"))
            alert.buttons[1].applyKeyChord(KeyChord(modifiers: [], key: .special(.escape)))
            let field = NSTextField(string: text)
            field.placeholderString = localized("app.remote.placeholder")
            field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
            field.act(on: alert.buttons[0], #selector(NSButton.performClick(_:)))
            alert.accessoryView = field
            alert.layout()
            alert.window.initialFirstResponder = field
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            text = field.stringValue
            guard let origin = RemoteOrigin(parsing: text) else {
                problem = localized("app.remote.invalid")
                continue
            }
            do {
                enqueueOpenRequest(root: try origin.placeholder(), sourceWindow: sourceWindow)
            } catch {
                reportOpenFailure(
                    localizedFormat("app.open.failureDetail", origin.displayName, error.localizedDescription),
                    preferredWindow: sourceWindow
                )
            }
            return
        }
    }

    @objc private func openRecentProject(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        enqueueOpenRequest(
            root: URL(fileURLWithPath: path, isDirectory: true),
            sourceWindow: projectCommandTarget()
        )
    }

    // MARK: - Project open routing (§3.1)

    func enqueueOpenRequest(root: URL, sourceWindow: MainWindowController? = nil) {
        pendingOpenURLs.append(root)
        requestSources.append((root.standardizedFileURL, sourceWindow))
        drainOpenRequests()
    }

    /// The window each request from a menu or a window came from; a request
    /// from Launch Services carries only its URL.
    private var requestSources: [(root: URL, window: MainWindowController?)] = []

    /// Serial open pipeline: validates, dedupes, and routes one request at
    /// a time (§3.3).
    private func drainOpenRequests() {
        guard !isDrainingOpenRequests else { return }
        guard !pendingOpenURLs.isEmpty else {
            // Explicit requests that all failed or were cancelled leave a
            // welcome window rather than restoring an old project (§5.2).
            if launchFinished, receivedExplicitOpenRequest, projectWindows.isEmpty { createBlankWindow() }
            return
        }
        isDrainingOpenRequests = true
        Task { @MainActor [weak self] in
            while let self, !self.pendingOpenURLs.isEmpty {
                await self.processOpenRequest(self.pendingOpenURLs.removeFirst())
            }
            // Requests queued while the final item was still processing
            // restart the pipeline instead of waiting forever.
            self?.isDrainingOpenRequests = false
            self?.drainOpenRequests()
        }
    }

    /// Canonical project identity (§3.2): file URL only, real directory,
    /// symlink-resolved standardized path. Returns an error message for
    /// anything the app cannot open as a project.
    static func projectIdentity(for url: URL) -> Result<URL, OpenIdentityFailure> {
        guard url.isFileURL else {
            return .failure(OpenIdentityFailure(
                path: url.path.isEmpty ? url.absoluteString : url.path, reason: localized("app.open.notLocal")))
        }
        // Resolve symlinks first so aliases point at the real directory.
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory), isDirectory.boolValue
        else { return .failure(OpenIdentityFailure(path: url.path, reason: localized("app.open.notFolder"))) }
        return .success(resolved)
    }

    struct OpenIdentityFailure: Error {
        let path: String
        let reason: String

        var message: String { localizedFormat("app.open.failureDetail", path, reason) }
    }

    private func processOpenRequest(_ url: URL) async {
        guard !isTerminating else { return }
        let source = requestSources.firstIndex { $0.root == url.standardizedFileURL }
            .flatMap { requestSources.remove(at: $0).window }
        switch Self.projectIdentity(for: url) {
        case .failure(let failure): reportOpenFailure(failure.message, preferredWindow: source)
        case .success(let identity): await openProjectIdentity(identity, from: source)
        }
    }

    private func reportOpenFailure(_ message: String, preferredWindow: MainWindowController?) {
        let alert = NSAlert(localized("app.open.failed"), detail: message)
        // The error surfaces in the window that started the request; a
        // missing one falls back to the most recent project window rather
        // than a stranger's (§6.2).
        if let window = preferredWindow?.window ?? activeWindowOrder.last?.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    private func openProjectIdentity(_ identity: URL, from source: MainWindowController?) async {
        if let existing = projectWindows.first(where: { $0.projectURL?.standardizedFileURL == identity }) {
            if existing.isClosing {
                // A closing window still claims the project; wait for its
                // session writer to finish before reopening (§4.1). The
                // controller stays in the collection while closing, so the
                // wait is found and the claim is released afterwards.
                await existing.waitForCloseCompletion()
            } else {
                activateWindow(existing)
                return
            }
        }
        guard !isTerminating else { return }
        // Pick the destination window: source window when blank, then the
        // active blank window, then any blank window, then a new window.
        let destination = [source, activeWindowOrder.last].compactMap { $0 }.first(where: \.isUnclaimedForReuse)
            ?? projectWindows.first(where: \.isUnclaimedForReuse) ?? createBlankWindow()
        guard let destination else { return }
        // Claim before any asynchronous load so duplicate requests resolve
        // to this window (§3.2 step 5).
        destination.claimProject(identity)
        destination.adoptProjectFrameAutosave(for: identity)
        refreshWindowTitles()

        // Restores a saved reading session, otherwise opens the project
        // with the languages its worktree contains.
        destination.openProject(root: identity)
        activateWindow(destination)
    }

    private func activateWindow(_ controller: MainWindowController) {
        guard let window = controller.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        handleProjectWindowBecameActive(controller)
    }

    @objc private func clearRecentProjects(_ sender: Any?) {
        recentProjectsStore.clear()
        projectWindows.forEach { $0.refreshRecentProjects() }
    }

    @objc private func showAbout(_ sender: Any?) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: "Cairn",
            .applicationVersion: version,
            .credits: NSAttributedString(string: localized("app.about.description")),
        ])
    }

    /// Rebuilds Open Recent.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let paths = recentProjectsStore.paths
        if paths.isEmpty { menu.addItem(NSMenuItem(localized("app.recent.empty"), enabled: false)) }
        for path in paths {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let remote = RemoteOrigin(placeholder: url)?.displayName
            let item = NSMenuItem(
                remote ?? url.lastPathComponent, #selector(openRecentProject(_:)), target: self, value: path)
            item.toolTip = remote ?? path
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            localized("app.recent.clear"), #selector(clearRecentProjects(_:)), target: self, enabled: !paths.isEmpty))
    }

    /// Shared trust list state for the Settings window; refreshed after
    /// every grant/revoke so it always reflects the shared registry.
    private(set) lazy var trustListModel = TrustListModel()

    @objc func showAISettings(_ sender: Any?) {
        keyBindingSettingsModel.selectedTab = .ai
        showSettings(sender)
    }

    @objc func showSettings(_ sender: Any?) {
        ThemeCatalog.reloadUserThemes(in: userThemesFolder)
        let validated = readerSettings.validatingThemes()
        if validated != readerSettings { commitReaderSettings(validated) }
        if settingsWindowController == nil {
            settingsWindowController = ReaderSettingsWindowController(
                settings: readerSettings,
                derivedDataStore: readerDerivedDataStore,
                trustModel: trustListModel,
                keyBindingsModel: keyBindingSettingsModel,
                onRevoke: { [weak self] repositoryURL in
                    await self?.revokeRepositoryTrustAppLevel(repositoryURL)
                },
                onClearCache: { [weak self] in
                    await self?.clearCheckoutsAppLevel() ?? .failed(localized("app.unavailable"))
                },
                checkoutSize: { [weak self] in self?.sharedCheckoutStore.totalSize() ?? 0 }
            ) { [weak self] settings in self?.commitReaderSettings(settings) }
        }
        Task { await trustListModel.refresh(from: sharedTrustRegistry) }
        settingsWindowController?.update(settings: readerSettings)
        settingsWindowController?.showWindow(nil)
        settingsWindowController?.window?.center()
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    /// Application-level trust revoke (§8.2): writes the registry, stops
    /// every window whose project matches, waits for the providers to exit
    /// and refreshes all surfaces. The registry goes first: a window that
    /// opens the project after the loop below then reads it as untrusted.
    private func revokeRepositoryTrustAppLevel(_ repositoryURL: URL) async {
        await enqueueTrustWork { [weak self] in
            await self?.performTrustRevoke(repositoryURL)
        }.value
    }

    private func enqueueTrustWork(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = trustWork
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        trustWork = task
        return task
    }

    /// Applies what other Cairn processes write to the shared trust file. A watch
    /// that could not start is tried again when the app becomes active.
    func followTrustFile() {
        guard trustFileFollower == nil else { return }
        let changes = sharedTrustRegistry.changes()
        trustFileFollower = Task { @MainActor [weak self] in
            // The file may have changed before this watch started.
            await self?.enqueueTrustFile().value
            for await _ in changes { await self?.enqueueTrustFile().value }
            self?.trustFileFollower = nil
        }
    }

    private func enqueueTrustFile() -> Task<Void, Never> {
        enqueueTrustWork { [weak self] in await self?.applyTrustFile() }
    }

    /// Restarts in Safe mode what still runs with trust the file no longer
    /// grants, and refreshes every trust list.
    private func applyTrustFile() async {
        for controller in projectWindows where !controller.isClosing {
            if await controller.model.exactCoordinator.stopRevokedWork(),
               !controller.isClosing {
                controller.model.restartExactAnalysis()
            }
        }
        await trustListModel.refresh(from: sharedTrustRegistry)
    }

    private func performTrustRevoke(_ repositoryURL: URL) async {
        do {
            let canonical = repositoryURL.resolvingSymlinksInPath().standardizedFileURL.path
            try await sharedTrustRegistry.revoke(repositoryURL)
            for controller in projectWindows where controller.projectURL?.path == canonical {
                try await controller.model.revokeRepositoryTrust(repositoryURL)
            }
            await refreshTrustEverywhere()
        } catch {
            await trustListModel.refresh(from: sharedTrustRegistry)
            presentTrustError(error)
        }
    }

    private func refreshTrustEverywhere() async {
        for controller in projectWindows { await controller.model.exactCoordinator.refreshTrust() }
        await trustListModel.refresh(from: sharedTrustRegistry)
    }

    /// Application-level checkout clear (§8.4): stops all projects' Exact
    /// work, which deletes each window's checkout directory, then removes
    /// the parent. Reader/index/tabs/sessions stay untouched.
    func clearCheckoutsAppLevel() async -> CheckoutClearOutcome {
        // Maintenance mode spans the whole operation: every coordinator
        // sharing this store refuses new prepares until the clear finished
        // (successfully or not), so nothing can create a directory
        // mid-deletion — including windows created while we wait (§8.4).
        sharedCheckoutStore.beginMaintenance()
        defer {
            sharedCheckoutStore.endMaintenance()
            for controller in projectWindows { controller.model.restartExactAnalysis() }
        }
        do {
            for coordinator in projectWindows.map(\.model.exactCoordinator) {
                await coordinator.stopAllWorkForCacheClear()
            }
            try sharedCheckoutStore.removeAll()
            // Remote projects keep theirs on their hosts; only open ones are
            // reachable, and one host that fails does not stop the others.
            var remoteFailures: [String] = []
            for controller in projectWindows {
                do {
                    try await controller.model.exactCoordinator.removeRemoteCache()
                } catch {
                    let name = controller.model.projectRoot.map(RemoteOrigin.displayName(for:)) ?? ""
                    remoteFailures.append("\(name): \(AppModel.failureSummary(error))")
                }
            }
            guard remoteFailures.isEmpty else {
                return .failed(localizedFormat("app.cache.failed", remoteFailures.joined(separator: "; ")))
            }
            return .cleared
        } catch {
            return .failed(localizedFormat("app.cache.failed", String(describing: error)))
        }
    }

    func grantCurrentRepositoryTrustAppLevel(_ targetModel: AppModel) async throws {
        try await targetModel.grantCurrentRepositoryTrust()
        await refreshTrustEverywhere()
    }

    @objc private func trustThisRepository(_ sender: Any?) {
        // Capture the target window now: after the sheet returns, the
        // user may have switched windows — the confirmation must still
        // apply to (and only to) this project (§6.2).
        guard let controller = projectCommandTarget(),
              let window = controller.window,
              controller.model.canTrustCurrentRepository
        else { return }
        let targetModel = controller.model
        NSAlert(
            localized("app.trust.title"), detail: localized("app.trust.detail"),
            buttons: localized("app.trust.action"), localized("app.cancel")
        ).ask(in: window) { [weak self] in
            Task { @MainActor in
                guard !controller.isClosing else { return }
                do {
                    try await self?.grantCurrentRepositoryTrustAppLevel(targetModel)
                } catch {
                    // Errors surface in the window that started the
                    // operation; if it is gone, they are dropped rather
                    // than pasted onto another project (§6.2).
                    guard !controller.isClosing else { return }
                    self?.presentTrustError(error, in: window)
                }
            }
        }
    }

    private func presentTrustError(_ error: any Error, in window: NSWindow? = nil) {
        let alert = NSAlert(error: error)
        // The error belongs to the window that started the operation; if
        // that window is gone it is shown app-modal, never as a sheet on
        // some other project's window (§6.2).
        let targetWindow = window ?? projectCommandTarget()?.window
        if let targetWindow, targetWindow.isVisible {
            alert.beginSheetModal(for: targetWindow)
        } else {
            alert.runModal()
        }
    }

    // MARK: - Menu routing (§6.1)

    /// Resolves the project window a menu action/shortcut applies to:
    /// key window when it is (or belongs to) a project window, otherwise
    /// the main window; global app windows (Settings, About) disable
    /// project commands without falling back.
    func projectCommandTarget() -> MainWindowController? {
        projectCommandTarget(keyWindow: NSApplication.shared.keyWindow, mainWindow: NSApplication.shared.mainWindow)
    }

    /// Resolution core with explicit windows so tests can drive routing
    /// deterministically; production always funnels through the overload
    /// above.
    func projectCommandTarget(keyWindow: NSWindow?, mainWindow: NSWindow?) -> MainWindowController? {
        func controller(of window: NSWindow) -> MainWindowController? {
            projectWindows.first { !$0.isClosing && $0.controls(window: window) }
        }
        if let keyWindow {
            if let owner = controller(of: keyWindow) { return owner }
            // A key window owned by this app but not by any project window
            // is a global surface: no project target, no fallback (§6.1.3).
            if NSApplication.shared.windows.contains(keyWindow) { return nil }
        }
        if let owner = mainWindow.flatMap(controller(of:)) { return owner }
        // An inactive application cannot receive user keyboard or menu
        // input, so no user command is being stolen here: programmatic
        // dispatch (self-tests, assistive scripting) targets the most
        // recently active project window instead of nothing (§6.1.5 keeps
        // its no-fallback rule for real key-window input).
        return NSApplication.shared.isActive ? nil : activeWindowOrder.last { !$0.isClosing }
    }

    /// ⌘N: a fresh blank welcome window; never auto-restores (§6.3).
    @objc private func newWindow(_ sender: Any?) { createBlankWindow() }

    @objc func increaseReaderFontSize(_ sender: Any?) { changeReaderFontSize(by: 1) }
    @objc func decreaseReaderFontSize(_ sender: Any?) { changeReaderFontSize(by: -1) }

    private func changeReaderFontSize(by delta: Double) {
        var settings = readerSettings
        let previous = settings.fontSize
        settings.fontSize += delta
        guard settings.fontSize != previous else { return }
        commitReaderSettings(settings)
    }

    /// View → Wrap Lines, ⌥Z (reader-wrap design D1.1, decision C1). Wrap is
    /// an application-level reading preference: the action works regardless
    /// of which window is key and never routes through a project target.
    @objc private func toggleWrapLines(_ sender: Any?) {
        var settings = readerSettings
        settings.wrapLines.toggle()
        commitReaderSettings(settings)
    }

    // Option-only key equivalents are consumed by NSTextView's text input
    // before reaching the menu; `handleMonitoredKeyEquivalent` (key binding
    // table, K0a) handles every option-only chord, ⌥Z included.

    func commitReaderSettings(_ settings: ReaderSettings) {
        readerSettings = settings
        applyApplicationAppearance()
        settings.save(to: .standard)
        // Reader preferences are global: every project window follows (§6.4).
        for controller in projectWindows { controller.applyReaderSettings(settings) }
        settingsWindowController?.update(settings: settings)
    }

    private func applyApplicationAppearance() {
        NSApplication.shared.appearance = cairnAppearance(for: ReaderTheme(settings: readerSettings).variant)
    }

    // MARK: - Commands

    /// A command that acts on the project window it is routed to (§6.1).
    @MainActor private struct WindowCommand {
        typealias Window = MainWindowController

        /// Whether the menu offers the command for a window, or for none.
        var isEnabled: (Window?) -> Bool = { $0 != nil }
        /// The checkmark of a command that shows one.
        var isOn: ((Window) -> Bool)?
        let run: (Window) -> Void

        init(run: @escaping (Window) -> Void) { self.run = run }

        /// Offered while `condition` holds for the window.
        init(if condition: @escaping (Window) -> Bool, run: @escaping (Window) -> Void) {
            isEnabled = { $0.map(condition) == true }
            self.run = run
        }

        static func always(run: @escaping (Window) -> Void) -> Self {
            var command = Self(run: run)
            command.isEnabled = { _ in true }
            return command
        }

        static func relations(_ direction: RelationTreeModel.Direction) -> Self {
            Self(if: \.canShowRelationsFromReaderSurface) { $0.showRelations(direction: direction) }
        }

        static func preset(_ preset: PanelPresetModel) -> Self {
            Self(if: { !preset.opensReaderSplit || !$0.isBrowseOnly }) { $0.applyPanelPreset(preset) }
        }

        /// Checked while the panel is on screen.
        static func panel(_ id: PanelID, run: ((Window) -> Void)? = nil) -> Self {
            var command = Self(run: run ?? { $0.setPanelVisible(id, !$0.isPanelShown(id)) })
            command.isOn = { $0.isPanelShown(id) }
            return command
        }

        static func readingHeight(_ level: ReadingHeightLevel) -> Self {
            var command = Self { $0.setReadingHeightLevel(level) }
            command.isOn = { $0.readingHeightLevel == level }
            return command
        }
    }

    private static let windowCommands: [CommandID: WindowCommand] = {
        typealias Window = MainWindowController
        // Caret commands; over the Overview skeleton the caret is not in the source.
        let caretIsInSource = { (window: Window) in window.canFindInFile && !window.isShowingSkeleton }
        let hasDiffHunks = { (window: Window) in window.model.compare.diff?.hunks.isEmpty == false }
        let hasProject = { (window: Window) in window.model.projectRoot != nil }
        let hasSeveralTabs = { (window: Window) in window.model.tabStrip.tabs.count > 1 }
        var focusScope = WindowCommand(if: \.canFocusCurrentScope) { $0.toggleFocusCurrentScope() }
        focusScope.isOn = \.isFocusMode
        return [
            .fileQuickOpen: .init { $0.showPalette() },
            .fileOpenInNewTab: .init(if: { $0.sidebarController.selectedFile != nil }) { $0.openSelectedFileInNewTab() },
            // ⌘W with nothing to close falls through to the window (§6.3).
            .fileCloseTab: .init {
                if $0.model.tabStrip.tabs.isEmpty { $0.window?.performClose(nil) } else { $0.closeActiveTab() }
            },
            .fileCloseWindow: .init { $0.window?.performClose(nil) },
            .fileExportReading: .init(if: hasProject) { $0.exportReading() },
            .fileImportReading: .init(if: hasProject) { $0.importReading() },
            .fileClearReadingSession: .init(if: hasProject) { $0.confirmClearReadingSession() },
            .fileRefreshIndex: .init(if: \.canRefreshIndex) { $0.refreshProjectIndex(nil) },
            .fileExclusionRules: .init(if: \.canRefreshIndex) { $0.showExclusionRules() },
            .findInFile: .init(if: \.canFindInFile) { $0.showFindBar() },
            .findNext: .init(if: \.canFindInFile) { $0.findMatch(by: 1) },
            .findPrevious: .init(if: \.canFindInFile) { $0.findMatch(by: -1) },
            .findInProject: .init { $0.showProjectSearch() },
            .nextProjectSearchResult: .init { $0.nextProjectSearchResult() },
            .previousProjectSearchResult: .init { $0.previousProjectSearchResult() },
            .toggleProjectSearchResults: .panel(.search) { $0.toggleProjectSearchResults() },
            .findToggleHighlight: .init(if: caretIsInSource) { $0.toggleHighlightAtCaret() },
            .findClearHighlights: .init(if: \.hasHighlights) { $0.clearHighlights() },
            .goCommandPalette: .init { $0.showPalette(prefill: ">") },
            .goOpenSymbol: .init { $0.showSymbolSearch() },
            .goToLine: .init { $0.showPalette(prefill: ":") },
            .goBack: .init(if: \.canGoBack) { $0.goBack(nil) },
            .goForward: .init(if: \.canGoForward) { $0.goForward(nil) },
            .goPreviousTab: .init(if: hasSeveralTabs) { $0.selectPreviousTab() },
            .goNextTab: .init(if: hasSeveralTabs) { $0.selectNextTab() },
            .goPreviousDiffHunk: .init(if: hasDiffHunks) { $0.previousDiffHunk(nil) },
            .goNextDiffHunk: .init(if: hasDiffHunks) { $0.nextDiffHunk(nil) },
            .goMatchingBracket: .init(if: caretIsInSource) { $0.jumpToMatchingBracket() },
            .goSelectInsideBrackets: .init(if: caretIsInSource) { $0.selectInsideBrackets() },
            .navigateTypeDefinition: .always { $0.jumpToTypeDefinitionAtCaret() },
            .viewOpenToSide: .init(if: \.canOpenCurrentFileToSide) { $0.openCurrentFileToSide() },
            .viewCloseSplit: .init(if: \.hasReferencePane) { $0.closeReference() },
            .viewPresetReading: .preset(.reading),
            .viewPresetRelations: .preset(.relations),
            .viewPresetCompare: .preset(.compare),
            .viewPresetFocus: .preset(.focus),
            .viewCloseComparison: .init(if: \.canCloseComparison) { $0.closeComparison() },
            .viewPanelFiles: .panel(.files),
            .viewPanelOutline: .panel(.outline),
            .viewPanelContext: .panel(.context) { $0.toggleContext(nil) },
            .viewPanelDocs: .panel(.docs),
            .viewPanelSymbols: .panel(.symbols) { $0.toggleProjectSymbols() },
            .viewPanelAI: .panel(.ai) {
                if $0.isPanelShown(.ai) { $0.setPanelVisible(.ai, false) } else { $0.revealAIPanel() }
            },
            .viewPanelGuide: .panel(.guide),
            .viewLocateProjectSymbol: .init { $0.locateCurrentProjectSymbol() },
            .viewRestoreDefaultLayout: .init { $0.restoreDefaultPanelLayout() },
            .viewToggleFold: .init(if: \.canToggleFoldAtSelection) { $0.toggleFoldAtSelection() },
            .viewReadingHeightFull: .readingHeight(.full),
            .viewReadingHeightStructure: .readingHeight(.structure),
            .viewReadingHeightOverview: .readingHeight(.overview),
            .viewFocusCurrentScope: focusScope,
            .viewArchaeology: .init(if: \.canTraceHistory) { $0.traceHistory() },
            .viewToggleBookmark: .init(if: \.canToggleBookmark) { $0.toggleBookmark() },
            .viewShowBookmarks: .init { $0.showBookmarks() },
            .viewHideBookmarks: .init(if: \.bookmarksPanelIsVisible) { $0.closeBookmarks() },
            .viewShowReadingTrail: .init(if: \.canShowReadingTrail) { $0.showReadingTrail() },
            .relationsToggle: .panel(.relations),
            .relationsShowCallers: .relations(.callers),
            .relationsShowCalls: .relations(.calls),
            .relationsShowImplementations: .relations(.implementations),
            .relationsShowSymbolDocumentation: .init(if: \.canShowSymbolDocumentation) {
                $0.showSymbolDocumentationAtSelection()
            },
            .relationsShowInDocsPanel: .init(if: \.canShowInDocsPanel) { $0.showInDocsPanelAtSelection() },
            .relationsAskAI: .always { $0.askAIAboutSelection() },
            .relationsShowResolutionInspector: .init(if: \.canShowResolutionInspector) {
                $0.showResolutionInspector()
            },
            .lensPreviousCandidate: .init { $0.selectPreviousContextCandidate(nil) },
            .lensNextCandidate: .init { $0.selectNextContextCandidate(nil) },
            .lensTrackSymbol: .always { $0.setLensTracking(.symbol) },
            .lensTrackEnclosing: .always { $0.setLensTracking(.enclosing) },
            .lensTogglePin: .always { $0.toggleLensPin() },
        ]
    }()

    private static func windowCommand(of item: NSMenuItem) -> WindowCommand? {
        (item.representedObject as? String).flatMap(CommandID.init).flatMap { windowCommands[$0] }
    }

    @objc private func runWindowCommand(_ sender: NSMenuItem) {
        guard let target = projectCommandTarget() else { return }
        Self.windowCommand(of: sender)?.run(target)
    }

    // macOS 27 draws an icon of its own beside these two action names.
    @objc private func selectPreviousTab(_ sender: NSMenuItem) { runWindowCommand(sender) }
    @objc private func selectNextTab(_ sender: NSMenuItem) { runWindowCommand(sender) }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // Same routed target the action itself uses (§6.1): a global key
        // window disables project commands entirely.
        let target = projectCommandTarget()
        switch menuItem.action {
        case #selector(runWindowCommand(_:)), #selector(selectPreviousTab(_:)), #selector(selectNextTab(_:)):
            guard let command = Self.windowCommand(of: menuItem) else { return false }
            if let isOn = command.isOn { menuItem.state = target.map(isOn) == true ? .on : .off }
            switch menuItem.representedObject as? String {
            case CommandID.relationsShowInDocsPanel.rawValue:
                // Like "Open in Dash", absent without Dash.
                menuItem.isHidden = !DashIntegration.isInstalled
            case CommandID.viewToggleBookmark.rawValue:
                let help = target?.bookmarkCommandAccessibilityHelp
                menuItem.toolTip = help
                menuItem.setAccessibilityHelp(help)
            default: break
            }
            return command.isEnabled(target)
        case #selector(toggleWrapLines(_:)):
            // Application-level setting (D1.1/E1): stays available when the
            // Settings window or the welcome window is key, with no project
            // command target; the checkmark reads the same global value the
            // Settings form and the reader surfaces use.
            menuItem.state = readerSettings.wrapLines ? .on : .off
            return true
        case #selector(increaseReaderFontSize(_:)):
            return readerSettings.fontSize < ReaderSettings.fontSizeRange.upperBound
        case #selector(decreaseReaderFontSize(_:)):
            return readerSettings.fontSize > ReaderSettings.fontSizeRange.lowerBound
        case #selector(trustThisRepository(_:)):
            return target?.model.canTrustCurrentRepository == true
        default:
            return true
        }
    }

    // MARK: Key binding table (K0a)

    /// Effective bindings: the default scheme plus the user override layer.
    /// Every menu item, hidden alternate, toolbar menu representation, reader
    /// gesture, and option-only key monitor resolves through this table.
    var keyBindingTable = KeyBindingTable(scheme: .default)
    /// K-R1.4/K-R3.7: overrides persist globally and every window shares the
    /// committed table.
    private let keyBindingStore = KeyBindingStore(defaults: .standard)

    /// K-R3.6: applies a new table everywhere — persists the override layer,
    /// rebuilds the main menu (hidden alternates included), and refreshes
    /// every window's gesture/toolbar references and the settings page.
    func applyKeyBindings(_ table: KeyBindingTable) {
        keyBindingTable = table
        keyBindingStore.save(table.overrides)
        keyBindingSettingsModel.applyCommitted(table)
        NSApplication.shared.mainMenu = makeMainMenu()
        for controller in projectWindows { controller.applyKeyBindings() }
    }

    /// Settings-page state for the key bindings tab; commits flow back
    /// through `applyKeyBindings`.
    private(set) lazy var keyBindingSettingsModel = KeyBindingSettingsModel(
        table: keyBindingTable, onCommit: { [weak self] in self?.applyKeyBindings($0) })

    /// The selector and target of a command: the menus and the key monitor
    /// dispatch the same way, so a recorded ⌥-only chord does what its menu
    /// item does. A nil target is the responder chain.
    private func action(for id: CommandID) -> (selector: Selector, target: AnyObject?)? {
        switch id {
        case .appAbout: (#selector(showAbout(_:)), self)
        case .appSettings: (#selector(showSettings(_:)), self)
        case .appQuit: (#selector(NSApplication.terminate(_:)), NSApplication.shared)
        case .fileOpenProject: (#selector(openProject(_:)), self)
        case .fileOpenRemote: (#selector(openRemoteProject(_:)), self)
        case .fileNewWindow: (#selector(newWindow(_:)), self)
        case .fileTrustRepository: (#selector(trustThisRepository(_:)), self)
        case .editCut: (#selector(NSText.cut(_:)), nil)
        case .editCopy: (#selector(NSText.copy(_:)), nil)
        case .editPaste: (#selector(NSText.paste(_:)), nil)
        case .editSelectAll: (#selector(NSText.selectAll(_:)), nil)
        case .viewIncreaseFontSize: (#selector(increaseReaderFontSize(_:)), self)
        case .viewDecreaseFontSize: (#selector(decreaseReaderFontSize(_:)), self)
        case .viewWrapLines: (#selector(toggleWrapLines(_:)), self)
        case .goPreviousTab: (#selector(selectPreviousTab(_:)), self)
        case .goNextTab: (#selector(selectNextTab(_:)), self)
        default: Self.windowCommands[id] == nil ? nil : (#selector(runWindowCommand(_:)), self)
        }
    }

    /// A command's menu item without its chord.
    private func menuItem(for id: CommandID) -> NSMenuItem? {
        guard let definition = keyBindingTable.definition(for: id), let action = action(for: id) else { return nil }
        return NSMenuItem(localized(definition.titleKey), action.selector, target: action.target, value: id.rawValue)
    }

    /// Adds the commands, nil standing for a separator. Titles and chords come
    /// from the key binding table (K0a). A second or later chord (⌘[ and ⌘]
    /// for Back and Forward) sits on a hidden item that still answers to it.
    private func append(_ commands: [CommandID?], to menu: NSMenu) {
        for id in commands {
            guard let id else {
                menu.addItem(.separator())
                continue
            }
            let further = keyBindingTable.bindings(for: id).dropFirst().compactMap(\.keyboardChord)
            for (index, chord) in ([keyBindingTable.chord(for: id)] + further).enumerated() {
                guard let item = menuItem(for: id) else { break }
                if let chord { item.applyKeyChord(chord) }
                item.isHidden = index > 0
                item.allowsKeyEquivalentWhenHidden = index > 0
                menu.addItem(item)
            }
        }
    }

    /// Dispatches a command outside menu matching — the option-only key
    /// monitor path. Validation mirrors menu activation.
    func performCommand(_ id: CommandID) -> Bool {
        guard let sender = menuItem(for: id), let selector = sender.action,
              sender.target !== self || validateMenuItem(sender)
        else { return false }
        NSApplication.shared.sendAction(selector, to: sender.target, from: sender)
        return true
    }

    /// Option-only chords (⌥ or ⌥⇧, never ⌘/⌃) never match a menu item
    /// because Option changes the typed character (⌥Z → Ω). Handle them here,
    /// before responder dispatch, including while Settings owns the key
    /// window. Every option-only keyboard binding in the table dispatches,
    /// not just ⌥Z (K0a generalizes `handleWrapKeyEquivalent`).
    func handleMonitoredKeyEquivalent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags.contains(.option), flags.isDisjoint(with: [.command, .control]),
              let command = keyBindingTable.commands.first(where: { command in
                  keyBindingTable.bindings(for: command.id).contains { $0.keyboardChord?.matches(event) == true }
              })
        else { return false }
        if !event.isARepeat { _ = performCommand(command.id) }
        return true
    }

    /// Internal for the menu wiring tests: the wrap command must stay
    /// reachable and checkable without any project window (D1.1).
    func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()
        func menu(_ title: String, _ commands: [CommandID?] = []) -> NSMenu {
            let menu = NSMenu(title: title)
            append(commands, to: menu)
            return menu
        }
        func submenu(_ content: NSMenu) -> NSMenuItem {
            let item = NSMenuItem(content.title)
            item.submenu = content
            return item
        }
        func addToMenuBar(_ content: NSMenu) {
            let item = NSMenuItem()
            item.submenu = content
            mainMenu.addItem(item)
        }

        addToMenuBar(menu("Cairn", [.appAbout, nil, .appSettings, nil, .appQuit]))

        let file = menu(
            localized("app.menu.file"), [.fileOpenProject, .fileOpenRemote, .fileNewWindow, .fileQuickOpen])
        let recent = NSMenu(title: localized("app.menu.open.recent"))
        recent.delegate = self
        menuNeedsUpdate(recent)
        file.addItem(submenu(recent))
        append([
            .fileOpenInNewTab, .fileCloseTab, .fileCloseWindow,
            .fileExportReading, .fileImportReading, .fileClearReadingSession, nil,
            .fileRefreshIndex, .fileExclusionRules, nil,
            .fileTrustRepository,
        ], to: file)
        addToMenuBar(file)

        // Without an Edit menu, Cmd+C/Cmd+A have no key-equivalent route in a
        // programmatic menu bar (found by interactive walkthrough T3.4).
        addToMenuBar(menu(localized("app.menu.edit"), [.editCut, .editCopy, .editPaste, nil, .editSelectAll]))

        addToMenuBar(menu(localized("app.menu.find"), [
            .findInFile, .findNext, .findPrevious, nil,
            .findInProject, .nextProjectSearchResult, .previousProjectSearchResult, nil,
            .findToggleHighlight, .findClearHighlights,
        ]))

        addToMenuBar(menu(localized("app.menu.go"), [
            .goCommandPalette, .goOpenSymbol, .goToLine, .navigateTypeDefinition,
            .goMatchingBracket, .goSelectInsideBrackets, nil,
            .goBack, .goForward, .goPreviousTab, .goNextTab, nil,
            .lensPreviousCandidate, .lensNextCandidate, .lensTrackSymbol, .lensTrackEnclosing, .lensTogglePin, nil,
            .goPreviousDiffHunk, .goNextDiffHunk,
        ]))

        let view = NSMenu(title: localized("app.menu.view"))
        view.addItem(submenu(menu(localized("app.menu.preset"), [
            .viewPresetReading, .viewPresetRelations, .viewPresetCompare, .viewPresetFocus,
        ])))
        // Every panel, checked while it is on screen; Relations and Search
        // Results keep their existing commands and shortcuts.
        let panels = NSMenu(title: localized("app.menu.panels"))
        let panelCommands: [(PanelID, CommandID)] = [
            (.files, .viewPanelFiles), (.outline, .viewPanelOutline), (.relations, .relationsToggle),
            (.context, .viewPanelContext), (.search, .toggleProjectSearchResults), (.docs, .viewPanelDocs),
            (.symbols, .viewPanelSymbols), (.ai, .viewPanelAI), (.guide, .viewPanelGuide),
        ]
        for (panel, id) in panelCommands {
            let position = panels.items.count
            append([id], to: panels)
            panels.items[position].title = panelTitle(panel)
        }
        view.addItem(submenu(panels))
        append([
            .viewLocateProjectSymbol, .viewRestoreDefaultLayout, nil,
            .viewCloseComparison, .viewOpenToSide, .viewCloseSplit, nil,
        ], to: view)
        // ⌘⇧[ is already Previous Tab. P0 explicitly permits a non-conflicting
        // replacement, so folding keeps the bracket mnemonic with ⌃⌘[.
        view.addItem(submenu(menu(localized("app.menu.folding"), [
            .viewToggleFold, .viewReadingHeightFull, .viewReadingHeightStructure, .viewReadingHeightOverview, nil,
            .viewFocusCurrentScope,
        ])))
        append([
            nil, .viewArchaeology, .viewToggleBookmark, .viewShowBookmarks, .viewHideBookmarks, nil,
            .viewIncreaseFontSize, .viewDecreaseFontSize, .viewWrapLines, nil,
            .viewShowReadingTrail,
        ], to: view)
        addToMenuBar(view)

        addToMenuBar(menu(localized("app.menu.relations"), [
            .relationsShowCallers, .relationsShowCalls, .relationsShowImplementations, nil,
            .relationsShowSymbolDocumentation, .relationsShowInDocsPanel, .relationsAskAI,
            .relationsShowResolutionInspector,
        ]))

        // System window menu: switching, minimizing, Bring All to Front
        // (§6.3). The same instance must back the menu bar item and
        // NSApplication.windowsMenu so AppKit populates it once.
        let windowMenu = NSMenu(title: localized("app.menu.window"))
        addToMenuBar(windowMenu)
        NSApplication.shared.windowsMenu = windowMenu
        return mainMenu
    }

    static func menuItems(in menu: NSMenu?) -> [NSMenuItem] {
        (menu?.items ?? []).flatMap { [$0] + menuItems(in: $0.submenu) }
    }
}
