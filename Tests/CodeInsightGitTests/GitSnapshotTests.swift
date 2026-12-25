import Dispatch
import CodeInsightCore
import Foundation
import Testing
import os
@testable import CodeInsightGit

private let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

@Test
func libgit2SerialExecutorCompletesConcurrentHistoryAndSnapshotCapture() {
    let completion = DispatchSemaphore(value: 0)
    let failureDescription = OSAllocatedUnfairLock<String?>(initialState: nil)

    Task.detached {
        defer { completion.signal() }
        do {
            try await runLibGit2Stress()
        } catch {
            failureDescription.withLock { $0 = String(describing: error) }
        }
    }

    guard completion.wait(timeout: .now() + .seconds(60)) == .success else {
        Issue.record(
            "libgit2 stress hung: 5 rounds of 8 CommitLog + 8 snapshot captures exceeded 60s"
        )
        return
    }
    if let failure = failureDescription.withLock({ $0 }) {
        Issue.record("libgit2 stress error: \(failure)")
    }
}

private func runLibGit2Stress() async throws {
    var expected: (history: Int, commit: Int, worktree: Int)?
    for round in 1...5 {
        let counts = try await withThrowingTaskGroup(
            of: (kind: Int, count: Int).self,
            returning: (history: Int, commit: Int, worktree: Int).self
        ) { group in
            for index in 0..<8 {
                group.addTask {
                    (0, try CommitLog(repositoryURL: repositoryRoot).commits.count)
                }
                group.addTask {
                    if index.isMultiple(of: 2) {
                        return (
                            1,
                            try CommitSnapshot(repositoryURL: repositoryRoot)
                                .listFiles().count
                        )
                    }
                    return (
                        2,
                        try WorktreeSnapshot(repositoryURL: repositoryRoot)
                            .listFiles().count
                    )
                }
            }

            var histories: [Int] = []
            var commits: [Int] = []
            var worktrees: [Int] = []
            for try await result in group {
                switch result.kind {
                case 0: histories.append(result.count)
                case 1: commits.append(result.count)
                default: worktrees.append(result.count)
                }
            }
            guard let history = histories.first,
                  let commit = commits.first,
                  let worktree = worktrees.first,
                  histories.count == 8,
                  commits.count == 4,
                  worktrees.count == 4,
                  history > 0,
                  commit > 0,
                  worktree > 0,
                  histories.allSatisfy({ $0 == history }),
                  commits.allSatisfy({ $0 == commit }),
                  worktrees.allSatisfy({ $0 == worktree })
            else {
                throw NSError(
                    domain: "CodeInsightGitTests.libgit2Stress",
                    code: round,
                    userInfo: [NSLocalizedDescriptionKey: "round \(round) returned inconsistent results"]
                )
            }
            return (history, commit, worktree)
        }

        if let expected,
           counts.history != expected.history
            || counts.commit != expected.commit
            || counts.worktree != expected.worktree
        {
            throw NSError(
                domain: "CodeInsightGitTests.libgit2Stress",
                code: round,
                userInfo: [NSLocalizedDescriptionKey: "round \(round) differed from earlier rounds"]
            )
        }
        expected = counts
    }
}

@Test
func commitLogReadsHeadFirstWithBranchLabels() throws {
    let commits = try CommitLog(repositoryURL: repositoryRoot).commits
    let expectedSHA = try repositoryGit("rev-parse", "HEAD")
    let expectedSummary = try repositoryGit("log", "-1", "--format=%s")

    #expect(commits.count > 10)
    let head = try #require(commits.first)
    #expect(head.fullSHA == expectedSHA)
    #expect(head.shortSHA == String(expectedSHA.prefix(7)))
    #expect(head.summary == expectedSummary)
    let expectedBranches = try repositoryGit(
        "for-each-ref", "--points-at=HEAD", "--format=%(refname:short)", "refs/heads/"
    ).split(separator: "\n").map(String.init)
    #expect(head.branchNames.sorted() == expectedBranches.sorted())
}

@Test
func commitLogPagesAlongTheFirstParentChainAndResolvesRevisions() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    try fixture.git("config", "user.name", "CodeInsight")
    try fixture.git("config", "user.email", "codeinsight@example.com")
    let file = fixture.root.appendingPathComponent("main.rs")
    for index in 1...5 {
        try Data("fn v\(index)() {}\n".utf8).write(to: file)
        try fixture.git("add", "main.rs")
        try fixture.commit("mainline \(index)")
    }
    // A merged side branch must not leak into the first-parent pages.
    try fixture.git("checkout", "-q", "-b", "side", "HEAD~1")
    try Data("fn side() {}\n".utf8).write(to: fixture.root.appendingPathComponent("side.rs"))
    try fixture.git("add", "side.rs")
    try fixture.commit("side work")
    try fixture.git("checkout", "-q", "-")
    try fixture.git("merge", "-q", "--no-ff", "--no-edit", "side")
    try fixture.git("tag", "-a", "v1.0", "-m", "release", "HEAD~2")
    let expected = try fixture.git("rev-parse", "HEAD", "HEAD~1", "HEAD~2", "HEAD~3", "HEAD~4", "HEAD~5")
        .split(separator: "\n").map(String.init)

    let first = try CommitLog(repositoryURL: fixture.root, pageSize: 4)
    #expect(first.commits.map(\.fullSHA) == Array(expected.prefix(4)))
    #expect(first.hasMore)
    let second = try CommitLog(repositoryURL: fixture.root, after: first.commits.last?.fullSHA, pageSize: 4)
    #expect(second.commits.map(\.fullSHA) == Array(expected.dropFirst(4)))
    #expect(!second.hasMore)
    #expect(first.commits[2].tagNames == ["v1.0"])

    let short = String(expected[3].prefix(8))
    #expect(CommitLog.resolve(repositoryURL: fixture.root, revision: "HEAD~3")?.fullSHA == expected[3])
    #expect(CommitLog.resolve(repositoryURL: fixture.root, revision: short)?.fullSHA == expected[3])
    #expect(CommitLog.resolve(repositoryURL: fixture.root, revision: "v1.0")?.fullSHA == expected[2])
    #expect(CommitLog.resolve(repositoryURL: fixture.root, revision: "side")?.summary == "side work")
    #expect(CommitLog.resolve(repositoryURL: fixture.root, revision: "no-such-ref") == nil)
    #expect(CommitLog.resolve(repositoryURL: fixture.root, revision: "HEAD:main.rs") == nil)
    #expect(CommitLog.resolve(repositoryURL: fixture.root, revision: "") == nil)
}

