import CodeInsightCore
import CodeInsightExact
import CodeInsightGit
import Foundation
import Testing

@testable import CodeInsightAppModel

// §8 acceptance coverage for the multi-window design: one process, several
// windows, shared persistence and Exact caches. Tests use isolated
// temporary stores — never the global singleton.

private func multiWindowBookmarkFileURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("MultiWindowSharing-\(UUID().uuidString)")
        .appendingPathComponent("bookmarks.json")
}

private func multiWindowRecord(
    id: UInt32,
    path: String,
    note: String = "",
    updatedAt: Date = Date(timeIntervalSince1970: 10)
) -> BookmarkRecord {
    BookmarkRecord(
        id: UUID(uuidString: String(
            format: "00000000-0000-4000-8000-%012x", id
        ))!,
        projectPath: "/tmp/project",
        snapshot: .worktree,
        path: path,
        contentID: ContentID.sha256(of: Data(path.utf8)),
        byteOffset: 0,
        line: 1,
        symbolName: nil,
        symbolKind: nil,
        note: note,
        updatedAt: updatedAt
    )
}

/// W10: two windows (BookmarkModels) over one shared store — interleaved
/// add/modify/delete never loses the other window's update.
@MainActor
@Test
func sharedBookmarkStoreInterleavesTwoWindowsWithoutLosingUpdates() throws {
    let fileURL = multiWindowBookmarkFileURL()
    defer {
        try? FileManager.default.removeItem(
            at: fileURL.deletingLastPathComponent()
        )
    }
    let shared = SharedBookmarkStore(fileURL: fileURL)
    let windowA = BookmarkModel(sharedStore: shared)
    let windowB = BookmarkModel(sharedStore: shared)

    let fromA = multiWindowRecord(id: 1, path: "src/a.rs")
    #expect(windowA.toggle(fromA) == .added)
    // B sees A's record without any reload.
    #expect(windowB.records == [fromA])

    // B adds its own record; A's record survives B's full-table commit.
    let fromB = multiWindowRecord(id: 2, path: "src/b.rs")
    #expect(windowB.toggle(fromB) == .added)
    #expect(windowA.records.count == 2)

    // A modifies its record; B's record survives.
    var modified = fromA
    modified = multiWindowRecord(id: 1, path: "src/a.rs", note: "note")
    #expect(windowA.update(modified) == true)
    #expect(windowB.records.first { $0.id == fromA.id }?.note == "note")
    #expect(windowB.records.contains { $0.id == fromB.id })

    // B deletes its record; A's modified record survives.
    #expect(windowB.delete(id: fromB.id) == true)
    #expect(windowA.records == [modified])

    // The global 32-record cap stays an application-wide cap.
    let filler = (0..<BookmarkStore.maximumRecordCount).map { index in
        multiWindowRecord(
            id: UInt32(100 + index),
            path: "src/filler-\(index).rs"
        )
    }
    for record in filler.dropLast() {
        #expect(windowA.toggle(record) == .added)
    }
    #expect(
        windowA.toggle(filler.last!) == .rejected,
        "the shared table enforces one global record cap"
    )
    #expect(
        windowB.records.count == BookmarkStore.maximumRecordCount
    )
    // Disk matches the latest shared table.
    #expect(try BookmarkStore(fileURL: fileURL).load().count
        == BookmarkStore.maximumRecordCount)
}

/// W10: a change from one window reaches the other window's observer.
@MainActor
@Test
func sharedBookmarkStoreNotifiesBothWindows() {
    let shared = SharedBookmarkStore()
    let windowA = BookmarkModel(sharedStore: shared)
    let windowB = BookmarkModel(sharedStore: shared)
    var notifiedA = 0
    var notifiedB = 0
    windowA.onSharedRecordsChanged = { notifiedA += 1 }
    windowB.onSharedRecordsChanged = { notifiedB += 1 }

    _ = windowA.toggle(multiWindowRecord(id: 1, path: "src/a.rs"))

    #expect(notifiedA >= 1)
    #expect(notifiedB >= 1)
    #expect(windowB.records.count == 1)
}

