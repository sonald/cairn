import CLibGit2
import Foundation

public struct BlameHunk: Equatable, Sendable {
    /// 1-based line numbers in the blamed content (the working-tree bytes when given).
    public let lines: ClosedRange<Int>
    /// nil = not committed (changed in the working tree, or the file is untracked).
    public let commit: CommitInfo?

    public init(lines: ClosedRange<Int>, commit: CommitInfo?) {
        self.lines = lines
        self.commit = commit
    }
}

public enum GitBlame {
    /// `path` is repository-relative with "/" separators.
    /// `revision == nil` means the working tree: blame HEAD, then overlay `workingTreeBytes`
    /// with git_blame_buffer so lines changed since HEAD come back with `commit == nil`.
    /// An untracked file (not in HEAD) returns one hunk covering all lines with commit nil.
    /// A commit revision blames that commit (newest_commit) and ignores workingTreeBytes.
    ///
    /// Blaming a long history is slow, so this runs on the caller's thread.
    public static func blame(
        repositoryURL: URL,
        path: String,
        revision: String?,
        workingTreeBytes: [UInt8]?
    ) throws -> [BlameHunk] {
        try LibGit2.withRepository(repositoryURL) { repository in
            let bytes = revision == nil ? workingTreeBytes : nil
            if bytes?.isEmpty == true { return [] }
            guard let commit = try revision.map({ try LibGit2.commit($0, in: repository) })
                ?? LibGit2.head(in: repository)
            else { return uncommitted(bytes) }
            defer { git_commit_free(commit) }
            guard try LibGit2.entry(at: path, of: commit)?.isBlob == true else {
                if revision != nil { throw GitError.missingPath(path) }
                return uncommitted(bytes)
            }

            var options = git_blame_options()
            try check(git_blame_options_init(&options, UInt32(GIT_BLAME_OPTIONS_VERSION)), "git_blame_options_init")
            options.newest_commit = git_commit_id(commit).pointee

            let base = try LibGit2.made("git_blame_file") { git_blame_file(&$0, repository, path, &options) }
            defer { git_blame_free(base) }
            let overlay = try bytes?.withUnsafeBufferPointer { buffer in
                try buffer.withMemoryRebound(to: CChar.self) { chars in
                    try LibGit2.made("git_blame_buffer") { git_blame_buffer(&$0, base, chars.baseAddress, chars.count) }
                }
            }
            defer { git_blame_free(overlay) }
            let blame = overlay ?? base

            // ponytail: paint one slot per line, then run-length encode, so the
            // result covers every line exactly once whatever libgit2's hunk edges.
            var raw: [(start: Int, count: Int, oid: git_oid?)] = []
            for index in 0..<git_blame_hunkcount(blame) {
                guard let hunk = git_blame_hunk_byindex(blame, index)?.pointee else { continue }
                var oid = hunk.final_commit_id
                raw.append((Int(hunk.final_start_line_number), Int(hunk.lines_in_hunk), git_oid_is_zero(&oid) == 1 ? nil : oid))
            }
            let lineCount = bytes.map(countLines) ?? raw.map { $0.start + $0.count - 1 }.max() ?? 0
            guard lineCount > 0 else { return [] }

            var lines = [String?](repeating: nil, count: lineCount)
            var commits: [String: CommitInfo] = [:]
            for hunk in raw {
                var sha: String?
                if var oid = hunk.oid {
                    let key = oidString(&oid).hex
                    if commits[key] == nil {
                        let commit = try LibGit2.made("git_commit_lookup") { git_commit_lookup(&$0, repository, &oid) }
                        defer { git_commit_free(commit) }
                        commits[key] = CommitInfo(authored: commit)
                    }
                    sha = key
                }
                let start = max(hunk.start, 1)
                let end = min(hunk.start + hunk.count - 1, lineCount)
                guard start <= end else { continue }
                for line in start...end { lines[line - 1] = sha }
            }

            var hunks: [BlameHunk] = []
            var runStart = 1
            for line in 2...(lineCount + 1) where line > lineCount || lines[line - 1] != lines[runStart - 1] {
                hunks.append(BlameHunk(lines: runStart...(line - 1), commit: lines[runStart - 1].flatMap { commits[$0] }))
                runStart = line
            }
            return hunks
        }
    }

    /// What one commit did to `path`: its full message and the file before
    /// (in the first parent) and after. `before` is nil when the file is new
    /// there (or the commit is a root); `after` is nil when the commit has no
    /// file at `path` (it was renamed since).
    public struct Change: Sendable {
        public let message: String
        public let before: [UInt8]?
        public let after: [UInt8]?
    }

    public static func change(repositoryURL: URL, sha: String, path: String) throws -> Change {
        try LibGit2.withRepository(repositoryURL) { repository in
            func bytes(in commit: OpaquePointer) throws -> [UInt8]? {
                guard let entry = try LibGit2.entry(at: path, of: commit), entry.isBlob else { return nil }
                return try LibGit2.blob(entry.oid, in: repository)
            }
            let commit = try LibGit2.commit(sha, in: repository)
            defer { git_commit_free(commit) }
            let parent = try LibGit2.parent(of: commit)
            defer { git_commit_free(parent) }
            return Change(
                message: LibGit2.string(git_commit_message(commit)),
                before: try parent.flatMap(bytes), after: try bytes(in: commit)
            )
        }
    }

    private static func uncommitted(_ bytes: [UInt8]?) -> [BlameHunk] {
        let count = bytes.map(countLines) ?? 0
        return count > 0 ? [BlameHunk(lines: 1...count, commit: nil)] : []
    }

    private static func countLines(_ bytes: [UInt8]) -> Int {
        bytes.count { $0 == 0x0A } + (bytes.last.map { $0 == 0x0A ? 0 : 1 } ?? 0)
    }
}
