import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import CodeInsightReaderUI
import Foundation
import Testing

@testable import CodeInsightApp

private func appServicesMakeGitProject(at project: URL) throws {
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try "fn alpha() {}\n".write(to: project.appendingPathComponent("lib.rs"), atomically: true, encoding: .utf8)
    for arguments in [
        ["init", "-q"], ["add", "-A"],
        ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture"],
    ] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = hermeticGitEnvironment
        process.arguments = arguments
        process.currentDirectoryURL = project
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}

@MainActor
private func appServicesEventually(_ condition: () -> Bool) async -> Bool {
    // Hang fuse only; a parallel target run has taken longer than 10 s to open.
    let deadline = Date(timeIntervalSinceNow: 30)
    while !condition(), Date() < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
@Test(arguments: [false, true])
func appCacheClearResumesExactAfterSuccessOrFailure(retainedDirectory: Bool) async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppServices-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    let cache = root.appendingPathComponent("cache")
    try appServicesMakeGitProject(at: project)
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let registry = TrustRegistry(fileURL: root.appendingPathComponent("trust.json"))
    let store = CheckoutStore(parentURL: cache)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in throw CocoaError(.featureUnsupported) },
        sandboxAvailable: { false },
        trustRegistry: registry,
        checkoutStore: store
    )
    let model = AppModel(
        sessionURL: root.appendingPathComponent("session.json"),
        exactCoordinator: coordinator
    )
    let delegate = AppDelegate(
        startedAt: .now,
        model: model,
        sharedTrustRegistry: registry,
        sharedCheckoutStore: store
    )
    let controller = MainWindowController(model: model, settings: ReaderSettings(), offscreen: true)
    delegate.registerProjectWindow(controller)
    defer { controller.window?.orderOut(nil); coordinator.shutdown() }
    await model.openProject(root: project).value
    if case .ready = model.projectState {} else {
        Issue.record("Git fixture did not reach ready: \(String(describing: model.projectFailureReason))")
        return
    }
    let expected = ExactCoordinator.Readiness.off("Safe exact disabled: sandbox-exec unavailable")
    #expect(await appServicesEventually { coordinator.readiness == expected })

    // A checkout owned outside these windows forces the real removeAll() failure.
    let outsider = UUID()
    if retainedDirectory { _ = try store.root(owner: outsider, source: project) }
    defer { if retainedDirectory { try? store.release(owner: outsider) } }
    let outcome = await delegate.clearCheckoutsAppLevel()
    if retainedDirectory {
        if case .failed = outcome {} else { Issue.record("clear must fail with a live checkout directory") }
    } else {
        #expect(outcome == .cleared)
    }
    #expect(!store.isUnderMaintenance)
    // This terminal state proves prepare ran again; simply clearing the
    // maintenance flag would leave readiness at off(cache maintenance).
    #expect(await appServicesEventually { coordinator.readiness == expected })
    await coordinator.shutdownAndWait()
}

@MainActor
@Test
func existingAppSettingsRefreshesSharedTrustOnEveryOpen() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppSettings-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let registry = TrustRegistry(fileURL: root.appendingPathComponent("trust.json"))
    let delegate = AppDelegate(startedAt: .now, sharedTrustRegistry: registry)
    try await registry.grant(root.appendingPathComponent("initial"), mode: .trusted)
    delegate.showSettings(nil)
    defer { delegate.settingsWindowController?.close() }
    let original = try #require(delegate.settingsWindowController)
    // Observe the first refresh before adding the later record.
    #expect(await appServicesEventually { delegate.trustListModel.repositories.count == 1 })
    original.close()
    try await registry.grant(root.appendingPathComponent("project"), mode: .trusted)
    delegate.showSettings(nil)
    #expect(delegate.settingsWindowController === original)
    #expect(await appServicesEventually { delegate.trustListModel.repositories.count == 2 })
}

