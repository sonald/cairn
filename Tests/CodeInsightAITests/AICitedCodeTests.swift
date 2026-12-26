@testable import CodeInsightAI
import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import Foundation
import Testing

extension AIChangesTests.Repository {
    /// The working tree with its Rust analyzed.
    func indexed() throws -> AISnapshot {
        let worktree = try WorktreeSnapshot(repositoryURL: root)
        let prepared = try ProjectIndexer().prepareSnapshots(worktree, into: ProjectIndexStore(), languages: [.rust])
        let sessions = try prepared.flatMap { try ProjectIndexer().completeSnapshot($0) }.map { session in
            (session, QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1))
        }
        return AISnapshot(root: root, revision: nil, id: nil, files: worktree.listFiles().map(\.path),
                          source: nil, sessions: sessions, text: worktree)
    }
}

/// What of the code an answer cites is different in another version.
struct AICitedCodeTests {
    struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// Rust functions in files, for making versions of a project.
    struct Program {
        struct Function {
            let name: String
            var body: Int
            /// Inside a module, so indented.
            var isNested = false
            var file: String
        }
        static let files = ["src/a.rs", "src/b.rs", "src/c.rs"]
        var functions = (0..<9).map { Function(name: "work_\($0)", body: 0, file: files[$0 % 3]) }
        /// Comment lines at the top of a file.
        var preamble: [String: Int] = [:]

        mutating func change(_ random: inout Random) {
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                guard let at = functions.indices.randomElement(using: &random) else { return }
                switch Int.random(in: 0..<6, using: &random) {
                case 0: functions[at].body = Int.random(in: 0..<3, using: &random)
                case 1: functions[at].file = Self.files.randomElement(using: &random)!
                case 2: functions[at].isNested.toggle()
                case 3: functions.remove(at: at)
                case 4: preamble[functions[at].file] = Int.random(in: 0..<5, using: &random)
                default: functions.swapAt(at, functions.indices.randomElement(using: &random)!)
                }
            }
        }

        /// The text of each file, and a line inside each function.
        func written() -> (files: [String: String], lines: [String: Int]) {
            var files: [String: String] = [:], lines: [String: Int] = [:]
            for file in Self.files {
                var text = Array(repeating: "// About this file", count: preamble[file] ?? 0)
                for function in functions where function.file == file {
                    let code = ["fn \(function.name)(input: u32) -> u32 {", "    let doubled = input + \(function.body);",
                                "", "    doubled * 2", "}"]
                    if function.isNested { text.append("mod in_\(function.name) {") }
                    lines[function.name] = text.count + 2
                    text += code.map { function.isNested && !$0.isEmpty ? "    " + $0 : $0 }
                    if function.isNested { text.append("}") }
                }
                files[file] = text.joined(separator: "\n") + "\n"
            }
            return (files, lines)
        }
    }

    /// Answers given at any version and looked at from any other, in any order and more than
    /// once: each names the functions it cites that read differently there and those that are not
    /// there, and says nothing of one that only moved.
    @Test(arguments: 1...4) func switchingVersionsNamesWhatDiffersAndComingBackSaysTheSame(seed: UInt64) throws {
        var random = Random(state: seed)
        let made = try AIChangesTests.Repository()
        var program = Program(), versions: [Program] = []
        for _ in 0..<7 {
            versions.append(program)
            program.change(&random)
        }
        var answers: [(version: Program, cited: AICitedCode)] = []
        for (visit, version) in (Array(versions.indices) + (0..<8).map { _ in versions.indices.randomElement(using: &random)! }).enumerated() {
            let now = versions[version], written = now.written()
            for (path, text) in written.files { try made.write(path, text) }
            let snapshot = try made.indexed()
            if visit < versions.count {
                let answer = now.functions.map { "`\($0.name)` at \($0.file):\(written.lines[$0.name]!)" }.joined(separator: ", ")
                answers.append((now, AICitedCode(in: answer, snapshot)))
            }
            let id = SnapshotID(rawValue: UUID())
            for (then, cited) in answers {
                var expected = AICitedCode.Difference(snapshot: id)
                for function in then.functions {
                    let other = now.functions.first { $0.name == function.name }
                    if other == nil { expected.missing.append(function.name) }
                    if let other, other.body != function.body { expected.changed.append(function.name) }
                }
                #expect(cited.difference(in: snapshot, id: id) == expected, "visit \(visit), version \(version)")
            }
        }
    }

    @Test func linesOutsideOfAFunctionStandForThemselves() throws {
        let made = try AIChangesTests.Repository()
        let one = "fn one() -> u32 {\n    let value = 1;\n    value\n}\n"
        try made.write("src/a.rs", one)
        try made.write("src/short.rs", "const LIMIT: u32 = 3;\n")
        try made.write("notes.md", "Set the limit\nfirst.\n")
        try made.write(".env", "LIMIT=3\n")
        let id = SnapshotID(rawValue: UUID())
        let cited = AICitedCode(
            in: "src/a.rs:2, a.rs:3-4, src/a.rs:99, src/short.rs:1, notes.md:1-2, .env:1, 127.0.0.1:80 and gone.rs:1", try made.indexed())
        func differs() throws -> [[String]] {
            let found = cited.difference(in: try made.indexed(), id: id)
            return [found.changed, found.missing]
        }
        #expect(try differs() == [[], []])

        // The constant is in another file now, too short to tell from one that is alike by chance.
        try made.write("src/short.rs", "\n")
        try made.write("src/other.rs", "const LIMIT: u32 = 3;\n")
        try made.write("notes.md", "Read this.\n\n  Set the limit  \n  first.\n")
        #expect(try differs() == [["LIMIT"], []])

        try made.write("src/a.rs", one.replacingOccurrences(of: "= 1", with: "= 2"))
        try made.write("src/other.rs", "\n")
        try made.write("notes.md", "Set no limit.\n")
        #expect(try differs() == [["one", "notes.md:1-2"], ["LIMIT"]])

        try FileManager.default.removeItem(at: made.root.appendingPathComponent("notes.md"))
        #expect(try differs() == [["one"], ["LIMIT", "notes.md:1-2"]])
    }
}