/// W11: a failed write keeps the newest shared table dirty; another
/// window's later modification retries from that table, and the final
/// successful write contains both windows' updates.
@MainActor
@Test
func sharedBookmarkStoreRetainsDirtyTableForRetryAcrossWindows() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("MultiWindowSharing-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let blockedFile = directory.appendingPathComponent("bookmarks.json")
    // A plain file where a directory is expected: every write fails with
    // writeFailed while the in-memory table stays authoritative.
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    let blockedURL = blockedFile.appendingPathComponent("bookmarks.json")

    let shared = SharedBookmarkStore(fileURL: blockedURL)
    try Data().write(to: blockedFile)
    let windowA = BookmarkModel(sharedStore: shared)
    let windowB = BookmarkModel(sharedStore: shared)

    let fromA = multiWindowRecord(id: 1, path: "src/a.rs")
    #expect(windowA.toggle(fromA) == .added)
    #expect(windowA.isDirty)
    #expect(windowA.storageError == .writeFailed)

    // B's edit commits from the dirty table, not from stale disk.
    let fromB = multiWindowRecord(id: 2, path: "src/b.rs")
    #expect(windowB.toggle(fromB) == .added)
    #expect(windowB.isDirty)
    #expect(windowB.records.count == 2)

    // Repair the storage location: the ORIGINAL dirty store retries on
    // its original path, its dirty/error state clears, and both windows
    // observe the successful retry (review W11 correction).
    try FileManager.default.removeItem(at: blockedFile)
    var notifiedA = 0
    var notifiedB = 0
    windowA.onSharedRecordsChanged = { notifiedA += 1 }
    windowB.onSharedRecordsChanged = { notifiedB += 1 }
    let fromB2 = multiWindowRecord(id: 3, path: "src/b2.rs")
    #expect(windowB.toggle(fromB2) == .added)
    #expect(shared.isDirty == false)
    #expect(shared.storageError == nil)
    #expect(windowA.isDirty == false)
    #expect(notifiedA >= 1 && notifiedB >= 1)
    // The final disk state contains both windows' updates, retried from
    // the dirty table — including the post-repair edit. The store's own
    // path (inside the repaired directory) is the read-back target.
    let loaded = try BookmarkStore(fileURL: blockedURL).load()
    #expect(loaded.count == 3)
    #expect(
        Set(loaded.map(\.path))
            == ["src/a.rs", "src/b.rs", "src/b2.rs"]
    )
}

/// W12: one TrustRegistry shared by two coordinators — grants and revokes
/// are visible to both windows' coordinators.
@MainActor
@Test
func sharedTrustRegistryServesTwoCoordinators() async throws {
    let trustFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("MultiWindowTrust-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: trustFile) }
    let registry = TrustRegistry(fileURL: trustFile)
    let projectA = URL(fileURLWithPath: "/tmp/window-a", isDirectory: true)
    let projectB = URL(fileURLWithPath: "/tmp/window-b", isDirectory: true)

    let windowA = ExactCoordinator(
        providerFactory: { _, _ in throw CocoaError(.featureUnsupported) },
        sandboxAvailable: { false },
        trustRegistry: registry
    )
    let windowB = ExactCoordinator(
        providerFactory: { _, _ in throw CocoaError(.featureUnsupported) },
        sandboxAvailable: { false },
        trustRegistry: registry
    )
    defer {
        windowA.shutdown()
        windowB.shutdown()
    }

    try await windowA.grantTrust(projectA)
    // B's coordinator observes the grant through the same registry.
    await windowB.refreshTrust()
    #expect(windowB.trustedRepositories.map(\.path) == [projectA.path])
    #expect(windowB.isTrusted(projectA))

    try await windowB.revokeTrust(projectA)
    await windowA.refreshTrust()
    #expect(windowA.trustedRepositories.isEmpty)
    #expect(!windowA.isTrusted(projectA))
    #expect(await registry.query(projectA) == nil)
    _ = projectB
}

/// §7.1: explicit project teardown cancels the model's work, resets the
/// project state, and leaves Exact off.
@MainActor
@Test
func appModelCloseProjectResetsStateAndStopsExact() async throws {
    let fixture = try MultiWindowAppFixture()
    defer { fixture.remove() }
    let model = fixture.model

    try model.openProject(root: fixture.root)
    #expect(await testWaitUntil("ready") {
        if case .ready = model.projectState { return true }
        return false
    })
    #expect(model.exactCoordinator.readiness != .off("no project"))

    await model.closeProject()

    if case .empty = model.projectState {
        #expect(true)
    } else {
        Issue.record("project state should be empty after closeProject")
    }
    #expect(model.projectRoot == nil)
    #expect(model.tabStrip.tabs.isEmpty)
    #expect(model.navigationHistory.records.isEmpty)
    #expect(model.fileTree == nil)
    #expect(
        model.exactCoordinator.readiness
            == .off("application terminating")
            || model.exactCoordinator.readiness == .off("no project")
    )
    // Idempotent.
    await model.closeProject()
}