/// Another registry on the same file stands for another Cairn process.
@MainActor
@Test
func anotherProcessesRevokeRestartsTheOpenProjectInSafeMode() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppFollowTrust-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    // A Rust project needs a manifest before its server can start.
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try Data("[package]\nname='follow-trust'\nversion='0.1.0'\n".utf8)
        .write(to: project.appendingPathComponent("Cargo.toml"))
    try appServicesMakeGitProject(at: project)
    let trustFile = root.appendingPathComponent("trust.json")
    let otherProcess = TrustRegistry(fileURL: trustFile)
    try await otherProcess.grant(project, mode: .trusted)
    let registry = TrustRegistry(fileURL: trustFile)
    let store = CheckoutStore(parentURL: root.appendingPathComponent("cache"))
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in InProcessExactProvider(location: nil) },
        sandboxAvailable: { true },
        trustRegistry: registry,
        checkoutStore: store
    )
    let model = AppModel(
        sessionURL: root.appendingPathComponent("session.json"),
        exactCoordinator: coordinator
    )
    let delegate = AppDelegate(
        startedAt: .now, model: model,
        sharedTrustRegistry: registry, sharedCheckoutStore: store
    )
    let controller = MainWindowController(model: model, settings: ReaderSettings(), offscreen: true)
    delegate.registerProjectWindow(controller)
    delegate.followTrustFile()
    defer { controller.window?.orderOut(nil); coordinator.shutdown() }
    await model.openProject(root: project).value
    try #require(await appServicesEventually {
        coordinator.readiness == .ready && coordinator.trustMode == .trusted
    })
    try #require(await appServicesEventually { delegate.trustListModel.repositories.count == 1 })

    try await otherProcess.revoke(project)
    #expect(await appServicesEventually {
        coordinator.readiness == .ready && coordinator.trustMode == .safe
    })
    #expect(await appServicesEventually { delegate.trustListModel.repositories.isEmpty })
    await coordinator.shutdownAndWait()
}

@MainActor
@Test
func appTrustGrantRefreshesExistingSettingsAndOtherWindows() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("AppGrant-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    try appServicesMakeGitProject(at: project)
    let registry = TrustRegistry(fileURL: root.appendingPathComponent("trust.json"))
    let store = CheckoutStore(parentURL: root.appendingPathComponent("cache"))
    let delegate = AppDelegate(
        startedAt: .now, sharedTrustRegistry: registry, sharedCheckoutStore: store
    )
    let coordinators = (0..<2).map { _ in
        ExactCoordinator(
            providerFactory: { _, _ in throw CocoaError(.featureUnsupported) },
            sandboxAvailable: { false },
            trustRegistry: registry,
            checkoutStore: store
        )
    }
    let models = coordinators.map { AppModel(exactCoordinator: $0) }
    let windows = models.map { MainWindowController(model: $0, settings: ReaderSettings(), offscreen: true) }
    for window in windows { delegate.registerProjectWindow(window) }
    delegate.showSettings(nil)
    defer {
        delegate.settingsWindowController?.close()
        for window in windows { window.window?.orderOut(nil) }
        for coordinator in coordinators { coordinator.shutdown() }
    }
    await models[0].openProject(root: project).value
    if case .ready = models[0].projectState {} else {
        Issue.record("grant fixture must be loaded")
        return
    }
    try await delegate.grantCurrentRepositoryTrustAppLevel(models[0])
    let expected = await registry.trustedRepositories()
    #expect(expected.count == 1)
    #expect(delegate.trustListModel.repositories == expected)
    #expect(coordinators[1].trustedRepositories == expected)
    for coordinator in coordinators { await coordinator.shutdownAndWait() }
}

/// Exercise main's production assembly, including the first window. Building
/// two models by hand would miss an independently injected bootstrap model.
@MainActor
@Test
func productionFirstAndLaterWindowsShareBookmarksTrustAndCache() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ProductionServices-\(UUID().uuidString)")
    let suite = NSTemporaryDirectory() + "ProductionServices-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    let registry = TrustRegistry(fileURL: root.appendingPathComponent("trust.json"))
    let store = CheckoutStore(parentURL: root.appendingPathComponent("cache"))
    let delegate = AppDelegate(
        startedAt: .now,
        recentProjectsStore: RecentProjectsStore(defaults: defaults),
        windowSessionURL: root.appendingPathComponent("session.json"),
        sharedTrustRegistry: registry,
        sharedCheckoutStore: store
    )
    delegate.launch(offscreen: true)
    #expect(NSApplication.shared.sendAction(NSSelectorFromString("newWindow:"), to: delegate, from: nil))
    let first = try #require(delegate.projectWindows.first)
    let second = try #require(delegate.projectWindows.dropFirst().first)
    defer { first.close(); second.close() }
    for (index, controller) in [first, second].enumerated() {
        let record = BookmarkRecord(
            id: UUID(), projectPath: root.appendingPathComponent("project-\(index)").path,
            snapshot: .worktree, path: "lib.rs",
            contentID: ContentID.sha256(of: Data("project-\(index)".utf8)),
            byteOffset: 0, line: 1, symbolName: nil, symbolKind: nil,
            note: "window-\(index)", updatedAt: .now
        )
        #expect(controller.model.bookmarkModel.toggle(record) == .added)
    }
    #expect(first.model.bookmarkModel.records.count == 2)
    #expect(second.model.bookmarkModel.records.count == 2)
    #expect(try BookmarkStore(fileURL: root.appendingPathComponent("bookmarks.json")).load().count == 2)
    for controller in [first, second] {
        #expect(controller.model.exactCoordinator.trustRegistry === registry)
    }
    store.beginMaintenance()
    defer { store.endMaintenance() }
    for controller in [first, second] {
        let coordinator = controller.model.exactCoordinator
        try coordinator.prepare(projectURL: root, revision: nil, analysisProfile: AnalysisProfile(
            language: .rust, projectRoot: PathID(rawValue: 0), projectUnitName: ".",
            configFingerprint: "", environmentFingerprint: "", featureSelection: .defaultFeatures,
            featureNames: [], edition: nil, trustMode: .safe
        ), generation: 1)
        #expect(coordinator.readiness == .off("cache maintenance"))
        await coordinator.shutdownAndWait()
    }
}

