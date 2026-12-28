import Foundation
import Testing
@testable import CodeInsightGit

/// Two Cairn processes claim, check out, delete and clear the same checkout directories at random,
/// often at the same time, and write down each call, what it returned, and what is on disk once
/// all have returned. After the tests, scripts/check-traces.py asks TLC whether the model in
/// specs/tla/CheckoutStore.tla allows each recorded run.
struct CheckoutTraceTests {
    @Test(arguments: 0..<60)
    func processesShareCheckoutDirectories(seed: Int) throws {
        let fixture = try GitFixture()
        defer { fixture.remove() }
        let run = try CheckoutRun(seed: seed, fixture: fixture)
        defer { run.thaw() }
        for _ in 0..<40 { run.step() }
        try run.save(as: "processesShareCheckoutDirectories-\(seed)")
    }
}

/// Each process is a CheckoutStore of its own and the roots it handed out. The system tells locks
/// apart by open file, not by process, so two stores exclude each other as two processes do; a
/// process that loses every reference has given up its locks as if it had died.
private final class CheckoutRun: @unchecked Sendable {
    private struct Event: Encodable {
        var ev: String
        var id: Int?
        var p: String?
        var op: String?
        var d: String?
        var src: String?
        /// The call that made the root which is used or returned
        var root: Int?
        var tracks, links: Bool?
        var how: String?
        var dirs: [String]?
        var shown: Shown?
    }

    /// What the model has variables for
    private struct Shown: Encodable {
        var exists, held, linked: [String]
        /// Roots that remember a link
        var known: [Int]
        var maintained: [String]
        /// Whether the user's workspace is as it was
        var intact: Bool
    }

    private struct Root {
        let id: Int
        let process: String
        let directory: String
        let isDirect: Bool
        let root: CheckoutRoot
    }

    private static let link = "app/node_modules"

    private let parent: URL
    private let sources: [String: URL]
    private let workspace: URL
    /// Without and with files where the link would be
    private let commits: [GitOID]
    private let owners = ["D1": UUID(), "D2": UUID()]
    private var random: Random
    private var frozen: Set<String> = []

    // Calls on other threads use these.
    private let lock = NSLock()
    private var stores: [String: CheckoutStore] = [:]
    private var roots: [Root] = []
    private var events: [Event] = []
    private var calls = 0

    init(seed: Int, fixture: GitFixture) throws {
        random = Random(state: UInt64(seed))
        let scratch = fixture.root.deletingLastPathComponent()
        parent = scratch.appendingPathComponent("checkouts", isDirectory: true)
        workspace = scratch.appendingPathComponent("workspace/node_modules", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: workspace, withIntermediateDirectories: true)
        try Data("dependency\n".utf8).write(to: workspace.appendingPathComponent("index.js"))

        let app = fixture.root.appendingPathComponent("app")
        try files.createDirectory(at: app.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: app.appendingPathComponent("package.json"))
        try fixture.git("add", "-A")
        try fixture.commit("no dependencies")
        let first = try CommitSnapshot(repositoryURL: fixture.root).commitOID
        try Data("// tracked\n".utf8).write(to: fixture.root.appendingPathComponent(Self.link + "/vendored.js"))
        try fixture.git("add", "-f", Self.link + "/vendored.js")
        try fixture.commit("vendored")
        commits = [first, try CommitSnapshot(repositoryURL: fixture.root).commitOID]
        // Another repository with the same commits
        let copy = scratch.appendingPathComponent("copy", isDirectory: true)
        try files.copyItem(at: fixture.root, to: copy)
        sources = ["A": fixture.root, "B": copy]
        for process in ["P1", "P2"] { stores[process] = CheckoutStore(parentURL: parent) }
    }