/// §7.1/§8.3: shutdownAndWait waits for the closed session and then
/// deletes the window's checkout directory.
@MainActor
@Test
func coordinatorShutdownAndWaitDeletesItsCheckoutDirectory() async throws {
    let root = try multiWindowGitFixture(files: [
        "src/lib.rs": "pub fn target() {}\n",
        "src/main.rs": "fn main() {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CheckoutStore(
        parentURL: root.appendingPathComponent("cache")
    )
    let providerState = ExactProviderState()
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in ExactTestProvider(state: providerState) },
        snapshotFactory: { root, revision in
            try CommitSnapshot(
                repositoryURL: root,
                revision: revision ?? "HEAD"
            )
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        ),
        checkoutStore: store
    )

    try coordinator.prepare(
        projectURL: root,
        revision: "HEAD",
        analysisProfile: exactAnalysisProfile(),
        generation: 1
    )
    #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })
    #expect(store.liveDirectoryCount == 1)
    let directory = try #require(store.liveDirectories().first)
    #expect(FileManager.default.fileExists(
        atPath: directory.appendingPathComponent("src/lib.rs").path
    ))

    await coordinator.shutdownAndWait()

    #expect(store.liveDirectoryCount == 0)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
}

/// Review F4: prepares for a project under trust revocation are refused
/// at entry; after the revocation finishes they run again.
@MainActor
@Test
func suspendedPrepareIsRefusedUntilTheSuspensionLifts() async throws {
    let fixture = try MultiWindowAppFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in ExactTestProvider(state: state) },
        snapshotFactory: { root, _ in
            try WorktreeSnapshot(repositoryURL: root)
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: fixture.root.appendingPathComponent("trust2.json")
        )
    )
    defer { coordinator.shutdown() }

    // The revoke guard: while suspended, prepare is refused outright.
    coordinator.suspendPrepares(for: fixture.root)
    #expect(coordinator.prepareIsSuspended(for: fixture.root))
    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        generation: 1
    )
    #expect(coordinator.readiness == .off("trust revoking"))
    #expect(state.prepareCount == 0, "no provider may start while suspended")
    // A refused prepare must not lift the in-flight revocation guard.
    #expect(coordinator.prepareIsSuspended(for: fixture.root))

    coordinator.resumePrepares(for: fixture.root)
    #expect(!coordinator.prepareIsSuspended(for: fixture.root))
    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        generation: 2
    )
    #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })
    #expect(state.prepareCount == 1)

    // revokeTrust leaves no suspension behind (defer-cleaned).
    try await coordinator.revokeTrust(fixture.root)
    #expect(!coordinator.prepareIsSuspended(for: fixture.root))
}