@MainActor
@Test
func closedWindowIgnoresLateTrustSheetConfirmation() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LateTrustSheet-\(UUID().uuidString)")
    let suite = NSTemporaryDirectory() + "LateTrustSheet-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
    let project = root.appendingPathComponent("project")
    try appServicesMakeGitProject(at: project)
    let registry = TrustRegistry(fileURL: root.appendingPathComponent("trust.json"))
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in throw CocoaError(.featureUnsupported) },
        sandboxAvailable: { false },
        trustRegistry: registry,
        checkoutStore: CheckoutStore(parentURL: root.appendingPathComponent("cache"))
    )
    let recent = RecentProjectsStore(defaults: defaults)
    let model = AppModel(
        sessionURL: root.appendingPathComponent("session.json"),
        exactCoordinator: coordinator
    )
    let delegate = AppDelegate(
        startedAt: .now, model: model, recentProjectsStore: recent,
        sharedTrustRegistry: registry
    )
    delegate.launch(offscreen: true)
    let controller = try #require(delegate.projectWindows.first)
    let window = try #require(controller.window)
    defer { controller.close(); coordinator.shutdown() }
    delegate.enqueueOpenRequest(root: project)
    try #require(await appServicesEventually {
        if case .ready = model.projectState { return !delegate.isDrainingOpenRequests }
        return false
    })
    window.makeKeyAndOrderFront(nil)
    try #require(await appServicesEventually { delegate.projectCommandTarget() === controller })
    try #require(NSApplication.shared.sendAction(
        NSSelectorFromString("trustThisRepository:"), to: delegate, from: nil
    ))
    let sheet = try #require(window.attachedSheet)
    window.close()
    try #require(controller.isClosing)
    if sheet.sheetParent === window {
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    }
    try #require(await appServicesEventually {
        delegate.projectWindows.count == 0 && sheet.sheetParent == nil
    })
    await controller.teardownTask?.value
    await Task.yield()
    #expect(await registry.trustedRepositories().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("trust.json").path))
}

/// With the Auto theme the text of a window follows the system by itself; the surfaces under
/// it, painted on layers, have to follow too, or it is light on light.
@MainActor
@Test
func anAutoThemeRepaintsItsSurfacesWhenTheSystemSwitches() async throws {
    let app = NSApplication.shared
    let before = app.appearance
    defer { app.appearance = before }
    let light = try #require(NSAppearance(named: .aqua)), dark = try #require(NSAppearance(named: .darkAqua))
    app.appearance = light
    let delegate = AppDelegate(startedAt: .now)
    try #require(delegate.readerSettings.theme == .auto)
    let controller = MainWindowController(model: AppModel(), settings: delegate.readerSettings, offscreen: true)
    delegate.registerProjectWindow(controller)
    defer { controller.close() }
    let theme = ReaderTheme(settings: delegate.readerSettings)
    /// How many views are painted as a surface of the theme is in `appearance`.
    func painted(_ appearance: NSAppearance) throws -> Int {
        var surfaces: [CGColor] = []
        appearance.performAsCurrentDrawingAppearance {
            surfaces = [theme.backgroundColor, theme.chromeColor, theme.chromeHeaderColor, theme.chromeDividerColor].map(\.cgColor)
        }
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        // AppKit paints views of its own when it draws.
        return all(try #require(controller.window?.contentView)).count { view in
            !view.className.hasPrefix("_NS") && view.layer?.backgroundColor.map(surfaces.contains) == true
        }
    }
    let surfaces = try painted(light)
    #expect(try surfaces > 5 && painted(dark) == 0)
    for appearance in [dark, light, dark] {
        app.appearance = appearance
        #expect(await appServicesEventually { (try? painted(appearance)) == surfaces })
        #expect(try painted(appearance === dark ? light : dark) == 0)
    }
}
