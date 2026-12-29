import CodeInsightCore
import CodeInsightExact
import CodeInsightGit
import Foundation
import Testing
@testable import CodeInsightAppModel

/// Two Cairn processes open and close one repository, switch its version, and grant and revoke its
/// trust at random, often at the same time, and write down each of these, when a trusted server
/// runs, and what is there once all is quiet. After the tests, scripts/check-traces.py asks TLC
/// whether the model in specs/tla/TrustRevocation.tla allows each recorded run.
@MainActor
struct TrustTraceTests {
    @Test(arguments: 0..<60)
    func processesShareTrust(seed: Int) async throws {
        _ = isolatedIndexCacheRoot
        _ = isolatedRemotesRoot
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("trust-trace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let run = try TrustRun(seed: seed, scratch: scratch)
        try await run.start()
        for _ in 0..<12 { guard try await run.step() else { break } }
        await run.stop()
        try run.save(as: "processesShareTrust-\(seed)")
    }
}

/// What happened, in order; servers write from other threads.
private final class TrustRecord: @unchecked Sendable {
    /// What the model has variables for, once nothing is under way
    struct Shown: Encodable, Equatable {
        /// Trusted repositories in the file
        var file: [String]
        /// By process: "open" or "closed", and whether its server is "trusted" or "safe"
        var life, mode: [String: String]
    }

    struct Event: Encodable {
        var ev: String
        var id: Int?
        var p: String?
        var op, repo: String?
        var shown: Shown?
    }

    private let lock = NSLock()
    private var random: Random
    private var events: [Event] = []
    private var ids = 0
    private var running: [Int: String] = [:]

    init(random: Random) { self.random = random }

    func add(_ event: Event) { lock.withLock { events.append(event) } }

    func call(_ p: String, _ op: String, _ repo: String) -> Int {
        lock.withLock {
            ids += 1
            events.append(Event(ev: "call", id: ids, p: p, op: op, repo: repo))
            return ids
        }
    }

    func startServer(_ p: String) -> Int {
        lock.withLock {
            ids += 1
            running[ids] = p
            events.append(Event(ev: "start", id: ids, p: p))
            return ids
        }
    }

    func endServer(_ id: Int) {
        lock.withLock {
            guard let p = running.removeValue(forKey: id) else { return }
            events.append(Event(ev: "exit", id: id, p: p))
        }
    }

    /// Whether a trusted server runs in `p`
    func isTrusting(_ p: String) -> Bool { lock.withLock { running.values.contains(p) } }

    /// Now and then something takes a while.
    func dawdle() {
        let time = lock.withLock { random.chance(0.5) ? 0 : UInt32.random(in: 0...4_000, using: &random) }
        if time > 0 { usleep(time) }
    }

    func chance(_ probability: Double) -> Bool { lock.withLock { random.chance(probability) } }

    func save(to file: URL) throws {
        let lines = try lock.withLock {
            try events.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) + "\n" }
        }
        try Data(lines.joined().utf8).write(to: file)
    }
}

private struct TracedProvider: ExactProvider {
    let process: String
    let record: TrustRecord
    let language = LanguageID.rust
    let capabilities: ExactCapabilities = [.definition]
    let toolVersion = "traced-1"

    func prepare(
        snapshot: any Snapshot, profile: ExactProfileKey, trustMode: TrustMode
    ) throws -> any ExactSession {
        let id = trustMode == .trusted ? record.startServer(process) : nil
        record.dawdle()
        return TracedSession(id: id, record: record, attribution: ExactAttribution(
            provider: "traced", toolVersion: toolVersion,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint,
            featureSelection: profile.featureSelection,
            environment: ExactAnalysisEnvironment(trustMode: trustMode, limitations: []),
            generatedAt: Date(timeIntervalSince1970: 0)
        ))
    }
}

private final class TracedSession: ExactSession, @unchecked Sendable {
    let id: Int?
    let record: TrustRecord
    let attribution: ExactAttribution
    let negotiatedCapabilities: ExactCapabilities = [.definition]
    let readiness = ExactReadiness.ready

    init(id: Int?, record: TrustRecord, attribution: ExactAttribution) {
        (self.id, self.record, self.attribution) = (id, record, attribution)
    }

    func switchSnapshot(
        to snapshot: any Snapshot, profile: ExactProfileKey, changes: [ExactFileChange], configChanged: Bool,
        prepareFiles: () throws -> Void
    ) throws {
        record.dawdle()
        if record.chance(0.3) { throw ExactError.unavailable("The server did not follow.") }
        try prepareFiles()
    }

