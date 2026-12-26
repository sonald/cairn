@testable import CodeInsightAI
import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import Foundation
import Testing

/// `changes` against a real repository, and what `search` covers.
struct AIChangesTests {
    /// A repository made with the git command, deleted at the end of a test.
    final class Repository {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-changes-\(UUID().uuidString)")
        private var day = 1

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try git("init", "-q", "-b", "main")
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func git(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = root
            let date = "2026-01-\(day < 10 ? "0" : "")\(day)T12:00:00Z"
            process.environment = ["HOME": root.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                                   "GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date]
            process.arguments = ["-c", "user.name=Dev", "-c", "user.email=dev@example.com"] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments)")
        }

        func write(_ path: String, _ text: String) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }

        func commit(_ message: String) throws {
            try git("add", "-A")
            try git("commit", "-q", "-m", message)
            day += 1
        }

        func snapshot(revision: String? = nil, files: [String], pathRules: ProjectPathRules = ProjectPathRules()) -> AISnapshot {
            AISnapshot(root: root, revision: revision, id: nil, files: files, source: nil, sessions: [], pathRules: pathRules)
        }
    }

    func changes(_ arguments: [String: String], in snapshot: AISnapshot) async throws -> (output: String, step: AIToolStep) {
        let ran = await AITools.run(
            AIToolCall(callID: "1", name: "changes", arguments: try JSONSerialization.data(withJSONObject: arguments)),
            step: 1, in: snapshot)
        return (ran.output, ran.step)
    }

    /// Three commits: `gone.txt` is added and deleted, `lib/a.txt` renamed.
    func history() throws -> Repository {
        let made = try Repository()
        try made.write("lib/a.txt", (1...12).map { "line \($0)" }.joined(separator: "\n") + "\n")
        try made.write("gone.txt", "old\n")
        try made.commit("Start")
        try made.git("rm", "-q", "gone.txt")
        try made.commit("Drop gone\n\nNobody reads it.\n\nSigned-off-by: Dev <dev@example.com>")
        try made.git("mv", "lib/a.txt", "lib/b.txt")
        try made.write("lib/b.txt", (1...12).map { $0 == 3 ? "line three" : "line \($0)" }.joined(separator: "\n") + "\n")
        try made.commit("Rename a to b")
        return made
    }

    @Test func theLogListsCommitsByPathAndMessageAndFindsDeletedFiles() async throws {
        let made = try history()
        let snapshot = made.snapshot(files: ["lib/b.txt"])

        let all = try await changes([:], in: snapshot)
        #expect(all.step.kind == .changes && all.step.count == 3)
        #expect(all.output.contains("3 commits, newest first"), "\(all.output)")
        let newest = try #require(all.output.range(of: "2026-01-03 Rename a to b"))
        let oldest = try #require(all.output.range(of: "2026-01-01 Start"))
        #expect(newest.lowerBound < oldest.lowerBound)
        #expect(all.output.contains("uncommitted: 0 files"))

        let gone = try await changes(["path": "gone.txt"], in: snapshot).output
        #expect(gone.contains("2 commits that changed gone.txt") && !gone.contains("Rename"), "\(gone)")
        let said = try await changes(["query": "nobody READS"], in: snapshot).output
        #expect(said.contains("1 commits") && said.contains("Drop gone"), "\(said)")
        #expect(!said.contains("Dev"), "no people in what is sent")

        // A commit's own snapshot knows nothing of what came later.
        let earlier = try await changes([:], in: made.snapshot(revision: "HEAD~1", files: ["lib/a.txt"])).output
        #expect(earlier.contains("2 commits") && !earlier.contains("Rename") && !earlier.contains("uncommitted"), "\(earlier)")
    }

    @Test func aCommitShowsItsMessageFilesAndNumberedDiff() async throws {
        let made = try history()
        let snapshot = made.snapshot(files: ["lib/b.txt"])

        let renamed = try await changes(["commit": "HEAD"], in: snapshot).output
        #expect(renamed.contains("renamed  lib/a.txt → lib/b.txt  +1 -1"), "\(renamed)")
        #expect(renamed.contains("  3\t+line three") && renamed.contains("  \t-line 3"), "\(renamed)")

        let dropped = try await changes(["commit": "HEAD~1"], in: snapshot).output
        #expect(dropped.contains("Nobody reads it.") && dropped.contains("deleted  gone.txt  +0 -1"), "\(dropped)")
        #expect(!dropped.contains("dev@example.com"))
        #expect(dropped.contains("not of the snapshot"))

        let first = try await changes(["commit": "HEAD~2"], in: snapshot).output
        #expect(first.contains("the first commit") && first.contains("added  gone.txt  +1 -0"), "\(first)")

        let since = try await changes(["base": "HEAD~2", "path": "lib"], in: snapshot).output
        #expect(since.contains("1 of them under lib (2 in all)") && !since.contains("gone.txt"), "\(since)")
        let unknown = try await changes(["commit": "nope"], in: snapshot)
        #expect(unknown.output.hasPrefix("error: ") && unknown.step.count == nil)
    }

    @Test func uncommittedChangesIncludeNewFilesButNotSecretsOrExcludedOnes() async throws {
        let made = try history()
        try made.write("lib/b.txt", "rewritten\n")
        try made.write("new.txt", "fresh\n")
        try made.write(".env", "TOKEN=1\n")
        try made.write("private/plan.txt", "hidden\n")
        let rules = ProjectPathRules(lines: ["private/"])
        let snapshot = made.snapshot(files: ["lib/b.txt", "new.txt"], pathRules: rules)

        let open = try await changes(["commit": "uncommitted"], in: snapshot).output
        #expect(open.contains("added  new.txt  +1 -0") && open.contains("1\t+fresh"), "\(open)")
        #expect(open.contains("modified  lib/b.txt"))
        #expect(open.contains("2 files withheld"))
        for hidden in ["TOKEN", ".env", "private", "hidden\n"] { #expect(!open.contains(hidden), "\(open)") }
        for path in [".env", "private/plan.txt", "private"] {
            #expect(try await changes(["commit": "uncommitted", "path": path], in: snapshot).output.contains("withheld"), "\(path)")
        }
        let past = try await changes(["commit": "uncommitted"], in: made.snapshot(revision: "HEAD", files: ["lib/b.txt"])).output
        #expect(past.contains("has no uncommitted changes"))
    }

    /// Past the limits the numbers stay those of the whole change.
    @Test func aLargeChangeListsItsFilesAndCutsTheDiffOfOne() async throws {
        let made = try Repository()
        try made.write("a.txt", "a\n")
        try made.commit("Start")
        try made.write("big.txt", (1...1000).map { "row \($0)" }.joined(separator: "\n") + "\n")
        for index in 1...70 { try made.write("many/\(index).txt", "x\n") }
        try made.commit("Grow")
        let snapshot = made.snapshot(files: ["a.txt", "big.txt"])

        let all = try await changes(["commit": "HEAD"], in: snapshot).output
        #expect(all.contains("71 files differ") && all.contains("… 11 more files"), "\(all)")
        #expect(!all.contains("+row 1"))
        let one = try await changes(["commit": "HEAD", "path": "big.txt"], in: snapshot).output
        #expect(one.contains("+1000 -0") && one.contains("+row 400") && !one.contains("+row 401"), "\(one.suffix(200))")
        #expect(one.contains("the diff was cut at 400 lines"))
    }

    /// Documentation and configuration are text of the project too: they are
    /// searched after the source, whose symbols the index knows.
    @Test func searchCoversTheWholeProjectAndGlobsFindFiles() async throws {
        let made = try Repository()
        try made.write("src/main.rs", "fn retry_limit() -> u32 {\n    3\n}\n")
        try made.write("docs/guide.md", "Set `retry_limit` in the config.\n")
        try made.write("app.toml", "retry_limit = 3\n")
        try made.write(".env", "retry_limit=9\n")
        let worktree = try WorktreeSnapshot(repositoryURL: made.root)
        let prepared = try ProjectIndexer().prepareSnapshots(worktree, into: ProjectIndexStore(), languages: [.rust])
        let sessions = try prepared.flatMap { try ProjectIndexer().completeSnapshot($0) }.map { session in
            (session, QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1))
        }
        let files = worktree.listFiles().map(\.path)
        func snapshot(_ text: (any Snapshot)?, _ sessions: [(EngineSession, QueryContext)]) -> AISnapshot {
            AISnapshot(root: made.root, revision: nil, id: nil, files: files, source: nil, sessions: sessions, text: text)
        }

        let found = try await AITools.search("retry_limit", isRegex: false, path: nil, in: snapshot(worktree, sessions)).output
        #expect(found.hasPrefix("3 matches in 3 files"), "\(found)")
        let source = try #require(found.range(of: "src/main.rs (1)"))
        let config = try #require(found.range(of: "app.toml (1)"))
        #expect(source.lowerBound < config.lowerBound && found.contains("[retry_limit]"))
        #expect(!found.contains(".env"))

        let unanalyzed = try await AITools.search("retry_limit", isRegex: false, path: "docs", in: snapshot(worktree, [])).output
        #expect(unanalyzed.contains("docs/guide.md (1)"), "\(unanalyzed)")
        let missed = try await AITools.search("nowhere", isRegex: false, path: nil, in: snapshot(worktree, sessions)).output
        #expect(missed.contains("no matches for \"nowhere\" in"), "\(missed)")

        let listed = try AITools.read("**/*.md", from: nil, to: nil, step: 1, in: snapshot(worktree, sessions))
        #expect(listed.kind == .list && listed.output.contains("docs/guide.md") && listed.count == 1)
        #expect(try AITools.read("**/*.env", from: nil, to: nil, step: 1, in: snapshot(worktree, sessions)).count == 0)
    }

    /// Nothing found is not nothing there: the model must not read a folder
    /// Cairn leaves out, or a library without source, as an answer.
    @Test func emptyAnswersSayWhatWasNotLookedAt() async throws {
        let made = try Repository()
        try made.write("src/main.rs", "use dep::connect;\nfn main() {\n    connect();\n}\n")
        try made.write("vendor/dep/lib.rs", "pub fn connect() {}\n")
        let worktree = try WorktreeSnapshot(repositoryURL: made.root)
        let prepared = try ProjectIndexer().prepareSnapshots(worktree, into: ProjectIndexStore(), languages: [.rust])
        let sessions = try prepared.flatMap { try ProjectIndexer().completeSnapshot($0) }.map { session in
            (session, QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1))
        }
        func snapshot(revision: String? = nil) -> AISnapshot {
            AISnapshot(root: made.root, revision: revision, id: nil, files: worktree.listFiles().map(\.path), source: nil,
                       sessions: sessions, text: worktree)
        }

        let hidden = try await AITools.search("connect", isRegex: false, path: "vendor/dep", in: snapshot()).output
        #expect(hidden.contains("nothing was searched") && hidden.contains("leaves out folders named vendor"), "\(hidden)")
        let misspelt = try await AITools.search("connect", isRegex: false, path: "source", in: snapshot()).output
        #expect(misspelt.contains("no file is under source") && !misspelt.contains("leaves out"), "\(misspelt)")
        #expect(throws: (any Error).self) { try AITools.read("vendor/dep/lib.rs", from: nil, to: nil, step: 1, in: snapshot()) }
        #expect(snapshot().leftOutNote("vendor/dep/lib.rs").contains("vendor"))
        #expect(snapshot(revision: "HEAD").leftOutNote("vendor/dep/lib.rs").isEmpty, "a commit shows every tracked file")

        let library = try await AITools.symbol("connect", path: "src/main.rs", line: 3, relation: nil, step: 1, in: snapshot())
        #expect(library.count == 0 && library.output.contains("that library's source cannot be read here"), "\(library.output)")
    }

    /// Too many matches to list still show where each file's first one is.
    @Test func aBroadSearchShowsTheFirstMatchOfEachFile() async throws {
        let made = try Repository()
        for index in 1...3 {
            try made.write("f\(index).txt", "intro\n" + (1...20).map { "needle \(index).\($0)" }.joined(separator: "\n") + "\n")
        }
        let worktree = try WorktreeSnapshot(repositoryURL: made.root)
        let snapshot = AISnapshot(root: made.root, revision: nil, id: nil, files: worktree.listFiles().map(\.path),
                                  source: nil, sessions: [], text: worktree)
        let found = try await AITools.search("needle", isRegex: false, path: nil, in: snapshot).output
        #expect(found.contains("60 matches in 3 files"), "\(found)")
        for index in 1...3 { #expect(found.contains("f\(index).txt  20  · 2\tneedle \(index).1\n"), "\(found)") }
    }

    /// The files with the most matches come first; the one that answers may have a single one.
    @Test func aBroadSearchSaysWhereTheFilesItLeavesOutAre() async throws {
        let made = try Repository()
        for index in 10..<40 { try made.write("packages/state/src/f\(index).txt", "needle\nneedle\n") }
        try made.write("packages/tree/src/index.txt", "needle\n")
        try made.write("top.txt", "needle\n")
        let worktree = try WorktreeSnapshot(repositoryURL: made.root)
        let snapshot = AISnapshot(root: made.root, revision: nil, id: nil, files: worktree.listFiles().map(\.path),
                                  source: nil, sessions: [], text: worktree)
        let found = try await AITools.search("needle", isRegex: false, path: nil, in: snapshot).output
        #expect(found.contains("62 matches in 32 files") && found.contains("… 2 more files: ./ 1, packages/tree/src/ 1\n"), "\(found)")

        // As deep as fits: many directories are named by the ones they are in.
        let many = (1...50).map { "client/part\($0 % 2)/d\($0)/f.ts" }
        #expect(AITools.directories(of: many) == "client/part0/ 25, client/part1/ 25")
        #expect(AITools.directories(of: (10..<60).map { "d\($0)/f.ts" }).hasSuffix("d49/ 1, … 10 more directories"))
    }

    /// The search panel's syntax, where a space means "and" and a colon names a filter, is not the model's.
    @Test func aRegularExpressionIsOneAndMatchesAtEveryLine() async throws {
        let made = try Repository()
        try made.write("a.txt", "one\nlet limit = 3\nlimit = let 3\nkey: value\n")
        try made.write("large.txt", String(repeating: "let limit = 30\n", count: 300_000))
        let worktree = try WorktreeSnapshot(repositoryURL: made.root)
        let snapshot = AISnapshot(root: made.root, revision: nil, id: nil, files: worktree.listFiles().map(\.path),
                                  source: nil, sessions: [], text: worktree)
        func search(_ query: String, path: String? = nil) async throws -> String {
            try await AITools.search(query, isRegex: true, path: path, in: snapshot).output
        }
        for (query, line) in [("^let \\w+ = \\d$", "2\tlet limit = 3"), ("key: v", "4\tkey: value"), ("^(one|two)$", "1\tone")] {
            let found = try await search(query, path: "a.txt")
            #expect(found.hasPrefix("1 matches in 1 files") && found.contains(line) && !found.contains("large.txt"), "\(found)")
        }
        let all = try await search("^let \\w+")
        #expect(all.hasPrefix("1 matches in 1 files") && all.contains("not searched") && all.contains("4 MB: large.txt)"), "\(all)")
        #expect(!all.contains("stopped early"))
        await #expect(throws: AIToolError.self) { try await search("(") }
    }

    /// More matches than the engine counts lie outside the path, so it must not read there.
    @Test func aSearchUnderAPathIsNotCutShortByOtherFiles() async throws {
        let made = try Repository()
        try made.write("logs/all.txt", String(repeating: "needle\n", count: 6_000))
        try made.write("src/one.txt", "needle\n")
        let worktree = try WorktreeSnapshot(repositoryURL: made.root)
        let snapshot = AISnapshot(root: made.root, revision: nil, id: nil, files: worktree.listFiles().map(\.path),
                                  source: nil, sessions: [], text: worktree)
        for path in ["src", "src/one.txt", "src/*.txt", "./src/"] {
            let found = try await AITools.search("needle", isRegex: false, path: path, in: snapshot).output
            #expect(found.hasPrefix("1 matches in 1 files") && !found.contains("stopped early"), "\(found)")
        }
        let all = try await AITools.search("needle", isRegex: false, path: "**/*.txt", in: snapshot).output
        #expect(all.contains("stopped early"), "\(all)")
    }
}
