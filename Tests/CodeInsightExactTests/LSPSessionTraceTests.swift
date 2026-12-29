import CodeInsightCore
import CodeInsightGit
@testable import CodeInsightExact
import Foundation
import Testing

/// Several threads ask one session, switch it to other versions of its files, cancel and close it,
/// at random and often at the same time, while its server may crash. The test and the server write
/// down what they do. After the tests, scripts/check-traces.py asks TLC whether the model in
/// specs/tla/LSPSessionClient.tla allows each recorded run.
struct LSPSessionTraceTests {
    @Test(arguments: 0..<80)
    func aSessionOutlivesACrash(seed: Int) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-trace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let run = try SessionRun(seed: seed, directory: directory)
        await run.askTogether()
        for _ in 0..<6 { guard await run.step() else { break } }
        await run.end()
    }

    /// The server is gone, but with no document open and no file changed the switch sends nothing
    /// that would tell.
    @Test
    func aSwitchFailsWhenTheRestartBeforeItFailed() throws {
        let exitsOnceInitialized = """
            import json, sys
            def read():
                size = int(sys.stdin.buffer.readline().split(b":")[1])
                sys.stdin.buffer.readline()
                return json.loads(sys.stdin.buffer.read(size))
            body = json.dumps({"jsonrpc": "2.0", "id": read()["id"], "result": {"capabilities": {}}}).encode()
            sys.stdout.buffer.write(b"Content-Length: %d\\r\\n\\r\\n" % len(body) + body)
            sys.stdout.flush()
            read()
            """
        let (starts, restarts, mayFail) = (
            LockedCount(), DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)
        )
        let session = try LSPLanguageSession.start(
            makeClient: {
                if starts.next() > 1 {
                    restarts.signal()
                    _ = mayFail.wait(timeout: .now() + 10)
                    throw ExactError.unavailable("no such server")
                }
                return try LSPClient(
                    executableURL: URL(fileURLWithPath: "/usr/bin/python3"), arguments: ["-c", exitsOnceInitialized]
                )
            },
            projectURL: FileManager.default.temporaryDirectory,
            snapshot: Version(number: 0),
            language: LSPLanguageSpec(serverName: "gone", capabilities: { _ in [.definition] }, languageID: { _ in "rust" }),
            requestTimeout: 10,
            closeGrace: 0.5,
            profile: profile,
            toolVersion: "1",
            analysis: ExactAnalysisEnvironment(trustMode: .safe, limitations: [])
        )
        defer { session.close() }
        #expect(eventually { if case .unavailable = session.readiness { true } else { false } })

        Thread.detachNewThread { _ = try? session.definition(file: "main.rs", byteOffset: 0) }
        #expect(restarts.wait(timeout: .now() + 10) == .success)
        Thread.detachNewThread {
            // The switch below has begun by then, and waits for the restart.
            usleep(100_000)
            mayFail.signal()
        }
        #expect(throws: ExactError.self) {
            try session.switchSnapshot(
                to: Version(number: 0), profile: profile, changes: [], configChanged: false, prepareFiles: {}
            )
        }
    }
}

private let profile = ExactProfileKey(language: .rust, configFingerprint: "", environmentFingerprint: "")

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

/// One file with its version in every byte range that matters; versions have the same length.
private struct Version: Snapshot {
    let number: Int
    var text: String { String(repeating: "v \(String(format: "%03d", number)) .\n", count: 100) }

    let snapshotID = SnapshotID(rawValue: UUID())
    let objectFormat = GitObjectFormat.sha1
    let sourceKind = SourceKind.tracked
    let projectRootName = "project"
    let configurationPaths: [String] = []
    let ruleExcludedPaths: [String] = []

    func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] { [] }
    func readBytes(path: String) throws -> [UInt8] { Array(text.utf8) }
    func fileSize(path: String) throws -> UInt64 { UInt64(text.utf8.count) }
}

private final class SessionRun: @unchecked Sendable {
    private let trace: LSPTraceTests.Trace
    private let session: LSPLanguageSession
    private let file: URL
    /// Those that `makeClient` opened
    private let clients: Clients
    private let settles: Bool
    private let part: Part
    /// The second server will not start; and the first one is gone before anything is open, so that
    /// a switch has nothing to send that would tell.
    private let mayNotStart: Bool, crashesUnasked: Bool
    private let lock = NSLock()
    private var random: LSPTraceTests.Random
    private var version = Version(number: 0)
    private var asked = [0, 0, 0]
    private let group = DispatchGroup()
    /// The session's user switches it once at a time.
    private let switching = NSLock()
    private var switchFailed = false
    private var isClosed = false

