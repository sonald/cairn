@testable import CodeInsightAI
import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import Foundation
import Testing

/// The `python` tool with the real interpreter, against a real repository.
struct AIScriptTests {
    /// Rust with a call from another file, in three commits, and files around it.
    struct Project {
        let made: AIChangesTests.Repository
        var snapshot: AISnapshot

        init(_ script: AIScript = AIScript(executable: AIConversationTests.helperURL)) throws {
            made = try AIChangesTests.Repository()
            try made.write("src/main.rs", "mod limit;\n\nfn main() {\n    limit::retry_limit();\n    limit::retry_limit();\n}\n")
            try made.write("src/limit.rs", "pub fn retry_limit() -> u32 {\n    tries(2)\n}\n")
            try made.write("docs/guide.md", "Set `retry_limit` in the config.\n")
            try made.write(".env", "retry_limit=9\n")
            try made.commit("Start")
            try made.write("src/limit.rs", "pub fn retry_limit() -> u32 {\n    tries(3)\n}\n")
            try made.commit("Allow three tries\n\nTwo were too few.\n\nSigned-off-by: Dev <dev@example.com>")
            let worktree = try WorktreeSnapshot(repositoryURL: made.root)
            let prepared = try ProjectIndexer().prepareSnapshots(worktree, into: ProjectIndexStore(), languages: [.rust])
            let sessions = try prepared.flatMap { try ProjectIndexer().completeSnapshot($0) }.map { session in
                (session, QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1))
            }
            snapshot = AISnapshot(root: made.root, revision: nil, id: nil, files: worktree.listFiles().map(\.path),
                                  source: nil, sessions: sessions, text: worktree)
            snapshot.script = script
        }

