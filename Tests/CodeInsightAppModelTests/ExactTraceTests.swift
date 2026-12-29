import CodeInsightCore
import CodeInsightExact
import CodeInsightGit
import Foundation
import Testing
@testable import CodeInsightAppModel

/// A window prepares one version after another, revokes and grants trust, clears the checkouts,
/// shuts down and asks servers that have crashed, at random and often at the same time. Written
/// down are each of these, when a server starts and exits, and what the coordinator has. After the
/// tests, scripts/check-traces.py asks TLC whether the model in specs/tla/ExactCoordinator.tla
/// allows each recorded run.
@MainActor
struct ExactTraceTests {
    @Test(arguments: 0..<60)
    func serversStartAndStopInAnyOrder(seed: Int) async throws {
        _ = isolatedIndexCacheRoot
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("exact-trace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let run = try ExactRun(seed: seed, scratch: scratch)
        try await run.start()
        for _ in 0..<12 { guard try await run.step() else { break } }
        try await run.stop()
        try run.save(as: "serversStartAndStopInAnyOrder-\(seed)")
    }
}

/// What happened, in order; servers write from other threads.
private final class ExactRecord: @unchecked Sendable {
    /// What the model has variables for
    struct Shown: Encodable, Equatable {
        /// The server that answers, 0 for none
        var active: Int
        /// Slots that have a server
        var slots: [String]
        /// Whether the checkout directory exists, and whether prepares are refused by a revoke
        var checkout, suspended: Bool
    }

    struct Event: Encodable {
        var ev: String
        var id: Int?
        var op, slot: String?
        var trusted: Bool?
        var shown: Shown?
    }

    private let lock = NSLock()
    private var random: Random
    private var events: [Event] = []
    private var ids = 0
    private var running: Set<Int> = []

    init(random: Random) { self.random = random }

    func add(_ event: Event) { lock.withLock { events.append(event) } }

    /// No server starts or exits while `shown` looks.
    func look(_ ev: String, _ shown: () -> Shown) {
        lock.withLock {
            let shown = shown()
            if ev == "show", events.last(where: { $0.shown != nil })?.shown == shown, events.last?.shown != nil { return }
            events.append(Event(ev: ev, shown: shown))
        }
    }

    func call(_ op: String) -> Int {
        lock.withLock {
            ids += 1
            events.append(Event(ev: "call", id: ids, op: op))
            return ids
        }
    }

    func startServer(slot: String, trusted: Bool) -> Int {
        lock.withLock {
            ids += 1
            running.insert(ids)
            events.append(Event(ev: "start", id: ids, slot: slot, trusted: trusted))
            return ids
        }
    }

    func endServer(_ id: Int) {
        lock.withLock { if running.remove(id) != nil { events.append(Event(ev: "exit", id: id)) } }
    }

    var runningCount: Int { lock.withLock { running.count } }