@Test
func currentBranchNameReadsTheCheckedOutBranch() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    try Data("fn main() {}\n".utf8).write(
        to: fixture.root.appendingPathComponent("main.rs")
    )
    try fixture.git("add", "main.rs")
    try fixture.commit("base")
    try fixture.git("branch", "-M", "feature/toolbar")

    #expect(currentBranchName(repositoryURL: fixture.root) == "feature/toolbar")
    try fixture.git("branch", "-M", "detached")
    #expect(currentBranchName(repositoryURL: fixture.root) == "detached")
}

@Test
func currentBranchNameReportsDetachedHead() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    try Data("fn main() {}\n".utf8).write(
        to: fixture.root.appendingPathComponent("main.rs")
    )
    try fixture.git("add", "main.rs")
    try fixture.commit("base")
    try fixture.git("checkout", "--detach", "-q")

    #expect(currentBranchName(repositoryURL: fixture.root) == "HEAD")
}

@Test
func currentBranchNameReturnsNilOutsideARepository() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightGitNonRepository-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    #expect(currentBranchName(repositoryURL: root) == nil)
}

@Test
func commitSnapshotsReadTrackedRawBytesAndDistinguishAdjacentCommits() throws {
    let head = try CommitSnapshot(repositoryURL: repositoryRoot)
    let headFiles = head.listFiles()

    #expect(!headFiles.isEmpty)
    #expect(headFiles.contains { $0.path == "Package.swift" })
    #expect(headFiles.contains { $0.path == "Package.resolved" })
    #expect(head.objectFormat == .sha1)

    let packageBytes = try head.readBytes(path: "Package.swift")
    #expect(!packageBytes.isEmpty)
    #expect(String(bytes: packageBytes, encoding: .utf8)?.contains("PackageDescription") == true)

    let fixture = try GitFixture()
    defer { fixture.remove() }
    let file = fixture.root.appendingPathComponent("sample.rs")
    try Data("first\n".utf8).write(to: file)
    try fixture.git("add", "sample.rs")
    try fixture.commit("first")
    try Data("second\n".utf8).write(to: file)
    try fixture.git("add", "sample.rs")
    try fixture.commit("second")
    let current = try CommitSnapshot(repositoryURL: fixture.root)
    let previous = try CommitSnapshot(repositoryURL: fixture.root, revision: "HEAD~1")
    let headContents = Dictionary(uniqueKeysWithValues: current.listFiles().map {
        ($0.path, $0.contentID)
    })
    let previousContents = Dictionary(uniqueKeysWithValues: previous.listFiles().map {
        ($0.path, $0.contentID)
    })
    #expect(headContents != previousContents)
}

/// One commit of the seeded history: path → (content, mode), as written.
private typealias ModelCommit = [String: (content: String, mode: FileMode)]

private let lfsPointerFixture = """
    version https://git-lfs.github.com/spec/v1
    oid sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
    size 12

    """

/// Commits a seeded history whose few contents recur: one blob sits at
/// several paths, a path changes content between commits, a symlink's
/// target bytes equal a regular file's, a gitlink comes and goes. Returns
/// each commit's OID with the files written, the independent reference.
private func commitSeededHistory(
    in fixture: GitFixture,
    seed: UInt64,
    commits: Int
) throws -> [(oid: String, files: ModelCommit)] {
    var state = seed
    func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
    let paths = ["a.rs", "src/b.rs", "src/c.rs", "dup/a.rs", "Cargo.toml", "notes.txt", "big.bin"]
    // "a.rs" is also the symlink's target, so that blob is both a file and
    // a link; the LFS pointer marks a file by its bytes.
    let contents = ["fn a() {}\n", "fn b() {}\n", "[package]\n", "a.rs", "x", lfsPointerFixture]
    var history: [(oid: String, files: ModelCommit)] = []
    var anchor: String?
    for index in 0..<commits {
        var files: ModelCommit = [:]
        for path in paths where next(4) != 0 {
            files[path] = (contents[next(contents.count)], .regular)
        }
        if next(2) == 0 { files["link"] = ("a.rs", .symlink) }
        if let anchor, next(2) == 0 { files["dependency"] = (anchor, .gitlink) }

        try fixture.git("rm", "-r", "-q", "--cached", "--ignore-unmatch", ".")
        for item in try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)
            where item != ".git"
        {
            try FileManager.default.removeItem(at: fixture.root.appendingPathComponent(item))
        }
        for (path, file) in files where file.mode != .gitlink {
            let url = fixture.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if file.mode == .symlink {
                try FileManager.default.createSymbolicLink(
                    atPath: url.path,
                    withDestinationPath: file.content
                )
            } else {
                try Data(file.content.utf8).write(to: url)
            }
        }
        try fixture.git("add", "-A", ".")
        if let gitlink = files["dependency"] {
            try fixture.git("update-index", "--add", "--cacheinfo", "160000,\(gitlink.content),dependency")
        }
        try fixture.git(
            "-c", "user.name=CodeInsight", "-c", "user.email=codeinsight@example.com",
            "commit", "-q", "--allow-empty", "-m", "commit \(index)"
        )
        let oid = try fixture.git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        anchor = anchor ?? oid
        history.append((oid, files))
    }
    return history
}

