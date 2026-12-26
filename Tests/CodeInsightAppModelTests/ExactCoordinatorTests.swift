import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import Dispatch
import Foundation
import Observation
import Testing
@testable import CodeInsightAppModel

@MainActor
@Test
func exactCoordinatorAttributionObservationTracksPrepareAndInvalidate()
    async throws
{
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let prepareGate = DispatchSemaphore(value: 0)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in ExactTestProvider(state: state) },
        snapshotFactory: { _, _ in
            prepareGate.wait()
            return ExactTestSnapshot(files: fixture.files)
        },
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.trustMode == .safe") { coordinator.trustMode == .safe })

    await confirmation("prepare publishes attribution") { observed in
        withObservationTracking {
            _ = coordinator.attribution
        } onChange: {
            observed()
        }
        prepareGate.signal()
        #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    }
    #expect(coordinator.attribution != nil)

    await confirmation("invalidate clears attribution") { observed in
        withObservationTracking {
            _ = coordinator.attribution
        } onChange: {
            observed()
        }
        coordinator.invalidate(generation: 2)
    }
    #expect(coordinator.attribution == nil)
}

/// The status bar must not say ready while a cold-started server loads,
/// yet requests keep going to it as before.
@MainActor
@Test
func exactCoordinatorReportsPreparingUntilALoadingServerIsReady() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState(startsLoading: true)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in ExactTestProvider(state: state) },
        snapshotFactory: { _, _ in ExactTestSnapshot(files: fixture.files) },
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("session activated") { coordinator.attribution != nil })
    #expect(coordinator.readiness == .preparing)
    #expect(coordinator.acceptsRequests)

    state.finishLoading()
    #expect(await testWaitUntil("coordinator.readiness == .ready") {
        coordinator.readiness == .ready
    })
}

@MainActor
@Test
func exactCoordinatorNestedProfileRootMapsProviderRootAndRejectsOutsideProfile()
    async throws
{
    let root = try exactTemporaryProject([
        "tools/ts/package.json": "{}\n",
        "tools/ts/tsconfig.json": "{ \"compilerOptions\": {} }\n",
        "tools/ts/main.ts": "export function target(): void {}\n",
        "tools/ts/other.ts": "export function other(): void {}\n",
        "outside.ts": "export function forbidden(): void {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }

    let profilePrefix = "tools/ts"
    let state = ExactProviderState { _, file, _ in
        switch file {
        case "main.ts":
            ExactLocation(
                file: "main.ts",
                byteOffset: 0,
                line: 1,
                column: 1
            )
        case "other.ts":
            ExactLocation(
                file: "other.ts",
                byteOffset: 0,
                line: 1,
                column: 1
            )
        case "external.ts":
            ExactLocation(
                file: "/tmp/real-external/defs.ts",
                byteOffset: 0,
                line: 1,
                column: 1
            )
        case "absOutside.ts":
            ExactLocation(
                file: root.appendingPathComponent("outside.ts").path,
                byteOffset: 0,
                line: 1,
                column: 1
            )
        default:
            nil
        }
    }
    let providerRootBox = ExactVersionBox("")
    let snapshot = ExactTestSnapshot(files: [
        "tools/ts/package.json": "{}\n",
        "tools/ts/tsconfig.json": "{ \"compilerOptions\": {} }\n",
        "tools/ts/main.ts": "export function target(): void {}\n",
        "tools/ts/other.ts": "export function other(): void {}\n",
        "outside.ts": "export function forbidden(): void {}\n",
    ], configurationPaths: ["tools/ts/package.json", "tools/ts/tsconfig.json"])
    let expectedProfile = try ExactProfileKey(
        snapshot: snapshot,
        language: .typescript,
        pathPrefix: profilePrefix
    )
    let coordinator = ExactCoordinator(
        providerFactory: { projectURL, language in
            providerRootBox.value = projectURL.path
            return ExactTestProvider(language: language, state: state)
        },
        snapshotFactory: { _, _ in snapshot },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        )
    )

    try coordinator.prepare(
        projectURL: root,
        revision: nil,
        analysisProfile: exactTypeScriptProfile(
            language: .typescript,
            projectUnitName: profilePrefix,
            configFingerprint: expectedProfile.configFingerprint,
            environmentFingerprint: expectedProfile.environmentFingerprint
        ),
        profileRoot: profilePrefix,
        generation: 1
    )

    #expect(await testWaitUntil("nested profile ready") {
        coordinator.readiness == .ready
    })
    #expect(URL(fileURLWithPath: providerRootBox.value).lastPathComponent == "ts")
    #expect(state.prepareCount == 1)
    let provided = try #require(state.latestPrepareSnapshot)
    #expect(Set(provided.listFiles().map { $0.path }) == Set([
        "package.json",
        "tsconfig.json",
        "main.ts",
        "other.ts",
    ]))
    #expect(provided.configurationPaths == ["package.json", "tsconfig.json"])
    #expect((try? provided.readBytes(path: "main.ts")) != nil)
    #expect((try? provided.readBytes(path: "outside.ts")) == nil)

    let inProfile = await coordinator.definition(
        file: "tools/ts/main.ts",
        byteOffset: 0,
        generation: 1
    )
    #expect(exactCompletedEntry(inProfile)?.location.file == "tools/ts/main.ts")
    #expect(state.filesRequested == ["main.ts"])

    guard case .completed(let absoluteEntries) = await coordinator.definition(
        file: "tools/ts/external.ts",
        byteOffset: 0,
        generation: 1
    ) else {
        Issue.record("provider external dependency should preserve location")
        return
    }
    #expect(absoluteEntries.count == 1)
    #expect(absoluteEntries[0].location.file == "/tmp/real-external/defs.ts")

    let outsideResult = await coordinator.definition(
        file: "tools/ts/absOutside.ts",
        byteOffset: 0,
        generation: 1
    )
    guard case .completed(let outsideEntries) = outsideResult else {
        Issue.record("absolute outside-profile query should complete empty")
        return
    }
    #expect(outsideEntries.isEmpty)
    #expect(state.filesRequested == ["main.ts", "external.ts", "absOutside.ts"])
}

@MainActor
@Test
func exactCoordinatorRejectsInvalidProfileRootBeforeInvalidate() throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }

    let state = ExactProviderState()
    let providerCalls = ExactVersionBox("not called")
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            providerCalls.value = "called"
            return ExactTestProvider(state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: fixture.files).make,
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    let originalReadiness = coordinator.readiness
    #expect(throws: ExactError.self) {
        try coordinator.prepare(
            projectURL: fixture.root,
            revision: nil,
            analysisProfile: exactAnalysisProfile(
                language: .typescript,
                projectUnitName: "tools/ts",
                configFingerprint: "x",
                environmentFingerprint: ""
            ),
            profileRoot: "../outside",
            generation: 1
        )
    }
    #expect(coordinator.readiness == originalReadiness)
    #expect(providerCalls.value == "not called")
    #expect(state.prepareCount == 0)
}

@MainActor
@Test
func exactCoordinatorPreparesNestedProfilesAcrossLanguageNavigation() async throws {
    let root = try exactTemporaryProject([
        "crates/r/Cargo.toml": "[package]\nname = \"r\"\n",
        "crates/r/src/lib.rs": "pub fn f() {}\n",
        "pyproject.toml": "[project]\nname = \"p\"\n",
        "lib.py": "def f():\n    pass\n",
        "tools/ts/package.json": "{}\n",
        "tools/ts/tsconfig.json": "{}\n",
        "tools/ts/src/lib.ts": "export function f() {}\n",
    ])
    try FileManager.default.removeItem(at: root.appendingPathComponent("Cargo.toml"))
    try exactGit(root, "init", "-q")
    try exactGit(root, "config", "user.name", "CodeInsight Tests")
    try exactGit(root, "config", "user.email", "tests@codeinsight.invalid")
    try exactGit(root, "add", "-A")
    try exactGit(root, "commit", "-q", "-m", "fixture")
    let indexService = ProjectIndexService()
    defer {
        indexService.flushPersistentIndexCache()
        try? FileManager.default.removeItem(at: root)
    }

    let state = ExactProviderState()
    let model = AppModel(
        indexService: indexService,
        exactCoordinator: ExactCoordinator(
            providerFactory: { projectURL, language in
                state.recordPrepare(language: language, root: projectURL)
                return ExactTestProvider(
                    language: language,
                    state: state
                )
            },
            sandboxAvailable: { true },
            trustRegistry: TrustRegistry(
                fileURL: root.appendingPathComponent("trust.json")
            )
        )
    )
    await model.openProject(root: root).value
    #expect(await testWaitUntil("initial exact prepare count=1") {
        state.prepareCount == 1
    })
    #expect(model.querySessions.map {
        $0.0.paths.resolve($0.0.analysisProfile.projectRoot)
    } == ["crates/r", ".", "tools/ts"])

    model.navigate(to: root.appendingPathComponent("crates/r/src/lib.rs"))
    try await Task.sleep(for: .milliseconds(50))
    #expect(state.prepareCount == 1)
    #expect(state.prepareRoots.last?.lastPathComponent == "r")
    #expect(state.prepareLanguages == [.rust])

    model.navigate(to: root.appendingPathComponent("lib.py"))
    #expect(await testWaitUntil("python exact prepare count=2") {
        state.prepareCount == 2
    })
    #expect(state.prepareLanguages.last == .python)
    #expect(state.prepareRoots.last?.path == root.path)
    #expect(state.closedSessions.contains(1))

    model.navigate(to: root.appendingPathComponent("tools/ts/src/lib.ts"))
    #expect(await testWaitUntil("ts exact prepare count=3") {
        state.prepareCount == 3
    })
    #expect(state.prepareRoots.last?.path == root.appendingPathComponent("tools/ts").path)

    model.navigate(to: root.appendingPathComponent("crates/r/src/lib.rs"))
    #expect(await testWaitUntil("rust exact prepare count=4") {
        state.prepareCount == 4
    })
    #expect(state.prepareLanguages == [.rust, .python, .typescript, .rust])
    #expect(state.closedSessions.count == 3)
}

@MainActor
@Test
func exactCoordinatorPreparesSecondRustUnitRootWhenNavigatingBetweenCrates() async throws {
    let root = try exactTemporaryProject([
        "crates/a/Cargo.toml": "[package]\nname = \"a\"\n",
        "crates/a/src/lib.rs": "pub fn a() {}\n",
        "crates/b/Cargo.toml": "[package]\nname = \"b\"\n",
        "crates/b/src/lib.rs": "pub fn b() {}\n",
    ])
    try FileManager.default.removeItem(at: root.appendingPathComponent("Cargo.toml"))
    try exactGit(root, "init", "-q")
    try exactGit(root, "config", "user.name", "CodeInsight Tests")
    try exactGit(root, "config", "user.email", "tests@codeinsight.invalid")
    try exactGit(root, "add", "-A")
    try exactGit(root, "commit", "-q", "-m", "fixture")
    let indexService = ProjectIndexService()
    defer {
        indexService.flushPersistentIndexCache()
        try? FileManager.default.removeItem(at: root)
    }

    let state = ExactProviderState()
    let model = AppModel(
        indexService: indexService,
        exactCoordinator: ExactCoordinator(
            providerFactory: { projectURL, language in
                state.recordPrepare(language: language, root: projectURL)
                return ExactTestProvider(language: language, state: state)
            },
            sandboxAvailable: { true },
            trustRegistry: TrustRegistry(
                fileURL: root.appendingPathComponent("trust.json")
            )
        )
    )
    await model.openProject(root: root).value
    #expect(await testWaitUntil("initial exact prepare count=1") {
        state.prepareCount == 1
    })
    model.navigate(to: root.appendingPathComponent("crates/a/src/lib.rs"))
    model.navigate(to: root.appendingPathComponent("crates/b/src/lib.rs"))
    #expect(await testWaitUntil("second crate exact prepare count=2") {
        state.prepareCount == 2
    })
    #expect(state.prepareRoots.map(\.path) == [
        root.appendingPathComponent("crates/a").path,
        root.appendingPathComponent("crates/b").path,
    ])
}

@MainActor
@Test
func exactCoordinatorGateOldPrepareBeforeNewProviderPrepare() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }

    let oldPrepareEntered = ExactVersionBox("not started")
    let secondPrepareEntered = ExactVersionBox("not started")
    let releaseOldPrepare = DispatchSemaphore(value: 0)
    let state = ExactProviderState()
    let providerFactoryCalls = ExactVersionBox("0")
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            let count = Int(providerFactoryCalls.value) ?? 0
            providerFactoryCalls.value = String(count + 1)
            if count == 0 {
                oldPrepareEntered.value = "started"
                releaseOldPrepare.wait()
            } else {
                secondPrepareEntered.value = "started"
            }
            return ExactTestProvider(state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: fixture.files).make,
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("old provider prepare entered") {
        oldPrepareEntered.value == "started"
    })
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 2)
    try await Task.sleep(for: .milliseconds(50))
    #expect(secondPrepareEntered.value == "not started")
    releaseOldPrepare.signal()
    #expect(await testWaitUntil("new profile ready") {
        coordinator.readiness == .ready
    })
    #expect(state.prepareCount == 2)
    #expect(providerFactoryCalls.value == "2")
    #expect(state.closedSessions.contains(1))
}

@MainActor
@Test
func exactCoordinatorPublishesTrustBeforeSessionReadyAndClearsOnInvalidate()
    async throws
{
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let prepareGate = DispatchSemaphore(value: 0)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in ExactTestProvider(state: state) },
        snapshotFactory: { _, _ in
            prepareGate.wait()
            return ExactTestSnapshot(files: fixture.files)
        },
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)

    #expect(await testWaitUntil("coordinator.trustMode == .safe") { coordinator.trustMode == .safe })
    #expect(coordinator.readiness == .preparing)
    coordinator.invalidate(generation: 2)
    #expect(coordinator.trustMode == nil)
    prepareGate.signal()
    #expect(await testWaitUntil("state.prepareCount == 1") { state.prepareCount == 1 })
}

@MainActor
@Test
func exactCoordinatorPreparesOpportunistically() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(state: state)

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)

    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    #expect(state.prepareCount == 1)
}

@MainActor
@Test
func exactCoordinatorRejectsJavaScriptWithoutChangingState() throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let snapshots = ExactSnapshotFactoryState(files: fixture.files)
    let providerFactoryStatus = ExactVersionBox("not called")
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            providerFactoryStatus.value = "called"
            return ExactTestProvider(state: state)
        },
        snapshotFactory: snapshots.make,
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )
    let originalReadiness = coordinator.readiness

    do {
        try coordinator.prepare(
            projectURL: fixture.root,
            revision: nil,
            analysisProfile: exactAnalysisProfile(language: .javascript),
            generation: 1
        )
        Issue.record("expected unsupported language")
    } catch let error as CocoaError {
        #expect(error.code == .featureUnsupported)
        #expect(
            (error.userInfo[NSLocalizedFailureReasonErrorKey] as? String)?
                .contains("javascript") == true
        )
    } catch {
        Issue.record("unexpected error: \(error)")
    }

    #expect(coordinator.readiness == originalReadiness)
    #expect(coordinator.attribution == nil)
    #expect(coordinator.analysisEnvironment == nil)
    #expect(coordinator.trustMode == nil)
    #expect(snapshots.snapshotIDs.isEmpty)
    #expect(providerFactoryStatus.value == "not called")
    #expect(state.prepareCount == 0)
}

@MainActor
@Test
func exactCoordinatorRejectsPythonProfileMismatchBeforeProvider() async throws {
    let root = try exactTemporaryPythonProject([
        "pyproject.toml": "[tool.pyright]\npythonVersion = \"3.12\"\n",
        "main.py": "def target():\n    pass\n\ntarget()\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let state = ExactProviderState()
    let coordinator = ExactCoordinator(
        providerFactory: { _, language in
            ExactTestProvider(language: language, state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: [
            "pyproject.toml": "[tool.pyright]\npythonVersion = \"3.12\"\n",
            "main.py": "def target():\n    pass\n\ntarget()\n",
        ]).make,
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        )
    )

    var outdatedNotices = 0
    coordinator.onProfileOutdated = { outdatedNotices += 1 }
    // A second mismatch before any success must not ask for another
    // re-index, or a persistent disagreement would refresh forever.
    for generation in UInt64(1)...2 {
        try coordinator.prepare(
            projectURL: root,
            revision: nil,
            analysisProfile: exactPythonProfile(
                language: .python,
                configFingerprint: "wrong-config",
                environmentFingerprint: ""
            ),
            generation: generation
        )

        #expect(await testWaitUntil("python mismatch leaves preparing") {
            coordinator.readiness != .preparing
        })
        guard case .unavailable = coordinator.readiness else {
            Issue.record("python profile mismatch did not fail")
            return
        }
    }
    #expect(outdatedNotices == 1)
    #expect(state.prepareCount == 0)
}