    /// Now and then something takes a while.
    func dawdle() {
        let time = lock.withLock { random.chance(0.4) ? 0 : UInt32.random(in: 0...6_000, using: &random) }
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

private struct RecordedProvider: ExactProvider {
    let slot: String
    let record: ExactRecord
    let language = LanguageID.rust
    let capabilities: ExactCapabilities = [.definition]
    let toolVersion = "recorded-1"

    func prepare(
        snapshot: any Snapshot, profile: ExactProfileKey, trustMode: TrustMode
    ) throws -> any ExactSession {
        record.dawdle()
        if record.chance(0.08) { throw ExactError.unavailable("The server did not start.") }
        let id = record.startServer(slot: slot, trusted: trustMode == .trusted)
        record.dawdle()
        return RecordedSession(id: id, record: record, attribution: ExactAttribution(
            // The one thing of a session that the coordinator shows
            provider: String(id), toolVersion: toolVersion,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint,
            featureSelection: profile.featureSelection,
            environment: ExactAnalysisEnvironment(trustMode: trustMode, limitations: []),
            generatedAt: Date(timeIntervalSince1970: 0)
        ))
    }
}

/// A server that has crashed whenever it is asked
private final class RecordedSession: ExactSession, @unchecked Sendable {
    let id: Int
    let record: ExactRecord
    let attribution: ExactAttribution
    let negotiatedCapabilities: ExactCapabilities = [.definition]
    let readiness = ExactReadiness.ready

    init(id: Int, record: ExactRecord, attribution: ExactAttribution) {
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
        record.endServer(id)
    }

    func definition(file: String, byteOffset: Int) throws -> ExactDefinitionQueryResult {
        throw LSPError.processExited(1, "crashed")
    }
    func implementations(file: String, byteOffset: Int) throws -> [ExactLocation]? { nil }
    func references(file: String, byteOffset: Int, includeDeclaration: Bool) throws -> [ExactLocation]? { nil }
    func prepareCallHierarchy(file: String, byteOffset: Int) throws -> [ExactCallHierarchyItem]? { nil }
    func incomingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func outgoingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? { nil }
    func cancel() {}
}

/// One coordinator, a user who does something at random, and the record of what followed
@MainActor
private final class ExactRun {
    private let root: URL
    private let commit: String
    private let checkouts: URL
    private let store: CheckoutStore
    private let coordinator: ExactCoordinator
    private let record: ExactRecord
    private var random: Random
    private var generation: UInt64 = 0
    private var calls: [String: Int] = [:]
    /// Nothing tells when a prepare ends that was overtaken by no other prepare or stop.
    private var mayStillBuild = false
    private var invalidations = 0

    init(seed: Int, scratch: URL) throws {
        random = Random(state: UInt64(seed))
        let record = ExactRecord(random: Random(state: UInt64(seed) &+ 1_000_000))
        self.record = record
        let project = scratch.appendingPathComponent("project", isDirectory: true)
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
        checkouts = scratch.appendingPathComponent("checkouts", isDirectory: true)
        store = CheckoutStore(parentURL: checkouts)
        let checkoutPath = checkouts.lastPathComponent
        coordinator = ExactCoordinator(
            providerFactory: { directory, _ in
                record.dawdle()
                let isCheckout = directory.deletingLastPathComponent().lastPathComponent == checkoutPath
                return RecordedProvider(slot: isCheckout ? "checkout" : "worktree", record: record)
            },
            sandboxAvailable: { true },
            trustRegistry: TrustRegistry(fileURL: scratch.appendingPathComponent("trust.json")),
            checkoutStore: store
        )
    }

    func start() async throws { try await coordinator.grantTrust(root) }

    /// The user does a few things in a row, and then all of it ends. Returns whether it did.
    func step() async throws -> Bool {
        if random.chance(0.4), coordinator.attribution != nil {
            // Something often comes while a restart starts its server, 100 ms after the crash.
            ask()
            try await Task.sleep(for: .milliseconds(Int.random(in: 98...112, using: &random)))
            act()
            look()
        }
        for _ in 0..<Int.random(in: 1...5, using: &random) {
            act()
            look()
            switch Int.random(in: 0..<4, using: &random) {
            case 0: break
            case 1: await Task.yield()
            case 2: try await Task.sleep(for: .microseconds(Int.random(in: 0...3_000, using: &random)))
            default: try await Task.sleep(for: .milliseconds(Int.random(in: 0...15, using: &random)))
            }
            look()
        }
        return try await settle()
    }

    private func act() {
        let (coordinator, root) = (coordinator, root)
        switch Int.random(in: 0..<20, using: &random) {
        case 0..<9:
            prepare(Bool.random(using: &random) ? "checkout" : "worktree")
        case 9:
            generation += 1
            invalidations += 1
            record.add(.init(ev: "invalidate"))
            coordinator.invalidate(generation: generation)
            mayStillBuild = true
        case 10:
            record.add(.init(ev: "evict"))
            coordinator.releaseStandby(now: .distantFuture)
            record.add(.init(ev: "evicted"))
        case 11, 12, 13:
            // Several requests may see the same crash.
            for _ in 0..<Int.random(in: 1...2, using: &random) where calls["ask", default: 0] < 3 { ask() }
        case 14, 15:
            guard calls["revoke"] == nil, calls["grant"] == nil else { break }
            perform("revoke") { try await coordinator.revokeTrust(root) }
        case 16, 17:
            guard calls["revoke"] == nil, calls["grant"] == nil else { break }
            perform("grant") { try await coordinator.grantTrust(root) }
        case 18:
            guard calls["clear"] == nil else { break }
            let (store, isAppLevel) = (store, Bool.random(using: &random))
            perform("clear") {
                guard isAppLevel else { return try await coordinator.clearCheckouts() }
                store.beginMaintenance()
                await coordinator.stopAllWorkForCacheClear()
                store.endMaintenance()
            }
        default:
            guard calls["shutdown"] == nil else { break }
            shutdown()
        }
    }

    private func ask() {
        perform("ask") { [coordinator, generation] in
            _ = await coordinator.definition(file: "main.rs", byteOffset: 0, generation: generation)
        }
    }

    private func shutdown() { perform("shutdown") { [coordinator] in await coordinator.shutdownAndWait() } }

    private func prepare(_ slot: String) {
        generation += 1
        if random.chance(0.1) { coordinator.startColdOnNextPrepare() }
        record.add(.init(ev: "prepare", slot: slot))
        coordinator.prepare(projectURL: root, revision: slot == "checkout" ? commit : nil, generation: generation)
        mayStillBuild = coordinator.readiness != .preparing
    }

    private func perform(_ op: String, _ body: @escaping @MainActor () async throws -> Void) {
        calls[op, default: 0] += 1
        Task {
            let id = record.call(op)
            let before = invalidations
            do { try await body() } catch { Issue.record(error) }
            record.add(.init(ev: "ret", id: id))
            calls[op] = calls[op] == 1 ? nil : calls[op]! - 1
            // One that came meanwhile leaves the coordinator preparing until the next prepare.
            if op == "shutdown" || op == "clear", invalidations == before { mayStillBuild = false }
            look()
        }
    }

    private func look() { record.look("show", shown) }

    /// Waits until nothing is under way, and writes down what is there. If that takes too long,
    /// it writes down what is there then, for the model to refuse.
    private func settle() async throws -> Bool {
        if mayStillBuild { prepare("worktree") }
        for _ in 0..<5_000 {
            if isQuiet {
                record.look("idle", shown)
                return true
            }
            try await Task.sleep(for: .milliseconds(2))
            look()
            if calls.isEmpty, mayStillBuild { prepare("worktree") }
        }
        record.look("idle", shown)
        Issue.record("After 10 s: \(calls) under way, \(coordinator.readiness), \(shown())")
        return false
    }

    private var isQuiet: Bool {
        calls.isEmpty && !mayStillBuild && coordinator.readiness != .preparing
            && record.runningCount == shown().slots.count
    }

    private func shown() -> ExactRecord.Shown {
        let children = (try? FileManager.default.contentsOfDirectory(atPath: checkouts.path)) ?? []
        return .init(
            active: coordinator.attribution.flatMap { Int($0.provider) } ?? 0,
            slots: (coordinator.hasSession(in: .worktree) ? ["worktree"] : [])
                + (coordinator.hasSession(in: .checkout) ? ["checkout"] : []),
            checkout: children.contains { !$0.hasPrefix(".") },
            suspended: coordinator.prepareIsSuspended(for: root)
        )
    }

    func stop() async throws {
        shutdown()
        _ = try await settle()
    }

    func save(as name: String) throws {
        // scripts/ci.sh empties it before a run.
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/exact-traces")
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