    /// One call, or a few at the same time; then a look at the result.
    func step() {
        if random.chance(0.15) {
            changeOutside()
        } else {
            let count = random.chance(0.5) ? 1 : Int.random(in: 2...3, using: &random)
            let group = DispatchGroup()
            // Now and then whoever has a directory gives it up, and the others want it meanwhile.
            let contested = count > 1 && random.chance(0.6) ? roots.last : nil
            for call in (0..<count).map({ nextCall($0, after: contested) }) {
                let waits = contested != nil && call.p != contested?.process
                let delay = waits ? Int.random(in: 0...8_000, using: &random) : 0
                DispatchQueue.global().async(group: group) {
                    usleep(UInt32(delay))
                    self.perform(call)
                }
            }
            group.wait()
            for directory in owners.keys { fill(directory) }
        }
        look()
    }

    /// Something other than a call: a process dies, or what it cannot delete changes.
    private func changeOutside() {
        // Directories with a link are the ones where something can go wrong.
        let directory = ["D1", "D2"].filter(hasLink).randomElement(using: &random) ?? random.pick(["D1", "D2"])
        let app = url(directory).appendingPathComponent("app")
        switch random.pick(["crash", "crash", "drop", "freeze", "freeze", "thaw", "thaw", "thaw"]) {
        case "crash":
            let process = random.pick(["P1", "P2"])
            roots.removeAll { $0.process == process }
            stores[process] = CheckoutStore(parentURL: parent)
            events.append(Event(ev: "crash", p: process))
        case "drop":
            guard let index = roots.indices.filter({ roots[$0].isDirect }).randomElement(using: &random) else { return }
            let root = roots.remove(at: index)
            events.append(Event(ev: "drop", p: root.process, d: root.directory, root: root.id))
        case "freeze":
            guard !frozen.contains(directory), kind(of: app) == S_IFDIR, chmod(app.path, 0o555) == 0 else { return }
            frozen.insert(directory)
            events.append(Event(ev: "freeze", d: directory))
        default:
            guard let directory = frozen.randomElement(using: &random) else { return }
            chmod(url(directory).appendingPathComponent("app").path, 0o755)
            frozen.remove(directory)
            events.append(Event(ev: "thaw", d: directory))
        }
    }

    func thaw() {
        for directory in frozen { chmod(url(directory).appendingPathComponent("app").path, 0o755) }
    }

    private func nextCall(_ index: Int, after contested: Root?) -> Event {
        calls += 1
        var call = Event(ev: "call", id: calls, p: random.pick(["P1", "P2"]))
        var kinds = ["claim", "claim", "claim", "claimDirect", "release", "sweep", "sweep", "clear",
                     "begin", "end", "end", "live", "live"]
        if !roots.isEmpty { kinds += Array(repeating: "checkout", count: 6) + ["remove"] }
        if let contested {
            kinds = ["claim", "claim", "claimDirect", "sweep"]
            if index == 0 {
                kinds = [contested.isDirect || random.chance(0.5) ? "remove" : "release"]
                call.p = contested.process
            }
        }
        call.op = random.pick(kinds)
        switch call.op {
        case "claim", "claimDirect", "release":
            call.d = contested?.directory ?? random.pick(["D1", "D2"])
            if call.op == "claim" { call.src = random.chance(0.75) ? "A" : "B" }
        case "checkout", "remove":
            // Mostly a recent root: it may still have its lease.
            var root = random.chance(0.6) ? roots.suffix(2).randomElement(using: &random)! : random.pick(roots)
            if random.chance(0.6), let hampered = roots.last(where: { frozen.contains($0.directory) }) {
                root = hampered
            }
            if let contested { root = contested }
            (call.p, call.d, call.root) = (root.process, root.directory, root.id)
            if call.op == "checkout" { (call.tracks, call.links) = (random.chance(0.4), random.chance(0.7)) }
        default: break
        }
        return call
    }

