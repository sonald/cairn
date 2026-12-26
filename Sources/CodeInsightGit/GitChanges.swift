import CLibGit2
import Foundation

/// What commits did: the log, by path or by message, and the files that
/// differ between two versions. Like `GitBlame`, each call runs on the
/// caller's thread.
public enum GitChanges {
    public struct Log: Sendable {
        public let commits: [CommitInfo]
        /// How many commits were looked at to find them.
        public let scanned: Int
        /// Whether older commits were left out.
        public let hasMore: Bool
    }

    /// The version a comparison ends at.
    public enum Target: Equatable, Sendable {
        case commit(String)
        /// The files on disk, untracked ones included.
        case workingTree
    }

    public struct Line: Equatable, Sendable {
        /// `+`, `-` or a space.
        public let sign: Character
        /// The line's number in the target; nil for a removed line.
        public let number: Int?
        public let text: String
    }

    public struct File: Equatable, Sendable {
        public enum Status: String, Sendable {
            case added, deleted, modified, renamed
        }
        public let path: String
        /// The path before a rename.
        public let oldPath: String?
        public let status: Status
        public let isBinary: Bool
        public let added: Int
        public let removed: Int
        /// One entry per hunk; empty where the text was not asked for.
        public let hunks: [[Line]]
    }

    public struct Comparison: Sendable {
        /// nil for the working tree.
        public let target: CommitInfo?
        public let message: String?
        /// nil when the target is a repository's first commit.
        public let base: CommitInfo?
        /// The target is a merge, compared with its first parent.
        public let isMerge: Bool
        public let files: [File]
        /// Files that differ, those past `fileLimit` included.
        public let fileCount: Int
    }

    /// Newest first, merged branches included. `path` (a file or directory)
    /// keeps the commits that changed it, which leaves out merges that only
    /// took one side; `matching` those whose message has the text.
    public static func log(
        repositoryURL: URL, revision: String?, path: String? = nil, matching: String? = nil,
        limit: Int, scanLimit: Int = 20_000
    ) throws -> Log {
        try LibGit2.withRepository(repositoryURL) { repository in
            guard let head = try revision.map({ try LibGit2.commit($0, in: repository) })
                ?? LibGit2.head(in: repository)
            else { return Log(commits: [], scanned: 0, hasMore: false) }
            defer { git_commit_free(head) }
            let walk = try LibGit2.made("git_revwalk_new") { git_revwalk_new(&$0, repository) }
            defer { git_revwalk_free(walk) }
            try check(git_revwalk_sorting(walk, GIT_SORT_TIME.rawValue), "git_revwalk_sorting")
            try check(git_revwalk_push(walk, git_commit_id(head)), "git_revwalk_push")

            var commits: [CommitInfo] = []
            var scanned = 0
            var oid = git_oid()
            while true {
                try Task.checkCancellation()
                let code = git_revwalk_next(&oid, walk)
                if code == GIT_ITEROVER.rawValue { return Log(commits: commits, scanned: scanned, hasMore: false) }
                try check(code, "git_revwalk_next")
                if commits.count == limit || scanned == scanLimit {
                    return Log(commits: commits, scanned: scanned, hasMore: true)
                }
                scanned += 1
                let commit = try LibGit2.made("git_commit_lookup") { git_commit_lookup(&$0, repository, &oid) }
                defer { git_commit_free(commit) }
                if let matching, LibGit2.string(git_commit_message(commit))
                    .range(of: matching, options: .caseInsensitive) == nil { continue }
                if let path, try !changed(path, commit: commit) { continue }
                commits.append(CommitInfo(authored: commit))
            }
        }
    }

    /// What `target` changed against `base`; without a base, against its
    /// first parent, or the working tree against HEAD. `textOf` says whose
    /// changed lines to include, up to `lineLimit` in all.
    public static func compare(
        repositoryURL: URL, base: String?, target: Target,
        fileLimit: Int, lineLimit: Int, textOf wantsText: (_ path: String, _ oldPath: String?) -> Bool
    ) throws -> Comparison {
        try LibGit2.withRepository(repositoryURL) { repository in
            var after: OpaquePointer?
            if case .commit(let revision) = target { after = try LibGit2.commit(revision, in: repository) }
            defer { git_commit_free(after) }
            let before = try base.map { try LibGit2.commit($0, in: repository) }
                ?? (after.map { try LibGit2.parent(of: $0) } ?? LibGit2.head(in: repository))
            defer { git_commit_free(before) }
            let (files, count) = try difference(
                in: repository, from: before, to: after, fileLimit: fileLimit, lineLimit: lineLimit, wantsText)
            return Comparison(
                target: after.map(CommitInfo.init(authored:)),
                message: after.flatMap { git_commit_message($0) }.map(String.init(cString:)),
                base: before.map(CommitInfo.init(authored:)),
                isMerge: base == nil && after.map { git_commit_parentcount($0) > 1 } ?? false,
                files: files, fileCount: count)
        }
    }

