import CodeInsightCore
import Foundation
import Testing
@testable import CodeInsightGit

@Test(arguments: [
    ("https://github.com/sonald/cairn", "sonald/cairn"),
    ("https://github.com/sonald/cairn.git", "sonald/cairn"),
    ("https://user:secret@github.com/a-b/c.d_e.git/", "a-b/c.d_e"),
    ("git@github.com:sonald/cairn.git", "sonald/cairn"),
    ("ssh://git@github.com:22/sonald/cairn.git", "sonald/cairn"),
    ("https://gitlab.com/sonald/cairn", nil),
    ("https://github.com.example.org/sonald/cairn", nil),
    ("https://example.org/github.com/sonald/cairn", nil),
    ("/srv/git/cairn.git", nil),
    ("", nil),
] as [(String, String?)])
func gitHubRepositoryKeepsOnlyOwnerAndName(_ address: String, _ expected: String?) {
    #expect(PublishedSource.gitHubRepository(address) == expected)
}

@Test
func repositoryNamesFromOutsideArePlain() {
    #expect(PublishedSource.isGitHubRepository("sonald/cairn"))
    for name in ["sonald/..", "sonald/.", "a/b/c", "a", "-x", "a/b?c", "a/b.git", "https://github.com/a/b", ""] {
        #expect(!PublishedSource.isGitHubRepository(name), "\(name)")
    }
}

@Test
func publishedSourceNeedsEveryFileAsCommitted() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let file = fixture.root.appendingPathComponent("a.rs")
    let first = Data("fn a() {}\n".utf8), second = Data("fn a() { b() }\n".utf8)
    func find(_ data: Data, revision: String? = nil, path: String = "a.rs") -> PublishedSource? {
        PublishedSource.find(repositoryURL: fixture.root, revision: revision,
                             files: [path: .sha256(of: Array(data))])
    }
    #expect(find(first) == nil)
    try first.write(to: file)
    try fixture.git("add", "a.rs")
    try fixture.commit("first")
    let source = try #require(find(first))
    #expect(source.commit.isObjectID)
    #expect(source.repository == nil)
    try fixture.git("remote", "add", "origin", "https://token@github.com/sonald/cairn.git")
    #expect(find(first)?.repository == "sonald/cairn")
    #expect(find(second) == nil)
    #expect(find(first, path: "missing.rs") == nil)

    try second.write(to: file)
    try fixture.git("add", "a.rs")
    try fixture.commit("second")
    #expect(find(first) == nil)
    #expect(find(first, revision: source.commit) == PublishedSource(commit: source.commit, repository: "sonald/cairn"))
    #expect(PublishedSource.find(repositoryURL: fixture.root.appendingPathComponent("none"), revision: nil, files: [:]) == nil)
}