/// The capture's files must be exactly the model's: bytes as written,
/// content ID their SHA-256 (a gitlink's is its commit ID's text), and the
/// mode of the tree entry at that path.
private func expectCapture(
    _ snapshot: CommitSnapshot,
    matches files: ModelCommit,
    _ label: String
) throws {
    let listed = snapshot.listFiles()
    #expect(listed.map(\.path) == files.keys.sorted(), "\(label)")
    for file in listed {
        let expected = try #require(files[file.path], "\(label) \(file.path)")
        let bytes = Array(expected.content.utf8)
        let mode: FileMode = expected.mode == .regular && expected.content == lfsPointerFixture
            ? .lfsPointer : expected.mode
        #expect(try snapshot.readBytes(path: file.path) == bytes, "\(label) \(file.path)")
        #expect(file.contentID == ContentID.sha256(of: bytes), "\(label) \(file.path)")
        #expect(file.fileMode == mode, "\(label) \(file.path)")
    }
}

@Test
func commitCapturesTakingBlobFactsFromEarlierCapturesMatchTheWrittenHistory() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let history = try commitSeededHistory(in: fixture, seed: 0xB10B, commits: 8)
    // The seed covers every case the reuse must keep apart.
    #expect(history.contains { commit in
        commit.files["link"] != nil
            && commit.files.values.contains { $0.mode == .regular && $0.content == "a.rs" }
    })
    #expect(history.contains { $0.files["dependency"] != nil })
    #expect(history.contains { $0.files.values.contains { $0.content == lfsPointerFixture } })
    #expect(history.contains { commit in
        Dictionary(grouping: commit.files.values.filter { $0.mode == .regular }, by: \.content)
            .values.contains { $0.count > 1 }
    })
    #expect(Set(history.compactMap { $0.files["a.rs"]?.content }).count > 1)

    // With nothing of this repository known, every blob is read.
    for (index, commit) in history.enumerated() {
        try CommitSnapshot.forgetKnownBlobs(repositoryURL: fixture.root)
        let fresh = try CommitSnapshot(repositoryURL: fixture.root, revision: commit.oid)
        #expect(fresh.reusedBlobCount == 0)
        try expectCapture(fresh, matches: commit.files, "fresh \(index)")
    }

    // Captures in a seeded order that revisits commits take most blob
    // facts from earlier ones, which need not be alive; the bytes are read
    // from the object database either way.
    try CommitSnapshot.forgetKnownBlobs(repositoryURL: fixture.root)
    var state: UInt64 = 0x0DDBA11
    var reused = 0
    for step in 0..<24 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let index = Int((state >> 33) % UInt64(history.count))
        let snapshot = try CommitSnapshot(repositoryURL: fixture.root, revision: history[index].oid)
        try expectCapture(snapshot, matches: history[index].files, "step \(step) commit \(index)")
        reused += snapshot.reusedBlobCount
    }
    #expect(reused > 0)
}

@Test
func commitCaptureNeverTakesBlobsFromAnotherRepository() throws {
    let first = try GitFixture()
    let second = try GitFixture()
    defer {
        first.remove()
        second.remove()
    }
    // Identical histories: every blob has the same object ID in both.
    let history = try commitSeededHistory(in: first, seed: 0x5A5E, commits: 1)
    _ = try commitSeededHistory(in: second, seed: 0x5A5E, commits: 1)

    _ = try CommitSnapshot(repositoryURL: first.root)
    let again = try CommitSnapshot(repositoryURL: first.root)
    #expect(again.reusedBlobCount > 0)
    let other = try CommitSnapshot(repositoryURL: second.root)
    #expect(other.reusedBlobCount == 0)
    try expectCapture(other, matches: history[0].files, "other repository")
}

@Test
func worktreeSnapshotRefusesFilesChangedOrRemovedAfterCapture() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }

    let file = fixture.root.appendingPathComponent("sample.rs")
    let captured = Array("captured bytes".utf8)
    try Data(captured).write(to: file)
    let cargo = fixture.root.appendingPathComponent("Cargo.toml")
    let capturedCargo = Array("[package]\nname = \"sample\"\n".utf8)
    try Data(capturedCargo).write(to: cargo)
    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)

    #expect(try snapshot.readBytes(path: "Cargo.toml") == capturedCargo)
    // The bytes are not kept: a changed or removed file is refused, never
    // returned with other content; the manifest still has the capture.
    try Data("changed later".utf8).write(to: file)
    try FileManager.default.removeItem(at: cargo)
    #expect(throws: GitError.self) { try snapshot.readBytes(path: "sample.rs") }
    #expect(throws: GitError.self) { try snapshot.readBytes(path: "Cargo.toml") }
    #expect(try snapshot.fileSize(path: "sample.rs") == UInt64(captured.count))
    #expect(snapshot.listFiles().first { $0.path == "sample.rs" }?.contentID == ContentID.sha256(of: captured))
    #expect(snapshot.listFiles().contains { $0.path == "Cargo.toml" })
    // Restoring the captured bytes makes the file readable again.
    try Data(captured).write(to: file)
    #expect(try snapshot.readBytes(path: "sample.rs") == captured)
    #expect(snapshot.projectRootName == fixture.root.lastPathComponent)
}