@MainActor
@Test
func exactCoordinatorFiltersPythonStubTargets() async throws {
    let root = try exactTemporaryPythonProject([
        "pyproject.toml": "[project]\nname = \"p\"\n",
        "main.py": "def target():\n    pass\n\ntarget()\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    // A relative stub is not a project source; an absolute one is a
    // dependency (an installed package's .pyi) and stays a jump target.
    let stub = "/opt/site-packages/torch/__init__.pyi"
    let state = ExactProviderState { _, _, byteOffset in
        byteOffset == 0
            ? ExactLocation(file: "typeshed/foo.pyi", byteOffset: 0, line: 1, column: 1)
            : ExactLocation(file: stub, byteOffset: 0, line: 1, column: 1)
    }
    let expectedProfile = try ExactProfileKey(
        projectURL: root,
        language: .python
    )
    let coordinator = ExactCoordinator(
        providerFactory: { _, language in
            ExactTestProvider(language: language, state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: [
            "pyproject.toml": "[project]\nname = \"p\"\n",
            "main.py": "def target():\n    pass\n\ntarget()\n",
        ]).make,
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        )
    )

    try coordinator.prepare(
        projectURL: root,
        revision: nil,
        analysisProfile: exactPythonProfile(
            language: .python,
            projectUnitName: root.lastPathComponent,
            configFingerprint: expectedProfile.configFingerprint,
            environmentFingerprint: expectedProfile.environmentFingerprint
        ),
        generation: 1
    )
    #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })

    guard case .completed(let entries) = await coordinator.definition(
        file: "main.py",
        byteOffset: 0,
        generation: 1
    ) else {
        Issue.record("python stub filter should complete empty")
        return
    }
    #expect(entries.isEmpty)
    let dependency = await coordinator.definition(
        file: "main.py",
        byteOffset: 4,
        generation: 1
    )
    #expect(exactCompletedEntry(dependency)?.location.file == stub)
}

@MainActor
@Test
func exactCoordinatorTypeScriptRejectsProfileMismatchBeforeProvider() async throws {
    let root = try exactTemporaryTypeScriptProject([
        "tsconfig.json": "{ \"compilerOptions\": {} }\n",
        "package.json": "{}\n",
        "main.ts": "export function target(): void {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let state = ExactProviderState()
    let coordinator = ExactCoordinator(
        providerFactory: { _, language in
            ExactTestProvider(language: language, state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: [
            "tsconfig.json": "{ \"compilerOptions\": {} }\n",
            "package.json": "{}\n",
            "main.ts": "export function target(): void {}\n",
        ]).make,
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        )
    )
    var outdatedNotices = 0
    coordinator.onProfileOutdated = { outdatedNotices += 1 }

    try coordinator.prepare(
        projectURL: root,
        revision: nil,
        analysisProfile: exactTypeScriptProfile(
            language: .typescript,
            projectUnitName: root.lastPathComponent,
            configFingerprint: "wrong",
            environmentFingerprint: ""
        ),
        generation: 1
    )
    #expect(await testWaitUntil("ts profile mismatch leaves preparing") {
        coordinator.readiness != .preparing
    })
    guard case .unavailable = coordinator.readiness else {
        Issue.record("ts profile mismatch did not fail")
        return
    }
    #expect(outdatedNotices == 1)
    #expect(state.prepareCount == 0)
}

@Test
func exactTypeScriptProfileTracksConfigPackageAndLockFingerprints() throws {
    let root = try exactTemporaryTypeScriptProject([
        "tsconfig.json": "{ \"compilerOptions\": { \"strict\": true } }\n",
        "package.json": "{ \"name\": \"p\", \"version\": \"1.0.0\" }\n",
        "bun.lockb": Data([0x01, 0x02, 0x03]).base64EncodedString(),
        "main.ts": "export function target(): void {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }

    let base = try ExactProfileKey(
        projectURL: root,
        language: .typescript
    )
    #expect(base.featureSelection == .defaultFeatures)
    #expect(!base.configFingerprint.isEmpty)
    #expect(!base.environmentFingerprint.isEmpty)

    try "{ \"name\": \"p\", \"version\": \"2.0.0\" }\n".write(
        to: root.appendingPathComponent("package.json"),
        atomically: true,
        encoding: .utf8
    )
    let packageChanged = try ExactProfileKey(
        projectURL: root,
        language: .typescript
    )
    #expect(packageChanged.configFingerprint != base.configFingerprint)
    #expect(packageChanged.environmentFingerprint == base.environmentFingerprint)

    try "[0x09, 0x0a]".write(
        to: root.appendingPathComponent("bun.lockb"),
        atomically: true,
        encoding: .utf8
    )
    let lockChanged = try ExactProfileKey(
        projectURL: root,
        language: .typescript
    )
    #expect(lockChanged.environmentFingerprint != base.environmentFingerprint)
}

@MainActor
@Test
func exactCoordinatorFiltersDeferredTypeScriptTargets() async throws {
    let root = try exactTemporaryTypeScriptProject([
        "tsconfig.json": "{ \"compilerOptions\": {} }\n",
        "package.json": "{}\n",
        "main.ts": "export function target(): void {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let state = ExactProviderState { _, _, _ in
        ExactLocation(file: "index.d.ts", byteOffset: 0, line: 1, column: 1)
    }
    let profile = try ExactProfileKey(
        projectURL: root,
        language: .typescript
    )
    let coordinator = ExactCoordinator(
        providerFactory: { _, language in
            ExactTestProvider(language: language, state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: [
            "tsconfig.json": "{ \"compilerOptions\": {} }\n",
            "package.json": "{}\n",
            "main.ts": "export function target(): void {}\n",
        ]).make,
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        )
    )

    try coordinator.prepare(
        projectURL: root,
        revision: nil,
        analysisProfile: exactTypeScriptProfile(
            language: .typescript,
            projectUnitName: root.lastPathComponent,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint
        ),
        generation: 1
    )
    #expect(await testWaitUntil("ts ready") { coordinator.readiness == .ready })
    let result = await coordinator.definition(
        file: "main.ts",
        byteOffset: 0,
        generation: 1
    )
    guard case .completed(let entries) = result else {
        Issue.record("deferred target should complete empty")
        return
    }
    #expect(entries.isEmpty)
    #expect(state.definitionCount == 1)
}

@MainActor
@Test
func exactCoordinatorReturnsUnsupportedForForeignLanguageRelationTargets()
    async throws
{
    let root = try exactTemporaryProject([
        "Cargo.toml": "[package]\nname='exact-test'\nversion='0.1.0'\n",
        "main.rs": "fn target() {}\nfn main() { target(); }\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let state = ExactProviderState(references: [
        ExactLocation(
            file: "main.py",
            byteOffset: 0,
            line: 1,
            column: 1
        )
    ])
    let profile = try ExactProfileKey(projectURL: root)
    let coordinator = ExactCoordinator(
        providerFactory: { _, language in
            ExactTestProvider(language: language, state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: [
            "Cargo.toml": "[package]\nname='exact-test'\nversion='0.1.0'\n",
            "main.rs": "fn target() {}\nfn main() { target(); }\n",
        ]).make,
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        )
    )
    try coordinator.prepare(
        projectURL: root,
        revision: nil,
        analysisProfile: exactAnalysisProfile(
            language: .rust,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint
        ),
        generation: 1
    )
    #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })
    let result = await coordinator.relations(
        file: "main.rs",
        byteOffset: 0,
        item: nil,
        direction: .references,
        generation: 1
    )
    guard case .unsupported = result! else {
        Issue.record("foreign language relation should be unsupported")
        return
    }
}

@MainActor
@Test
func exactCoordinatorRejectsProviderLanguageMismatchBeforePrepare() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let factoryLanguage = ExactVersionBox("")
    let profile = try ExactProfileKey(snapshot: ExactTestSnapshot(
        files: fixture.files.merging(
            ["Cargo.toml": "[package]\nname='exact-test'\nversion='0.1.0'\n"],
            uniquingKeysWith: { _, new in new }
        )
    ))
    let coordinator = ExactCoordinator(
        providerFactory: { _, language in
            factoryLanguage.value = String(describing: language)
            return ExactTestProvider(language: .python, state: state)
        },
        snapshotFactory: ExactSnapshotFactoryState(files: fixture.files).make,
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        analysisProfile: exactAnalysisProfile(
            language: .rust,
            projectUnitName: "exact-test",
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint
        ),
        generation: 1
    )

    #expect(await testWaitUntil("coordinator leaves preparing") {
        coordinator.readiness != .preparing
    })
    guard case .unavailable(let reason) = coordinator.readiness else {
        Issue.record("provider language mismatch did not fail")
        return
    }
    #expect(reason.contains("python"))
    #expect(reason.contains("rust"))
    #expect(factoryLanguage.value == "rust")
    #expect(state.prepareCount == 0)
}

@MainActor
@Test
func exactCoordinatorAcceptsRustProfileWithDifferentFingerprintRepresentation()
    async throws
{
    let root = try exactTemporaryProject(["main.rs": "fn main() {}\n"])
    defer { try? FileManager.default.removeItem(at: root) }
    let state = ExactProviderState()
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in ExactTestProvider(state: state) },
        snapshotFactory: ExactSnapshotFactoryState(files: [
            "Cargo.toml": "[package]\nname='exact-test'\nversion='0.1.0'\n",
            "main.rs": "fn main() {}\n",
        ]).make,
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: root.appendingPathComponent("trust.json")
        )
    )

    try coordinator.prepare(
        projectURL: root,
        revision: nil,
        analysisProfile: exactAnalysisProfile(
            language: .rust,
            configFingerprint: "analysis-aggregate-config",
            environmentFingerprint: ""
        ),
        generation: 1
    )

    #expect(await testWaitUntil("rust fingerprint mismatch leaves preparing") {
        coordinator.readiness != .preparing
    })
    guard case .ready = coordinator.readiness else {
        Issue.record(
            "rust fingerprint representation mismatch should not fail exact"
        )
        return
    }
    #expect(state.prepareCount > 0)
}

@MainActor
@Test
func exactCoordinatorRefreshesEnvironmentWithoutAQuery() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(state: state)
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready && coordinator.analysisEnvironment != nil") {
        coordinator.readiness == .ready
            && coordinator.analysisEnvironment?.limitations
                == [.buildScriptsDisabled, .procMacrosDisabled]
    })

    state.publishEnvironment(ExactAnalysisEnvironment(
        trustMode: .safe,
        limitations: [
            .buildScriptsDisabled,
            .procMacrosDisabled,
            .dependenciesUnavailableOffline,
        ]
    ))

    #expect(await testWaitUntil("coordinator environment includes offline limitation") {
        coordinator.analysisEnvironment?.limitations.contains(
            .dependenciesUnavailableOffline
        ) == true
    })
    #expect(state.definitionCount == 0)
}

@MainActor
@Test
func exactCoordinatorRestartsOneCrashThenBecomesUnavailable() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState { _, _, _ in
        throw LSPError.processExited(9, "test crash")
    }
    let coordinator = fixture.coordinator(state: state)
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })

    let result = await coordinator.definition(
        file: "main.rs",
        byteOffset: 0,
        generation: 1
    )

    guard case .unavailable(let reason) = result else {
        Issue.record("restart exhaustion did not publish unavailable")
        return
    }
    #expect(reason.contains("restart exhausted"))
    #expect(state.prepareCount == 2)
    #expect(state.definitionCount == 2)
    guard case .unavailable = coordinator.readiness else {
        Issue.record("coordinator did not exhaust the single restart")
        return
    }
}

@MainActor
@Test
func exactCoordinatorTurnsOffSafeModeWithoutSandbox() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(
        state: state,
        sandboxAvailable: { false }
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)

    #expect(await testWaitUntil("if case .off = coordinator.readiness { return true } return false") {
        if case .off = coordinator.readiness { return true }
        return false
    })
    #expect(state.prepareCount == 0)
}

@MainActor
@Test
func exactCoordinatorTrustUIStateFlowsGrantAndRevoke() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(state: state)
    let grantedAt = Date(timeIntervalSince1970: 1_700_000_000)

    await coordinator.refreshTrust()
    #expect(coordinator.trustedRepositories.isEmpty)

    try await coordinator.grantTrust(fixture.root, grantedAt: grantedAt)
    #expect(coordinator.trustedRepositories.count == 1)
    #expect(coordinator.trustedRepositories.first?.path == fixture.root.path)
    #expect(coordinator.trustedRepositories.first?.grantedAt == grantedAt)
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    #expect(state.trustModes.last == "trusted")
    #expect(coordinator.trustMode == .trusted)

    coordinator.invalidate(generation: 2)
    #expect(coordinator.trustMode == nil)
    try await coordinator.revokeTrust(fixture.root)
    #expect(coordinator.trustedRepositories.isEmpty)
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 2)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    #expect(state.trustModes.last == "safe")
    #expect(coordinator.trustMode == .safe)
}

@MainActor
@Test
func appModelTrustActionsRebuildExactSessionImmediately() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(state: state)
    let model = AppModel(exactCoordinator: coordinator)

    model.openProject(root: fixture.root)
    #expect(await testWaitUntil("guard case .ready = model.projectState else { return false } return coordinator.readiness == .ready") {
        guard case .ready = model.projectState else { return false }
        return coordinator.readiness == .ready
    })
    #expect(state.trustModes == ["safe"])

    try await model.grantCurrentRepositoryTrust()
    #expect(await testWaitUntil("state.prepareCount == 2 && coordinator.readiness == .ready") {
        state.prepareCount == 2 && coordinator.readiness == .ready
    })
    #expect(state.trustModes == ["safe", "trusted"])

    try await model.revokeRepositoryTrust(fixture.root)
    #expect(await testWaitUntil("state.prepareCount == 3 && coordinator.readiness == .ready") {
        state.prepareCount == 3 && coordinator.readiness == .ready
    })
    #expect(state.trustModes == ["safe", "trusted", "safe"])
}

@MainActor
@Test
func exactOverlaySeparatesTrustModesAndReusesWithinEachMode() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(state: state)
    let model = AppModel(exactCoordinator: coordinator)

    model.openProject(root: fixture.root)
    #expect(await testWaitUntil("guard case .ready = model.projectState else { return false } return coordinator.readiness == .ready") {
        guard case .ready = model.projectState else { return false }
        return coordinator.readiness == .ready
    })
    let generation = model.generation

    let safe = try #require(exactCompletedEntry(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: generation
    )))
    #expect(safe.attribution.environment.trustMode == .safe)
    #expect(safe.attribution.environment.limitations
        == [.buildScriptsDisabled, .procMacrosDisabled])
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: generation
    ) != nil)
    #expect(state.definitionCount == 1)

    try await model.grantCurrentRepositoryTrust()
    #expect(await testWaitUntil("state.prepareCount == 2 && coordinator.readiness == .ready") {
        state.prepareCount == 2 && coordinator.readiness == .ready
    })
    let trustedNew = try #require(exactCompletedEntry(await coordinator.definition(
        file: "main.rs", byteOffset: 1, generation: generation
    )))
    #expect(trustedNew.attribution.environment.trustMode == .trusted)
    #expect(trustedNew.attribution.environment.limitations.isEmpty)
    let trustedOld = try #require(exactCompletedEntry(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: generation
    )))
    #expect(trustedOld.attribution.environment.trustMode == .trusted)
    #expect(trustedOld.attribution.environment.limitations.isEmpty)
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: generation
    ) != nil)
    #expect(state.definitionCount == 3)

    try await model.revokeRepositoryTrust(fixture.root)
    #expect(await testWaitUntil("state.prepareCount == 3 && coordinator.readiness == .ready") {
        state.prepareCount == 3 && coordinator.readiness == .ready
    })
    let safeAgain = try #require(exactCompletedEntry(await coordinator.definition(
        file: "main.rs", byteOffset: 1, generation: generation
    )))
    #expect(safeAgain.attribution.environment.trustMode == .safe)
    #expect(safeAgain.attribution.environment.limitations
        == [.buildScriptsDisabled, .procMacrosDisabled])
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 1, generation: generation
    ) != nil)
    #expect(state.definitionCount == 4)
}

