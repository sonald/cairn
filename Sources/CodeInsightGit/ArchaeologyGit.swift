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
        var object: OpaquePointer?
        try check(git_revparse_single(&object, repo.raw, revision), "git_revparse_single")
        defer { git_object_free(object) }
        var commit: OpaquePointer?
        try check(git_object_peel(&commit, object, GIT_OBJECT_COMMIT), "git_object_peel")
        defer { git_commit_free(commit) }
        var changes: [Change] = []
        var cached: [UInt8]?
        var total = 0
        for scanned in 1...limit {
            try Task.checkCancellation()
            var parent: OpaquePointer?
            if git_commit_parentcount(commit) > 0 {
                try check(git_commit_parent(&parent, commit, 0), "git_commit_parent")
            }
            defer {
                git_commit_free(commit)
                commit = parent
            }
            var tree: OpaquePointer?
            try check(git_commit_tree(&tree, commit), "git_commit_tree")
            defer { git_tree_free(tree) }
            var previous: OpaquePointer?
            if let parent {
                try check(git_commit_tree(&previous, parent), "git_commit_tree")
            }
            defer { git_tree_free(previous) }
            let current = try oid(tree, path)
            var prior = try oid(previous, path)
            var oldPath = path
            if let previous, current != nil, prior == nil,
               let candidate = try rename(repo, previous, tree, path) {
                oldPath = candidate
                prior = try oid(previous, candidate)
            }
            if oldPath != path || current.map(identity) != prior.map(identity) {
                let after = try cached ?? current.map { try read(repo, $0) }
                let before = try prior.map { try read(repo, $0) }
                changes.append(Change(
                    sha: oidString(git_commit_id(commit)).hex,
                    parent: parent.map { oidString(git_commit_id($0)).hex },
                    summary: git_commit_summary(commit).map(String.init(cString:)) ?? "",
                    date: Date(timeIntervalSince1970: TimeInterval(git_commit_time(commit))),
                    before: before, after: after, oldPath: oldPath
                ))
                cached = before
                total += before?.count ?? 0
                if oldPath != path || total >= 16 * 1024 * 1024 {
                    return (changes, changes.last?.parent, scanned)
                }
            }
            if parent == nil { return (changes, nil, scanned) }
        }
        return (changes, commit.map { oidString(git_commit_id($0)).hex }, limit)
    }

    private static func identity(_ id: git_oid) -> GitOID {
        var id = id
        return oidString(&id)
    }

    private static func oid(_ tree: OpaquePointer?, _ path: String) throws -> git_oid? {
        guard let tree else { return nil }
        var entry: OpaquePointer?
        let result = git_tree_entry_bypath(&entry, tree, path)
        if result == GIT_ENOTFOUND.rawValue { return nil }
        try check(result, "git_tree_entry_bypath")
        defer { git_tree_entry_free(entry) }
        guard git_tree_entry_type(entry) == GIT_OBJECT_BLOB else { return nil }
        return git_tree_entry_id(entry).pointee
    }

    private static func read(_ repo: GitRepository, _ id: git_oid) throws -> [UInt8] {
        try Task.checkCancellation()
        var id = id
        var blob: OpaquePointer?
        try check(git_blob_lookup(&blob, repo.raw, &id), "git_blob_lookup")
        defer { git_blob_free(blob) }
        let size = git_blob_rawsize(blob)
        guard size <= 2 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        if size == 0 { return [] }
        guard let raw = git_blob_rawcontent(blob) else { throw CocoaError(.fileReadCorruptFile) }
        return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt8.self), count: Int(size)))
    }

    private static func rename(
        _ repo: GitRepository, _ previous: OpaquePointer, _ tree: OpaquePointer?, _ path: String
    ) throws -> String? {
        var diff: OpaquePointer?
        try check(git_diff_tree_to_tree(&diff, repo.raw, previous, tree, nil), "git_diff_tree_to_tree")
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
