@testable import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import Foundation
import Testing

/// Tools read only files in the snapshot's file list, inside its root.
struct AIToolsConfinementTests {
    @Test func readsOutsideTheSnapshotAreRefused() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ai-confine-\(UUID().uuidString)")
        let root = base.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "secret\n".write(to: base.appendingPathComponent("outside.txt"), atomically: true, encoding: .utf8)
        try "inside\n".write(to: root.appendingPathComponent("inside.txt"), atomically: true, encoding: .utf8)
        // A symlink listed as a snapshot file (the tree skips them; a worktree
        // can gain one after the snapshot was taken).
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("link.txt"), withDestinationURL: base.appendingPathComponent("outside.txt"))
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: ["inside.txt", "link.txt"], source: nil, sessions: [])

        #expect(try AITools.read("inside.txt", from: nil, to: nil, step: 1, in: snapshot).output.contains("inside"))
        for path in ["../outside.txt", AITools.normalized("/etc/passwd"), "link.txt", AITools.normalized("./../outside.txt")] {
            #expect(throws: AIToolError.self, "\(path)") {
                try AITools.read(path, from: nil, to: nil, step: 1, in: snapshot)
            }
        }
        #expect(throws: AIToolError.self) { try AITools.read("..", from: nil, to: nil, step: 1, in: snapshot) }
    }

    /// `.env` and keys are often ignored by Git but present in the working
    /// tree. No tool lists or reads them; ordinary neighbours stay readable.
    @MainActor
    @Test func filesThatMayHoldSecretsAreWithheld() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-secrets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let withheld = [".env", "web/.env.local", "deploy/prod.env", "certs/Server.PEM", "certs/server.key",
                        "home/id_ed25519", "home/id_ecdsa_sk", ".npmrc", ".aws/credentials",
                        "gcp/service-account.json", "config/secrets.yml", "Credentials.json"]
        let readable = [".env.example", "web/.env.local.sample", "src/env.rs", "src/keys.py", "src/credentials.go",
                        "src/secrets.py", "config/settings.json", "home/id_ed25519.pub", ".env.d/readme.txt"]
        for path in withheld + readable {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "TOKEN=\(path)\n".write(to: file, atomically: true, encoding: .utf8)
        }
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: withheld + readable, source: nil, sessions: [])

        #expect(snapshot.files == readable.sorted())
        #expect(snapshot.overview().contains("\(readable.count) files."))
        #expect(snapshot.overview().contains("\(withheld.count) files that may hold secrets"))
        for path in readable {
            #expect(try AITools.read(path, from: nil, to: nil, step: 1, in: snapshot).output.contains("TOKEN=\(path)"))
        }
        for path in withheld {
            #expect(throws: AIToolError.self, "\(path)") { try snapshot.bytes(of: path) }
            let error = #expect(throws: AIToolError.self, "\(path)") {
                try AITools.read(path, from: nil, to: nil, step: 1, in: snapshot)
            }
            #expect(error?.description.contains("withheld") == true)
            // Refused by name, before the missing repository is noticed.
            let history = await #expect(throws: AIToolError.self, "\(path)") {
                try await AITools.history(path, from: nil, to: nil, step: 1, in: snapshot)
            }
            #expect(history?.description.contains("withheld") == true)
        }
        for directory in ["", "certs", "deploy"] {
            let listing = try? AITools.read(directory, from: nil, to: nil, step: 1, in: snapshot).output
            #expect(listing?.contains("prod.env") != true && listing?.contains("server.key") != true)
        }
    }
    /// The index covers every source file, so `symbol` filters by name too.
    @MainActor
    @Test func symbolsOfWithheldSourcesAreNotReported() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-symbols-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "def secret_token():\n    return 1\n".write(
            to: root.appendingPathComponent(".env.py"), atomically: true, encoding: .utf8)
        try "def open_token():\n    return 2\n".write(
            to: root.appendingPathComponent("app.py"), atomically: true, encoding: .utf8)
        let model = AppModel()
        await model.openProject(root: root).value
        let snapshot = try #require(AISnapshot(model: model))

        #expect(AITools.definitions(named: "open_token", in: snapshot).map(\.path) == ["app.py"])
        #expect(AITools.definitions(named: "secret_token", in: snapshot).isEmpty)
        #expect(AITools.fuzzy("token", in: snapshot).allSatisfy { !$0.contains("secret_token") })
        let answer = try await AITools.symbol(
            "secret_token", path: nil, line: nil, relation: nil, step: 1, in: snapshot).output
        #expect(!answer.contains(".env.py"), "\(answer)")
    }

    /// Every language's manifest lists the whole snapshot; the model is told
    /// only the files each one analyzes, and nothing about an empty unit.
    @MainActor
    @Test func fileCountsAreThoseOfEachLanguage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-counts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let files = ["a.rs": "fn a() {}\n", "b.rs": "fn b() {}\n", "c.py": "def c():\n    pass\n"]
        for (path, text) in files {
            try text.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        // One shared manifest for all languages, as a window indexes a project.
        let prepared = try ProjectIndexer().prepareSnapshots(
            WorktreeSnapshot(repositoryURL: root), into: ProjectIndexStore(), languages: [.rust, .python, .go])
        let sessions = try prepared.flatMap { try ProjectIndexer().completeSnapshot($0) }.map { session in
            (session, QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1))
        }
        #expect(sessions.count == 3, "Go has a session, without files")
        let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: Array(files.keys), source: nil, sessions: sessions)

        let overview = snapshot.overview()
        #expect(overview.contains("(2 files); python unit"))
        #expect(overview.contains("(1 files)."))
        #expect(!overview.contains("go unit"))
        let missed = try await AITools.search("nowhere", isRegex: false, path: nil, in: snapshot)
        #expect(missed.output.contains("in the 3 analyzed source files"))
    }

    /// A monorepo's packages come as their number, not as a list to choose from.
    @MainActor
    @Test func overviewCountsTheUnitsOfAMonorepo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ai-units-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func overview(packages: Int) throws -> String {
            var files = ["tool.py": "def tool():\n    pass\n"]
            for number in 1...packages {
                // Units with the same configuration would become one at the root.
                files["packages/p\(number)/tsconfig.json"] = #"{"files": ["\#(number).ts"]}"#
                files["packages/p\(number)/\(number).ts"] = "export const value = \(number);\n"
            }
            for (path, text) in files {
                let url = root.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            let prepared = try ProjectIndexer().prepareSnapshots(
                WorktreeSnapshot(repositoryURL: root), into: ProjectIndexStore(), languages: [.python, .typescript])
            let sessions = try prepared.flatMap { try ProjectIndexer().completeSnapshot($0) }.map { session in
                (session, QueryContext(snapshotID: session.snapshotID, analysisProfileID: session.analysisProfile.id, generation: 1))
            }
            return AISnapshot(root: root, revision: nil, id: nil, files: Array(files.keys), source: nil, sessions: sessions).overview()
        }

        let few = try overview(packages: AITools.maxListedUnits)
        #expect(few.contains("at packages/p1/ (1 files)"))
        let count = AITools.maxListedUnits + 1
        let many = try overview(packages: count)
        #expect(many.contains("typescript in \(count) units (\(count) files)"))
        #expect(!many.contains("packages/p1/"))
        #expect(many.contains("python unit"), "a language with few units keeps them")
    }
}