@Test
func worktreeSnapshotCapturesEveryRegularFileAndSkipsMetadataAndSymlinks() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let files: [String: [UInt8]] = [
        "README.md": Array("# read me\n".utf8),
        "docs/guide.html": Array("<h1>guide</h1>".utf8),
        "image.png": [0x89, 0x50, 0x4e, 0x47],
        "paper.pdf": [0x25, 0x50, 0x44, 0x46],
        "notes.txt": Array("plain text\n".utf8),
        "payload.bin": [0x00, 0xff, 0x01],
        "pointer.bin": Array("version https://git-lfs.github.com/spec/v1\n".utf8),
        "src/main.rs": Array("fn main() {}\n".utf8),
        "Cargo.toml": Array("[package]\nname = \"fixture\"\n".utf8),
        ".DS_Store": Array("metadata".utf8),
        "node_modules/skip.md": Array("skip".utf8),
    ]
    for (path, bytes) in files {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(bytes).write(to: url)
    }
    try FileManager.default.createSymbolicLink(
        atPath: fixture.root.appendingPathComponent("linked.md").path,
        withDestinationPath: "README.md"
    )

    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)
    let paths = Set(snapshot.listFiles().map(\.path))
    let expected = Set([
        "README.md", "docs/guide.html", "image.png", "paper.pdf", "notes.txt",
        "payload.bin", "pointer.bin", "src/main.rs", "Cargo.toml",
    ])
    #expect(paths == expected)
    #expect(snapshot.configurationPaths == ["Cargo.toml"])
    #expect(try snapshot.readBytes(path: "payload.bin") == [0x00, 0xff, 0x01])
    #expect(snapshot.listFiles().first { $0.path == "pointer.bin" }?.fileMode == .lfsPointer)

    try Data("changed\n".utf8).write(
        to: fixture.root.appendingPathComponent("README.md")
    )
    #expect(throws: GitError.self) { try snapshot.readBytes(path: "README.md") }
}

@Test
func worktreeSnapshotCapturesEveryFileAndNestedConfigInventory() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let files: [String: String] = [
        "src/main.rs": "fn main() {}\n",
        "src/lib.rs": "pub fn lib() {}\n",
        "src/lib.py": "class Service: pass\n",
        "src/a.ts": "export const a = 1\n",
        "src/b.tsx": "export const b = 1\n",
        "src/ignored.d.ts": "export declare const x: number\n",
        "src/ignored.js": "const ignored = 1\n",
        "src/ignored.pyi": "class Stub: ...\n",
        "src/ignored.mts": "export const m = 1\n",
        "src/ignored.cts": "export const c = 1\n",
        "src/ignored.rs.old": "fn old() {}\n",
        "Cargo.toml": "[package]\nname = \"fixture\"\n",
        "Cargo.lock": "version = 4\n",
        "pyproject.toml": "[project]\nname = \"sample\"\n",
        "uv.lock": "version = 1\n",
        "tsconfig.json": "{}\n",
        "package.json": "{}\n",
        "node_modules/pkg.ts": "export const pkg = 1\n",
        ".build/generated.ts": "export const built = 1\n",
        "nested/Cargo.toml": "[package]\nname = \"nested\"\n",
        "nested/Cargo.lock": "# nested lock\n",
        "nested/pyproject.toml": "[project]\nname = \"nested\"\n",
        "nested/uv.lock": "version = 1\n",
        "nested/tsconfig.json": "{}\n",
        "nested/package.json": "{}\n",
        "nested/bun.lockb": Array(repeating: UInt8(ascii: "B"), count: 4).map(String.init).joined(),
    ]
    for (path, contents) in files {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
    }
    let projectBytes = try Data(
        contentsOf: fixture.root.appendingPathComponent("Cargo.toml")
    )
    let skippedBytes = try Data(
        contentsOf: fixture.root.appendingPathComponent("node_modules/pkg.ts")
    )
    try FileManager.default.createDirectory(
        at: fixture.root.appendingPathComponent("src/config-link"),
        withIntermediateDirectories: true
    )
    try FileManager.default.createSymbolicLink(
        atPath: fixture.root.appendingPathComponent("src/config-link/tsconfig.json").path,
        withDestinationPath: "../../tsconfig.json"
    )

    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)

    #expect(Set(snapshot.listFiles().map(\.path)) == Set([
        "Cargo.lock", "Cargo.toml", "nested/Cargo.lock", "nested/Cargo.toml",
        "nested/bun.lockb", "nested/package.json", "nested/pyproject.toml",
        "nested/tsconfig.json", "nested/uv.lock", "package.json", "pyproject.toml",
        "src/a.ts", "src/b.tsx", "src/ignored.cts", "src/ignored.d.ts", "src/ignored.js",
        "src/ignored.mts", "src/ignored.pyi", "src/ignored.rs.old", "src/lib.py",
        "src/lib.rs", "src/main.rs", "tsconfig.json", "uv.lock",
    ]))
    #expect(Set(snapshot.configurationPaths) == Set([
        "Cargo.toml",
        "Cargo.lock",
        "pyproject.toml",
        "uv.lock",
        "tsconfig.json",
        "package.json",
        "nested/Cargo.toml",
        "nested/Cargo.lock",
        "nested/pyproject.toml",
        "nested/uv.lock",
        "nested/tsconfig.json",
        "nested/package.json",
        "nested/bun.lockb",
    ]))
    #expect(snapshot.configurationPaths.contains("src/config-link/tsconfig.json") == false)
    #expect(snapshot.listFiles().contains { $0.path == "Cargo.toml" })
    #expect(snapshot.listFiles().contains { $0.path == "package.json" })
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("Cargo.toml"))
        == projectBytes)
    #expect(try Data(contentsOf: fixture.root.appendingPathComponent("node_modules/pkg.ts"))
        == skippedBytes)
}