    /// Runs on any thread.
    private func perform(_ call: Event) {
        let store = lock.withLock {
            events.append(call)
            return stores[call.p!]!
        }
        var result = Event(ev: "ret", id: call.id, how: "ok")
        do {
            switch call.op! {
            case "claim":
                let root = try store.root(owner: owners[call.d!]!, source: sources[call.src!]!)
                (result.how, result.root) = note(root, from: call)
            case "claimDirect":
                let root = try CheckoutRoot(directory: url(call.d!), source: sources["A"]!)
                (result.how, result.root) = note(root, from: call)
            case "checkout":
                try root(call.root!).checkout(
                    commit: commits[call.tracks! ? 1 : 0], links: call.links! ? [Self.link: workspace] : [:]
                )
            case "remove": try root(call.root!).remove()
            case "release": try store.release(owner: owners[call.d!]!)
            case "sweep": store.removeUnowned()
            case "clear": try store.removeAll()
            case "begin": store.beginMaintenance()
            case "end": store.endMaintenance()
            default: result.dirs = names(store.liveDirectories())
            }
        } catch CheckoutError.underMaintenance {
            result.how = "maintenance"
        } catch let CheckoutError.directoriesInUse(paths) {
            result.how = "inUse"
            result.dirs = names(paths.map { URL(fileURLWithPath: $0) })
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ESTALE) {
            result.how = "stale"
        } catch {
            result.how = "failed"
        }
        lock.withLock { events.append(result) }
    }

    /// A root that a call returned: a new one is named after the call.
    private func note(_ root: CheckoutRoot, from call: Event) -> (how: String, id: Int) {
        lock.withLock {
            if let known = roots.first(where: { $0.root === root }) { return ("same", known.id) }
            roots.append(Root(
                id: call.id!, process: call.p!, directory: call.d!, isDirect: call.op == "claimDirect", root: root
            ))
            return ("new", call.id!)
        }
    }

    private func root(_ id: Int) -> CheckoutRoot { lock.withLock { roots.first { $0.id == id }!.root } }

    /// Enough files that deleting a directory takes a while: another call may come in between.
    private func fill(_ directory: String) {
        let objects = url(directory).appendingPathComponent(".git/objects")
        guard kind(of: objects) == S_IFDIR, kind(of: objects.appendingPathComponent("0")) == nil else { return }
        for name in 0..<200 {
            let descriptor = open(objects.appendingPathComponent("\(name)").path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o644)
            if descriptor >= 0 { close(descriptor) }
        }
    }

    /// liveDirectories() is not asked here but by a call: it also forgets roots that let go.
    private func look() {
        let all = owners.keys.sorted()
        events.append(Event(ev: "show", shown: Shown(
            exists: all.filter { kind(of: url($0)) != nil },
            held: all.filter(isHeld),
            linked: all.filter(hasLink),
            known: roots.filter { !$0.root.borrowedLinks.isEmpty }.map(\.id),
            maintained: stores.filter(\.value.isUnderMaintenance).keys.sorted(),
            intact: (try? FileManager.default.contentsOfDirectory(atPath: workspace.path)) == ["index.js"]
        )))
    }

    private func isHeld(_ directory: String) -> Bool {
        let descriptor = open(CheckoutRoot.lockPath(for: url(directory)), O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        return flock(descriptor, LOCK_EX | LOCK_NB) != 0
    }

    private func hasLink(_ directory: String) -> Bool {
        kind(of: url(directory).appendingPathComponent(Self.link)) == S_IFLNK
    }

    private func kind(of url: URL) -> mode_t? {
        var status = stat()
        return lstat(url.path, &status) == 0 ? status.st_mode & S_IFMT : nil
    }

    private func url(_ directory: String) -> URL {
        parent.appendingPathComponent(owners[directory]!.uuidString, isDirectory: true)
    }

    private func names(_ urls: [URL]) -> [String] {
        urls.map { url in owners.first { $0.value.uuidString == url.lastPathComponent }?.key ?? url.path }.sorted()
    }

    func save(as name: String) throws {
        // scripts/ci.sh empties it before a run.
        let directory = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/checkout-traces")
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
    mutating func pick<Value>(_ values: [Value]) -> Value { values.randomElement(using: &self)! }
}