/// Review F8: maintenance mode halts prepares on every coordinator
/// sharing the checkout store and lifts afterwards.
@MainActor
@Test
func cacheMaintenanceHaltsPreparesAcrossSharedCoordinators() async throws {
    let fixture = try MultiWindowAppFixture()
    defer { fixture.remove() }
    let sharedCacheRoot = fixture.root.appendingPathComponent("shared-cache")
    let store = CheckoutStore(parentURL: sharedCacheRoot)
    let state = ExactProviderState()
    func makeCoordinator() -> ExactCoordinator {
        ExactCoordinator(
            providerFactory: { _, _ in ExactTestProvider(state: state) },
            snapshotFactory: { root, _ in
                try WorktreeSnapshot(repositoryURL: root)
            },
            sandboxAvailable: { true },
            trustRegistry: TrustRegistry(
                fileURL: fixture.root.appendingPathComponent("trust3.json")
            ),
            checkoutStore: store
        )
    }
    let windowA = makeCoordinator()
    let windowB = makeCoordinator()
    defer {
        windowA.shutdown()
        windowB.shutdown()
    }

    store.beginMaintenance()
    #expect(store.isUnderMaintenance)
    for (index, coordinator) in [windowA, windowB].enumerated() {
        try coordinator.prepare(
            projectURL: fixture.root,
            revision: nil,
            generation: UInt64(index + 1)
        )
    }
    #expect(windowA.readiness == .off("cache maintenance"))
    #expect(windowB.readiness == .off("cache maintenance"))
    #expect(state.prepareCount == 0, "no provider may start during maintenance")

    store.endMaintenance()
    #expect(!store.isUnderMaintenance)
    try windowA.prepare(projectURL: fixture.root, revision: nil, generation: 3)
    #expect(await testWaitUntil("ready") { windowA.readiness == .ready })
    #expect(state.prepareCount == 1)
}

/// W12: the real model revoke entry suspends prepares while provider close
/// is blocked, then restarts Safe analysis for the feature generation now shown.
@MainActor
@Test
func revocationBlocksNewProvidersAndRestartsCurrentGenerationSafely() async throws {
    let root = try multiWindowGitFixture(files: ["src/lib.rs": "pub fn target() {}\n"])
    defer { try? FileManager.default.removeItem(at: root) }
    let state = ExactProviderState()
    let closeGate = MultiWindowProviderGate()
    defer { closeGate.release() }
    let registry = TrustRegistry(fileURL: root.appendingPathComponent("trust.json"))
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            MultiWindowGatedProvider(state: state, closeGate: closeGate)
        },
        sandboxAvailable: { true },
        trustRegistry: registry
    )
    let model = AppModel(exactCoordinator: coordinator)
    try await coordinator.grantTrust(root)
    try model.openProject(root: root)
    try #require(await testWaitUntil("trusted provider ready") {
        coordinator.readiness == .ready && model.snapshotPhase == .fullReady
    })
    #expect(state.trustModes == ["trusted"])
    let previousGeneration = model.generation
    var revokeFinished = false
    let revoke = Task {
        try await model.revokeRepositoryTrust(root)
        revokeFinished = true
    }
    try #require(await testWaitUntil("provider close entered") { closeGate.entered })
    #expect(coordinator.prepareIsSuspended(for: root))
    #expect(!revokeFinished)
    #expect(await registry.query(root) == nil, "the registry is written before the server exits")
    model.switchFeatureSelection(.allFeatures)
    #expect(model.generation > previousGeneration)
    #expect(coordinator.readiness == .off("trust revoking"))
    #expect(state.prepareCount == 1, "no new provider started while close was blocked")
    closeGate.release()
    try #require(await testWaitUntil("revoke finished") { revokeFinished })
    try await revoke.value
    try #require(await testWaitUntil("Safe provider for current generation ready") {
        coordinator.readiness == .ready
    })
    #expect(await registry.query(root) == nil)
    #expect(!coordinator.prepareIsSuspended(for: root))
    #expect(state.trustModes == ["trusted", "safe"])
    #expect(state.featureSelections == [.defaultFeatures, .allFeatures])
    #expect(state.closedSessions == [1])
    let currentResult = await coordinator.definition(
        file: "src/lib.rs", byteOffset: 0, generation: model.generation
    )
    if case .completed = currentResult {
        #expect(state.definitionCount >= 1)
    } else {
        Issue.record("the Safe session must serve the current generation")
    }
    let staleResult = await coordinator.definition(
        file: "src/lib.rs", byteOffset: 0, generation: previousGeneration
    )
    #expect(staleResult == nil)
    await model.closeProject()
}