@Test
func commitSnapshotExposesHistoricalConfigurationInventoryAndExcludesSymlinkMarkers() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let files: [String: String] = [
        "src/main.rs": "fn main() {}\n",
        "src/lib.py": "def f(): pass\n",
        "src/a.ts": "export const a = 1\n",
        "src/ignored.d.ts": "export declare const x: number\n",
        "src/ignored.js": "const ignored = 1\n",
        "Cargo.toml": "[package]\nname = \"fixture\"\n",
        "Cargo.lock": "# lock\n",
        "pyrightconfig.json": "{}\n",
        "uv.lock": "version = 1\n",
        "tsconfig.json": "{}\n",
        "package.json": "{}\n",
        "nested/Cargo.toml": "[package]\nname = \"nested\"\n",
        "nested/pyproject.toml": "[project]\nname = \"nested\"\n",
        "nested/tsconfig.json": "{}\n",
    ]
    for (path, contents) in files {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
    }
    try FileManager.default.createDirectory(
        at: fixture.root.appendingPathComponent("nested/link"),
        withIntermediateDirectories: true
    )
    try FileManager.default.createSymbolicLink(
        atPath: fixture.root.appendingPathComponent("nested/link/Cargo.toml").path,
        withDestinationPath: "../../Cargo.toml"
    )
    try fixture.git("add", ".")
    try fixture.commit("base")

    let first = try CommitSnapshot(repositoryURL: fixture.root)
    let firstPaths = Set(first.configurationPaths)
    #expect(firstPaths.contains("Cargo.toml"))
    #expect(firstPaths.contains("Cargo.lock"))
    #expect(firstPaths.contains("pyrightconfig.json"))
    #expect(firstPaths.contains("pyproject.toml") == false)
    #expect(firstPaths.contains("tsconfig.json"))
    #expect(firstPaths.contains("package.json"))
    #expect(firstPaths.contains("nested/Cargo.toml"))
    #expect(firstPaths.contains("nested/pyproject.toml"))
    #expect(firstPaths.contains("nested/tsconfig.json"))
    #expect(firstPaths.contains("nested/link/Cargo.toml") == false)

    try fixture.git("rm", "-q", "nested/Cargo.toml")
    try Data("# new marker\n".utf8).write(
        to: fixture.root.appendingPathComponent("nested/Cargo.lock")
    )
    try fixture.git("add", "nested/Cargo.lock")
    try fixture.commit("nested marker inventory change")

    let second = try CommitSnapshot(repositoryURL: fixture.root)
    let secondPaths = Set(second.configurationPaths)
    #expect(secondPaths.contains("nested/Cargo.lock"))
    #expect(secondPaths.contains("nested/Cargo.toml") == false)
    #expect(try second.readBytes(path: "nested/Cargo.lock")
        == Array("# new marker\n".utf8))
    #expect(firstPaths != secondPaths)
    #expect(first.commitOID != second.commitOID)
}

@Test
func pythonWorktreeSnapshotCapturesAllRegularFilesAndRootConfigs() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let files: [String: String] = [
        "main.py": "print('main')\n",
        "src/service.py": "class Service: pass\n",
        "src/ignored.rs": "fn rust() {}\n",
        "src/ignored.ts": "const ignored = 1\n",
        "src/ignored.js": "const ignored = 1\n",
        "nested/pyproject.toml": "[tool.pyright]\n",
        ".venv/lib.py": "print('venv')\n",
        "__pycache__/main.cpython-311.pyc": "pyc",
        "build/generated.py": "print('build')\n",
        "dist/generated.py": "print('dist')\n",
        "pyrightconfig.json": "{\"venvPath\": \".\"}\n",
        "pyproject.toml": "[project]\nname = \"sample\"\n",
        "uv.lock": "version = 1\n",
    ]
    for (path, contents) in files {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
    }

    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)

    #expect(Set(snapshot.listFiles().map(\.path)) == Set([
        "main.py", "pyrightconfig.json", "pyproject.toml", "src/ignored.js",
        "src/ignored.rs", "src/ignored.ts", "src/service.py", "uv.lock",
        "nested/pyproject.toml",
    ]))
    #expect(try snapshot.readBytes(path: "pyrightconfig.json")
        == Array(files["pyrightconfig.json"]!.utf8))
    #expect(try snapshot.readBytes(path: "pyproject.toml")
        == Array(files["pyproject.toml"]!.utf8))
    #expect(try snapshot.readBytes(path: "uv.lock")
        == Array(files["uv.lock"]!.utf8))
    #expect(try snapshot.readBytes(path: "nested/pyproject.toml")
        == Array(files["nested/pyproject.toml"]!.utf8))
}

