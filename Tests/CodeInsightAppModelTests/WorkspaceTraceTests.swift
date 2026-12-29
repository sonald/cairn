import CodeInsightCore
import CodeInsightExact
import CodeInsightGit
import Foundation
import Testing
@testable import CodeInsightAppModel
@testable import CodeInsightEngine

/// Opens, switches, refreshes and jumps at random while captures and indexes return late, out of
/// order or not at all, and writes down what the window shows after each step. After the tests,
/// scripts/check-traces.py asks TLC whether the model in specs/tla/WorkspacePublication.tla
/// allows each recorded run.
@MainActor
struct WorkspaceTraceTests {
    @Test(arguments: 0..<60)
    func theWindowShowsOneVersionWhateverReturnsWhen(seed: Int) async throws {
        _ = isolatedIndexCacheRoot
        _ = isolatedRemotesRoot
        let remote = seed.isMultiple(of: 4)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("workspace-trace-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let files = scratch.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data("notes\n".utf8).write(to: files.appendingPathComponent("notes.txt"))
        try Window.source.write(to: files.appendingPathComponent("kept.rs"))
        var commit: String?
        var root = files
        if remote {
            root = try #require(RemoteOrigin(host: "test-host", path: files.path)).placeholder()
        } else {
            try git("init", "-q", in: files)
            try git("add", ".", in: files)
            try git(
                "-c", "user.name=Cairn", "-c", "user.email=cairn@example.com", "commit", "-q", "-m", "one", in: files
            )
            commit = try git("rev-parse", "HEAD", in: files)
        }
        let window = Window(seed: seed, files: files, root: root, commit: commit)
        try await window.run()
        try window.save(as: "theWindowShowsOneVersionWhateverReturnsWhen-\(seed)")
    }

    @discardableResult
    private func git(_ arguments: String..., in directory: URL) throws -> String {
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

/// The user operation whose task runs now: a task inherits it from where it was started.
@TaskLocal private var operation = 0

/// The real index service, but every result waits until the test hands it over.
@MainActor
private final class HeldIndexService: IndexService {
    struct Call {
        let operation: Int
        let stage: String
        /// Does the real work, and returns the snapshot that a capture took.
        let work: () async throws -> (any Snapshot)?
        let finish: (Bool) -> Void
    }

    struct IndexingFailed: Error {}

    private nonisolated let wrapped: ProjectIndexService
    private(set) var calls: [Call] = []

    init(_ wrapped: ProjectIndexService) { self.wrapped = wrapped }

    private func hold<Value: Sendable>(
        _ stage: String, _ work: @escaping () async throws -> Value
    ) async throws -> Value {
        var result: Value?
        let isDone = await withCheckedContinuation { waiting in
            calls.append(Call(
                operation: operation,
                stage: stage,
                work: {
                    result = try await work()
                    return result as? any Snapshot
                },
                finish: { waiting.resume(returning: $0) }
            ))
        }
        guard isDone, let result else { throw IndexingFailed() }
        return result
    }

    func take(_ index: Int) -> Call { calls.remove(at: index) }

    func captureSnapshot(root: URL, revision: String?) async throws -> any Snapshot {
        try await hold("capture") { [wrapped] in
            try await wrapped.captureSnapshot(root: root, revision: revision)
        }
    }

    func prepareSnapshots(
        _ snapshot: any Snapshot, root: URL, languages: [LanguageID]
    ) async throws -> [ProjectIndexer.PreparedSnapshot] {
        try await hold("prepare") { [wrapped] in
            try await wrapped.prepareSnapshots(snapshot, root: root, languages: languages)
        }
    }

    func completeSnapshot(_ prepared: ProjectIndexer.PreparedSnapshot) async throws -> [EngineSession] {
        try await hold("complete") { [wrapped] in try await wrapped.completeSnapshot(prepared) }
    }

    nonisolated func closeRemoteConnection() { wrapped.closeRemoteConnection() }
}

/// One window, a user who does something at random, and the record of what it showed
@MainActor
private final class Window {
    static let source = Data("pub fn kept() {}\n".utf8)

    /// What the model in WorkspacePublication.tla has variables for. A snapshot is named by the
    /// operation that captured it, 0 if there is none.
    private struct Shown: Encodable, Equatable {
        var gen: UInt64
        var state, phase, rev: String
        var languages, refreshing, notice: Bool
        var tree, sessions, remote: Int
    }

    private struct Event: Encodable {
        var ev: String
        var remote: Bool?
        var op: Int?
        var kind: String?
        var rev: String?
        var stage: String?
        var ok: Bool?
        var languages: Bool?
        var shown: Shown?
    }

    private let model: AppModel
    private let service: HeldIndexService
    /// Where the files are; a remote project's `root` is an empty placeholder.
    private let files: URL
    private let root: URL
    /// The only commit; nil for a remote project, which has none.
    private let commit: String?
    private var random: Random
    private var events: [Event] = []
    private var operations = 0
    private var capturedBy: [SnapshotID: Int] = [:]
    /// Snapshots shown since the project was opened, by revision: history leads back to them.
    private var visited: [(id: SnapshotID, revision: String?)] = []

    init(seed: Int, files: URL, root: URL, commit: String?) {
        (self.files, self.root, self.commit) = (files, root, commit)
        random = Random(state: UInt64(seed))
        service = HeldIndexService(ProjectIndexService(sourceBytes: SourceByteCache()) {
            try SSHTransport(remotePath: $0.path, commandPrefix: sshLikePrefix)
        })
        model = AppModel(
            indexService: service,
            exactCoordinator: ExactCoordinator(checkoutStore: CheckoutStore(
                parentURL: files.deletingLastPathComponent().appendingPathComponent("checkouts")
            ))
        )
        events.append(Event(ev: "start", remote: commit == nil))
    }

    func run() async throws {
        while operations < 16 {
            if service.calls.isEmpty || random.chance(0.2) {
                await act()
            } else {
                try await handOver()
            }
            if random.chance(0.5) {
                // A result reaches its task through another thread, which a busy machine may delay.
                try await Task.sleep(for: .milliseconds(5))
                // The rest runs on the main actor, in fewer turns than this.
                for _ in 0..<20 { await Task.yield() }
                look()
                events.append(Event(ev: "idle"))
            }
            for _ in 0..<Int.random(in: 0...4, using: &random) {
                try await Task.sleep(for: .milliseconds(Bool.random(using: &random) ? 0 : 1))
                look()
            }
        }
        // Everything still under way ends, and nothing more follows.
        var quiet = 0
        while quiet < 20 {
            if service.calls.isEmpty {
                try await Task.sleep(for: .milliseconds(5))
                look()
                quiet += 1
            } else {
                try await handOver()
                quiet = 0
            }
        }
        events.append(Event(ev: "end"))
        if case .indexing = model.projectState { Issue.record("Indexing never ends") }
        #expect(!model.isRefreshingIndex)
        await model.closeProject()
    }

    /// The user does something that is possible now.
    private func act() async {
        look()
        let current = visited.first { $0.id == model.currentSnapshotID }
        let isOpen = model.projectRoot != nil
        var kinds = ["worktree", "commit", "refresh", "refresh", "replay", "replay", "replay",
                     "bookmark", "bookmark", "bookmark", "features", "features"]
        if random.chance(0.3) { kinds += ["open", "close"] }
        // Rare otherwise: a refresh of a refresh
        if model.isRefreshingIndex { kinds += Array(repeating: "refresh", count: 20) }
        switch isOpen ? kinds.randomElement(using: &random)! : "open" {
        case "open":
            visited = []
            perform("open") { model.openProject(root: root) }
        case "worktree":
            guard model.fileTree != nil else { break }
            perform("switch") { model.switchToWorktree() }
        case "commit":
            // The window offers no commits before it lists files.
            guard let commit, model.fileTree != nil else { break }
            perform("switch", revision: commit) { model.switchToCommit(commit) }
        case "refresh":
            guard model.projectState.isOpen else { break }
            perform("refresh") { model.refreshIndex(leaving: nil) }
        case "replay":
            // Back to another version that was shown
            guard current != nil, let target = visited.filter({ $0.id != current?.id }).randomElement(using: &random)
            else { break }
            perform("replay", revision: target.revision) {
                model.replay(NavigationRecord(jump: JumpRecord(
                    path: "notes.txt", contentID: nil, byteOffset: 0, line: 1, column: 1, symbolAnchor: nil,
                    snapshotID: target.id, revision: target.revision
                ), trailNodeID: nil))
            }
        case "bookmark":
            // A bookmark of the version that is shown opens in place.
            guard let commit, let current, !model.projectLanguages.isEmpty else { break }
            let revision = current.revision == nil ? commit : nil
            perform("bookmark", revision: revision) {
                model.openStrictBookmark(BookmarkRecord(
                    id: UUID(), projectPath: root.standardizedFileURL.path,
                    snapshot: revision.map { .commit(fullOID: $0) } ?? .worktree,
                    path: "kept.rs", contentID: .sha256(of: Array(Self.source)), byteOffset: 0, line: 1,
                    symbolName: nil, symbolKind: nil, note: "", updatedAt: .now
                ), leaving: nil)
            }
        case "features":
            guard model.snapshotPhase == .fullReady, let selected = model.currentFeatureSelection else { break }
            perform("features") {
                model.switchFeatureSelection(selected == .allFeatures ? .defaultFeatures : .allFeatures)
            }
        default:
            visited = []
            begin("close")
            await model.closeProject()
            look()
        }
    }

    private func perform(_ kind: String, revision: String? = nil, _ body: () -> Void) {
        begin(kind, revision: revision)
        $operation.withValue(operations, operation: body)
        look()
    }

    private func begin(_ kind: String, revision: String? = nil) {
        operations += 1
        events.append(Event(ev: "op", op: operations, kind: kind, rev: name(revision)))
    }

    /// One of the waiting results arrives, or fails.
    private func handOver() async throws {
        let call = service.take(Int.random(in: 0..<service.calls.count, using: &random))
        var event = Event(ev: "return", op: call.operation, stage: call.stage, ok: !random.chance(call.stage == "complete" ? 0.3 : 0.12), languages: false)
        if event.ok == true {
            // Now and then the project has no source left, or has some again.
            let source = files.appendingPathComponent("kept.rs")
            if call.stage == "capture", random.chance(0.2) {
                if FileManager.default.fileExists(atPath: source.path) {
                    try FileManager.default.removeItem(at: source)
                } else {
                    try Self.source.write(to: source)
                }
            }
            if let snapshot = try await call.work() {
                capturedBy[snapshot.snapshotID] = call.operation
                event.languages = !snapshot.languages.isEmpty
            }
        }
        look()
        events.append(event)
        call.finish(event.ok == true)
    }

    private func look() {
        let tree = model.currentSnapshotID
        if let tree, !visited.contains(where: { $0.id == tree }) { visited.append((tree, model.currentRevision)) }
        let sessions = Set(model.querySessions.map(\.0.snapshotID))
        // Three more views of the same version
        #expect(model.projectSearch.textSnapshot?.snapshotID == tree)
        #expect((model.fileTree == nil) == (tree == nil))
        #expect(sessions.count <= 1)
        func capture(_ id: SnapshotID?) -> Int { id.map { capturedBy[$0] ?? -1 } ?? 0 }
        let state = switch model.projectState {
        case .empty: "empty"
        case .indexing: "indexing"
        case .ready: "ready"
        case .browsing: "browsing"
        case .failed: "failed"
        }
        let phase = switch model.snapshotPhase {
        case nil: "none"
        case .firstPaint: "firstPaint"
        case .cachedReady: "cached"
        case .fullReady: "full"
        }
        let shown = Shown(
            gen: model.generation,
            state: state,
            phase: phase,
            rev: name(model.currentRevision),
            languages: !model.projectLanguages.isEmpty,
            refreshing: model.isRefreshingIndex,
            notice: model.indexRefreshNotice != nil,
            tree: capture(tree),
            sessions: capture(sessions.first),
            remote: capture(model.exactCoordinator.remoteWorktree?.snapshotID)
        )
        if events.last?.ev == "op" || events.last(where: { $0.shown != nil })?.shown != shown {
            events.append(Event(ev: "show", shown: shown))
        }
    }

    private func name(_ revision: String?) -> String { revision == nil ? "worktree" : "commit" }

    func save(as name: String) throws {
        // scripts/ci.sh empties it before a run.
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/workspace-traces")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lines = try events.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) + "\n" }
        try Data(lines.joined().utf8).write(to: directory.appendingPathComponent("\(name).jsonl"))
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