    func close() {
        record.dawdle()
        if let id { record.endServer(id) }
    }

    func definition(file: String, byteOffset: Int) throws -> ExactDefinitionQueryResult {
        throw ExactError.unavailable("not asked here")
    }
    func implementations(file: String, byteOffset: Int) throws -> [ExactLocation]? { nil }
    func references(file: String, byteOffset: Int, includeDeclaration: Bool) throws -> [ExactLocation]? { nil }
    func prepareCallHierarchy(file: String, byteOffset: Int) throws -> [ExactCallHierarchyItem]? { nil }
    func incomingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func outgoingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func cancel() {}
}

/// What MainWindowController does with a project, without the window
@MainActor
private final class TracedWindow: TrustingWindow {
    let model: AppModel
    var projectURL: URL?
    var isClosing = false

    init(model: AppModel, projectURL: URL) { (self.model, self.projectURL) = (model, projectURL) }
}

/// What AppDelegate keeps of trust. The system tells file locks apart by open file, not by process,
/// so two registries exclude each other as two processes do.
@MainActor
private final class TracedProcess {
    let name: String
    var window: TracedWindow?
    /// The list of trusted repositories in the settings
    private(set) var listed: [String] = []
    let registry: TrustRegistry
    private(set) lazy var trust = SharedTrust(
        registry: registry,
        windows: { [weak self] in (self?.window).map { [$0] } ?? [] },
        refreshList: { [weak self] in await self?.refreshList() }
    )

    init(name: String, file: URL) {
        self.name = name
        registry = TrustRegistry(fileURL: file)
    }

    private func refreshList() async { listed = await registry.trustedRepositories().map(\.path) }
}

/// Two processes, a user who does something at random, and the record of what followed
@MainActor
private final class TrustRun {
    private let root: URL
    private let other: URL
    private let commit: String
    private let checkouts: URL
    private let file: URL
    private let processes: [TracedProcess]
    /// Reads the file for the record
    private let reader: TrustRegistry
    private let record: TrustRecord
    private var random: Random
    private var calls = 0