@Test
func commitSnapshotPreservesTreeFileModes() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }

    try Data("fn main() {}".utf8).write(
        to: fixture.root.appendingPathComponent("sample.rs")
    )
    try FileManager.default.createSymbolicLink(
        atPath: fixture.root.appendingPathComponent("link.rs").path,
        withDestinationPath: "sample.rs"
    )
    try fixture.git("add", "sample.rs", "link.rs")
    try fixture.commit("base")

    let commit = try fixture.git("rev-parse", "HEAD")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    try fixture.git(
        "update-index", "--add", "--cacheinfo",
        "160000,\(commit),dependency"
    )
    try fixture.commit("gitlink")

    let snapshot = try CommitSnapshot(repositoryURL: fixture.root)
    let modes = Dictionary(uniqueKeysWithValues: snapshot.listFiles().map {
        ($0.path, $0.fileMode)
    })
    #expect(modes["sample.rs"] == .regular)
    #expect(modes["link.rs"] == .symlink)
    #expect(modes["dependency"] == .gitlink)
    #expect(String(bytes: try snapshot.readBytes(path: "link.rs"), encoding: .utf8) == "sample.rs")
}

@Test
func commitSnapshotMarksLFSPointersAndReturnsRawBytes() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let pointer = """
        version https://git-lfs.github.com/spec/v1
        oid sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
        size 123456

        """
    try Data(pointer.utf8).write(
        to: fixture.root.appendingPathComponent("large.rs")
    )
    try fixture.git("add", "large.rs")
    try fixture.commit("lfs pointer")

    let snapshot = try CommitSnapshot(repositoryURL: fixture.root)
    let file = try #require(snapshot.listFiles().first { $0.path == "large.rs" })

    #expect(file.fileMode == .lfsPointer)
    #expect(try snapshot.readBytes(path: "large.rs") == Array(pointer.utf8))
}

@Test
func trackedIgnoredRustFileAppearsInCommitAndWorktreeSnapshots() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let contents = Array("fn tracked_ignored() {}\n".utf8)
    try Data("ignored.rs\n".utf8).write(
        to: fixture.root.appendingPathComponent(".gitignore")
    )
    try Data(contents).write(
        to: fixture.root.appendingPathComponent("ignored.rs")
    )
    try fixture.git("add", ".gitignore")
    try fixture.git("add", "-f", "ignored.rs")
    try fixture.commit("tracked ignored file")

    let commit = try CommitSnapshot(repositoryURL: fixture.root)
    let worktree = try WorktreeSnapshot(repositoryURL: fixture.root)

    // .gitignore must not hide a file once Git tracks it in either view.
    #expect(commit.listFiles().contains { $0.path == "ignored.rs" })
    #expect(worktree.listFiles().contains { $0.path == "ignored.rs" })
    #expect(try commit.readBytes(path: "ignored.rs") == contents)
    #expect(try worktree.readBytes(path: "ignored.rs") == contents)
}

@Test
func typescriptWorktreeSnapshotCapturesAllRegularFilesAndRootConfigs() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let files: [String: String] = [
        "src/a.ts": "export const a = 1\n",
        "src/b.tsx": "export const b = 1\n",
        "src/ignored.d.ts": "export declare const x: number\n",
        "src/ignored.js": "const ignored = 1\n",
        "src/ignored.rs": "fn rust() {}\n",
        "nested/tsconfig.json": "{}\n",
        ".gitignore": "node_modules/\n",
        "node_modules/pkg.ts": "export const pkg = 1\n",
        ".build/generated.ts": "export const built = 1\n",
        "tsconfig.json": "{}\n",
        "package.json": "{}\n",
        "bun.lockb": Array(repeating: UInt8(ascii: "B"), count: 8).map(String.init).joined(),
    ]
    for (path, contents) in files {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url)
    }
    try FileManager.default.createSymbolicLink(
        atPath: fixture.root.appendingPathComponent("src/link.ts").path,
        withDestinationPath: "b.tsx"
    )

    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)

    #expect(Set(snapshot.listFiles().map(\.path)) == Set([
        ".gitignore", "nested/tsconfig.json", "package.json", "src/a.ts",
        "src/b.tsx", "src/ignored.d.ts", "src/ignored.js",
        "src/ignored.rs", "tsconfig.json", "bun.lockb",
    ]))
    #expect(try snapshot.readBytes(path: "tsconfig.json") == Array(files["tsconfig.json"]!.utf8))
    #expect(try snapshot.readBytes(path: "package.json") == Array(files["package.json"]!.utf8))
    #expect(try snapshot.readBytes(path: "bun.lockb") == Array(files["bun.lockb"]!.utf8))
    #expect(try snapshot.readBytes(path: "nested/tsconfig.json")
        == Array(files["nested/tsconfig.json"]!.utf8))
}

@Test
func projectRulesPruneWorktreeAndFilterCommitWithoutHidingTrackedBuiltInDirectories() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let files = [
        "src/lib.rs": "fn lib() {}\n",
        "src/api.pb.rs": "fn generated() {}\n",
        "third_party/dep/lib.rs": "fn dep() {}\n",
        "build/gen/schema.rs": "fn schema() {}\n",
        "target/debug/out.rs": "fn out() {}\n",
    ]
    for (path, contents) in files {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }
    try fixture.git("add", "-A", "-f")
    try fixture.commit("fixture")
    let rules = ProjectPathRules(lines: ["third_party/", "*.pb.rs", "!build/"])

    let worktree = try WorktreeSnapshot(repositoryURL: fixture.root, pathRules: rules)
    #expect(Set(worktree.listFiles().map(\.path))
        == ["src/lib.rs", "build/gen/schema.rs", "target/debug/out.rs"])
    #expect(worktree.ruleExcludedPaths == ["src/api.pb.rs", "third_party"],
            "a pruned directory is reported once; built-in skips are not listed")

    let commit = try CommitSnapshot(repositoryURL: fixture.root, revision: "HEAD", pathRules: rules)
    #expect(Set(commit.listFiles().map(\.path))
        == ["src/lib.rs", "build/gen/schema.rs", "target/debug/out.rs"],
        "tracked files under built-in skipped directories stay visible in commits")
    #expect(commit.ruleExcludedPaths == ["src/api.pb.rs", "third_party"], "counted like the worktree walk")

    let unruled = try WorktreeSnapshot(repositoryURL: fixture.root)
    #expect(Set(unruled.listFiles().map(\.path))
        == Set(files.keys), "no rules, and every file is tracked")
}