/// A window that opens the project while a revoke still waits for the old
/// server reads the repository as untrusted.
@MainActor
@Test
func windowOpenedDuringRevocationStartsSafe() async throws {
    let root = try multiWindowGitFixture(files: ["src/lib.rs": "pub fn target() {}\n"])
    defer { try? FileManager.default.removeItem(at: root) }
    let closeGate = MultiWindowProviderGate()
    defer { closeGate.release() }
    let registry = TrustRegistry(fileURL: root.appendingPathComponent("trust.json"))
    let states = [ExactProviderState(), ExactProviderState()]
    let coordinators = states.enumerated().map { index, state in
        ExactCoordinator(
            providerFactory: { _, _ in
                MultiWindowGatedProvider(state: state, closeGate: index == 0 ? closeGate : nil)
            },
            sandboxAvailable: { true },
            trustRegistry: registry
        )
    }
    try await coordinators[0].grantTrust(root)
    coordinators[0].prepare(projectURL: root, revision: nil, generation: 1)
    try #require(await testWaitUntil("trusted provider ready") { coordinators[0].readiness == .ready })
    #expect(states[0].trustModes == ["trusted"])

    let revoke = Task { try await coordinators[0].revokeTrust(root) }
    try #require(await testWaitUntil("provider close entered") { closeGate.entered })
    coordinators[1].prepare(projectURL: root, revision: nil, generation: 1)
    try #require(await testWaitUntil("second window ready") { coordinators[1].readiness == .ready })
    #expect(states[1].trustModes == ["safe"])

    closeGate.release()
    try await revoke.value
    for coordinator in coordinators { await coordinator.shutdownAndWait() }
}

/// Two registries on one file stand for two Cairn processes: a revoke in the
/// other one stops a trusted server here, and leaves a safe one running.
@MainActor
@Test(arguments: [false, true])
func anotherProcessesRevokeStopsTrustedWork(whilePreparing: Bool) async throws {
    let root = try multiWindowGitFixture(files: ["src/lib.rs": "pub fn target() {}\n"])
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = MultiWindowProviderGate()
    defer { gate.release() }
    let trustFile = root.appendingPathComponent("trust.json")
    let otherProcess = TrustRegistry(fileURL: trustFile)
    try await otherProcess.grant(root, mode: .trusted)
    let state = ExactProviderState()
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            MultiWindowGatedProvider(state: state, prepareGate: whilePreparing ? gate : nil)
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(fileURL: trustFile)
    )
    coordinator.prepare(projectURL: root, revision: nil, generation: 1)
    if whilePreparing {
        try #require(await testWaitUntil("provider prepare entered") { gate.entered })
    } else {
        try #require(await testWaitUntil("trusted provider ready") { coordinator.readiness == .ready })
    }
    #expect(await coordinator.stopRevokedWork() == false, "granted trust stops nothing")

    try await otherProcess.revoke(root)
    let stop = Task { await coordinator.stopRevokedWork() }
    if whilePreparing {
        try #require(await testWaitUntil("stop started") { coordinator.prepareIsSuspended(for: root) })
        gate.release()
    }
    #expect(await stop.value)
    #expect(state.trustModes == ["trusted"])
    #expect(state.closedSessions == [1])

    coordinator.prepare(projectURL: root, revision: nil, generation: 1)
    try #require(await testWaitUntil("safe provider ready") { coordinator.readiness == .ready })
    #expect(state.trustModes == ["trusted", "safe"])
    #expect(await coordinator.stopRevokedWork() == false, "safe work keeps running")
    #expect(coordinator.readiness == .ready)
    #expect(state.closedSessions == [1])
    await coordinator.shutdownAndWait()
}