@MainActor
@Test
func appModelFeatureSwitchReprofilesAndRepreparesExactWithoutExtraction()
    async throws
{
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(state: state)
    let model = AppModel(exactCoordinator: coordinator)

    model.openProject(root: fixture.root)
    #expect(await testWaitUntil("guard case .ready = model.projectState else { return false } return coordinator.readiness == .ready") {
        guard case .ready = model.projectState else { return false }
        return coordinator.readiness == .ready
    })
    guard case let .ready(original, _) = model.projectState else {
        Issue.record("expected original ready session")
        return
    }
    let originalGeneration = model.generation
    let relationGeneration = model.relationTree.generation
    let main = try #require(
        original.definitions(
            of: "main",
            context: exactQueryContext(
                for: original,
                generation: originalGeneration
            )
        ).first?.0
    )
    _ = model.relationTree.setRoot(target: .engine(main), direction: .calls)
    #expect(await testWaitUntil("model.relationTree.root?.title == \"main\" && model.relationTree.root?.children?.contains { $0.kind == .loading } == false") {
        model.relationTree.root?.title == "main"
            && model.relationTree.root?.children?.contains {
                $0.kind == .loading
            } == false
    })

    model.switchFeatureSelection(.allFeatures)

    #expect(await testWaitUntil("state.prepareCount == 2 && coordinator.readiness == .ready") {
        state.prepareCount == 2 && coordinator.readiness == .ready
    })
    guard case let .ready(reprofiled, context) = model.projectState else {
        Issue.record("expected reprofiled ready session")
        return
    }
    #expect(model.generation == originalGeneration + 1)
    #expect(reprofiled.snapshotID == original.snapshotID)
    #expect(reprofiled.stats.extractedCount == 0)
    #expect(reprofiled.analysisProfile.featureSelection == .allFeatures)
    #expect(context.analysisProfileID == reprofiled.analysisProfile.id)
    #expect(context.generation == model.generation)
    #expect(model.relationTree.generation > relationGeneration)
    #expect(await testWaitUntil("model.relationTree.root?.title == \"main\" && model.relationTree.root?.children?.isEmpty == false && model.relationTree.root?.children?.contains { $0.kind == .loading } == false") {
        model.relationTree.root?.title == "main"
            && model.relationTree.root?.children?.isEmpty == false
            && model.relationTree.root?.children?.contains {
                $0.kind == .loading
            } == false
    })
    #expect(model.currentFeatureSelection == .allFeatures)
    #expect(model.availableFeatureSelections == [
        .defaultFeatures, .allFeatures, .noDefaultFeatures,
    ])
    #expect(state.featureSelections == [.defaultFeatures, .allFeatures])
    #expect(coordinator.attribution?.featureSelection == .allFeatures)
}

@MainActor
@Test
func appModelRevokeTrustClearsRegistryClosesTrustedSessionAndPreparesSafe()
    async throws
{
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let coordinator = fixture.coordinator(state: state)
    let model = AppModel(exactCoordinator: coordinator)

    model.openProject(root: fixture.root)
    #expect(await testWaitUntil("guard case .ready = model.projectState else { return false } return coordinator.readiness == .ready") {
        guard case .ready = model.projectState else { return false }
        return coordinator.readiness == .ready
    })

    try await model.grantCurrentRepositoryTrust()
    #expect(await testWaitUntil("state.prepareCount == 2 && coordinator.readiness == .ready") {
        state.prepareCount == 2 && coordinator.readiness == .ready
    })
    let trustedRepository: TrustedRepository = try #require(
        coordinator.trustedRepositories.first
    )
    #expect(trustedRepository.path == fixture.root.path)

    try await model.revokeRepositoryTrust(fixture.root)
    #expect(await testWaitUntil("state.prepareCount == 3 && coordinator.readiness == .ready && state.closedSessions.contains(2)") {
        state.prepareCount == 3
            && coordinator.readiness == .ready
            && state.closedSessions.contains(2)
    })
    #expect(coordinator.trustedRepositories.isEmpty)
    #expect(state.trustModes == ["safe", "trusted", "safe"])
    let trustObject = try #require(
        try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.trustFile))
            as? [String: Any]
    )
    #expect(trustObject.isEmpty)

    coordinator.shutdown()
    #expect(state.closedSessions.contains(3))
    #expect(coordinator.readiness == .off("application terminating"))
}

@MainActor
@Test
func exactOverlayReusesVersionProfileAndToolButNotSnapshotID() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let versions = ExactVersionBox("fake-1")
    let snapshots = ExactSnapshotFactoryState(files: fixture.files)
    let exactProfile = try ExactProfileKey(projectURL: fixture.root)
    let analysisProfile = exactAnalysisProfile(
        language: .rust,
        configFingerprint: exactProfile.configFingerprint,
        environmentFingerprint: exactProfile.environmentFingerprint
    )
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            ExactTestProvider(toolVersion: versions.value, state: state)
        },
        snapshotFactory: snapshots.make,
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        analysisProfile: analysisProfile,
        generation: 1
    )
    #expect(await testWaitUntil("coordinator leaves preparing") {
        coordinator.readiness != .preparing
    })
    if case .unavailable(let reason) = coordinator.readiness {
        Issue.record("Exact overlay reuse became unavailable: \(reason)")
        return
    }
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 1
    ) != nil)

    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        analysisProfile: analysisProfile,
        generation: 2
    )
    #expect(await testWaitUntil("coordinator leaves preparing") {
        coordinator.readiness != .preparing
    })
    if case .unavailable(let reason) = coordinator.readiness {
        Issue.record("Exact overlay reuse became unavailable: \(reason)")
        return
    }
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 2
    ) != nil)
    #expect(state.definitionCount == 1)
    #expect(Set(snapshots.snapshotIDs).count == 2)

    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        analysisProfile: exactAnalysisProfile(
            language: .rust,
            projectUnitName: "other-unit",
            configFingerprint: exactProfile.configFingerprint,
            environmentFingerprint: exactProfile.environmentFingerprint
        ),
        generation: 3
    )
    #expect(await testWaitUntil("coordinator leaves preparing") {
        coordinator.readiness != .preparing
    })
    if case .unavailable(let reason) = coordinator.readiness {
        Issue.record("Exact overlay reuse became unavailable: \(reason)")
        return
    }
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 3
    ) != nil)
    #expect(state.definitionCount == 2)

    try "version = 3\n".write(
        to: fixture.root.appendingPathComponent("Cargo.lock"),
        atomically: true,
        encoding: .utf8
    )
    let exactProfileAfterLock = try ExactProfileKey(
        projectURL: fixture.root
    )
    let analysisProfileAfterLock = exactAnalysisProfile(
        language: .rust,
        configFingerprint: exactProfileAfterLock.configFingerprint,
        environmentFingerprint: exactProfileAfterLock.environmentFingerprint
    )
    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        analysisProfile: analysisProfileAfterLock,
        generation: 4
    )
    #expect(await testWaitUntil("coordinator leaves preparing") {
        coordinator.readiness != .preparing
    })
    if case .unavailable(let reason) = coordinator.readiness {
        Issue.record("Exact overlay reuse became unavailable: \(reason)")
        return
    }
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 4
    ) != nil)
    #expect(state.definitionCount == 3)

    versions.value = "fake-2"
    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        analysisProfile: analysisProfileAfterLock,
        generation: 5
    )
    #expect(await testWaitUntil("coordinator leaves preparing") {
        coordinator.readiness != .preparing
    })
    if case .unavailable(let reason) = coordinator.readiness {
        Issue.record("Exact overlay reuse became unavailable: \(reason)")
        return
    }
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 5
    ) != nil)
    #expect(state.definitionCount == 4)

    try "[package]\nname='changed'\nversion='0.1.0'\n".write(
        to: fixture.root.appendingPathComponent("Cargo.toml"),
        atomically: true,
        encoding: .utf8
    )
    let exactProfileAfterCargo = try ExactProfileKey(
        projectURL: fixture.root
    )
    try coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        analysisProfile: exactAnalysisProfile(
            language: .rust,
            configFingerprint: exactProfileAfterCargo.configFingerprint,
            environmentFingerprint: exactProfileAfterCargo.environmentFingerprint
        ),
        generation: 6
    )
    #expect(await testWaitUntil("coordinator leaves preparing") {
        coordinator.readiness != .preparing
    })
    if case .unavailable(let reason) = coordinator.readiness {
        Issue.record("Exact overlay reuse became unavailable: \(reason)")
        return
    }
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 6
    ) != nil)
    #expect(state.definitionCount == 5)
}

@MainActor
@Test
func exactOverlayRequestsDefinitionAgainWhenWorktreeSourceChanges() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let snapshots = ExactSnapshotFactoryState(files: fixture.files)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in ExactTestProvider(state: state) },
        snapshotFactory: snapshots.make,
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("exact ready for first source") {
        coordinator.readiness == .ready
    })
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 1
    ) != nil)
    #expect(state.definitionCount == 1)

    snapshots.replaceFile("main.rs", content: "fn changed() {}\n")
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 2)
    #expect(await testWaitUntil("exact ready for changed source") {
        coordinator.readiness == .ready
    })
    #expect(await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 2
    ) != nil)
    #expect(state.definitionCount == 2)
}

@Test
func exactOverlayDoesNotReuseDefinitionsAcrossFeatureSelections() {
    var overlay = ExactOverlay()
    var providerCallCount = 0
    let defaultKey = exactReuseKey(featureSelection: .defaultFeatures)
    let allKey = exactReuseKey(featureSelection: .allFeatures)

    func resolve(_ key: ExactOverlay.ReuseKey) -> ExactOverlay.Entry? {
        if let cached = overlay.definition(
            for: key,
            file: "main.rs",
            byteOffset: 0
        ) {
            return cached.first
        }
        providerCallCount += 1
        let entry = exactEntry(file: "main.rs", byteOffset: 0)
        overlay.store([entry], for: key, file: "main.rs", byteOffset: 0)
        return entry
    }

    #expect(resolve(defaultKey) != nil)
    #expect(resolve(allKey) != nil)
    #expect(providerCallCount == 2)
}

@Test
func exactOverlayDoesNotReuseAcrossLanguageProfileOrEnvironment() {
    var overlay = ExactOverlay()
    var providerCallCount = 0
    let profileID = exactAnalysisProfile(language: .rust).id
    let keys = [
        exactReuseKey(analysisProfileID: profileID),
        exactReuseKey(language: .python, analysisProfileID: profileID),
        exactReuseKey(
            analysisProfileID: exactAnalysisProfile(
                language: .rust,
                projectUnitName: "other-unit"
            ).id
        ),
        exactReuseKey(
            analysisProfileID: profileID,
            environmentFingerprint: "other-environment"
        ),
    ]

    func resolve(_ key: ExactOverlay.ReuseKey) -> ExactOverlay.Entry? {
        if let cached = overlay.definition(
            for: key,
            file: "main.rs",
            byteOffset: 0
        ) {
            return cached.first
        }
        providerCallCount += 1
        let entry = exactEntry(file: "main.rs", byteOffset: 0)
        overlay.store([entry], for: key, file: "main.rs", byteOffset: 0)
        return entry
    }

    for key in keys {
        #expect(resolve(key) != nil)
    }
    #expect(providerCallCount == 4)
}

@MainActor
@Test
func exactCoordinatorInvalidatesAnOlderSnapshotResult() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let blocker = BlockingExactSession()
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in BlockingExactProvider(session: blocker) },
        snapshotFactory: ExactSnapshotFactoryState(files: fixture.files).make,
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })

    let request = Task {
        await coordinator.definition(file: "main.rs", byteOffset: 0, generation: 1)
    }
    #expect(await testWaitUntil("blocker.started") { blocker.started })
    coordinator.invalidate(generation: 2)
    blocker.release()

    #expect(await request.value == nil)
}

@MainActor
@Test
func exactCoordinatorChecksOutCommitRootAndMapsResultPath() async throws {
    let root = try exactTemporaryProject([
        "src/lib.rs": "pub fn target() {}\n",
        "src/main.rs": "use exact_test::target;\nfn main() { target(); }\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    try exactGit(root, "init", "-q")
    try exactGit(root, "config", "user.name", "CodeInsight Tests")
    try exactGit(root, "config", "user.email", "tests@codeinsight.invalid")
    try exactGit(root, "add", "-A")
    try exactGit(root, "commit", "-q", "-m", "fixture")
    let snapshot = try CommitSnapshot(repositoryURL: root)
    let profile = try ExactProfileKey(snapshot: snapshot)
    let store = CheckoutStore(
        parentURL: root.appendingPathComponent("cache/checkouts")
    )
    let providerRoot = ExactVersionBox("")
    // The provider answers with an absolute path inside the window's
    // checkout directory, as a language server would.
    let state = ExactProviderState { _, _, _ in
        ExactLocation(
            file: store.liveDirectories()[0].appendingPathComponent("src/lib.rs").path,
            byteOffset: 4,
            line: 1,
            column: 5
        )
    }
    let coordinator = ExactCoordinator(
        providerFactory: { root, _ in
            providerRoot.value = root.path
            return ExactTestProvider(state: state)
        },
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
        analysisProfile: exactAnalysisProfile(
            language: .rust,
            projectUnitName: "exact-test",
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint
        ),
        generation: 1
    )
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    let result = await coordinator.definition(
        file: "src/main.rs",
        byteOffset: 0,
        generation: 1
    )

    let checkout = try #require(store.liveDirectories().first)
    #expect(providerRoot.value == checkout.path)
    #expect(checkout.path.hasPrefix(store.parentURL.path))
    #expect(try Data(contentsOf: checkout.appendingPathComponent("src/lib.rs"))
        == Data(snapshot.readBytes(path: "src/lib.rs")))
    #expect(exactCompletedEntry(result)?.location.file == "src/lib.rs")
    #expect(exactCompletedEntry(result)?.origin == .materialized(
        commitOID: snapshot.commitOID.hex
    ))
}

@MainActor
@Test
func exactCoordinatorChecksOutNoConfigPythonCommitAndMapsResultPath()
    async throws
{
    let root = try exactTemporaryPythonProject([
        "main.py": "def target():\n    pass\n\ntarget()\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    try exactGit(root, "init", "-q")
    try exactGit(root, "config", "user.name", "CodeInsight Tests")
    try exactGit(root, "config", "user.email", "tests@codeinsight.invalid")
    try exactGit(root, "add", "-A")
    try exactGit(root, "commit", "-q", "-m", "fixture")
    let snapshot = try CommitSnapshot(repositoryURL: root)
    let profile = try ExactProfileKey(
        snapshot: snapshot,
        language: .python
    )
    let store = CheckoutStore(
        parentURL: root.appendingPathComponent("cache/checkouts")
    )
    let providerRoot = ExactVersionBox("")
    let state = ExactProviderState { _, _, _ in
        ExactLocation(
            file: store.liveDirectories()[0].appendingPathComponent("main.py").path,
            byteOffset: 4,
            line: 1,
            column: 5
        )
    }
    let coordinator = ExactCoordinator(
        providerFactory: { root, language in
            providerRoot.value = root.path
            return ExactTestProvider(language: language, state: state)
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
        analysisProfile: exactPythonProfile(
            language: .python,
            projectUnitName: root.lastPathComponent,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint
        ),
        generation: 1
    )
    #expect(await testWaitUntil("coordinator.readiness == .ready") {
        coordinator.readiness == .ready
    })
    let result = await coordinator.definition(
        file: "main.py",
        byteOffset: 0,
        generation: 1
    )

    #expect(providerRoot.value == store.liveDirectories().first?.path)
    #expect(exactCompletedEntry(result)?.location.file == "main.py")
    #expect(exactCompletedEntry(result)?.origin == .materialized(
        commitOID: snapshot.commitOID.hex
    ))
}

@MainActor
@Test
func exactCoordinatorChecksOutTypeScriptCommitAndMapsResultPath() async throws {
    let root = try exactTemporaryTypeScriptProject([
        "tools/ts/tsconfig.json": "{ \"compilerOptions\": {} }\n",
        "tools/ts/package.json": "{}\n",
        "tools/ts/src/lib.ts": "export function target(): void {}\n",
        "tools/ts/src/main.ts": "import { target } from './lib'; target();\n",
    ])
    let profilePrefix = "tools/ts"
    defer { try? FileManager.default.removeItem(at: root) }
    try exactGit(root, "init", "-q")
    try exactGit(root, "config", "user.name", "CodeInsight Tests")
    try exactGit(root, "config", "user.email", "tests@codeinsight.invalid")
    try exactGit(root, "add", "-A")
    try exactGit(root, "commit", "-q", "-m", "fixture")
    let snapshot = try CommitSnapshot(repositoryURL: root)
    let profile = try ExactProfileKey(
        snapshot: snapshot,
        language: .typescript,
        pathPrefix: profilePrefix
    )
    let store = CheckoutStore(
        parentURL: root.appendingPathComponent("cache/checkouts")
    )
    @Sendable func expectedProviderRoot() -> URL? {
        store.liveDirectories().first?.appendingPathComponent(
            profilePrefix,
            isDirectory: true
        )
    }
    let providerRoot = ExactVersionBox("")
    let state = ExactProviderState { _, _, _ in
        ExactLocation(
            file: expectedProviderRoot()!.appendingPathComponent("src/lib.ts").path,
            byteOffset: 4,
            line: 1,
            column: 5
        )
    }
    let coordinator = ExactCoordinator(
        providerFactory: { root, language in
            providerRoot.value = root.path
            return ExactTestProvider(language: language, state: state)
        },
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
        analysisProfile: exactTypeScriptProfile(
            language: .typescript,
            projectUnitName: profilePrefix,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint
        ),
        profileRoot: profilePrefix,
        generation: 1
    )
    #expect(await testWaitUntil("ts commit ready") {
        coordinator.readiness == .ready
    })
    let result = await coordinator.definition(
        file: "tools/ts/src/main.ts",
        byteOffset: 0,
        generation: 1
    )

    #expect(providerRoot.value == expectedProviderRoot()?.path)
    #expect(exactCompletedEntry(result)?.location.file == "tools/ts/src/lib.ts")
    #expect(exactCompletedEntry(result)?.origin == .materialized(
        commitOID: snapshot.commitOID.hex
    ))
}