@Test
func worktreeOpensOutputDirectoriesOnlyWhereGitTracksFiles() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    func write(_ paths: [String]) throws {
        for path in paths {
            let url = fixture.root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: url)
        }
    }
    try write(["main.go", "internal/target/target.go", "internal/target/queue/queue.go", "vendor/dep/dep.go",
               "dist/node_modules/a/index.ts", "build/keep.min.js"])
    try Data("*.min.js\n".utf8).write(to: fixture.root.appendingPathComponent(".gitignore"))
    try fixture.git("add", "-A", "-f")
    try fixture.commit("sources in folders named like build output")
    // Beside tracked files a new one shows, unless Git ignores it; a folder
    // without any stays out.
    try write(["internal/target/queue/new.go", "internal/target/debug/out.go", "target/debug/out.rs", "build/app.min.js"])

    let tracked = [".gitignore", "build/keep.min.js", "internal/target/queue/new.go", "internal/target/queue/queue.go",
                   "internal/target/target.go", "main.go"]
    let worktree = try WorktreeSnapshot(repositoryURL: fixture.root)
    #expect(worktree.listFiles().map(\.path) == tracked)

    let ruled = try WorktreeSnapshot(repositoryURL: fixture.root, pathRules: ProjectPathRules(lines: ["internal/target/queue/"]))
    #expect(ruled.listFiles().map(\.path) == [".gitignore", "build/keep.min.js", "internal/target/target.go", "main.go"])
    #expect(ruled.ruleExcludedPaths == ["internal/target/queue"])

    // Outside a repository the names alone decide.
    try FileManager.default.removeItem(at: fixture.root.appendingPathComponent(".git"))
    #expect(try WorktreeSnapshot(repositoryURL: fixture.root).listFiles().map(\.path) == [".gitignore", "main.go"])
}

@Test
func commitLikeWorktreeCannotReincludeFilesUnderAnExcludedDirectory() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    for path in ["src/lib.rs", "vendor/v.rs", "vendor/keep/k.rs"] {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: url)
    }
    try fixture.git("add", "-A")
    try fixture.commit("fixture")
    let rules = ProjectPathRules(lines: ["vendor/", "!vendor/keep/"])

    let worktree = try WorktreeSnapshot(repositoryURL: fixture.root, pathRules: rules)
    let commit = try CommitSnapshot(repositoryURL: fixture.root, revision: "HEAD", pathRules: rules)
    #expect(worktree.listFiles().map(\.path) == ["src/lib.rs"])
    #expect(commit.listFiles().map(\.path) == worktree.listFiles().map(\.path))
    #expect(commit.ruleExcludedPaths == worktree.ruleExcludedPaths)
}

@Test
func worktreeAndCommitDetectTheSameLanguagesFromSourcesOnly() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    // TypeScript appears only as a declaration file, plain JavaScript, a
    // rule-excluded source and a symlink; none of them make it a language.
    let files = [
        "src/main.rs": "fn main() {}\n",
        "tools/run.py": "print('run')\n",
        "web/types.d.ts": "export declare const x: number\n",
        "web/app.js": "const app = 1\n",
        "gen/only.ts": "export const generated = 1\n",
        "tsconfig.json": "{}\n",
    ]
    for (path, contents) in files {
        let url = fixture.root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }
    try FileManager.default.createSymbolicLink(
        atPath: fixture.root.appendingPathComponent("alias.ts").path,
        withDestinationPath: "web/types.d.ts"
    )
    try fixture.git("add", "-A")
    try fixture.commit("mixed")
    let rules = ProjectPathRules(lines: ["gen/"])

    let worktree = try WorktreeSnapshot(repositoryURL: fixture.root, pathRules: rules)
    let commit = try CommitSnapshot(repositoryURL: fixture.root, revision: "HEAD", pathRules: rules)

    #expect(worktree.languages == [.rust, .python])
    #expect(commit.languages == worktree.languages)
    #expect(commit.listFiles().contains { $0.path == "alias.ts" && $0.fileMode == .symlink })
    #expect(try WorktreeSnapshot(repositoryURL: fixture.root).languages == [.rust, .python, .typescript])
}

