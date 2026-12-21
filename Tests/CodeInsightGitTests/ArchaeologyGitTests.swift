import Foundation
import Testing
@testable import CodeInsightGit

@Test
func archaeologyPagesPastUnrelatedCommitsAndContinuesFromTheOldPath() throws {
    let fixture = try GitFixture()
    defer { fixture.remove() }
    let body = Data("fn cleanup() {}\n".utf8)
    try body.write(to: fixture.root.appendingPathComponent("old.rs"))
    try fixture.git("add", "old.rs")
    try fixture.commit("original")
    try fixture.git("mv", "old.rs", "new.rs")
    try fixture.commit("rename")
    try body.write(to: fixture.root.appendingPathComponent("other.rs"))
    try fixture.git("add", "other.rs")
    try fixture.commit("unrelated")

    let first = try ArchaeologyGit.page(root: fixture.root, revision: "HEAD", path: "new.rs", limit: 1)
    #expect(first.changes.isEmpty)
    let cursor = try #require(first.next)
    let second = try ArchaeologyGit.page(root: fixture.root, revision: cursor, path: "new.rs", limit: 10)
    #expect(second.changes.count == 1)
    let moved = try #require(second.changes.first)
    #expect(moved.oldPath == "old.rs")
    #expect(moved.before == Array(body))
    #expect(moved.after == moved.before)
    let parent = try #require(second.next)
    #expect(parent == moved.parent)
    let last = try ArchaeologyGit.page(root: fixture.root, revision: parent, path: moved.oldPath, limit: 10)
    #expect(last.next == nil)
    #expect(last.changes.first?.summary == "original")
    #expect(last.changes.first?.before == nil)
    #expect(throws: GitError.self) {
        try ArchaeologyGit.page(root: fixture.root, revision: "bad-ref", path: moved.oldPath, limit: 1)
    }
}