/// A trusted prepare that another project's prepare replaced is still stopped.
@MainActor
@Test
func anotherProcessesRevokeStopsAReplacedTrustedPrepare() async throws {
    let roots = try (0..<2).map { _ in
        try multiWindowGitFixture(files: ["src/lib.rs": "pub fn target() {}\n"])
    }
    defer { for root in roots { try? FileManager.default.removeItem(at: root) } }
    let gate = MultiWindowProviderGate()
    defer { gate.release() }
    let trustFile = roots[0].appendingPathComponent("trust.json")
    let otherProcess = TrustRegistry(fileURL: trustFile)
    try await otherProcess.grant(roots[0], mode: .trusted)
    let state = ExactProviderState()
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in MultiWindowGatedProvider(state: state, prepareGate: gate) },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(fileURL: trustFile)
    )
    coordinator.prepare(projectURL: roots[0], revision: nil, generation: 1)
    try #require(await testWaitUntil("provider prepare entered") { gate.entered })
    coordinator.prepare(projectURL: roots[1], revision: nil, generation: 2)

    try await otherProcess.revoke(roots[0])
    let stop = Task { await coordinator.stopRevokedWork() }
    try #require(await testWaitUntil("stop started") { coordinator.prepareIsSuspended(for: roots[0]) })
    gate.release()
    #expect(await stop.value)
    #expect(state.closedSessions.contains(1))
    try #require(await testWaitUntil("second project ready") { coordinator.readiness == .ready })
    #expect(state.trustModes == ["trusted", "safe"])
    #expect(state.closedSessions == [1])
    await coordinator.shutdownAndWait()
}

/// W07: closing while prepare is in provider code waits for its late
/// session to close before releasing the commit directory reference.
@MainActor
@Test
func shutdownWaitsForLatePrepareToCloseAndReleaseItsDirectory() async throws {
    let root = try multiWindowGitFixture(files: ["src/lib.rs": "pub fn target() {}\n"])
    defer { try? FileManager.default.removeItem(at: root) }
    let state = ExactProviderState()
    let prepareGate = MultiWindowProviderGate()
    let closeGate = MultiWindowProviderGate()
    defer { prepareGate.release(); closeGate.release() }
    let store = CheckoutStore(parentURL: root.appendingPathComponent("cache"))
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            MultiWindowGatedProvider(state: state, prepareGate: prepareGate, closeGate: closeGate)
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(fileURL: root.appendingPathComponent("trust.json")),
        checkoutStore: store
    )
    coordinator.prepare(projectURL: root, revision: "HEAD", generation: 1)
    try #require(await testWaitUntil("provider prepare entered") { prepareGate.entered })
    #expect(store.liveDirectoryCount == 1)
    var shutdownFinished = false
    let shutdown = Task {
        await coordinator.shutdownAndWait()
        shutdownFinished = true
    }
    try #require(await testWaitUntil("shutdown started") {
        coordinator.readiness == .off("application terminating")
    })
    #expect(!shutdownFinished)
    prepareGate.release()
    try #require(await testWaitUntil("late session close entered") { closeGate.entered })
    #expect(!shutdownFinished, "shutdown must await the late session close")
    #expect(store.liveDirectoryCount == 1)
    #expect(state.closedSessions.isEmpty)
    closeGate.release()
    try #require(await testWaitUntil("shutdown finished") { shutdownFinished })
    await shutdown.value
    #expect(state.closedSessions == [1])
    #expect(store.liveDirectoryCount == 0)
    #expect(coordinator.readiness == .off("application terminating"))
    try store.removeAll()
}

