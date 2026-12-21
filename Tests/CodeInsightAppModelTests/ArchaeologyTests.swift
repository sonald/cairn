import CodeInsightCore
import Foundation
import Testing
@testable import CodeInsightAppModel

@Test
func archaeologyKeepsChangedRenameTentativeAcrossOlderCommits() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func git(_ args: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = hermeticGitEnvironment
        process.arguments = args
        process.currentDirectoryURL = root
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
    let url = root.appendingPathComponent("main.rs")
    func commit(_ source: String, _ message: String) throws {
        try source.write(to: url, atomically: true, encoding: .utf8)
        try git("add", "main.rs")
        try git("-c", "user.name=T", "-c", "user.email=t@example.org", "commit", "-q", "-m", message)
    }
    try git("init", "-q")
    let original = """
    fn drop_calls(req: &mut Req) {
        req.pop();
    }
    fn handle(req: &mut Req) {
        drop_calls(req);
    }
    """
    let updated = original.replacingOccurrences(of: "drop_calls", with: "drop_tail")
        .replacingOccurrences(of: "req.pop();", with: "while req.pending() { req.pop(); }")
    try commit(original, "first")
    try commit(updated, "rollback")
    let shifted = "// unrelated\n" + updated + "\n#[test]\nfn rollback_test() { drop_tail(&mut req); }"
    try commit(shifted, "comment")
    let local = shifted.replacingOccurrences(of: "req.pending()", with: "req.ready()")
    func trace(_ limit: Int) throws -> [Archaeology.Event] {
        try Archaeology.trace(
            root: root, revision: "HEAD", path: "main.rs", bytes: Array(local.utf8),
            line: 3, mode: LanguageMode(language: .rust), limit: limit
        )
    }
    let history = try trace(20)
    #expect(history.count == 4)
    #expect(history.first?.sha == "")
    #expect(history.last?.candidate == true)
    #expect(history.last?.source.contains("fn drop_calls") == true)
    #expect(history.last?.source.contains("fn handle") == false)
    #expect(history.last?.start == 1)
    #expect(history.last?.truncated == false)
    let snapshot = try #require(history.dropFirst().first)
    let hits = try ArchaeologyEvidence.find(root: root, revision: snapshot.sha, path: snapshot.path,
                                           source: snapshot.source, mode: LanguageMode(language: .rust))
    #expect(hits.contains { $0.isTest && $0.name == "rollback_test" })
    #expect(hits.contains { !$0.isTest && $0.name == "handle" })
    let limited = try trace(1)
    #expect(limited.last?.truncated == true)
    #expect(limited.contains(where: \.candidate) == false)
    let inserted = shifted.replacingOccurrences(of: "while req.pending()", with: "if req.closed() { return; }\n    while req.pending()")
    try commit(inserted, "guard")
    let unrelated = inserted.replacingOccurrences(of: "fn handle", with: "fn run")
    try commit(unrelated, "caller")
    func scoped(_ scope: String) throws -> [Archaeology.Event] {
        try Archaeology.trace(root: root, revision: "HEAD", path: "main.rs", bytes: Array(unrelated.utf8),
                              line: 3, mode: LanguageMode(language: .rust), limit: 20, scope: scope)
    }
    let lines = try scoped("line")
    #expect(lines.count == 2)
    #expect(lines.last?.detail.hasSuffix("guard") == true)
    #expect(lines.last?.source.contains("fn drop_tail") == true)
    #expect(lines.last?.source.contains("fn handle") == false)
    let file = try scoped("file")
    #expect(file.count == 5)
    #expect(file.first?.source == unrelated)
    #expect(file.last?.source == original)
    #expect(file.first?.explanation.isEmpty == false)
}