    private static func difference(
        in repository: OpaquePointer, from before: OpaquePointer?, to after: OpaquePointer?,
        fileLimit: Int, lineLimit: Int, _ wantsText: (String, String?) -> Bool
    ) throws -> (files: [File], count: Int) {
        let old = try before.map(LibGit2.tree)
        defer { git_tree_free(old) }
        let new = try after.map(LibGit2.tree)
        defer { git_tree_free(new) }
        var options = git_diff_options()
        try check(git_diff_options_init(&options, UInt32(GIT_DIFF_OPTIONS_VERSION)), "git_diff_options_init")
        // A submodule is another repository.
        options.flags = GIT_DIFF_IGNORE_SUBMODULES.rawValue
        if new == nil {
            options.flags |= GIT_DIFF_INCLUDE_UNTRACKED.rawValue | GIT_DIFF_RECURSE_UNTRACKED_DIRS.rawValue
                | GIT_DIFF_SHOW_UNTRACKED_CONTENT.rawValue
        }
        let diff = try LibGit2.made("git_diff") {
            new == nil
                ? git_diff_tree_to_workdir_with_index(&$0, repository, old, &options)
                : git_diff_tree_to_tree(&$0, repository, old, new, &options)
        }
        defer { git_diff_free(diff) }
        var similar = git_diff_find_options()
        try check(git_diff_find_options_init(&similar, UInt32(GIT_DIFF_FIND_OPTIONS_VERSION)), "git_diff_find_options_init")
        similar.flags = GIT_DIFF_FIND_RENAMES.rawValue | GIT_DIFF_FIND_FOR_UNTRACKED.rawValue
        similar.rename_limit = 200
        try check(git_diff_find_similar(diff, &similar), "git_diff_find_similar")

        let count = git_diff_num_deltas(diff)
        var files: [File] = []
        var room = lineLimit
        for index in 0..<min(count, fileLimit) {
            try Task.checkCancellation()
            guard let delta = git_diff_get_delta(diff, index)?.pointee,
                  let newName = delta.new_file.path, let oldName = delta.old_file.path else { continue }
            let path = String(cString: newName), oldPath = String(cString: oldName)
            let status: File.Status
            switch delta.status {
            case GIT_DELTA_ADDED, GIT_DELTA_UNTRACKED, GIT_DELTA_COPIED: status = .added
            case GIT_DELTA_DELETED: status = .deleted
            case GIT_DELTA_RENAMED: status = .renamed
            default: status = .modified
            }
            // nil for a file whose text has no diff, such as a binary one.
            var patch: OpaquePointer?
            try check(git_patch_from_diff(&patch, diff, index), "git_patch_from_diff")
            defer { git_patch_free(patch) }
            var added = 0, removed = 0
            var hunks: [[Line]] = []
            var isBinary = delta.flags & GIT_DIFF_FLAG_BINARY.rawValue != 0
            if let patch {
                if let read = git_patch_get_delta(patch)?.pointee { isBinary = read.flags & GIT_DIFF_FLAG_BINARY.rawValue != 0 }
                try check(git_patch_line_stats(nil, &added, &removed, patch), "git_patch_line_stats")
                if room > 0, wantsText(path, status == .renamed ? oldPath : nil) { hunks = try text(of: patch, room: &room) }
            }
            files.append(File(path: path, oldPath: status == .renamed ? oldPath : nil, status: status,
                              isBinary: isBinary, added: added, removed: removed, hunks: hunks))
        }
        return (files, count)
    }

    private static func text(of patch: OpaquePointer, room: inout Int) throws -> [[Line]] {
        var hunks: [[Line]] = []
        for hunk in 0..<git_patch_num_hunks(patch) where room > 0 {
            var lines: [Line] = []
            for index in 0..<max(0, Int(git_patch_num_lines_in_hunk(patch, hunk))) where room > 0 {
                var found: UnsafePointer<git_diff_line>?
                try check(git_patch_get_line_in_hunk(&found, patch, hunk, index), "git_patch_get_line_in_hunk")
                guard let line = found?.pointee, let content = line.content else { continue }
                let sign = Character(UnicodeScalar(UInt8(bitPattern: line.origin)))
                // Not the notes about a missing newline at the end of a file.
                guard "+- ".contains(sign) else { continue }
                let bytes = UnsafeRawBufferPointer(start: content, count: line.content_len)
                var text = String(decoding: bytes, as: UTF8.self)
                while text.last?.isNewline == true { text.removeLast() }
                lines.append(Line(sign: sign, number: line.new_lineno > 0 ? Int(line.new_lineno) : nil, text: text))
                room -= 1
            }
            hunks.append(lines)
        }
        return hunks
    }

    /// Whether the commit's `path` differs from that of every parent.
    private static func changed(_ path: String, commit: OpaquePointer) throws -> Bool {
        func name(in commit: OpaquePointer) throws -> GitOID? {
            guard var entry = try LibGit2.entry(at: path, of: commit) else { return nil }
            return oidString(&entry.oid)
        }
        let current = try name(in: commit)
        var index: UInt32 = 0
        while let parent = try LibGit2.parent(of: commit, at: index) {
            defer { git_commit_free(parent) }
            if try name(in: parent) == current { return false }
            index += 1
        }
        return index > 0 || current != nil
    }
}