/// W15 coordinator/cache contract: both windows hold a checkout of the same
/// commit; maintenance blocks prepares while close is held, then clear and
/// subsequent prepares succeed. The AppDelegate entry is exercised by UI.
@MainActor
@Test
func sharedCacheClearWaitsForBothProvidersAndAllowsRestartAfterMaintenance() async throws {
    let root = try multiWindowGitFixture(files: ["src/lib.rs": "pub fn target() {}\n"])
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CheckoutStore(parentURL: root.appendingPathComponent("cache"))
    let states = [ExactProviderState(), ExactProviderState()]
    let gates = [MultiWindowProviderGate(), MultiWindowProviderGate()]
    defer { gates.forEach { $0.release() } }
    let coordinators = zip(states, gates).map { state, gate in
        ExactCoordinator(
            providerFactory: { _, _ in MultiWindowGatedProvider(state: state, closeGate: gate) },
            sandboxAvailable: { true },
            trustRegistry: TrustRegistry(fileURL: root.appendingPathComponent("trust.json")),
            checkoutStore: store
        )
    }
    for coordinator in coordinators {
        coordinator.prepare(projectURL: root, revision: "HEAD", generation: 1)
    }
    try #require(await testWaitUntil("both providers ready") {
        coordinators.allSatisfy { $0.readiness == .ready }
    })
    #expect(store.liveDirectoryCount == 2)
    store.beginMaintenance()
    defer { store.endMaintenance() }
    var stopped = [false, false]
    let stopTasks = coordinators.enumerated().map { index, coordinator in
        Task {
            await coordinator.stopAllWorkForCacheClear()
            stopped[index] = true
        }
    }
    try #require(await testWaitUntil("both provider closes entered") {
        gates.allSatisfy(\.entered)
    })
    for coordinator in coordinators {
        coordinator.prepare(projectURL: root, revision: "HEAD", generation: 2)
        #expect(coordinator.readiness == .off("cache maintenance"))
    }
    #expect(states.allSatisfy { $0.prepareCount == 1 })
    #expect(stopped == [false, false])
    #expect(throws: (any Error).self) { try store.removeAll() }
    gates[0].release()
    try #require(await testWaitUntil("first provider stopped") { stopped[0] })
    #expect(!stopped[1])
    #expect(store.liveDirectoryCount == 1)
    #expect(throws: (any Error).self) { try store.removeAll() }
    gates[1].release()
    try #require(await testWaitUntil("both providers stopped") { stopped.allSatisfy { $0 } })
    for task in stopTasks { await task.value }
    #expect(store.liveDirectoryCount == 0)
    try await coordinators[0].clearCheckouts()
    #expect(!FileManager.default.fileExists(atPath: store.parentURL.path))
    store.endMaintenance()
    for coordinator in coordinators {
        coordinator.prepare(projectURL: root, revision: "HEAD", generation: 3)
    }
    try #require(await testWaitUntil("both providers restarted") {
        coordinators.allSatisfy { $0.readiness == .ready }
    })
    #expect(states.allSatisfy { $0.prepareCount == 2 })
    #expect(store.liveDirectoryCount == 2)
    for coordinator in coordinators { await coordinator.shutdownAndWait() }
    #expect(store.liveDirectoryCount == 0)
}

