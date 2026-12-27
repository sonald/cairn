import CLibGit2
import Foundation

package enum ArchaeologyGit {
    package struct Change: Sendable {
        package let sha: String
        package let parent: String?
        package let summary: String
        package let date: Date
        package let before: [UInt8]?
        package let after: [UInt8]?
        package let oldPath: String
    }

    /// Walk at most limit first-parent edges, including unchanged commits.
    /// A rename ends the page so its caller can review the suggested old path.
    package static func page(
        root: URL, revision: String, path: String, limit: Int
    ) throws -> (changes: [Change], next: String?, scanned: Int) {
        try Task.checkCancellation()
        guard limit > 0, !path.isEmpty, !path.utf8.contains(0), !revision.utf8.contains(0) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let repo = try GitRepository(url: root)
        var commit: OpaquePointer? = try LibGit2.commit(revision, in: repo.raw)
        defer { git_commit_free(commit) }
        func read(_ oid: git_oid) throws -> [UInt8] {
            try Task.checkCancellation()
            return try LibGit2.blob(oid, in: repo.raw, limit: 2 * 1024 * 1024)
        }
        func sha(_ commit: OpaquePointer) -> String { oidString(git_commit_id(commit)).hex }
        var changes: [Change] = []
        var cached: [UInt8]?
        var total = 0
        for scanned in 1...limit {
            guard let current = commit else { break }
            try Task.checkCancellation()
            let parent = try LibGit2.parent(of: current)
            defer {
                git_commit_free(current)
                commit = parent
            }
            let tree = try LibGit2.tree(of: current)
            defer { git_tree_free(tree) }
            let previous = try parent.map(LibGit2.tree)
            defer { git_tree_free(previous) }
            let new = try blob(at: path, in: tree)
            var old = try previous.flatMap { try blob(at: path, in: $0) }
            var oldPath = path
            if let previous, new != nil, old == nil, let candidate = try rename(repo, previous, tree, path) {
                oldPath = candidate
                old = try blob(at: candidate, in: previous)
            }
            if oldPath != path || new.map(name) != old.map(name) {
                let before = try old.map(read)
                changes.append(Change(
                    sha: sha(current), parent: parent.map(sha),
                    summary: LibGit2.string(git_commit_summary(current)),
                    date: Date(timeIntervalSince1970: TimeInterval(git_commit_time(current))),
                    before: before, after: try cached ?? new.map(read), oldPath: oldPath
                ))
                cached = before
                total += before?.count ?? 0
                if oldPath != path || total >= 16 * 1024 * 1024 { return (changes, parent.map(sha), scanned) }
            }
            if parent == nil { return (changes, nil, scanned) }
        }
        return (changes, commit.map(sha), limit)
    }

    private static func name(_ oid: git_oid) -> GitOID {
        var oid = oid
        return oidString(&oid)
    }

    private static func blob(at path: String, in tree: OpaquePointer) throws -> git_oid? {
        try LibGit2.entry(at: path, in: tree).flatMap { $0.isBlob ? $0.oid : nil }
    }

    private static func rename(
        _ repo: GitRepository, _ previous: OpaquePointer, _ tree: OpaquePointer, _ path: String
    ) throws -> String? {
        let diff = try LibGit2.made("git_diff_tree_to_tree") {
            git_diff_tree_to_tree(&$0, repo.raw, previous, tree, nil)
        }
        defer { git_diff_free(diff) }
        var options = git_diff_find_options()
        try check(git_diff_find_options_init(&options, 1), "git_diff_find_options_init")
        options.flags = UInt32(GIT_DIFF_FIND_RENAMES.rawValue)
        options.rename_limit = 100
        try Task.checkCancellation()
        try check(git_diff_find_similar(diff, &options), "git_diff_find_similar")
        for index in 0..<git_diff_num_deltas(diff) {
            try Task.checkCancellation()
            guard let delta = git_diff_get_delta(diff, index)?.pointee,
                  delta.status == GIT_DELTA_RENAMED,
                  String(cString: delta.new_file.path) == path else { continue }
            return String(cString: delta.old_file.path)
        }
        return nil
    }
}