    private enum Part { case together, meddled, mixed }

    private final class Clients: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [LSPClient] = []
        func add(_ client: LSPClient) { lock.withLock { all.append(client) } }
        var running: Int { lock.withLock { all.filter(\.isRunning).count } }
        var next: Int { lock.withLock { all.count + 1 } }
        /// Set once, before anything is asked
        var onRestart: @Sendable () -> Void = {}
    }

    init(seed: Int, directory: URL) throws {
        var random = LSPTraceTests.Random(state: UInt64(seed))
        // Half the servers say when they have loaded.
        settles = seed % 2 == 0
        part = [.together, .meddled, .mixed][seed / 2 % 3]
        let trace = try LSPTraceTests.Trace(name: "aSessionOutlivesACrash-\(seed)", directory: "session-traces")
        trace.record("session", ["settles": settles ? "yes" : "no"])
        let file = directory.appendingPathComponent("main.rs")
        try Data(version.text.utf8).write(to: file)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/fragile_server.py").path
        let clients = Clients()
        let mayNotStart = Int.random(in: 0..<4, using: &random) == 0
        let crashesUnasked = mayNotStart && seed / 4 % 2 == 0
        (self.mayNotStart, self.crashesUnasked) = (mayNotStart, crashesUnasked)
        let session = try LSPLanguageSession.start(
            makeClient: {
                let name = clients.next
                if name > 1 {
                    clients.onRestart()
                    trace.record("spawn", ["server": "\(name)", "how": mayNotStart ? "failed" : "ok"])
                    if mayNotStart { throw ExactError.unavailable("no such server") }
                }
                let client = try LSPClient(
                    executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                    arguments: [script, trace.url.path, "\(name)", "\(seed * 10 + name)", file.path]
                        + (crashesUnasked ? ["unasked"] : [])
                )
                clients.add(client)
                return client
            },
            projectURL: directory,
            snapshot: version,
            language: LSPLanguageSpec(
                serverName: "fragile",
                requestFlow: settles ? .awaitQuiescence : .direct,
                switchReadiness: settles ? .rustAnalyzer : nil,
                capabilities: { _ in [.definition] },
                languageID: { _ in "rust" }
            ),
            requestTimeout: 20,
            closeGrace: 0.5,
            profile: profile,
            toolVersion: "1",
            analysis: ExactAnalysisEnvironment(trustMode: .safe, limitations: [])
        )
        (self.trace, self.session, self.clients, self.file, self.random) = (trace, session, clients, file, random)
        clients.onRestart = { [weak self] in self?.meddle() }
    }

    /// What comes while the second server starts, where little would come by itself. A third of the
    /// runs have nothing there, and a third always have a switch that may come too late.
    private func meddle() {
        switch crashesUnasked ? 3 : part == .together ? 0 : part == .meddled ? pick(1...2) : pick(0...6) {
        case 0: return
        case 1, 2:
            start(within: mayNotStart ? 0 : 15) { self.switchVersion() }
            // The switch waits for the restart, and is not wanted any more then.
            start(within: 20) { self.chance(0.3) ? self.close() : self.cancel() }
        case 3, 4: start(within: mayNotStart ? 0 : 15) { self.switchVersion() }
        case 5: start(within: 5) { self.cancel() }
        default: start(within: 5) { self.close() }
        }
        usleep(UInt32(pick(0...5_000)))
    }

    /// Two wait for the server to load, and see the same crash if there is one.
    func askTogether() async {
        // Longer than a server waits that crashes unasked
        if crashesUnasked { usleep(60_000) }
        for asker in 1...2 { start(within: 1) { self.ask(asker) } }
        if part != .together, chance(0.5) { start(within: 60) { self.switchVersion() } }
        await withCheckedContinuation { done in group.notify(queue: .global()) { done.resume() } }
    }

    /// A few things at the same time, and then all of them end. Returns whether the session goes on.
    func step() async -> Bool {
        // Half of the time they get in each other's way, and see the same crash. Two are enough for
        // that, and three would leave TLC too many orders to try.
        let limit = chance(0.5) ? 5 : 150
        for asker in 1...(limit == 5 ? 2 : 3) where chance(limit == 5 ? 0.9 : 0.7) {
            let calls = pick(1...(limit == 5 ? 2 : 3))
            start(within: limit) { for _ in 0..<calls { self.ask(asker) } }
        }
        if chance(0.5) { start(within: limit == 5 ? 20 : 150) { self.switchVersion() } }
        if chance(0.25) { start(within: limit == 5 ? 20 : 150) { self.cancel() } }
        if chance(0.12) { start { self.close() } }
        await withCheckedContinuation { done in group.notify(queue: .global()) { done.resume() } }
        if switchFailed || isClosed { return false }
        return await idle()
    }

    /// Whoever has the session closes it.
    func end() async {
        close()
        _ = await idle()
    }

    private func start(within limit: Int = 150, _ body: @escaping @Sendable () -> Void) {
        let delay = chance(0.3) ? 0 : pick(0...limit)
        group.enter()
        Thread.detachNewThread {
            usleep(UInt32(delay) * 1_000)
            body()
            self.group.leave()
        }
    }

    private func ask(_ asker: Int) {
        let line = lock.withLock { () -> Int in
            asked[asker - 1] += 1
            return asked[asker - 1]
        }
        let batch = ExactRequestBatch()
        let id = ["id": "r\(asker)", "n": "\(line)"]
        if chance(0.15) {
            let delay = pick(0...40)
            Thread.detachNewThread {
                usleep(UInt32(delay) * 1_000)
                self.trace.record("drop", id)
                self.session.cancel(batch: batch)
            }
        }
        trace.record("ask", id)
        let how: String
        do {
            let answer = try session.definition(file: "main.rs", byteOffset: line * 8 + asker, batch: batch)
            how = if case .cancelled = answer { "nil" } else { "ok" }
        } catch {
            how = "failed"
        }
        trace.record("ret", id.merging(["how": how]) { $1 })
    }

    private func switchVersion() {
        guard switching.try() else { return }
        defer { switching.unlock() }
        if switchFailed { return }
        let old = version
        let changes = chance(crashesUnasked ? 0.2 : 0.5)
        let next = changes ? Version(number: old.number + 1) : old
        let breaks = chance(0.08)
        trace.record("switch")
        var how = "ok"
        do {
            try session.switchSnapshot(
                to: next,
                profile: profile,
                changes: changes ? [ExactFileChange(url: file, kind: .changed)] : [],
                configChanged: false
            ) {
                usleep(UInt32(pick(0...5_000)))
                if breaks {
                    trace.record("no files")
                    throw ExactError.unavailable("no checkout")
                }
                try Data(next.text.utf8).write(to: file, options: .atomic)
                trace.record("files", ["version": String(format: "%03d", next.number), "changed": changes ? "yes" : "no"])
            }
            version = next
        } catch {
            how = "failed"
            switchFailed = true
        }
        trace.record("switched", ["how": how])
    }

    private func cancel() {
        trace.record("cancel")
        session.cancel()
        trace.record("cancelled")
    }

    private func close() {
        let isFirst = lock.withLock {
            defer { isClosed = true }
            return !isClosed
        }
        guard isFirst else { return }
        trace.record("close")
        session.close()
        trace.record("closed")
    }

    /// Writes down what is there once the session has heard of a server that exited. If that takes
    /// too long, it writes down what is there then, for the model to refuse.
    private func idle() async -> Bool {
        var state = "", running = 0
        for _ in 0..<2_500 {
            running = clients.running
            state = switch session.readiness {
            case .preparing: "preparing"
            case .ready: "ready"
            case .unavailable: "unavailable"
            case .closed: "closed"
            }
            if running == (["preparing", "ready"].contains(state) ? 1 : 0) { break }
            try? await Task.sleep(for: .milliseconds(2))
        }
        trace.record("idle", ["state": state, "running": "\(running)"])
        return true
    }

    private func chance(_ probability: Double) -> Bool {
        lock.withLock { Double.random(in: 0..<1, using: &random) < probability }
    }

    private func pick(_ range: ClosedRange<Int>) -> Int { lock.withLock { Int.random(in: range, using: &random) } }
}