/// The conversation compares its answers with the version showing.
extension AIConversationTests {
    @Test func answersAreComparedWithTheVersionShowingAndAskedAgainWithTheirPlace() async throws {
        let provider = try FakeProvider(replies: ["See a.txt:1.", "See b.txt:1.", "Now a.txt:1."].map { .init(body: try says($0)) })
        defer { provider.stop() }
        guard let f = try fixture(provider: provider, wire: .anthropic) else { return }
        let picked = AIConversationModel.Selection(path: "a.txt", startLine: 1, endLine: 1, text: "alpha")
        f.model.ask("What is this?", about: picked, snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        f.model.ask("And b?", snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }

        let first = SnapshotID(rawValue: UUID()), second = SnapshotID(rawValue: UUID())
        try "gamma\n".write(to: f.snapshot.root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        f.model.compareAnswers(with: first, f.snapshot)
        try await waitUntil { f.model.turns.allSatisfy { $0.difference?.snapshot == first } }
        #expect(f.model.turns.map { $0.difference?.changed } == [["a.txt:1"], []])
        f.model.compareAnswers(with: first, { Issue.record("compared twice"); return nil }())

        // Of two versions shown right after each other the last one counts.
        f.model.compareAnswers(with: second, f.snapshot)
        f.model.compareAnswers(with: first, f.snapshot)
        f.model.compareAnswers(with: second, f.snapshot)
        try await waitUntil { f.model.turns.allSatisfy { $0.difference?.snapshot == second } }

        f.model.askAgain(f.model.turns[0], snapshot: f.snapshot)
        try await waitUntil { !f.model.isRunning }
        let sent = String(describing: try #require(provider.requests.last?.json["messages"]))
        #expect(sent.contains("a.txt line 1 as of an earlier state of the working tree. This is not the snapshot your tools read"), "\(sent)")
        #expect(sent.contains("What is this?") && !sent.contains("And b?"))
        #expect(f.model.turns.count == 3 && f.model.turns[2].startsConversation)
        // Asked again once more, the code is still of the version it was picked in.
        let commit = AISnapshot(root: f.snapshot.root, revision: "abc1234", id: nil, files: ["a.txt"], source: nil, sessions: [])
        let again = try #require(f.model.turns[2].selection)
        #expect(again.read(in: commit) == again && picked.read(in: commit).revision == "abc1234")
    }
}