        func run(_ code: String) async throws -> (output: String, step: AIToolStep, evidence: [AIEvidence]) {
            await AITools.run(AIToolCall(callID: "1", name: "python", arguments: try JSONSerialization.data(withJSONObject: ["code": code])),
                              step: 1, in: snapshot)
        }
    }

    @Test func theFunctionsReturnData() async throws {
        let project = try Project()
        let ran = try await project.run("""
        # What the lookups return
        print(files(), files("**/*.rs"), files("docs"))
        print(repr(read("src/limit.rs")), repr(read("limit.rs", 2, 2, numbered=True)))
        print(outline("src/limit.rs"))
        for hit in search("retry_limit", path="src"):
            print(hit)
        found = symbol("retry_limit")
        print(found["definitions"][0]["path"], found["definitions"][0]["text"].count("\\n"), found["answered_by"])
        print([(r["name"], r["path"], r["line"], r["end_line"], r["lines"]) for r in found["related"]])
        print([(r["name"], r["path"], r["lines"]) for r in symbol("main", relation="callees")["related"]])
        for entry in history("src/limit.rs"):
            print(entry["date"], repr(entry["message"]), entry["lines"], "+    tries(3)" in entry["diff"])
        print([c["message"] for c in changes()])
        last = changes("HEAD")
        print(last["files"][0]["path"], last["files"][0]["diff"].splitlines()[2:4])
        """)
        let lines = ran.output.components(separatedBy: "\n")
        #expect(lines[0] == "['docs/guide.md', 'src/limit.rs', 'src/main.rs'] ['src/limit.rs', 'src/main.rs'] ['docs/guide.md']", "\(ran.output)")
        #expect(lines[1] == #"'pub fn retry_limit() -> u32 {\n    tries(3)\n}\n' '2\t    tries(3)'"#)
        for field in ["'name': 'retry_limit'", "'kind': 'fn'", "'line': 1", "'end_line': 3", "'container': None"] {
            #expect(lines[2].contains(field), "\(lines[2])")
        }
        #expect(lines[3...5].allSatisfy { $0.contains("'text': '") && $0.contains("retry_limit") })
        #expect(lines[6] == "src/limit.rs 2 index")
        #expect(lines[7] == "[('main', 'src/main.rs', 3, 6, [4, 5])]")
        #expect(lines[8] == "[('retry_limit', 'src/limit.rs', [4, 5])]")
        #expect(lines[9] == #"2026-01-02 'Allow three tries\n\nTwo were too few.' [2] True"#)
        #expect(lines[10].hasPrefix("2026-01-01 'Start' [1, 3]"))
        #expect(lines[11] == "['Allow three tries', 'Start']")
        #expect(lines[12] == "src/limit.rs ['-    tries(2)', '+    tries(3)']")
        #expect(lines.last?.hasPrefix("(12 function calls returned ") == true && lines.last?.contains("matches by name") == true)
        #expect(!ran.output.contains("dev@example.com"))

        #expect(ran.step.kind == .script && ran.step.subject == "# What the lookups return" && ran.step.count == 12)
        #expect(ran.step.script?.calls[4] == #"read("limit.rs", 2, 2, numbered=true)"#, "\(ran.step.script?.calls ?? [])")
        #expect(ran.step.readChanges, "it looked at past versions, so its citations are not checked")
        #expect(ran.evidence.isEmpty)
    }

    /// A script reads what a direct call may read, and nothing by another way.
    @Test func aScriptCannotReachWhatADirectCallCannot() async throws {
        let project = try Project()
        let ran = try await project.run("""
        print([f for f in files("*") if "env" in f], [h["path"] for h in search("retry_limit=9")])
        for attempt in [lambda: read(".env"), lambda: history(".env"), lambda: changes(path=".env"), lambda: read("../outside"),
                        lambda: open(".env").read()]:
            try:
                print("READ", attempt())
            except Exception as error:
                print(type(error).__name__, error)
        print([f["path"] for f in changes("HEAD~1")["files"]], changes("HEAD~1")["withheld"])
        """)
        let lines = ran.output.components(separatedBy: "\n")
        #expect(lines[0] == "[] []", "\(ran.output)")
        #expect(lines[1...3].allSatisfy { $0 == "ValueError .env is withheld: files with this name may hold secrets" }, "\(ran.output)")
        #expect(lines[4].hasPrefix("ValueError no file ../outside in this snapshot"))
        #expect(!ran.output.contains("READ") && !ran.output.contains("=9"), "\(ran.output)")
        #expect(lines[6] == "['docs/guide.md', 'src/limit.rs', 'src/main.rs'] 1", "\(ran.output)")
    }

    /// All or an error, never a part passed off as all.
    @Test func wrongAndUnansweredCallsSayWhy() async throws {
        let project = try Project()
        let ran = try await project.run("""
        def said(attempt):
            try:
                return attempt()
            except ValueError as error:
                return str(error)
        print(said(lambda: read("src")))
        print(said(lambda: read("src/limit.rs", 90)))
        print(said(lambda: read()))
        print(said(lambda: read("a", 1, 2, True, 5)))
        print(said(lambda: read("a", path="b")))
        print(said(lambda: search("x", regx=True)))
        print(said(lambda: symbol("retry_lim")).splitlines()[0])
        print(said(lambda: outline("docs/guide.md")))
        found = symbol("retry_limit", relation="references")
        print(found["related"], found["notes"][-1][:42])
        """)
        let expected = [
            #""src" is a directory; files("src") lists what is in it"#,
            "src/limit.rs has 3 lines; there are none from 90 to 3",
            "read needs path; it takes path (required), start_line, end_line, numbered",
            "read takes path, start_line, end_line, numbered",
            "read got path twice",
            #"unknown parameter "regx"; search takes query (required), regex, path"#,
            #"no symbol named "retry_lim". Similar names:"#,
            "Cairn has not analyzed docs/guide.md, so it does not know its declarations; read or search it",
            "None references: only exact analysis finds refe",
        ]
        for (line, text) in zip(ran.output.components(separatedBy: "\n"), expected) { #expect(line.hasPrefix(text), "\(ran.output)") }
    }

    @Test func aFailedScriptKeepsWhatItPrintedAndItsStepSaysSo() async throws {
        let ran = try await Project().run("print('found', len(files()))\nread('nowhere.rs')")
        #expect(ran.output.hasPrefix("found 3\nTraceback"), "\(ran.output)")
        #expect(ran.output.contains("line 2") && ran.output.contains("ValueError: no file nowhere.rs in this snapshot"))
        #expect(ran.output.hasSuffix("to the script)"))
        #expect(ran.step.count == nil && ran.step.script?.calls == ["files()", #"read("nowhere.rs")"#])
    }

    @Test func eachLimitStopsAScriptAndSaysWhich() async throws {
        let script = AIScript(executable: AIConversationTests.helperURL)
        func output(_ code: String, _ change: (inout AIScript) -> Void) async throws -> String {
            var limited = script
            change(&limited)
            return try await Project(limited).run(code).output
        }
        async let long = output("print('é' * 500)") { $0.maxOutput = 100 }
        async let endless = output("print('a')\nwhile True: pass") { $0.maxCompute = 1 }
        async let chatty = output("while True: files()") { $0.maxCalls = 5 }
        async let hungry = output("while True: read('src/main.rs')") { $0.maxData = 200 }
        async let greedy = output("a = []\nwhile True: a.append('x' * 100000)") { $0.maxMemory = 32 << 20 }
        let ran = try await (long, endless, chatty, hungry, greedy)
        #expect(ran.0.hasPrefix(String(repeating: "é", count: 100) + "\n… 401 more characters were printed"), "\(ran.0)")
        #expect(ran.1.hasPrefix("a\n") && ran.1.contains("TimeoutError"), "\(ran.1)")
        #expect(ran.2.contains("the script made 5 function calls, the most it may"), "\(ran.2)")
        #expect(ran.3.contains("the functions returned more than 0 MB to this script"), "\(ran.3)")
        #expect(ran.4.contains("MemoryError"), "\(ran.4)")
    }

    @Test func cancellingTheQuestionEndsTheScript() async throws {
        let project = try Project()
        let started = ContinuousClock.now
        let task = Task { try await project.run("while True: pass") }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        _ = try await task.value
        #expect(ContinuousClock.now - started < .seconds(5), "the script alone would compute for 10 s")
    }

    @Test func outlineListsDeclarationsUnderTheirParents() async throws {
        let project = try Project()
        try project.made.write("src/shapes.rs", "struct Square {\n    side: u32,\n}\n\nimpl Square {\n    fn area(&self) -> u32 {\n        self.side\n    }\n}\n")
        let worktree = try WorktreeSnapshot(repositoryURL: project.made.root)
        let prepared = try ProjectIndexer().prepareSnapshots(worktree, into: ProjectIndexStore(), languages: [.rust])
        let sessions = try prepared.flatMap { try ProjectIndexer().completeSnapshot($0) }.map { session in
            (session, QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1))
        }
        let snapshot = AISnapshot(root: project.made.root, revision: nil, id: nil, files: ["src/shapes.rs"], source: nil, sessions: sessions)
        let ran = await AITools.run(AIToolCall(callID: "1", name: "outline", arguments: Data(#"{"path":"src/shapes.rs"}"#.utf8)),
                                    step: 1, in: snapshot)
        #expect(ran.output == """
        src/shapes.rs · 4 declarations
          1–3\tstruct Square
            2–2\tfield side
          5–9\timpl Square
            6–8\tmethod area
        """, "\(ran.output)")
        #expect(ran.step == AIToolStep(kind: .outline, subject: "src/shapes.rs", count: 4))
        #expect([.swiftFunction, .rustFn, .typescriptEnumMember].map(AITools.kindName) == ["function", "fn", "enumMember"])
    }
}