@MainActor
@Test
func contextExactUpgradeKeepsEveryFuzzyCandidateAndSelectsExact() async throws {
    let source = """
        struct A; impl A { fn close(&self) {} }
        struct B; impl B { fn close(&self) {} }
        fn f<T>(value: T) { value.close(); }
        """
    let root = try exactTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    model.updateProjectState(.ready(session, context), root: root)
    let callOffset = exactByteOffset(of: "close();", in: source)
    let secondDefinition = exactByteOffset(
        of: "close(&self)",
        in: String(source[source.range(of: "struct B")!.lowerBound...])
    ) + exactByteOffset(of: "struct B", in: source)

    model.tokenClicked(file: "main.rs", offset: callOffset)
    #expect(await testWaitUntil("model.candidateCount == 2 && gate.count == 1") { model.candidateCount == 2 && gate.count == 1 })
    let fuzzySymbols = exactSymbols(model)
    #expect(model.displayedCandidate?.provenanceBadge.contains("Exact") == false)

    gate.complete(0, with: exactEntry(
        file: "main.rs",
        byteOffset: secondDefinition
    ))

    #expect(await testWaitUntil("model.displayedCandidate?.provenanceBadge.contains(\"Exact\") == true") {
        model.displayedCandidate?.provenanceBadge.contains("Exact") == true
    })
    #expect(model.candidateCount == 2)
    #expect(Set(exactSymbols(model)) == Set(fuzzySymbols))
    #expect(model.displayedCandidate?.targetByteOffset == secondDefinition)
    #expect(model.displayedCandidate?.certainty == .exact)
    #expect(model.displayedCandidate?.exactAttribution?.environment.limitations
        == [.buildScriptsDisabled, .procMacrosDisabled])
    #expect(model.displayedCandidate?.exactOrigin == .worktree)
    #expect(model.displayedCandidate?.provenanceBadge.contains("(checkout)") == false)
    #expect(model.displayedCandidate?.provenanceBadge.contains(
        "features: default"
    ) == true)
    guard case .lsp = model.displayedCandidate?.provenance else {
        Issue.record("exact candidate did not carry LSP provenance")
        return
    }

    let commitOID = "0123456789abcdef"
    model.setMode(.pinned)
    #expect(await testWaitUntil("gate.count == 2") { gate.count == 2 })
    gate.complete(1, with: exactEntry(
        file: "main.rs",
        byteOffset: secondDefinition,
        origin: .materialized(commitOID: commitOID)
    ))
    #expect(await testWaitUntil("model.displayedCandidate?.provenanceBadge.contains(\"@0123456\") == true") {
        model.displayedCandidate?.provenanceBadge.contains("@0123456") == true
    })
    #expect(model.displayedCandidate?.exactOrigin == .materialized(
        commitOID: commitOID
    ))
    #expect(model.displayedCandidate?.provenanceBadge.contains("(checkout)") == true)
}