// Synchronous provider calls need a condition rather than an actor gate.
// Every wait has a deadline so a failed assertion cannot strand a worker.
private final class MultiWindowProviderGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var didEnter = false
    private var released = false
    var entered: Bool {
        condition.lock()
        defer { condition.unlock() }
        return didEnter
    }
    func wait() {
        condition.lock()
        defer { condition.unlock() }
        didEnter = true
        let deadline = Date().addingTimeInterval(15)
        while !released {
            guard condition.wait(until: deadline) else {
                Issue.record("provider gate timed out before release")
                return
            }
        }
    }
    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private final class MultiWindowGatedProvider: ExactProvider, @unchecked Sendable {
    let capabilities: ExactCapabilities = [.definition]
    let language: LanguageID = .rust
    let toolVersion = "gated-test-1"
    let state: ExactProviderState
    let prepareGate: MultiWindowProviderGate?
    let closeGate: MultiWindowProviderGate?
    init(state: ExactProviderState, prepareGate: MultiWindowProviderGate? = nil,
         closeGate: MultiWindowProviderGate? = nil) {
        self.state = state
        self.prepareGate = prepareGate
        self.closeGate = closeGate
    }
    func prepare(snapshot: any Snapshot, profile: ExactProfileKey,
                 trustMode: TrustMode) throws -> any ExactSession {
        prepareGate?.wait()
        let session = try ExactTestProvider(state: state).prepare(
            snapshot: snapshot, profile: profile, trustMode: trustMode
        )
        return MultiWindowGatedSession(base: session, closeGate: closeGate)
    }
}

private final class MultiWindowGatedSession: ExactSession, @unchecked Sendable {
    let base: any ExactSession
    let closeGate: MultiWindowProviderGate?
    var negotiatedCapabilities: ExactCapabilities { base.negotiatedCapabilities }
    var readiness: ExactReadiness { base.readiness }
    var attribution: ExactAttribution { base.attribution }
    init(base: any ExactSession, closeGate: MultiWindowProviderGate?) {
        self.base = base
        self.closeGate = closeGate
    }
    func definition(file: String, byteOffset: Int) throws -> ExactDefinitionQueryResult {
        try base.definition(file: file, byteOffset: byteOffset)
    }
    func implementations(file: String, byteOffset: Int) throws -> [ExactLocation]? { nil }
    func references(file: String, byteOffset: Int, includeDeclaration: Bool) throws -> [ExactLocation]? { nil }
    func prepareCallHierarchy(file: String, byteOffset: Int) throws -> [ExactCallHierarchyItem]? { nil }
    func incomingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func outgoingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func cancel() { base.cancel() }
    func close() {
        closeGate?.wait()
        base.close()
    }
}

// MARK: - Fixtures

private func multiWindowTemporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("MultiWindowSharing-\(UUID().uuidString)")
}

private func multiWindowGitFixture(files: [String: String]) throws -> URL {
    _ = isolatedIndexCacheRoot
    var files = files
    // ExactProfileKey requires a Cargo manifest for Rust projects.
    files["Cargo.toml"] = files["Cargo.toml"]
        ?? "[package]\nname='multi-window-test'\nversion='0.1.0'\n"
    let root = multiWindowTemporaryDirectory()
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true
    )
    for (path, contents) in files {
        let fileURL = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: fileURL)
    }
    try multiWindowGit(root, "init", "-q")
    try multiWindowGit(root, "config", "user.name", "CodeInsight Tests")
    try multiWindowGit(
        root, "config", "user.email", "tests@codeinsight.invalid"
    )
    try multiWindowGit(root, "add", "-A")
    try multiWindowGit(root, "commit", "-q", "-m", "fixture")
    return root
}

private func multiWindowGit(_ root: URL, _ arguments: String...) throws {
    let process = Process()
    process.currentDirectoryURL = root
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.environment = hermeticGitEnvironment
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(
            domain: "MultiWindowGit", code: Int(process.terminationStatus)
        )
    }
}

private func exactAnalysisProfile() -> AnalysisProfile {
    AnalysisProfile(
        language: .rust,
        projectRoot: PathID(rawValue: 0),
        projectUnitName: "exact-test",
        configFingerprint: "analysis-config",
        environmentFingerprint: "analysis-environment",
        featureSelection: .defaultFeatures,
        featureNames: [],
        edition: nil,
        trustMode: .safe
    )
}

@MainActor
private struct MultiWindowAppFixture {
    let root: URL
    let model: AppModel

    init() throws {
        root = try multiWindowGitFixture(files: [
            "main.rs": "fn main() {}\n",
        ])
        model = AppModel(
            sessionURL: root.appendingPathComponent("session.json"),
            indexService: SessionRestoreIndexService()
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}