@Test
func directoriesOutsideAGitRepositoryCaptureAsPlainSnapshots() throws {
    let plain = FileManager.default.temporaryDirectory
        .appendingPathComponent("CodeInsightPlainDirectory-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: plain) }
    try FileManager.default.createDirectory(at: plain.appendingPathComponent("pkg"), withIntermediateDirectories: true)
    try Data("def f(): pass\n".utf8).write(to: plain.appendingPathComponent("pkg/a.py"))
    try Data("fn main() {}\n".utf8).write(to: plain.appendingPathComponent("main.rs"))

    let snapshot = try WorktreeSnapshot(repositoryURL: plain)
    #expect(snapshot.objectFormat == .sha1)
    #expect(snapshot.projectRootName == plain.lastPathComponent)
    #expect(snapshot.listFiles().map(\.path) == ["main.rs", "pkg/a.py"])
    #expect(snapshot.languages == [.rust, .python])

    // A repository subdirectory is not a repository: it is captured on its
    // own rather than as the enclosing worktree.
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let sub = fixture.root.appendingPathComponent("web", isDirectory: true)
    try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
    try Data("export const a = 1\n".utf8).write(to: sub.appendingPathComponent("a.ts"))
    try Data("fn root() {}\n".utf8).write(to: fixture.root.appendingPathComponent("root.rs"))

    let subdirectory = try WorktreeSnapshot(repositoryURL: sub)
    #expect(subdirectory.listFiles().map(\.path) == ["a.ts"])
    #expect(subdirectory.languages == [.typescript])
}

// root can read a mode-000 file, so the case cannot be built there.
@Test(.enabled(if: getuid() != 0))
func worktreeCaptureSkipsAndReportsUnreadableFiles() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CodeInsightUnreadable-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("docs"), withIntermediateDirectories: true)
    let locked = root.appendingPathComponent("docs/secret.txt")
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path)
        try? FileManager.default.removeItem(at: root)
    }
    try Data("fn main() {}\n".utf8).write(to: root.appendingPathComponent("main.rs"))
    try Data("secret\n".utf8).write(to: locked)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

    let snapshot = try WorktreeSnapshot(repositoryURL: root)

    #expect(snapshot.languages == [.rust])
    #expect(snapshot.unreadablePaths == ["docs/secret.txt"])
    #expect(snapshot.listFiles().map(\.path) == ["main.rs"])
}

// root can list a mode-000 directory, so the case cannot be built there.
@Test(.enabled(if: getuid() != 0))
func worktreeCaptureSkipsAndReportsUnreadableDirectories() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CodeInsightUnreadableDir-\(UUID().uuidString)", isDirectory: true)
    let locked = root.appendingPathComponent("locked")
    try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path)
        try? FileManager.default.removeItem(at: root)
    }
    try Data("fn main() {}\n".utf8).write(to: root.appendingPathComponent("main.rs"))
    try Data("fn hidden() {}\n".utf8).write(to: locked.appendingPathComponent("hidden.rs"))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)

    let snapshot = try WorktreeSnapshot(repositoryURL: root)

    #expect(snapshot.listFiles().map(\.path) == ["main.rs"])
    #expect(snapshot.unreadablePaths == ["locked"])

    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path) }
    #expect(throws: (any Error).self) { try WorktreeSnapshot(repositoryURL: root) }
}

@Test
func treeWalkKeepsExactlyFilesWhoseAncestorsAndSelfAreIncluded() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CodeInsightTreeWalk-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let paths = [
        "a.rs", "b.pb.rs", "src/a.rs", "src/b.pb.rs", "src/tests/t.rs", "build/x.rs",
        "build/target/y.rs", "vendor/v.rs", "vendor/keep/k.rs", "dist/d.rs", "node_modules/n.rs",
    ]
    for path in paths {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: url)
    }
    let pool = ["vendor/", "!vendor/keep/", "*.pb.rs", "!build/", "tests/", "!src/b.pb.rs", "src/", "!dist/", "**"]
    var state: UInt64 = 0x5EED
    func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
    for trial in 0..<120 {
        let lines = (0..<next(5)).map { _ in pool[next(pool.count)] }
        let rules = ProjectPathRules(lines: lines)
        let walked = try ProjectTreeWalk.regularFiles(under: root, rules: rules)
        let kept = Set(walked.files.map { ProjectTreeWalk.relativePath(of: $0, under: root) })
        // Reference: a file survives when every ancestor directory and the
        // file itself are included, judged one path at a time.
        let expected = Set(paths.filter { path in
            let components = path.split(separator: "/").map(String.init)
            let ancestors = (1..<components.count).map { components.prefix($0).joined(separator: "/") }
            return ancestors.allSatisfy { !rules.verdict(for: $0, isDirectory: true).isExcluded }
                && !rules.verdict(for: path, isDirectory: false).isExcluded
        })
        #expect(kept == expected, "trial \(trial): \(lines)")
    }
}

final class GitFixture {
    private let directory: URL
    let root: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "CodeInsightGitTests-\(UUID().uuidString)",
            isDirectory: true
        )
        root = directory.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q")
    }

    func commit(_ message: String) throws {
        try git(
            "-c", "user.name=CodeInsight",
            "-c", "user.email=codeinsight@example.com",
            "commit", "-q", "-m", message
        )
    }

    @discardableResult
    func git(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = hermeticGitEnvironment
        process.arguments = arguments
        process.currentDirectoryURL = root
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(
                data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? "git failed"
            throw FixtureError.git(message)
        }
        return String(
            data: outputPipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

enum FixtureError: Error {
    case git(String)
}

private func repositoryGit(_ arguments: String...) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.environment = hermeticGitEnvironment
    process.arguments = arguments
    process.currentDirectoryURL = repositoryRoot
    let output = Pipe()
    let error = Pipe()
    process.standardOutput = output
    process.standardError = error
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw FixtureError.git(String(
            data: error.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? "git failed")
    }
    return String(
        data: output.fileHandleForReading.readDataToEndOfFile(),
        encoding: .utf8
    )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

/// Child environment for test git processes: no user or system config (the
/// user's ~/.gitconfig can sit behind a macOS privacy prompt) and a fixed
/// identity for fixture commits.
private let hermeticGitEnvironment = ProcessInfo.processInfo.environment.merging([
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "CodeInsight Tests",
    "GIT_AUTHOR_EMAIL": "codeinsight@example.com",
    "GIT_COMMITTER_NAME": "CodeInsight Tests",
    "GIT_COMMITTER_EMAIL": "codeinsight@example.com",
]) { $1 }