@MainActor
@Test
func contextShowsEntirePythonModuleAssignmentAfterExactUpgrade() async throws {
    let declaration = #"""
        ANALYST_PROMPT = f"""
        First line.
        Second line.
        Third line.
        Last line."""
        """#
    let source = declaration + "\n\ndef analyze():\n    return ANALYST_PROMPT\n"
    let root = try exactTemporaryPythonProject(["main.py": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root, language: .python)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    model.updateProjectState(.ready(session, context), root: root)

    let reference = exactByteOffset(of: "return ANALYST_PROMPT", in: source)
        + UInt32("return ".utf8.count)
    model.tokenClicked(file: "main.py", offset: reference)
    try #require(await testWaitUntil("assignment candidate and Exact request") {
        model.displayedCandidate != nil && gate.count == 1
    })
    #expect(model.displayedCandidate?.excerpt == declaration)

    gate.complete(0, with: exactEntry(file: "main.py", byteOffset: 0))
    try #require(await testWaitUntil("assignment upgraded to Exact") {
        model.displayedCandidate?.certainty == .exact
    })
    #expect(model.displayedCandidate?.targetByteOffset == 0)
    #expect(model.displayedCandidate?.excerpt == declaration)
}

@MainActor
@Test
func contextExactUpgradeSuspendsWhenTargetContentDriftsBehindTheIndex() async throws {
    let source = """
        struct A; impl A { fn close(&self) {} }
        struct B; impl B { fn close(&self) {} }
        fn f<T>(value: T) { value.close(); }
        """
    let root = try exactTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    var staleReports: [String] = []
    model.onStaleIndexContent = { staleReports.append($0) }
    model.updateProjectState(.ready(session, context), root: root)
    let callOffset = exactByteOffset(of: "close();", in: source)
    let secondDefinition = exactByteOffset(
        of: "close(&self)",
        in: String(source[source.range(of: "struct B")!.lowerBound...])
    ) + exactByteOffset(of: "struct B", in: source)

    model.tokenClicked(file: "main.rs", offset: callOffset)
    #expect(await testWaitUntil("fuzzy candidates pending exact") {
        model.candidateCount == 2 && gate.count == 1
    })

    // The provider roundtrip is still in flight while disk drifts; the
    // reply is only truthful against the captured bytes.
    try "struct A;\nstruct B;\nfn f<T>(value: T) { value.close(); }\n"
        .write(to: root.appendingPathComponent("main.rs"), atomically: true, encoding: .utf8)
    gate.complete(0, with: exactEntry(file: "main.rs", byteOffset: secondDefinition))
    // The stale report is where the upgrade is abandoned.
    #expect(await testWaitUntil("drift reported") { staleReports.contains("main.rs") })

    #expect(
        model.displayedCandidate?.certainty != .exact,
        "a drifted target must not be upgraded to Exact"
    )
    #expect(
        model.displayedCandidate?.provenanceBadge.contains("Exact") != true
    )
    #expect(model.candidateCount == 2, "index-consistent fuzzy candidates stay")
}

@MainActor
@Test
func contextExactInsertRequiresMatchingTargetBytes() async throws {
    let source = """
        fn target() {}
        fn main() { target(); }
        fn never_fuzzy() {}
        """
    let root = try exactTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    var staleReports: [String] = []
    model.onStaleIndexContent = { staleReports.append($0) }
    model.updateProjectState(.ready(session, context), root: root)

    model.tokenClicked(file: "main.rs", offset: exactByteOffset(of: "target()", in: source))
    #expect(await testWaitUntil("fuzzy candidate pending exact") {
        model.candidateCount >= 1 && gate.count == 1
    })
    let candidateCountBeforeExact = model.candidateCount

    // The Exact reply points at a definition the fuzzy list never produced,
    // and the target file drifted: no mixed-content candidate may appear.
    try "// drifted behind the index\nfn target() {}\nfn main() { target(); }\nfn never_fuzzy() {}\n"
        .write(to: root.appendingPathComponent("main.rs"), atomically: true, encoding: .utf8)
    gate.complete(0, with: exactEntry(
        file: "main.rs",
        byteOffset: exactByteOffset(of: "never_fuzzy", in: source)
    ))
    #expect(await testWaitUntil("drift reported") { staleReports.contains("main.rs") })

    #expect(model.candidateCount == candidateCountBeforeExact)
    #expect(model.displayedCandidate?.certainty != .exact)
}

@MainActor
@Test
func contextExactUpgradeSuspendsWhenSourceFileDrifts() async throws {
    let mainSource = "fn target() {}\n"
    let callerSource = "fn call_target() { target(); }\n"
    let root = try exactTemporaryProject([
        "main.rs": mainSource,
        "caller.rs": callerSource,
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    var staleReports: [String] = []
    model.onStaleIndexContent = { staleReports.append($0) }
    model.updateProjectState(.ready(session, context), root: root)

    model.tokenClicked(
        file: "caller.rs",
        offset: exactByteOffset(of: "target()", in: callerSource)
    )
    #expect(await testWaitUntil("caller fuzzy candidates pending exact") {
        model.candidateCount >= 1 && gate.count == 1
    })

    // Only the query source drifts; the target definition file is untouched.
    try "fn call_target() {}\n"
        .write(to: root.appendingPathComponent("caller.rs"), atomically: true, encoding: .utf8)
    gate.complete(0, with: exactEntry(
        file: "main.rs",
        byteOffset: exactByteOffset(of: "target", in: mainSource)
    ))
    #expect(await testWaitUntil("drift reported") { staleReports.contains("caller.rs") })

    #expect(
        model.displayedCandidate?.certainty != .exact,
        "a drifted query source must suspend the Exact upgrade"
    )
}

private let twoCloseSource = """
    struct A; impl A { fn close(&self) {} }
    struct B; impl B { fn close(&self) {} }
    fn f<T>(value: T) { value.close(); }
    """

private func twoCloseSecondDefinition() -> UInt32 {
    exactByteOffset(of: "struct B", in: twoCloseSource) + exactByteOffset(
        of: "close(&self)",
        in: String(twoCloseSource[twoCloseSource.range(of: "struct B")!.lowerBound...])
    )
}

@MainActor
private func contextCandidates(_ model: ContextWindowModel) -> [ContextWindowModel.Candidate] {
    guard case let .candidates(candidates, _) = model.stage else { return [] }
    return candidates
}

/// Releases the source and target verification reads one at a time, so the
/// caller can interleave user actions while the first read is suspended.
@MainActor
private func releaseExactVerification(_ identity: ContentIdentityGate) async -> Bool {
    for expected in 1...2 {
        let suspended = await testWaitUntil("verification read \(expected) suspended") {
            identity.requestCount == expected && identity.pendingCount == 1
        }
        guard suspended else { return false }
        identity.releaseAll()
    }
    return true
}

@MainActor
@Test
func contextExactUpgradeKeepsUserSelectionChangedDuringVerification() async throws {
    let root = try exactTemporaryProject(["main.rs": twoCloseSource])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let gate = ContextExactGate()
    let identity = ContentIdentityGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve,
        contentIdentity: { file in await identity.read(file) }
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )
    model.tokenClicked(file: "main.rs", offset: exactByteOffset(of: "close();", in: twoCloseSource))
    #expect(await testWaitUntil("fuzzy candidates pending exact") {
        model.candidateCount == 2 && gate.count == 1
    })
    let target = twoCloseSecondDefinition()
    let targetIndex = try #require(contextCandidates(model).firstIndex { $0.targetByteOffset == target })
    let chosen = contextCandidates(model)[1 - targetIndex].targetByteOffset

    gate.complete(0, with: exactEntry(file: "main.rs", byteOffset: target))
    #expect(await testWaitUntil("source verification suspended") { identity.pendingCount == 1 })
    // The user explicitly settles on the other candidate while the reply is
    // being verified.
    model.selectNext()
    if model.displayedCandidate?.targetByteOffset != chosen { model.selectNext() }
    #expect(await releaseExactVerification(identity))
    #expect(await testWaitUntil("target upgraded to Exact") {
        contextCandidates(model).contains {
            $0.targetByteOffset == target && $0.certainty == .exact
        }
    })

    #expect(model.candidateCount == 2)
    #expect(
        model.displayedCandidate?.targetByteOffset == chosen,
        "an Exact reply must not move an explicit user selection"
    )
}

@MainActor
@Test
func contextExactPinnedUpgradeUsesSelectionAfterVerification() async throws {
    let root = try exactTemporaryProject(["main.rs": twoCloseSource])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let gate = ContextExactGate()
    let identity = ContentIdentityGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve,
        contentIdentity: { file in await identity.read(file) }
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )
    model.tokenClicked(file: "main.rs", offset: exactByteOffset(of: "close();", in: twoCloseSource))
    #expect(await testWaitUntil("fuzzy candidates pending exact") {
        model.candidateCount == 2 && gate.count == 1
    })
    let target = twoCloseSecondDefinition()
    let targetIndex = try #require(contextCandidates(model).firstIndex { $0.targetByteOffset == target })
    model.select(at: targetIndex)
    // Pinning restarts the upgrade for the displayed token.
    model.setMode(.pinned)
    #expect(await testWaitUntil("pinned upgrade requested") { gate.count == 2 })
    gate.complete(0, with: nil)

    gate.complete(1, with: exactEntry(file: "main.rs", byteOffset: target))
    #expect(await testWaitUntil("source verification suspended") { identity.pendingCount == 1 })
    model.select(at: 1 - targetIndex)
    #expect(await releaseExactVerification(identity))
    try await Task.sleep(for: .milliseconds(300))

    #expect(model.selectedIndex == 1 - targetIndex)
    #expect(
        contextCandidates(model).allSatisfy { $0.certainty != .exact },
        "a pinned upgrade applies only to the candidate selected after verification"
    )
}

/// R6.1 + R4.3: Exact work the enclosing mode interrupted restarts on the
/// way back, and the candidate the user chose before the switch survives it.
@MainActor
@Test
func contextReturningToSymbolTrackingResumesInterruptedExactWork() async throws {
    let root = try exactTemporaryProject(["main.rs": twoCloseSource])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )
    model.tokenClicked(file: "main.rs", offset: exactByteOffset(of: "close();", in: twoCloseSource))
    #expect(await testWaitUntil("fuzzy candidates pending exact") {
        model.candidateCount == 2 && gate.count == 1
    })
    let target = twoCloseSecondDefinition()
    // Choose the candidate Exact will not name.
    model.selectNext()
    if model.displayedCandidate?.targetByteOffset == target { model.selectNext() }
    let chosen = try #require(model.displayedCandidate?.targetByteOffset)
    #expect(chosen != target)

    model.setTracking(.enclosing)
    model.setTracking(.symbol)
    #expect(model.displayedCandidate?.targetByteOffset == chosen)
    #expect(await testWaitUntil("interrupted upgrade restarted") { gate.count == 2 })
    gate.complete(0, with: nil)
    gate.complete(1, with: exactEntry(file: "main.rs", byteOffset: target))
    #expect(await testWaitUntil("target upgraded to Exact") {
        contextCandidates(model).contains {
            $0.targetByteOffset == target && $0.certainty == .exact
        }
    })
    #expect(model.displayedCandidate?.targetByteOffset == chosen)
}

@MainActor
@Test
func contextExactVerificationDoesNotBuildReaderDocuments() async throws {
    let root = try exactTemporaryProject(["main.rs": twoCloseSource])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let gate = ContextExactGate()
    let loads = ReaderDocumentLoadCounter()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        loader: { file, languageMode in await loads.load(file, languageMode: languageMode) },
        exactResolver: gate.resolve
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )
    model.tokenClicked(file: "main.rs", offset: exactByteOffset(of: "close();", in: twoCloseSource))
    #expect(await testWaitUntil("fuzzy candidates pending exact") {
        model.candidateCount == 2 && gate.count == 1
    })
    let loadsBeforeExact = await loads.count

    let target = twoCloseSecondDefinition()
    gate.complete(0, with: exactEntry(file: "main.rs", byteOffset: target))
    #expect(await testWaitUntil("target upgraded to Exact") {
        contextCandidates(model).contains {
            $0.targetByteOffset == target && $0.certainty == .exact
        }
    })

    #expect(
        await loads.count == loadsBeforeExact,
        "verifying content identity must not build reader documents"
    )
}

@MainActor
@Test
func contextExactInsertKeepsUserSelectionChangedDuringVerification() async throws {
    let root = try exactTemporaryProject(["main.rs": twoCloseSource])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let gate = ContextExactGate()
    let identity = ContentIdentityGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve,
        contentIdentity: { file in await identity.read(file) }
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )
    model.tokenClicked(file: "main.rs", offset: exactByteOffset(of: "close();", in: twoCloseSource))
    #expect(await testWaitUntil("fuzzy candidates pending exact") {
        model.candidateCount == 2 && gate.count == 1
    })

    // The Exact reply names a definition the fuzzy list never produced.
    let exactTarget = exactByteOffset(of: "f<T>", in: twoCloseSource)
    gate.complete(0, with: exactEntry(file: "main.rs", byteOffset: exactTarget))
    #expect(await testWaitUntil("source verification suspended") { identity.pendingCount == 1 })
    model.selectNext()
    let chosen = try #require(model.displayedCandidate?.targetByteOffset)
    #expect(await releaseExactVerification(identity))
    #expect(await testWaitUntil("exact candidate inserted") { model.candidateCount == 3 })

    #expect(contextCandidates(model).first?.targetByteOffset == exactTarget)
    #expect(contextCandidates(model).first?.certainty == .exact)
    #expect(
        model.displayedCandidate?.targetByteOffset == chosen,
        "inserting an Exact candidate must keep the explicit user selection"
    )
}

@MainActor
@Test
func contextFuzzyCandidatesDoNotMixExcerptsFromDriftedBytes() async throws {
    let source = "fn target() {}\nfn main() { target(); }\n"
    let root = try exactTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        }
    )
    model.updateProjectState(.ready(session, context), root: root)

    // The target drifts on disk before its first Context lookup. The lookup
    // must keep the index-located line/column but must not excerpt the
    // drifted bytes under the indexed offsets.
    try "fn renamed() {}\nfn main() { renamed(); }\n"
        .write(to: root.appendingPathComponent("main.rs"), atomically: true, encoding: .utf8)
    model.tokenClicked(file: "main.rs", offset: exactByteOffset(of: "target", in: source))
    #expect(await testWaitUntil("drifted candidate displayed") {
        model.displayedCandidate != nil
    })

    #expect(model.displayedCandidate?.excerpt.isEmpty == true,
            "excerpt must not mix drifted disk bytes with indexed offsets")
    #expect(model.displayedCandidate?.line == 1)
}

@MainActor
@Test
func contextExactDependencyTargetProducesAnHonestCardAndExcerpt() async throws {
    let source = "fn target() {}\nfn main() { target(); }\n"
    let root = try exactTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let dependency = exactDependencyFixture()
    let dependencySource = try String(contentsOf: dependency, encoding: .utf8)
    let dependencyExcerptBytes = Array(
        dependencySource.trimmingCharacters(in: .newlines).utf8
    )
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    model.updateProjectState(.ready(session, context), root: root)

    model.tokenClicked(
        file: "main.rs",
        offset: exactByteOffset(of: "target();", in: source)
    )
    #expect(await testWaitUntil("model.candidateCount == 1 && gate.count == 1") { model.candidateCount == 1 && gate.count == 1 })
    gate.complete(0, with: exactEntry(
        file: dependency.path,
        byteOffset: exactByteOffset(
            of: "dependency_target",
            in: dependencySource
        )
    ))
    #expect(await testWaitUntil("model.displayedCandidate?.path == dependency.path") {
        model.displayedCandidate?.path == dependency.path
    })
    let candidate = try #require(model.displayedCandidate)

    #expect(model.candidateCount == 2)
    #expect(Array(candidate.excerpt.utf8) == dependencyExcerptBytes)
    #expect(candidate.label == "External · in dependency")
    #expect(candidate.provenanceBadge.contains("dependency-fixture"))
    #expect(candidate.provenanceBadge.contains("fake-exact"))
    #expect(candidate.provenanceBadge.contains("fake-1"))
    #expect(candidate.provenanceBadge.contains(
        "limitations: build scripts disabled; proc macros disabled"
    ))
}

/// A venv package under the project root, outside the index (F2).
private let underRootDependencySource = """
    def helper():
        pass

    def is_available():
        return True
    """
private let underRootDependencyPath = ".venv/lib/python3.10/site-packages/pkg/__init__.py"
private let underRootMainSource = """
    from pkg import helper
    import pkg

    def local_fn():
        pass

    helper()
    local_fn()
    pkg.cuda.is_available()
    """

@MainActor
private func underRootDependencyModel(
    exactResolver: @escaping ContextWindowModel.ExactResolver,
    readiness: (() -> String?)? = nil
) throws -> (model: ContextWindowModel, root: URL, dependency: String) {
    let root = try exactTemporaryPythonProject([
        "main.py": underRootMainSource,
        underRootDependencyPath: underRootDependencySource,
    ])
    let session = try ProjectIndexer().index(root: root, language: .python)
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: exactResolver,
        typeDefinitionReadiness: readiness
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )
    return (model, root, root.appendingPathComponent(underRootDependencyPath).path)
}

@MainActor
@Test
func contextKeepsAnUnindexedFileUnderTheRootAsADependencyTarget() async throws {
    let gate = ContextExactGate()
    let (model, root, dependency) = try underRootDependencyModel(exactResolver: gate.resolve)
    defer { try? FileManager.default.removeItem(at: root) }

    model.tokenClicked(
        file: "main.py",
        offset: exactByteOffset(of: "helper()", in: underRootMainSource)
    )
    #expect(await testWaitUntil("local import candidate pending exact") {
        model.candidateCount == 1 && gate.count == 1
    })
    gate.complete(0, with: exactEntry(
        file: dependency,
        byteOffset: exactByteOffset(of: "helper", in: underRootDependencySource)
    ))

    #expect(await testWaitUntil("dependency candidate displayed") {
        model.displayedCandidate?.path == dependency
    })
    #expect(exactLocationIsInDependency(model.displayedCandidate?.path ?? ""))
    #expect(model.displayedCandidate?.label == "External · in dependency")
    #expect(model.candidateCount == 2)
}

@MainActor
@Test
func contextStillReadsAnIndexedAbsolutePathAsTheProjectFile() async throws {
    let gate = ContextExactGate()
    let (model, root, _) = try underRootDependencyModel(exactResolver: gate.resolve)
    defer { try? FileManager.default.removeItem(at: root) }

    model.tokenClicked(
        file: "main.py",
        offset: exactByteOffset(of: "local_fn()\n", in: underRootMainSource)
    )
    #expect(await testWaitUntil("local candidate pending exact") {
        model.candidateCount == 1 && gate.count == 1
    })
    gate.complete(0, with: exactEntry(
        file: root.appendingPathComponent("main.py").path,
        byteOffset: exactByteOffset(of: "local_fn():", in: underRootMainSource)
    ))

    #expect(await testWaitUntil("project candidate upgraded to Exact") {
        model.displayedCandidate?.certainty == .exact
    })
    #expect(model.displayedCandidate?.path == "main.py")
    #expect(model.candidateCount == 1)
}

@MainActor
@Test
func commandClickOnAnImportBindingJumpsToTheExactDependencyWhenReady() async throws {
    let dependencyOffset = exactByteOffset(of: "helper", in: underRootDependencySource)
    let clicked = exactByteOffset(of: "helper\n", in: underRootMainSource)
    var dependency = ""
    let exact: ContextWindowModel.ExactResolver = { _, _, _, _ in
        .completed([exactEntry(file: dependency, byteOffset: dependencyOffset)])
    }

    let ready = try underRootDependencyModel(exactResolver: exact)
    defer { try? FileManager.default.removeItem(at: ready.root) }
    dependency = ready.dependency
    let jump = await ready.model.explicitJump(file: "main.py", offset: clicked)
    #expect(jump?.path == ready.dependency)

    let notReady = try underRootDependencyModel(
        exactResolver: exact,
        readiness: { "preparing" }
    )
    defer { try? FileManager.default.removeItem(at: notReady.root) }
    dependency = notReady.dependency
    let local = await notReady.model.explicitJump(file: "main.py", offset: clicked)
    #expect(local?.path == "main.py")
    #expect(local?.line == 1)
}

@MainActor
@Test
func commandClickOnAUseOfAnImportedNameJumpsToTheExactDependency() async throws {
    var dependency = ""
    let dependencyOffset = exactByteOffset(of: "helper", in: underRootDependencySource)
    let (model, root, path) = try underRootDependencyModel(exactResolver: { _, _, _, _ in
        .completed([exactEntry(file: dependency, byteOffset: dependencyOffset)])
    })
    defer { try? FileManager.default.removeItem(at: root) }
    dependency = path

    // The local answer is the import line, not a declaration.
    let jump = await model.explicitJump(
        file: "main.py",
        offset: exactByteOffset(of: "helper()", in: underRootMainSource)
    )

    #expect(jump?.path == path)
}

/// TypeScript binds an import specifier lexically, not as an import binding.
@MainActor
@Test
func commandClickOnATypeScriptImportSpecifierJumpsToTheDeclarationFile() async throws {
    let source = "import { Tokenizer } from \"tok\";\nnew Tokenizer();\n"
    let declaration = "export declare class Tokenizer {}\n"
    let root = try exactTemporaryTypeScriptProject([
        "main.ts": source,
        "node_modules/tok/index.d.ts": declaration,
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let dependency = root.appendingPathComponent("node_modules/tok/index.d.ts").path
    let session = try ProjectIndexer().index(root: root, language: .typescript)
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: { _, _, _, _ in
            .completed([exactEntry(
                file: dependency,
                byteOffset: exactByteOffset(of: "Tokenizer", in: declaration)
            )])
        }
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )

    let jump = await model.explicitJump(
        file: "main.ts",
        offset: exactByteOffset(of: "Tokenizer }", in: source)
    )

    #expect(jump?.path == dependency)
}

/// A server without typeDefinition: the import must not
/// park in a "not ready" type hop while the jump already opened the target.
@MainActor
@Test
func commandClickOnATypeScriptImportShowsTheDependencyTargetWhenTypeDefinitionIsUnsupported() async throws {
    let source = "import { Tokenizer } from \"tok\";\nnew Tokenizer();\n"
    let declaration = "export declare class Tokenizer {}\n"
    let root = try exactTemporaryTypeScriptProject([
        "main.ts": source,
        "node_modules/tok/index.d.ts": declaration,
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let dependency = root.appendingPathComponent("node_modules/tok/index.d.ts").path
    let session = try ProjectIndexer().index(root: root, language: .typescript)
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: { _, _, _, _ in
            .completed([exactEntry(
                file: dependency,
                byteOffset: exactByteOffset(of: "Tokenizer", in: declaration)
            )])
        },
        typeHopResolver: { session, file, offset, context in
            let result = try session.typeHop(file: file, offset: offset, context: context)
            let spelling = try? session.bindingSpelling(
                file: file, offset: offset, context: context
            )
            return ContextWindowModel.TypeHopAnswer(
                result: result,
                viaText: spelling?.text,
                viaKind: spelling?.kind,
                boundNote: spelling?.boundNote
            )
        },
        typeDefinitionResolver: { _, _, _, _ in .unsupported },
        typeDefinitionReadiness: { nil }
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )

    let jump = await model.explicitJump(
        file: "main.ts",
        offset: exactByteOffset(of: "Tokenizer }", in: source)
    )

    #expect(jump?.path == dependency)
    #expect(await testWaitUntil("Context shows the dependency target") {
        model.displayedCandidate?.path == dependency
    })
    #expect(model.activeTypeHop == nil)
}

@MainActor
@Test
func commandClickOnAUseOfATypeScriptImportedNameJumpsToTheDeclarationFile() async throws {
    let source = "import { Tokenizer } from \"tok\";\nlet t: Tokenizer | null = null;\n"
    let declaration = "export declare class Tokenizer {}\n"
    let root = try exactTemporaryTypeScriptProject([
        "main.ts": source,
        "node_modules/tok/index.d.ts": declaration,
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let dependency = root.appendingPathComponent("node_modules/tok/index.d.ts").path
    let session = try ProjectIndexer().index(root: root, language: .typescript)
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: { _, _, _, _ in
            .completed([exactEntry(
                file: dependency,
                byteOffset: exactByteOffset(of: "Tokenizer", in: declaration)
            )])
        }
    )
    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 1)),
        root: root
    )

    let jump = await model.explicitJump(
        file: "main.ts",
        offset: exactByteOffset(of: "Tokenizer |", in: source)
    )

    #expect(jump?.path == dependency)
}

/// `pkg` in `pkg.cuda.is_available()` is a name the index never records.
@MainActor
@Test
func commandClickOnAnIdentifierTheIndexDoesNotRecordAsksExact() async throws {
    var dependency = ""
    let (model, root, path) = try underRootDependencyModel(exactResolver: { _, _, _, _ in
        .completed([exactEntry(file: dependency, byteOffset: 0)])
    })
    defer { try? FileManager.default.removeItem(at: root) }
    dependency = path

    let jump = await model.explicitJump(
        file: "main.py",
        offset: exactByteOffset(of: "pkg.cuda", in: underRootMainSource)
    )

    #expect(jump?.path == path)
}

@MainActor
@Test
func commandClickWithoutALocalCandidateJumpsToAndShowsTheExactTarget() async throws {
    var dependency = ""
    let dependencyOffset = exactByteOffset(of: "is_available", in: underRootDependencySource)
    let (model, root, path) = try underRootDependencyModel(exactResolver: { _, _, _, _ in
        .completed([exactEntry(file: dependency, byteOffset: dependencyOffset)])
    })
    defer { try? FileManager.default.removeItem(at: root) }
    dependency = path

    let jump = await model.explicitJump(
        file: "main.py",
        offset: exactByteOffset(of: "is_available()", in: underRootMainSource)
    )

    #expect(jump?.path == path)
    #expect(await testWaitUntil("Context shows the Exact target") {
        model.displayedCandidate?.path == path
    })
    #expect(model.candidateCount == 1)
}

@MainActor
@Test
func contextExactUpgradeRejectsStaleRequestAndGeneration() async throws {
    let source = "fn alpha() {}\nfn beta() {}\nfn main() { alpha(); beta(); }"
    let root = try exactTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    model.updateProjectState(.ready(session, context), root: root)
    let alphaCall = exactByteOffset(of: "alpha();", in: source)
    let betaCall = exactByteOffset(of: "beta();", in: source)
    let alphaDefinition = exactByteOffset(of: "alpha() {}", in: source)
    let betaDefinition = exactByteOffset(of: "beta() {}", in: source)

    model.tokenClicked(file: "main.rs", offset: alphaCall)
    #expect(await testWaitUntil("gate.count == 1") { gate.count == 1 })
    model.tokenClicked(file: "main.rs", offset: betaCall)
    #expect(await testWaitUntil("gate.count == 2") { gate.count == 2 })
    gate.complete(0, with: exactEntry(
        file: "main.rs",
        byteOffset: alphaDefinition
    ))
    for _ in 0..<10 { await Task.yield() }
    #expect(model.displayedCandidate?.targetByteOffset == betaDefinition)
    #expect(model.displayedCandidate?.certainty != .exact)

    model.updateProjectState(
        .ready(session, exactQueryContext(for: session, generation: 2)),
        root: root
    )
    gate.complete(1, with: exactEntry(
        file: "main.rs",
        byteOffset: betaDefinition
    ))
    for _ in 0..<10 { await Task.yield() }
    #expect(model.displayedCandidate?.targetByteOffset == betaDefinition)
    #expect(model.displayedCandidate?.certainty != .exact)
}

@MainActor
@Test
func pinnedContextOnlyUpgradesItsDisplayedTargetInPlace() async throws {
    let source = "fn alpha() {}\nfn beta() {}\nfn main() { alpha(); beta(); }"
    let root = try exactTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = exactQueryContext(for: session, generation: 1)
    let gate = ContextExactGate()
    let model = ContextWindowModel(
        { session, file, offset, context in
            try session.resolve(file: file, offset: offset, context: context)
        },
        exactResolver: gate.resolve
    )
    model.updateProjectState(.ready(session, context), root: root)
    let alphaCall = exactByteOffset(of: "alpha();", in: source)
    let alphaDefinition = exactByteOffset(of: "alpha() {}", in: source)
    let dependency = exactDependencyFixture()
    let dependencySource = try String(contentsOf: dependency, encoding: .utf8)
    let dependencyDefinition = exactByteOffset(
        of: "dependency_target",
        in: dependencySource
    )
    model.tokenClicked(file: "main.rs", offset: alphaCall)
    #expect(await testWaitUntil("model.candidateCount == 1 && gate.count == 1") { model.candidateCount == 1 && gate.count == 1 })
    let original = try #require(model.displayedCandidate)

    model.setMode(.pinned)
    #expect(await testWaitUntil("gate.count == 2") { gate.count == 2 })
    gate.complete(1, with: exactEntry(
        file: dependency.path,
        byteOffset: dependencyDefinition
    ))
    for _ in 0..<10 { await Task.yield() }
    #expect(model.displayedCandidate?.symbol == original.symbol)
    #expect(model.displayedCandidate?.targetByteOffset == original.targetByteOffset)
    #expect(model.candidateCount == 1)
    #expect(model.displayedCandidate?.certainty != .exact)

    model.setMode(.follow)
    model.setMode(.pinned)
    #expect(await testWaitUntil("gate.count == 3") { gate.count == 3 })
    gate.complete(2, with: exactEntry(
        file: "main.rs",
        byteOffset: alphaDefinition
    ))
    #expect(await testWaitUntil("model.displayedCandidate?.certainty == .exact") { model.displayedCandidate?.certainty == .exact })
    #expect(model.displayedCandidate?.symbol == original.symbol)
    #expect(model.displayedCandidate?.targetByteOffset == original.targetByteOffset)
    #expect(model.candidateCount == 1)

    gate.complete(0, with: exactEntry(
        file: dependency.path,
        byteOffset: dependencyDefinition
    ))
    for _ in 0..<10 { await Task.yield() }
    #expect(model.displayedCandidate?.symbol == original.symbol)
    #expect(model.displayedCandidate?.targetByteOffset == original.targetByteOffset)
    #expect(model.candidateCount == 1)
}

final class ExactTestProvider: ExactProvider, @unchecked Sendable {
    var capabilities: ExactCapabilities {
        state.hasReferencesCapability
            ? [.definition, .references]
            : [.definition]
    }
    let language: LanguageID
    let toolVersion: String
    private let state: ExactProviderState

    init(
        language: LanguageID = .rust,
        toolVersion: String = "fake-1",
        state: ExactProviderState
    ) {
        self.language = language
        self.toolVersion = toolVersion
        self.state = state
    }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        state.makeSession(
            snapshot: snapshot,
            attribution: ExactAttribution(
                provider: "fake-exact",
                toolVersion: toolVersion,
                configFingerprint: profile.configFingerprint,
                environmentFingerprint: profile.environmentFingerprint,
                featureSelection: profile.featureSelection,
                environment: ExactAnalysisEnvironment(
                    trustMode: trustMode,
                    limitations: trustMode == .safe
                        ? [.buildScriptsDisabled, .procMacrosDisabled]
                        : []
                ),
                generatedAt: Date(timeIntervalSince1970: 0)
            )
        )
    }
}

final class ExactProviderState: @unchecked Sendable {
    typealias Behavior = @Sendable (Int, String, Int) throws -> ExactLocation?

    private let lock = NSLock()
    private let behavior: Behavior
    private let referencesValue: [ExactLocation]?
    private var prepares = 0
    private var definitions = 0
    private var modes: [String] = []
    private var features: [FeatureSelection] = []
    private var languages: [LanguageID] = []
    private var roots: [URL] = []
    private var requestFiles: [String] = []
    private var storedPrepareSnapshot: (any Snapshot)?
    private var closed: Set<Int> = []
    private weak var latestSession: ExactStateSession?
    /// Sessions switch warm only when set; otherwise the protocol default
    /// refuses and the coordinator starts a new one.
    let supportsSwitch: Bool
    /// Sessions start preparing (a server still loading) until
    /// `finishLoading()`.
    let startsLoading: Bool
    private var recordedSwitches: [(ordinal: Int, changes: [ExactFileChange], configChanged: Bool)] = []

    init(
        behavior: @escaping Behavior = { _, _, _ in
            ExactLocation(file: "main.rs", byteOffset: 0, line: 1, column: 1)
        },
        references: [ExactLocation]? = nil,
        supportsSwitch: Bool = false,
        startsLoading: Bool = false
    ) {
        self.behavior = behavior
        referencesValue = references
        self.supportsSwitch = supportsSwitch
        self.startsLoading = startsLoading
    }

    func finishLoading() {
        locked { latestSession }?.finishLoading()
    }

    var switches: [(ordinal: Int, changes: [ExactFileChange], configChanged: Bool)] {
        locked { recordedSwitches }
    }

    func recordSwitch(ordinal: Int, changes: [ExactFileChange], configChanged: Bool) {
        locked { recordedSwitches.append((ordinal, changes, configChanged)) }
    }

    var prepareCount: Int { locked { prepares } }
    var definitionCount: Int { locked { definitions } }
    var filesRequested: [String] { locked { requestFiles } }
    var latestPrepareSnapshot: (any Snapshot)? {
        locked { storedPrepareSnapshot }
    }
    var prepareLanguages: [LanguageID] { locked { languages } }
    var prepareRoots: [URL] { locked { roots } }
    var trustModes: [String] { locked { modes } }
    var featureSelections: [FeatureSelection] { locked { features } }
    var closedSessions: Set<Int> { locked { closed } }
    var references: [ExactLocation]? { referencesValue }
    var hasReferencesCapability: Bool { referencesValue != nil }

    func makeSession(
        snapshot: any Snapshot,
        attribution: ExactAttribution
    ) -> ExactStateSession {
        let ordinal = locked {
            prepares += 1
            storedPrepareSnapshot = snapshot
            let mode = switch attribution.environment.trustMode {
            case .safe: "safe"
            case .trusted: "trusted"
            }
            modes.append(mode)
            features.append(attribution.featureSelection)
            return prepares
        }
        let session = ExactStateSession(
            attribution: attribution,
            ordinal: ordinal,
            state: self
        )
        locked { latestSession = session }
        return session
    }

    func recordPrepare(language: LanguageID, root: URL) {
        locked {
            languages.append(language)
            roots.append(root)
        }
    }

    func define(ordinal: Int, file: String, byteOffset: Int) throws -> ExactLocation? {
        locked {
            definitions += 1
            requestFiles.append(file)
        }
        return try behavior(ordinal, file, byteOffset)
    }

    func close(ordinal: Int) {
        _ = locked { closed.insert(ordinal) }
    }

    func publishEnvironment(_ environment: ExactAnalysisEnvironment) {
        locked { latestSession }?.publishEnvironment(environment)
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

final class ExactStateSession: ExactSession, @unchecked Sendable {
    var negotiatedCapabilities: ExactCapabilities {
        state.hasReferencesCapability
            ? [.definition, .references]
            : [.definition]
    }
    var readiness: ExactReadiness {
        lock.lock()
        defer { lock.unlock() }
        return loading ? .preparing : .ready
    }
    private let lock = NSLock()
    private var loading: Bool
    private var readyObserver: (@Sendable () -> Void)?
    private var storedAttribution: ExactAttribution
    private var environmentObserver: (@Sendable (ExactAnalysisEnvironment) -> Void)?
    private let ordinal: Int
    private let state: ExactProviderState

    var attribution: ExactAttribution {
        lock.lock()
        defer { lock.unlock() }
        return storedAttribution
    }

    var onEnvironmentChange: (@Sendable (ExactAnalysisEnvironment) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return environmentObserver
        }
        set {
            lock.lock()
            environmentObserver = newValue
            let environment = storedAttribution.environment
            lock.unlock()
            newValue?(environment)
        }
    }

    init(
        attribution: ExactAttribution,
        ordinal: Int,
        state: ExactProviderState
    ) {
        storedAttribution = attribution
        self.ordinal = ordinal
        self.state = state
        loading = state.startsLoading
    }

    var onReady: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return readyObserver
        }
        set {
            lock.lock()
            readyObserver = newValue
            let ready = !loading
            lock.unlock()
            if ready { newValue?() }
        }
    }

    func finishLoading() {
        lock.lock()
        loading = false
        let observer = readyObserver
        lock.unlock()
        observer?()
    }

    func definition(
        file: String,
        byteOffset: Int
    ) throws -> ExactDefinitionQueryResult {
        .completed(try state.define(
            ordinal: ordinal,
            file: file,
            byteOffset: byteOffset
        ).map { [ExactTarget(location: $0)] } ?? [])
    }

    func implementations(
        file: String,
        byteOffset: Int
    ) throws -> [ExactLocation]? {
        nil
    }

    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool
    ) throws -> [ExactLocation]? {
        state.references
    }

    func prepareCallHierarchy(
        file: String,
        byteOffset: Int
    ) throws -> [ExactCallHierarchyItem]? {
        nil
    }

    func incomingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? {
        nil
    }

    func outgoingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? {
        nil
    }

    func publishEnvironment(_ environment: ExactAnalysisEnvironment) {
        lock.lock()
        storedAttribution = ExactAttribution(
            provider: storedAttribution.provider,
            toolVersion: storedAttribution.toolVersion,
            configFingerprint: storedAttribution.configFingerprint,
            environmentFingerprint: storedAttribution.environmentFingerprint,
            featureSelection: storedAttribution.featureSelection,
            environment: environment,
            generatedAt: storedAttribution.generatedAt
        )
        let observer = environmentObserver
        lock.unlock()
        observer?(environment)
    }

    func switchSnapshot(
        to snapshot: any Snapshot,
        profile: ExactProfileKey,
        changes: [ExactFileChange],
        configChanged: Bool,
        prepareFiles: () throws -> Void
    ) throws {
        guard state.supportsSwitch else {
            throw ExactError.unavailable("warm switch unsupported")
        }
        try prepareFiles()
        lock.lock()
        storedAttribution = ExactAttribution(
            provider: storedAttribution.provider,
            toolVersion: storedAttribution.toolVersion,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint,
            featureSelection: storedAttribution.featureSelection,
            environment: storedAttribution.environment,
            generatedAt: storedAttribution.generatedAt
        )
        lock.unlock()
        state.recordSwitch(
            ordinal: ordinal,
            changes: changes,
            configChanged: configChanged
        )
    }

    /// The ordinal stands in for a pid; tests read memory through
    /// `ExactCoordinator.memoryFootprint`.
    var processIdentifier: Int32? { Int32(ordinal) }
    func cancel() {}
    func close() { state.close(ordinal: ordinal) }
}

private final class ExactVersionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String

    init(_ value: String) { stored = value }

    var value: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

private final class ExactSnapshotFactoryState: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: String]
    private var identifiers: [SnapshotID] = []

    init(files: [String: String]) { self.files = files }

    var snapshotIDs: [SnapshotID] {
        lock.lock()
        defer { lock.unlock() }
        return identifiers
    }

    func replaceFile(_ path: String, content: String) {
        lock.lock()
        files[path] = content
        lock.unlock()
    }

    func make(root: URL, revision: String?) throws -> any Snapshot {
        lock.lock()
        let snapshot = ExactTestSnapshot(files: files)
        identifiers.append(snapshot.snapshotID)
        lock.unlock()
        return snapshot
    }
}

private final class ExactTestSnapshot: Snapshot, @unchecked Sendable {
    let snapshotID = SnapshotID(rawValue: UUID())
    let objectFormat = GitObjectFormat.sha1
    let sourceKind = SourceKind.untracked
    private let files: [String: [UInt8]]
    private let storedConfigurationPaths: [String]?

    init(files: [String: String], configurationPaths: [String]? = nil) {
        self.files = files.mapValues { Array($0.utf8) }
        self.storedConfigurationPaths = configurationPaths?.sorted()
    }

    var configurationPaths: [String] {
        storedConfigurationPaths ?? []
    }

    func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] {
        files.keys.sorted().map { path in
            (path, ContentID.sha256(of: files[path]!), .regular)
        }
    }

    func readBytes(path: String) throws -> [UInt8] {
        guard let bytes = files[path] else { throw ExactTestError.missing(path) }
        return bytes
    }
}

private final class BlockingExactProvider: ExactProvider, @unchecked Sendable {
    let language: LanguageID = .rust
    let capabilities: ExactCapabilities = [.definition]
    let toolVersion = "blocking-1"
    private let session: BlockingExactSession

    init(session: BlockingExactSession) { self.session = session }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        session.attribution = ExactAttribution(
            provider: "blocking",
            toolVersion: toolVersion,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint,
            featureSelection: profile.featureSelection,
            environment: ExactAnalysisEnvironment(
                trustMode: trustMode,
                limitations: [.buildScriptsDisabled, .procMacrosDisabled]
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        return session
    }
}

private final class BlockingExactSession: ExactSession, @unchecked Sendable {
    let negotiatedCapabilities: ExactCapabilities = [.definition]
    private let condition = NSCondition()
    private var didStart = false
    private var released = false
    var attribution = exactAttribution()
    let readiness: ExactReadiness = .ready

    var started: Bool {
        condition.lock()
        defer { condition.unlock() }
        return didStart
    }

    func definition(
        file: String,
        byteOffset: Int
    ) throws -> ExactDefinitionQueryResult {
        condition.lock()
        didStart = true
        condition.broadcast()
        let deadline = Date().addingTimeInterval(120)
        while !released, condition.wait(until: deadline) {}
        if !released { Issue.record("Hang fuse expired waiting for definition release") }
        condition.unlock()
        return .completed([ExactTarget(location: ExactLocation(
            file: file,
            byteOffset: 0,
            line: 1,
            column: 1
        ))])
    }

    func implementations(
        file: String,
        byteOffset: Int
    ) throws -> [ExactLocation]? {
        nil
    }

    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool
    ) throws -> [ExactLocation]? {
        nil
    }

    func prepareCallHierarchy(
        file: String,
        byteOffset: Int
    ) throws -> [ExactCallHierarchyItem]? {
        nil
    }

    func incomingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? {
        nil
    }

    func outgoingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? {
        nil
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    func cancel() {}
    func close() {}
}

@MainActor
private final class ContextExactGate {
    private var continuations: [
        Int: CheckedContinuation<ExactCoordinator.DefinitionResult?, Never>
    ] = [:]
    private var nextID = 0

    var count: Int { nextID }
    private(set) var batches: [ExactRequestBatch] = []

    func resolve(
        file: String,
        offset: UInt32,
        generation: UInt64,
        batch: ExactRequestBatch
    ) async -> ExactCoordinator.DefinitionResult? {
        let id = nextID
        nextID += 1
        batches.append(batch)
        return await withCheckedContinuation { continuations[id] = $0 }
    }

    func complete(_ id: Int, with entry: ExactOverlay.Entry?) {
        continuations.removeValue(forKey: id)?.resume(
            returning: .completed(entry.map { [$0] } ?? [])
        )
    }
}

private actor ReaderDocumentLoadCounter {
    private(set) var count = 0

    func load(_ file: URL, languageMode: LanguageMode) -> ReaderDocument? {
        count += 1
        guard let data = try? Data(contentsOf: file) else { return nil }
        return ReaderDocument(bytes: Array(data), languageMode: languageMode)
    }
}

/// Suspends Context Exact content verification until the test releases it;
/// released reads report the file's current bytes.
@MainActor
private final class ContentIdentityGate {
    private var pending: [(file: URL, continuation: CheckedContinuation<ContentID?, Never>)] = []
    private(set) var requestCount = 0

    var pendingCount: Int { pending.count }

    func read(_ file: URL) async -> ContentID? {
        requestCount += 1
        return await withCheckedContinuation { pending.append((file, $0)) }
    }

    func releaseAll() {
        let released = pending
        pending = []
        for entry in released {
            let bytes = (try? Data(contentsOf: entry.file)).map { [UInt8]($0) }
            entry.continuation.resume(returning: bytes.map { ContentID.sha256(of: $0) })
        }
    }
}

private struct ExactTestFixture {
    let root: URL
    let files = [
        "Cargo.toml": "[package]\nname='exact-test'\nversion='0.1.0'\n",
        "main.rs": "fn target() {}\nfn main() { target(); }\n",
    ]
    let trustRegistry: TrustRegistry
    let trustFile: URL

    init() throws {
        root = try exactTemporaryProject(files)
        trustFile = root.appendingPathComponent("trust.json")
        trustRegistry = TrustRegistry(fileURL: trustFile)
    }

    @MainActor
    func coordinator(
        state: ExactProviderState,
        sandboxAvailable: @escaping @Sendable () -> Bool = { true }
    ) -> ExactCoordinator {
        ExactCoordinator(
            providerFactory: { _, _ in ExactTestProvider(state: state) },
            snapshotFactory: ExactSnapshotFactoryState(files: files).make,
            sandboxAvailable: sandboxAvailable,
            trustRegistry: trustRegistry
        )
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private func exactEntry(
    file: String,
    byteOffset: UInt32,
    origin: ExactOrigin = .worktree,
    featureSelection: FeatureSelection = .defaultFeatures
) -> ExactOverlay.Entry {
    ExactOverlay.Entry(
        location: ExactLocation(
            file: file,
            byteOffset: Int(byteOffset),
            line: 1,
            column: Int(byteOffset) + 1
        ),
        attribution: ExactAttribution(
            provider: "fake-exact",
            toolVersion: "fake-1",
            configFingerprint: "config",
            environmentFingerprint: "environment",
            featureSelection: featureSelection,
            environment: exactAttribution().environment,
            generatedAt: Date(timeIntervalSince1970: 0)
        ),
        origin: origin
    )
}

private func exactAttribution() -> ExactAttribution {
    ExactAttribution(
        provider: "fake-exact",
        toolVersion: "fake-1",
        configFingerprint: "config",
        environmentFingerprint: "environment",
        environment: ExactAnalysisEnvironment(
            trustMode: .safe,
            limitations: [.buildScriptsDisabled, .procMacrosDisabled]
        ),
        generatedAt: Date(timeIntervalSince1970: 0)
    )
}

private func exactAnalysisProfile(
    language: LanguageID,
    projectUnitName: String = "exact-test",
    configFingerprint: String = "analysis-config",
    environmentFingerprint: String = "analysis-environment",
    featureSelection: FeatureSelection = .defaultFeatures
) -> AnalysisProfile {
    AnalysisProfile(
        language: language,
        projectRoot: PathID(rawValue: 0),
        projectUnitName: projectUnitName,
        configFingerprint: configFingerprint,
        environmentFingerprint: environmentFingerprint,
        featureSelection: featureSelection,
        featureNames: [],
        edition: nil,
        trustMode: .safe
    )
}

private func exactReuseKey(
    language: LanguageID = .rust,
    analysisProfileID: AnalysisProfileID = exactAnalysisProfile(language: .rust).id,
    environmentFingerprint: String = "environment",
    featureSelection: FeatureSelection = .defaultFeatures
) -> ExactOverlay.ReuseKey {
    return ExactOverlay.ReuseKey(
        versionIdentity: "worktree:/fixture",
        language: language,
        analysisProfileID: analysisProfileID,
        configFingerprint: "config",
        environmentFingerprint: environmentFingerprint,
        featureSelection: featureSelection,
        trustMode: .safe,
        toolVersion: "fake-1"
    )
}

@MainActor
private func exactSymbols(_ model: ContextWindowModel) -> [SymbolOccurrenceID] {
    guard case let .candidates(candidates, _) = model.stage else { return [] }
    return candidates.compactMap(\.symbol)
}

private func exactTemporaryProject(_ files: [String: String]) throws -> URL {
    _ = isolatedIndexCacheRoot
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightExactCoordinatorTests-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try "[package]\nname='exact-test'\nversion='0.1.0'\n".write(
        to: root.appendingPathComponent("Cargo.toml"),
        atomically: true,
        encoding: .utf8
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

private func exactTemporaryPythonProject(
    _ files: [String: String]
) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightExactCoordinatorPythonTests-\(UUID().uuidString)",
        isDirectory: true
    )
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

private func exactTemporaryTypeScriptProject(
    _ files: [String: String]
) throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightExactCoordinatorTypeScriptTests-\(UUID().uuidString)",
        isDirectory: true
    )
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

private func exactPythonProfile(
    language: LanguageID,
    projectUnitName: String = "python-test",
    configFingerprint: String,
    environmentFingerprint: String
) -> AnalysisProfile {
    AnalysisProfile(
        language: language,
        projectRoot: PathID(rawValue: 0),
        projectUnitName: projectUnitName,
        configFingerprint: configFingerprint,
        environmentFingerprint: environmentFingerprint,
        featureSelection: .defaultFeatures,
        featureNames: [],
        edition: nil,
        trustMode: .safe
    )
}

private func exactTypeScriptProfile(
    language: LanguageID,
    projectUnitName: String = "typescript-test",
    configFingerprint: String,
    environmentFingerprint: String
) -> AnalysisProfile {
    AnalysisProfile(
        language: language,
        projectRoot: PathID(rawValue: 0),
        projectUnitName: projectUnitName,
        configFingerprint: configFingerprint,
        environmentFingerprint: environmentFingerprint,
        featureSelection: .defaultFeatures,
        featureNames: [],
        edition: nil,
        trustMode: .safe
    )
}

func exactDependencyFixture() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(
            "Tests/CodeInsightExactTests/Fixtures/fake-registry/registry/src/"
                + "index.crates.io-1949cf8c6b5b557f/"
                + "dependency-fixture-1.2.3/src/lib.rs"
        )
}

private func exactGit(_ root: URL, _ arguments: String...) throws {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.environment = hermeticGitEnvironment
    process.arguments = arguments
    process.currentDirectoryURL = root
    process.standardOutput = output
    process.standardError = output
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw ExactTestError.git(
            String(
                data: output.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? "git failed"
        )
    }
}

private func exactQueryContext(
    for session: EngineSession,
    generation: UInt64
) -> QueryContext {
    QueryContext(
        snapshotID: session.snapshotID,
        analysisProfileID: session.analysisProfile.id,
        generation: generation
    )
}

private func exactByteOffset(of needle: String, in source: String) -> UInt32 {
    let range = source.range(of: needle)!
    return UInt32(source[..<range.lowerBound].utf8.count)
}

private func exactCompletedEntry(
    _ result: ExactCoordinator.DefinitionResult?
) -> ExactOverlay.Entry? {
    guard case .completed(let entries) = result else { return nil }
    return entries.first
}

private enum ExactTestError: Error {
    case missing(String)
    case git(String)
}

/// P2: definition and typeDefinition caches never shadow each other, even
/// for the same reuse key and position.
@Test
func coordinatorKeepsTypeDefinitionCacheSeparate() {
    var overlay = ExactOverlay()
    let key = ExactOverlay.ReuseKey(
        versionIdentity: "worktree",
        language: .rust,
        analysisProfileID: AnalysisProfileID(rawValue: UUID()),
        configFingerprint: "config",
        environmentFingerprint: "",
        featureSelection: .defaultFeatures,
        trustMode: .safe,
        toolVersion: "test"
    )
    let definitionEntry = ExactOverlay.Entry(
        location: ExactLocation(file: "def.rs", byteOffset: 10, line: 1, column: 11),
        attribution: ExactAttribution(
            provider: "fake",
            toolVersion: "test",
            configFingerprint: "config",
            environmentFingerprint: "",
            environment: ExactAnalysisEnvironment(
                trustMode: .safe,
                limitations: []
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        ),
        origin: .worktree
    )
    let typeDefinitionEntry = ExactOverlay.Entry(
        location: ExactLocation(file: "type.rs", byteOffset: 20, line: 2, column: 3),
        attribution: definitionEntry.attribution,
        origin: .worktree
    )
    overlay.store([definitionEntry], for: key, file: "main.rs", byteOffset: 0)
    overlay.store([typeDefinitionEntry], for: key, file: "main.rs", byteOffset: 0, ofType: true)

    #expect(overlay.definition(for: key, file: "main.rs", byteOffset: 0)?
        .first?.location.file == "def.rs")
    #expect(overlay.definition(for: key, file: "main.rs", byteOffset: 0, ofType: true)?
        .first?.location.file == "type.rs")
    // Storing one does not evict the other.
    overlay.store([], for: key, file: "main.rs", byteOffset: 0, ofType: true)
    #expect(overlay.definition(for: key, file: "main.rs", byteOffset: 0) != nil)
}

@MainActor
@Test
func exactCoordinatorBorrowsWorkspaceNodeModulesAndKeepsTheirDeclarationsAsDependencies()
    async throws
{
    let root = try exactTemporaryProject([
        "package.json": "{}\n",
        "tsconfig.json": "{ \"compilerOptions\": {} }\n",
        "src/main.ts": "import { Tokenizer } from 'lib'\n",
        "src/types.d.ts": "export declare const local: number\n",
        ".gitignore": "node_modules/\ncache/\n",
        "node_modules/lib/index.d.ts": "export declare class Tokenizer {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    try exactGit(root, "init", "-q")
    try exactGit(root, "config", "user.name", "CodeInsight Tests")
    try exactGit(root, "config", "user.email", "tests@codeinsight.invalid")
    try exactGit(root, "add", "-A")
    try exactGit(root, "commit", "-q", "-m", "fixture")
    let snapshot = try CommitSnapshot(repositoryURL: root)
    let profile = try ExactProfileKey(snapshot: snapshot, language: .typescript)
    let store = CheckoutStore(parentURL: root.appendingPathComponent("cache/checkouts"))
    let modules = root.appendingPathComponent("node_modules", isDirectory: true)
    // Most npm packages ship only declarations: a `.d.ts` dependency is a
    // jump target, a project `.d.ts` is still not a source.
    let dependency = modules.appendingPathComponent("lib/index.d.ts")
    // tsserver answers with the workspace's real path, which lies under
    // the project root although no snapshot holds it.
    let state = ExactProviderState { _, _, byteOffset in
        byteOffset == 0
            ? ExactLocation(file: "src/types.d.ts", byteOffset: 21, line: 1, column: 22)
            : ExactLocation(file: dependency.path, byteOffset: 21, line: 1, column: 22)
    }
    let coordinator = ExactCoordinator(
        providerFactory: { _, language in
            ExactTestProvider(language: language, state: state)
        },
        snapshotFactory: { root, revision in
            if let revision {
                try CommitSnapshot(repositoryURL: root, revision: revision)
            } else {
                try WorktreeSnapshot(repositoryURL: root)
            }
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(fileURL: root.appendingPathComponent("trust.json")),
        checkoutStore: store
    )
    let analysisProfile = exactTypeScriptProfile(
        language: .typescript,
        configFingerprint: profile.configFingerprint,
        environmentFingerprint: profile.environmentFingerprint
    )

    for (generation, revision) in [(UInt64(1), "HEAD" as String?), (2, nil)] {
        try coordinator.prepare(
            projectURL: root,
            revision: revision,
            analysisProfile: analysisProfile,
            generation: generation
        )
        #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })
        let result = await coordinator.definition(
            file: "src/main.ts",
            byteOffset: 9,
            generation: generation
        )
        let file = try #require(exactCompletedEntry(result)?.location.file)
        #expect(file == dependency.path, "revision \(revision ?? "worktree")")
        #expect(exactLocationIsInDependency(file))
        let local = await coordinator.definition(
            file: "src/main.ts",
            byteOffset: 0,
            generation: generation
        )
        guard case .completed(let localEntries) = local else {
            Issue.record("project .d.ts definition did not complete")
            return
        }
        #expect(localEntries.isEmpty, "revision \(revision ?? "worktree")")
        #expect(coordinator.isDependencyFile(dependency))
        #expect(!coordinator.isDependencyFile(root.appendingPathComponent("src/main.ts")))
        if revision != nil {
            let checkout = try #require(store.liveDirectories().first)
            #expect(try FileManager.default.destinationOfSymbolicLink(
                atPath: checkout.appendingPathComponent("node_modules").path
            ) == modules.standardizedFileURL.path)
        }
    }
    await coordinator.shutdownAndWait()
}

// MARK: S2 — warm switch and the two slots

/// A repository with three commits: `HEAD~2`, `HEAD~1` (`src/lib.rs`
/// changes, `src/new.rs` appears) and `HEAD` (adds `Cargo.lock`), plus a
/// checkout store outside it.
private struct WarmSwitchFixture {
    let root: URL
    let store: CheckoutStore
    let trustFile: URL
    let trustRegistry: TrustRegistry

    init() throws {
        root = try exactTemporaryProject([
            "src/lib.rs": "pub fn target() {}\n",
            "src/main.rs": "use exact_test::target;\nfn main() { target(); }\n",
        ])
        try exactGit(root, "init", "-q")
        try exactGit(root, "config", "user.name", "CodeInsight Tests")
        try exactGit(root, "config", "user.email", "tests@codeinsight.invalid")
        try exactGit(root, "add", "-A")
        try exactGit(root, "commit", "-q", "-m", "first")
        try "// moved\npub fn target() {}\n".write(
            to: root.appendingPathComponent("src/lib.rs"),
            atomically: true,
            encoding: .utf8
        )
        try "pub fn added() {}\n".write(
            to: root.appendingPathComponent("src/new.rs"),
            atomically: true,
            encoding: .utf8
        )
        try exactGit(root, "add", "-A")
        try exactGit(root, "commit", "-q", "-m", "second")
        try "version = 3\n".write(
            to: root.appendingPathComponent("Cargo.lock"),
            atomically: true,
            encoding: .utf8
        )
        try exactGit(root, "add", "-A")
        try exactGit(root, "commit", "-q", "-m", "lock")
        store = CheckoutStore(
            parentURL: root.deletingLastPathComponent()
                .appendingPathComponent("\(root.lastPathComponent)-checkouts")
        )
        trustFile = root.deletingLastPathComponent()
            .appendingPathComponent("\(root.lastPathComponent)-trust.json")
        trustRegistry = TrustRegistry(fileURL: trustFile)
    }

    @MainActor
    func coordinator(state: ExactProviderState) -> ExactCoordinator {
        ExactCoordinator(
            providerFactory: { _, _ in ExactTestProvider(state: state) },
            snapshotFactory: { root, revision in
                if let revision {
                    return try CommitSnapshot(repositoryURL: root, revision: revision)
                }
                return try WorktreeSnapshot(repositoryURL: root)
            },
            sandboxAvailable: { true },
            trustRegistry: trustRegistry,
            checkoutStore: store
        )
    }

    func oid(_ revision: String) throws -> String {
        try CommitSnapshot(repositoryURL: root, revision: revision).commitOID.hex
    }

    func remove() {
        try? store.removeAll()
        try? FileManager.default.removeItem(at: store.parentURL)
        try? FileManager.default.removeItem(at: trustFile)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
@Test
func exactCoordinatorSwitchesTheCheckoutSessionWarmAcrossCommits() async throws {
    let fixture = try WarmSwitchFixture()
    defer { fixture.remove() }
    let state = ExactProviderState(
        behavior: { _, _, _ in
            ExactLocation(file: "src/lib.rs", byteOffset: 0, line: 1, column: 1)
        },
        supportsSwitch: true
    )
    let coordinator = fixture.coordinator(state: state)

    coordinator.prepare(projectURL: fixture.root, revision: "HEAD~2", generation: 1)
    #expect(await testWaitUntil("first commit ready") {
        coordinator.readiness == .ready
    })
    coordinator.prepare(projectURL: fixture.root, revision: "HEAD~1", generation: 2)
    #expect(await testWaitUntil("second commit ready") {
        coordinator.readiness == .ready && state.switches.count == 1
    })

    // One server followed both commits; nothing closed.
    #expect(state.prepareCount == 1)
    #expect(state.closedSessions.isEmpty)
    let checkout = try #require(fixture.store.liveDirectories().first)
    let changes = try #require(state.switches.first).changes
    #expect(changes == [
        ExactFileChange(url: checkout.appendingPathComponent("src/lib.rs"), kind: .changed),
        ExactFileChange(url: checkout.appendingPathComponent("src/new.rs"), kind: .created),
    ])
    #expect(try String(
        contentsOf: checkout.appendingPathComponent("src/lib.rs"),
        encoding: .utf8
    ) == "// moved\npub fn target() {}\n")

    let result = await coordinator.definition(
        file: "src/main.rs",
        byteOffset: 0,
        generation: 2
    )
    #expect(exactCompletedEntry(result)?.origin == .materialized(
        commitOID: try fixture.oid("HEAD~1")
    ))
    // A request from before the switch is turned away.
    #expect(await coordinator.definition(
        file: "src/main.rs",
        byteOffset: 0,
        generation: 1
    ) == nil)
}

@MainActor
@Test
func exactCoordinatorSwitchesWarmAcrossCargoLockButRestartsForFeaturesOrTrust()
    async throws
{
    let fixture = try WarmSwitchFixture()
    defer { fixture.remove() }
    let state = ExactProviderState(supportsSwitch: true)
    let coordinator = fixture.coordinator(state: state)

    coordinator.prepare(projectURL: fixture.root, revision: "HEAD~1", generation: 1)
    #expect(await testWaitUntil("HEAD~1 ready") { coordinator.readiness == .ready })

    // HEAD adds Cargo.lock; rust-analyzer reloads it like the manifest.
    coordinator.prepare(projectURL: fixture.root, revision: "HEAD", generation: 2)
    #expect(await testWaitUntil("Cargo.lock switch") {
        coordinator.readiness == .ready && state.switches.count == 1
    })
    #expect(state.prepareCount == 1)
    #expect(state.closedSessions.isEmpty)

    coordinator.prepare(
        projectURL: fixture.root,
        revision: "HEAD",
        featureSelection: .allFeatures,
        generation: 3
    )
    #expect(await testWaitUntil("feature restart") {
        coordinator.readiness == .ready && state.prepareCount == 2
    })
    #expect(state.closedSessions == [1])

    try await coordinator.grantTrust(fixture.root)
    coordinator.prepare(
        projectURL: fixture.root,
        revision: "HEAD",
        featureSelection: .allFeatures,
        generation: 4
    )
    #expect(await testWaitUntil("trust restart") {
        coordinator.readiness == .ready && state.prepareCount == 3
    })
    #expect(state.closedSessions == [1, 2])
    #expect(state.trustModes.last == "trusted")
    #expect(state.switches.count == 1)
}

@Test
func exactReuseKeyIgnoresTheLockFileOnlyForRust() {
    func key(_ language: LanguageID, environment: String) -> ExactOverlay.ReuseKey {
        ExactOverlay.ReuseKey(
            versionIdentity: environment,
            language: language,
            analysisProfileID: exactAnalysisProfile(language: language).id,
            configFingerprint: "config",
            environmentFingerprint: environment,
            featureSelection: .defaultFeatures,
            trustMode: .safe,
            toolVersion: "fake-1"
        )
    }
    #expect(key(.rust, environment: "lock-1").allowsWarmSwitch(to: key(.rust, environment: "lock-2")))
    #expect(!key(.python, environment: "uv-1").allowsWarmSwitch(to: key(.python, environment: "uv-2")))
    #expect(!key(.typescript, environment: "bun-1").allowsWarmSwitch(to: key(.typescript, environment: "bun-2")))
}

@MainActor
@Test
func exactCoordinatorReleasesAParkedSlotWhoseServerHoldsMoreThanTheMemoryLimit()
    async throws
{
    let fixture = try WarmSwitchFixture()
    defer { fixture.remove() }
    let state = ExactProviderState(supportsSwitch: true)
    let coordinator = fixture.coordinator(state: state)
    var footprint: [Int32: UInt64] = [:]
    coordinator.memoryFootprint = { footprint[$0] }

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("workspace ready") { coordinator.readiness == .ready })
    coordinator.prepare(projectURL: fixture.root, revision: "HEAD", generation: 2)
    #expect(await testWaitUntil("commit ready") {
        coordinator.readiness == .ready && state.prepareCount == 2
    })

    // Session 1 (workspace) is parked, session 2 (checkout) is active.
    footprint = [1: ExactCoordinator.standbyMemoryLimit, 2: 8 << 30]
    coordinator.releaseStandby(now: Date())
    #expect(coordinator.hasSession(in: .worktree))
    #expect(coordinator.hasSession(in: .checkout))

    footprint[1] = ExactCoordinator.standbyMemoryLimit + 1
    coordinator.releaseStandby(now: Date())
    #expect(!coordinator.hasSession(in: .worktree))
    #expect(coordinator.hasSession(in: .checkout))
    #expect(await testWaitUntil("parked server closed") { state.closedSessions == [1] })
}

/// The standby limit reads a real process's footprint. Compression, the
/// reason for footprint over resident size, cannot be forced here.
@Test
func physicalFootprintGrowsWithTouchedMemoryAndIsNilForAMissingProcess() throws {
    let pid = getpid()
    let before = try #require(physicalFootprint(of: pid))
    let size = 256 << 20
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 4096)
    defer { buffer.deallocate() }
    for page in stride(from: 0, to: size, by: 4096) {
        buffer.storeBytes(of: 1, toByteOffset: page, as: UInt8.self)
    }
    let after = try #require(physicalFootprint(of: pid))

    #expect(after > before + (200 << 20))
    #expect(physicalFootprint(of: Int32.max) == nil)
}

@MainActor
@Test
func exactCoordinatorReactivatesTheParkedWorkspaceSessionThroughASwitch()
    async throws
{
    let fixture = try WarmSwitchFixture()
    defer { fixture.remove() }
    let state = ExactProviderState(supportsSwitch: true)
    let coordinator = fixture.coordinator(state: state)

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("workspace ready") { coordinator.readiness == .ready })
    coordinator.prepare(projectURL: fixture.root, revision: "HEAD", generation: 2)
    #expect(await testWaitUntil("commit ready") {
        coordinator.readiness == .ready && state.prepareCount == 2
    })
    // The workspace session waits in its slot.
    #expect(state.closedSessions.isEmpty)
    #expect(coordinator.hasSession(in: .worktree))

    try "pub fn target() {}\npub fn edited() {}\n".write(
        to: fixture.root.appendingPathComponent("src/lib.rs"),
        atomically: true,
        encoding: .utf8
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 3)
    #expect(await testWaitUntil("workspace reactivated") {
        coordinator.readiness == .ready && state.switches.count == 1
    })
    // Coming back is a switch of session 1 over what changed on disk
    // meanwhile, not a new server.
    #expect(state.prepareCount == 2)
    let reactivation = try #require(state.switches.first)
    #expect(reactivation.ordinal == 1)
    #expect(reactivation.changes == [ExactFileChange(
        url: fixture.root.appendingPathComponent("src/lib.rs"),
        kind: .changed
    )])
    #expect(coordinator.hasSession(in: .checkout))

    // The parked checkout session closes after the idle limit; the active
    // one stays.
    coordinator.releaseStandby(now: Date())
    #expect(coordinator.hasSession(in: .checkout))
    coordinator.releaseStandby(
        now: Date().addingTimeInterval(ExactCoordinator.standbyIdleLimit + 1)
    )
    #expect(!coordinator.hasSession(in: .checkout))
    #expect(await testWaitUntil("standby closed") { state.closedSessions == [2] })

    // Revoking trust closes both slots.
    coordinator.prepare(projectURL: fixture.root, revision: "HEAD", generation: 4)
    #expect(await testWaitUntil("commit again") {
        coordinator.readiness == .ready && state.prepareCount == 3
    })
    await coordinator.stopWorkspaces(rootedAt: fixture.root)
    #expect(state.closedSessions == [1, 2, 3])
    #expect(!coordinator.hasSession(in: .worktree))
    #expect(!coordinator.hasSession(in: .checkout))
}

@MainActor
@Test
func exactCoordinatorFinishesACrashRestartWhoseRequestWasCancelled() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState { ordinal, _, _ in
        if ordinal == 1 { throw LSPError.processExited(9, "test crash") }
        return ExactLocation(file: "main.rs", byteOffset: 0, line: 1, column: 1)
    }
    let coordinator = fixture.coordinator(state: state)
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    try #require(await testWaitUntil("ready") { coordinator.readiness == .ready })

    let batch = ExactRequestBatch()
    let request = Task {
        await coordinator.definition(file: "main.rs", byteOffset: 0, generation: 1, batch: batch)
    }
    try #require(await testWaitUntil("restart begins") { coordinator.readiness == .preparing })
    batch.cancel()
    guard case .cancelled = await request.value else {
        Issue.record("a cancelled request should report cancelled")
        return
    }
    for _ in 0..<200 where coordinator.readiness != .ready {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(coordinator.readiness == .ready)
    #expect(state.prepareCount == 2)

    // The restarted session serves the next request without another restart.
    guard case .completed = await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 1
    ) else {
        Issue.record("restarted session did not answer")
        return
    }
    #expect(state.prepareCount == 2)
}

@MainActor
@Test
func exactCoordinatorReportsTheStatusReasonWithoutASession() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let coordinator = fixture.coordinator(state: ExactProviderState())
    let reason = localized("model.exact.noProject")
    #expect(await coordinator.hover(
        file: "main.rs", byteOffset: 0, generation: 0, batch: ExactRequestBatch()
    ) == .unavailable(reason))
    guard case .unavailable(reason) = await coordinator.definition(
        file: "main.rs", byteOffset: 0, generation: 0
    ), case .unavailable(reason) = await coordinator.typeDefinition(
        file: "main.rs", byteOffset: 0, generation: 0
    ) else {
        Issue.record("definition requests did not report the status reason")
        return
    }
    // Between invalidate and the next prepare nothing has failed yet.
    coordinator.invalidate(generation: 1)
    #expect(coordinator.readiness == .preparing)
    #expect(await coordinator.hover(
        file: "main.rs", byteOffset: 0, generation: 1, batch: ExactRequestBatch()
    ) == .cancelled)
}

@Test
func goModuleCachePathNamesTheModuleAndUnescapesUpperCase() {
    func name(_ path: String) -> String? {
        goModuleCachePath(Array(URL(fileURLWithPath: path).pathComponents.dropLast()))
    }
    #expect(name("/Users/me/go/pkg/mod/github.com/spf13/pflag@v1.0.9/flag.go")
        == "github.com/spf13/pflag")
    #expect(name("/g/pkg/mod/github.com/cpuguy83/go-md2man/v2@v2.0.6/md2man/md2man.go")
        == "github.com/cpuguy83/go-md2man/v2")
    #expect(name("/g/pkg/mod/github.com/!burnt!sushi/toml@v1.3.2/decode.go")
        == "github.com/BurntSushi/toml")
    #expect(name("/Users/me/src/mod/x@v1/a.go") == nil)
}

private final class GatedCloseSession: ExactSession, @unchecked Sendable {
    let attribution: ExactAttribution
    let processIdentifier: Int32?
    let negotiatedCapabilities: ExactCapabilities = [.definition]
    var readiness: ExactReadiness { isClosed ? .closed : .ready }
    let enteredClose: LockedBox<Bool>
    let releaseClose: DispatchSemaphore
    private let lock = NSLock()
    private var _closed = false

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _closed
    }

    init(
        attribution: ExactAttribution,
        pid: Int32 = 1,
        enteredClose: LockedBox<Bool>,
        releaseClose: DispatchSemaphore
    ) {
        self.attribution = attribution
        self.processIdentifier = pid
        self.enteredClose = enteredClose
        self.releaseClose = releaseClose
    }

    func definition(file: String, byteOffset: Int) throws -> ExactDefinitionQueryResult {
        .completed([])
    }
    func implementations(file: String, byteOffset: Int) throws -> [ExactLocation]? { nil }
    func references(file: String, byteOffset: Int, includeDeclaration: Bool) throws -> [ExactLocation]? { nil }
    func prepareCallHierarchy(file: String, byteOffset: Int) throws -> [ExactCallHierarchyItem]? { nil }
    func incomingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func outgoingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func cancel() {}
    func close() {
        enteredClose.set(true)
        _ = releaseClose.wait(timeout: .now() + 5)
        lock.lock()
        _closed = true
        lock.unlock()
    }
}

private final class GatedExactProvider: ExactProvider, @unchecked Sendable {
    let capabilities: ExactCapabilities = [.definition]
    let language: LanguageID = .rust
    let toolVersion = "fake-gated"
    let prepareSession: @Sendable (any Snapshot, ExactProfileKey, TrustMode) throws -> any ExactSession

    init(
        prepareSession: @escaping @Sendable (any Snapshot, ExactProfileKey, TrustMode) throws -> any ExactSession
    ) {
        self.prepareSession = prepareSession
    }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        try prepareSession(snapshot, profile, trustMode)
    }
}

@MainActor
@Test
func revokeTrustAfterInvalidateClosesInFlightTrustedPrepare() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let state = ExactProviderState()
    let enteredProvider = LockedBox<Bool>(false)
    let releaseProvider = DispatchSemaphore(value: 0)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            enteredProvider.set(true)
            _ = releaseProvider.wait(timeout: .now() + 5)
            return ExactTestProvider(state: state)
        },
        snapshotFactory: { _, _ in ExactTestSnapshot(files: fixture.files) },
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    try await coordinator.grantTrust(fixture.root)
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("enteredProvider") { enteredProvider.get() })

    // Invalidate clears prepareRoot while the detached trusted prepare is still running.
    coordinator.invalidate(generation: 2)

    let revokeFinished = LockedBox<Bool>(false)
    let revokeTask = Task {
        try await coordinator.revokeTrust(fixture.root)
        revokeFinished.set(true)
    }
    try await Task.sleep(for: .milliseconds(50))
    // revokeTrust must NOT have returned early while the detached trusted prepare is in flight.
    #expect(!revokeFinished.get())

    releaseProvider.signal()
    try await revokeTask.value

    #expect(state.prepareCount == 1)
    #expect(state.trustModes == ["trusted"])
    #expect(state.closedSessions == [1])
    #expect(!coordinator.hasSession(in: .worktree))
}

@MainActor
@Test
func releaseStandbyCloseIsAwaitedByShutdownAndWait() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let enteredClose = LockedBox<Bool>(false)
    let releaseClose = DispatchSemaphore(value: 0)
    let sessionBox = LockedBox<GatedCloseSession?>(nil)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            GatedExactProvider { _, profile, trustMode in
                let session = GatedCloseSession(
                    attribution: ExactAttribution(
                        provider: "fake-gated",
                        toolVersion: "1",
                        configFingerprint: profile.configFingerprint,
                        environmentFingerprint: profile.environmentFingerprint,
                        featureSelection: profile.featureSelection,
                        environment: ExactAnalysisEnvironment(trustMode: trustMode, limitations: []),
                        generatedAt: Date(timeIntervalSince1970: 0)
                    ),
                    pid: 42,
                    enteredClose: enteredClose,
                    releaseClose: releaseClose
                )
                sessionBox.set(session)
                return session
            }
        },
        snapshotFactory: { _, _ in ExactTestSnapshot(files: fixture.files) },
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )
    coordinator.memoryFootprint = { _ in ExactCoordinator.standbyMemoryLimit + 1 }

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })
    coordinator.invalidate(generation: 2)
    #expect(coordinator.hasSession(in: .worktree))

    coordinator.releaseStandby(now: Date())
    #expect(await testWaitUntil("enteredClose") { enteredClose.get() })

    let shutdownFinished = LockedBox<Bool>(false)
    let shutdownTask = Task {
        await coordinator.shutdownAndWait()
        shutdownFinished.set(true)
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!shutdownFinished.get())

    releaseClose.signal()
    await shutdownTask.value
    #expect(sessionBox.get()?.isClosed == true)
}

@MainActor
@Test
func shutdownAndWaitAwaitsInFlightRestartAndClosesRestartedSession() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let enteredSecondPrepare = LockedBox<Bool>(false)
    let releaseSecondPrepare = DispatchSemaphore(value: 0)
    let prepareCount = LockedBox<Int>(0)
    let state = ExactProviderState(behavior: { ordinal, _, _ in
        if ordinal == 1 {
            throw LSPError.processExited(1, "crashed")
        }
        return nil
    })
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            GatedExactProvider { snapshot, profile, trustMode in
                let count = prepareCount.modify { value -> Int in
                    value += 1
                    return value
                }
                if count == 2 {
                    enteredSecondPrepare.set(true)
                    _ = releaseSecondPrepare.wait(timeout: .now() + 5)
                }
                return try ExactTestProvider(state: state).prepare(
                    snapshot: snapshot,
                    profile: profile,
                    trustMode: trustMode
                )
            }
        },
        snapshotFactory: { _, _ in ExactTestSnapshot(files: fixture.files) },
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })

    let queryTask = Task {
        await coordinator.definition(file: "main.rs", byteOffset: 0, generation: 1)
    }
    #expect(await testWaitUntil("enteredSecondPrepare") { enteredSecondPrepare.get() })

    let shutdownFinished = LockedBox<Bool>(false)
    let shutdownTask = Task {
        await coordinator.shutdownAndWait()
        shutdownFinished.set(true)
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!shutdownFinished.get())

    releaseSecondPrepare.signal()
    await shutdownTask.value
    _ = await queryTask.value

    #expect(state.closedSessions.contains(1))
    #expect(state.closedSessions.contains(2))
    #expect(!coordinator.hasSession(in: .worktree))
}

@MainActor
@Test
func clearCheckoutsSerializesWithCloseTaskAndEntersMaintenance() async throws {
    let fixture = try ExactTestFixture()
    defer { fixture.remove() }
    let cacheDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("codeinsight-clear-maint-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: cacheDir) }
    let store = CheckoutStore(parentURL: cacheDir)

    let enteredClose = LockedBox<Bool>(false)
    let releaseClose = DispatchSemaphore(value: 0)
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in
            GatedExactProvider { _, profile, trustMode in
                GatedCloseSession(
                    attribution: ExactAttribution(
                        provider: "fake-gated",
                        toolVersion: "1",
                        configFingerprint: profile.configFingerprint,
                        environmentFingerprint: profile.environmentFingerprint,
                        featureSelection: profile.featureSelection,
                        environment: ExactAnalysisEnvironment(trustMode: trustMode, limitations: []),
                        generatedAt: Date(timeIntervalSince1970: 0)
                    ),
                    pid: 7,
                    enteredClose: enteredClose,
                    releaseClose: releaseClose
                )
            }
        },
        snapshotFactory: { _, _ in ExactTestSnapshot(files: fixture.files) },
        sandboxAvailable: { true },
        trustRegistry: fixture.trustRegistry,
        checkoutStore: store
    )

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("ready") { coordinator.readiness == .ready })

    let clearTask = Task { try await coordinator.clearCheckouts() }
    #expect(await testWaitUntil("enteredClose") { enteredClose.get() })

    // While clearCheckouts() is closing sessions, checkoutStore must be in maintenance.
    #expect(throws: CheckoutError.underMaintenance) {
        _ = try store.root(owner: UUID(), source: fixture.root)
    }

    // Concurrent shutdownAndWait() must wait for clearCheckouts() to finish closing.
    let shutdownFinished = LockedBox<Bool>(false)
    let shutdownTask = Task {
        await coordinator.shutdownAndWait()
        shutdownFinished.set(true)
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!shutdownFinished.get())

    releaseClose.signal()
    try await clearTask.value
    await shutdownTask.value
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func modify<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}
