import CLibGit2
import Foundation

public struct CommitInfo: Equatable, Hashable, Sendable {
    public let shortSHA: String
    public let fullSHA: String
    public let summary: String
    public let authorName: String
    public let date: Date
    public let branchNames: [String]
    public let tagNames: [String]

    public init(
        shortSHA: String,
        fullSHA: String,
        summary: String,
        authorName: String,
        date: Date,
        branchNames: [String] = [],
        tagNames: [String] = []
    ) {
        self.shortSHA = shortSHA
        self.fullSHA = fullSHA
        self.summary = summary
        self.authorName = authorName
        self.date = date
        self.branchNames = branchNames
        self.tagNames = tagNames
    }
}

extension CommitInfo {
    /// `date` nil means when it was committed.
    init(_ commit: OpaquePointer, date: git_time_t? = nil, branches: [String] = [], tags: [String] = []) {
        let sha = oidString(git_commit_id(commit)).hex
        self.init(
            shortSHA: String(sha.prefix(7)),
            fullSHA: sha,
            summary: LibGit2.string(git_commit_summary(commit)),
            authorName: LibGit2.string(git_commit_author(commit)?.pointee.name),
            date: Date(timeIntervalSince1970: TimeInterval(date ?? git_commit_time(commit))),
            branchNames: branches,
            tagNames: tags
        )
    }

    init(authored commit: OpaquePointer) {
        self.init(commit, date: git_commit_author(commit)?.pointee.when.time)
    }
}

public func currentBranchName(repositoryURL: URL) -> String? {
    try? LibGit2Executor.sync {
        let repository = try GitRepository(url: repositoryURL)
        let head = try LibGit2.made("git_repository_head") { git_repository_head(&$0, repository.raw) }
        defer { git_reference_free(head) }
        let detached = git_repository_head_detached(repository.raw)
        try check(detached, "git_repository_head_detached")
        // Git's own spelling (`rev-parse --abbrev-ref`); git refuses it as a
        // branch name, so no real branch can collide with it.
        if detached == 1 { return "HEAD" }
        return git_reference_shorthand(head).map(String.init(cString:))
    }
}

/// One page of HEAD's first-parent history. Pass the last commit of a page as
/// `after` to read the next one; `hasMore` says whether that page exists.
public struct CommitLog: Sendable {
    public let commits: [CommitInfo]
    public let hasMore: Bool

    public init(commits: [CommitInfo], hasMore: Bool) {
        self.commits = commits
        self.hasMore = hasMore
    }

    public init(repositoryURL: URL, after: String? = nil, pageSize: Int = 500) throws {
        (commits, hasMore) = try LibGit2Executor.sync {
            let repository = try GitRepository(url: repositoryURL)
            let references = try Self.referencesByCommit(in: repository)
            let walk = try LibGit2.made("git_revwalk_new") { git_revwalk_new(&$0, repository.raw) }
            defer { git_revwalk_free(walk) }
            if let after {
                // Continue from the first parent of the last loaded commit.
                guard let last = try? LibGit2.commit(after, in: repository.raw) else { return ([], false) }
                defer { git_commit_free(last) }
                guard let parent = git_commit_parent_id(last, 0) else { return ([], false) }
                try check(git_revwalk_push(walk, parent), "git_revwalk_push")
            } else {
                try check(git_revwalk_push_head(walk), "git_revwalk_push_head")
            }
            try check(git_revwalk_simplify_first_parent(walk), "git_revwalk_simplify_first_parent")

            var commits: [CommitInfo] = []
            var hasMore = false
            var oid = git_oid()
            while commits.count < pageSize {
                let code = git_revwalk_next(&oid, walk)
                if code == GIT_ITEROVER.rawValue { break }
                try check(code, "git_revwalk_next")
                let commit = try LibGit2.made("git_commit_lookup") { git_commit_lookup(&$0, repository.raw, &oid) }
                defer { git_commit_free(commit) }
                commits.append(Self.info(of: commit, references: references))
                hasMore = git_commit_parentcount(commit) > 0
            }
            return (commits, hasMore)
        }
    }

    /// The commit a revision names (SHA, short SHA, branch, tag, `HEAD~N`, …),
    /// or nil when the repository cannot resolve it to a commit.
    public static func resolve(repositoryURL: URL, revision: String) -> CommitInfo? {
        try? LibGit2Executor.sync {
            let repository = try GitRepository(url: repositoryURL)
            let commit = try LibGit2.commit(revision, in: repository.raw)
            defer { git_commit_free(commit) }
            return info(of: commit, references: try referencesByCommit(in: repository))
        }
    }

    /// Include tips outside HEAD's first-parent history. A branch and tag
    /// with the same shorthand can point at different commits.
    public static func references(repositoryURL: URL) throws -> [(name: String, sha: String, isTag: Bool)] {
        try LibGit2Executor.sync {
            var refs: [(name: String, sha: String, isTag: Bool)] = []
            for (sha, labels) in try referencesByCommit(in: GitRepository(url: repositoryURL)) {
                refs += labels.branches.map { ($0, sha, false) }
                refs += labels.tags.map { ($0, sha, true) }
            }
            return refs.sorted { $0.isTag == $1.isTag ? $0.name < $1.name : !$0.isTag }
        }
    }

    private typealias Labels = (branches: [String], tags: [String])

    private static func info(of commit: OpaquePointer, references: [String: Labels]) -> CommitInfo {
        let labels = references[oidString(git_commit_id(commit)).hex]
        return CommitInfo(commit, branches: labels?.branches ?? [], tags: labels?.tags ?? [])
    }

    private static func referencesByCommit(in repository: GitRepository) throws -> [String: Labels] {
        let iterator = try LibGit2.made("git_reference_iterator_new") {
            git_reference_iterator_new(&$0, repository.raw)
        }
        defer { git_reference_iterator_free(iterator) }

        var result: [String: Labels] = [:]
        while true {
            var next: OpaquePointer?
            let code = git_reference_next(&next, iterator)
            if code == GIT_ITEROVER.rawValue { break }
            try check(code, "git_reference_next")
            defer { git_reference_free(next) }

            let fullName = LibGit2.string(git_reference_name(next))
            let isBranch = fullName.hasPrefix("refs/heads/")
            guard isBranch || fullName.hasPrefix("refs/tags/") else { continue }
            var object: OpaquePointer?
            guard git_reference_peel(&object, next, GIT_OBJECT_COMMIT) == 0, let object else { continue }
            defer { git_object_free(object) }

            let name = git_reference_shorthand(next).map(String.init(cString:)) ?? fullName
            let sha = oidString(git_object_id(object)).hex
            if isBranch {
                result[sha, default: ([], [])].branches.append(name)
            } else {
                result[sha, default: ([], [])].tags.append(name)
            }
        }
        return result.mapValues { ($0.branches.sorted(), $0.tags.sorted()) }
    }
}
