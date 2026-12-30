import CLibGit2
import CodeInsightCore
import Foundation

/// The commit that holds exactly the files a page quotes, and the GitHub
/// repository `origin` names. Neither says that others can see the commit.
public struct PublishedSource: Equatable, Sendable {
    public let commit: String
    /// `owner/name` on github.com.
    public let repository: String?

    public init(commit: String, repository: String?) {
        self.commit = commit
        self.repository = repository
    }

    /// nil when the project is not a repository or a file differs from
    /// `revision` (HEAD for the working tree).
    public static func find(repositoryURL: URL, revision: String?, files: [String: ContentID]) -> Self? {
        try? LibGit2.withRepository(repositoryURL) { repository -> Self? in
            let commit = try LibGit2.commit(revision ?? "HEAD", in: repository)
            defer { git_commit_free(commit) }
            for (path, expected) in files {
                guard let entry = try LibGit2.entry(at: path, of: commit), entry.isBlob,
                      ContentID.sha256(of: try LibGit2.blob(entry.oid, in: repository)) == expected
                else { return nil }
            }
            var remote: OpaquePointer?
            defer { git_remote_free(remote) }
            let address = git_remote_lookup(&remote, repository, "origin") == 0
                ? LibGit2.string(git_remote_url(remote)) : ""
            return Self(commit: oidString(git_commit_id(commit)).hex, repository: gitHubRepository(address))
        }
    }

    /// Whether `name` is a plain `owner/name`, safe in an address and a path.
    public static func isGitHubRepository(_ name: String) -> Bool {
        gitHubRepository("https://github.com/" + name) == name && !name.hasSuffix("/.") && !name.hasSuffix("/..")
    }

    /// `owner/name` of an HTTPS, SSH or scp-style address. Whatever else the
    /// address holds, such as a token, is dropped.
    static func gitHubRepository(_ address: String) -> String? {
        let pattern = #/(?:(?:https?|ssh|git):\/\/)?(?:[^@\/]+@)?github\.com(?::[0-9]+\/|[:\/])([A-Za-z0-9-]+)\/([A-Za-z0-9._-]+?)(?:\.git)?\/?/#
        return address.wholeMatch(of: pattern).map { "\($0.1)/\($0.2)" }
    }
}