    init(seed: Int, scratch: URL) throws {
        random = Random(state: UInt64(seed))
        record = TrustRecord(random: Random(state: UInt64(seed) &+ 1_000_000))
        let project = scratch.appendingPathComponent("A", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try Data("[package]\nname='a'\nversion='0.1.0'\n".utf8).write(to: project.appendingPathComponent("Cargo.toml"))
        try Data("fn main() {}\n".utf8).write(to: project.appendingPathComponent("main.rs"))
        try Self.git("init", "-q", in: project)
        try Self.git("add", ".", in: project)
        try Self.git(
            "-c", "user.name=Cairn", "-c", "user.email=cairn@example.com", "commit", "-q", "-m", "one", in: project
        )
        commit = try Self.git("rev-parse", "HEAD", in: project)
        root = project.resolvingSymlinksInPath().standardizedFileURL
        other = scratch.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("B", isDirectory: true)
        checkouts = scratch.appendingPathComponent("checkouts")
        file = scratch.appendingPathComponent("settings/trust.json")
        processes = ["P1", "P2"].map { [file] in TracedProcess(name: $0, file: file) }
        reader = TrustRegistry(fileURL: file)
    }

    func start() async throws {
        try await reader.grant(root, mode: .trusted)
        for process in processes { process.trust.followFile() }
    }

    /// The user does a few things in a row, and then all of it ends. Returns whether it did.
    func step() async throws -> Bool {
        // Now and then all their changes have to wait for the file, and then follow at once.
        let lock = random.chance(0.4) ? try siblingFileLock(for: file) : nil
        for _ in 0..<Int.random(in: 1...4, using: &random) {
            act(in: processes.randomElement(using: &random)!)
            switch Int.random(in: 0..<4, using: &random) {
            case 0: break
            case 1: await Task.yield()
            case 2: try await Task.sleep(for: .microseconds(Int.random(in: 0...2_000, using: &random)))
            default: try await Task.sleep(for: .milliseconds(Int.random(in: 0...15, using: &random)))
            }
        }
        if let lock { close(lock) }
        return try await settle()
    }

    private func act(in process: TracedProcess) {
        let trust = process.trust
        guard let window = process.window else {
            if random.chance(0.6) { return open(in: process) }
            return changeTrust(in: process)
        }
        guard !window.isClosing else { return changeTrust(in: process) }
        switch Int.random(in: 0..<10, using: &random) {
        case 0:
            closeWindow(window, in: process)
        case 1, 2, 3:
            // The window offers no commits before it lists files.
            guard window.model.fileTree != nil else { break }
            if window.model.currentRevision == nil {
                window.model.switchToCommit(commit)
            } else {
                window.model.switchToWorktree()
            }
        case 4, 5:
            perform("grant", "A", in: process) { try await trust.grantCurrentRepository(of: window.model) }
        default:
            changeTrust(in: process)
        }
    }

    /// What the settings offer without a window
    private func changeTrust(in process: TracedProcess) {
        let (trust, registry, root, other) = (process.trust, process.registry, root, other)
        switch Int.random(in: 0..<6, using: &random) {
        case 0: perform("grant", "B", in: process) { try await registry.grant(other, mode: .trusted) }
        case 1: perform("revoke", "B", in: process) { try await trust.revoke(other) }
        default: perform("revoke", "A", in: process) { try await trust.revoke(root) }
        }
    }

    private func perform(
        _ op: String, _ repo: String, in process: TracedProcess, _ body: @escaping @MainActor () async throws -> Void
    ) {
        calls += 1
        Task {
            // A window that has closed offers nothing.
            if op == "revoke" || repo == "B" || process.window?.isClosing == false {
                let id = record.call(process.name, op, repo)
                do { try await body() } catch { Issue.record(error) }
                record.add(.init(ev: "ret", id: id))
            }
            calls -= 1
        }
    }

    private func open(in process: TracedProcess) {
        let (name, record) = (process.name, record)
        let model = AppModel(exactCoordinator: ExactCoordinator(
            providerFactory: { _, _ in
                record.dawdle()
                return TracedProvider(process: name, record: record)
            },
            sandboxAvailable: { true },
            trustRegistry: process.registry,
            checkoutStore: CheckoutStore(parentURL: checkouts)
        ))
        process.window = TracedWindow(model: model, projectURL: root)
        record.add(.init(ev: "open", p: name))
        model.openProject(root: root)
    }

    private func closeWindow(_ window: TracedWindow, in process: TracedProcess) {
        window.isClosing = true
        record.add(.init(ev: "close", p: process.name))
        Task {
            await window.model.closeProject()
            window.projectURL = nil
            process.window = nil
            record.add(.init(ev: "closed", p: process.name))
        }
    }

    /// Waits until nothing is under way, and writes down what is there. If that takes too long,
    /// it writes down what is there then, for the model to refuse.
    private func settle() async throws -> Bool {
        for _ in 0..<5_000 {
            if await isQuiet() {
                record.add(.init(ev: "show", shown: await shown()))
                return true
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        record.add(.init(ev: "show", shown: await shown()))
        let states = processes.map { "\($0.name): \(mode(of: $0)), lists \($0.listed)" }
        Issue.record("After 10 s: \(calls) calls under way, \(states)")
        return false
    }

    private func isQuiet() async -> Bool {
        let file = await reader.trustedRepositories().map(\.path)
        return calls == 0 && processes.allSatisfy { process in
            let mode = mode(of: process)
            return process.window?.isClosing != true
                && process.listed == file
                && (process.window == nil) == (mode == "none")
                && (mode != "trusted" || file.contains(root.path))
                && (mode == "trusted") == record.isTrusting(process.name)
        }
    }

    private func mode(of process: TracedProcess) -> String {
        guard let coordinator = process.window?.model.exactCoordinator, coordinator.readiness == .ready
        else { return "none" }
        return coordinator.trustMode == .trusted ? "trusted" : "safe"
    }

    private func shown() async -> TrustRecord.Shown {
        let file = await reader.trustedRepositories().map { $0.path == root.path ? "A" : "B" }
        return .init(
            file: file,
            life: Dictionary(uniqueKeysWithValues: processes.map {
                ($0.name, $0.window.map { $0.isClosing ? "closing" : "open" } ?? "closed")
            }),
            mode: Dictionary(uniqueKeysWithValues: processes.map { ($0.name, mode(of: $0)) })
        )
    }

    func stop() async {
        for process in processes { await process.window?.model.closeProject() }
    }

    func save(as name: String) throws {
        // scripts/ci.sh empties it before a run.
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/trust-traces")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try record.save(to: directory.appendingPathComponent("\(name).jsonl"))
    }

    @discardableResult
    private static func git(_ arguments: String..., in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = hermeticGitEnvironment
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &self) < probability }
}
