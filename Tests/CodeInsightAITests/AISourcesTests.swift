@testable import CodeInsightAI
import CodeInsightExact
import Foundation
import Testing

/// Third-party source: read and cited by a number a tool gave, never by path.
struct AISourcesTests {
    private static let text = (1...300).map { "line \($0)" }.joined(separator: "\n") + "\n"

    private func snapshot(files: [String] = []) -> AISnapshot {
        var snapshot = AISnapshot(root: URL(fileURLWithPath: "/project"), revision: nil, id: nil, files: files,
                                  source: { _ in Array("project\n".utf8) }, sessions: [])
        snapshot.sources = AISources()
        return snapshot
    }

    private func reader(leadingTo real: String? = nil) -> DependencyReader {
        DependencyReader(isLocal: true) { (real ?? $0, Array(Self.text.utf8)) }
    }

    @Test func readTakesANumberAToolGaveAndNoPath() throws {
        let snapshot = snapshot()
        let sources = try #require(snapshot.sources)
        let first = try sources.add("/deps/dep-1.0/src/lib.rs", line: 150, label: "dep-1.0/src/lib.rs", reader: reader())
        #expect(first.number == 1 && first.lineCount == 300)
        #expect(try sources.add(first.path, line: 150, label: first.label, reader: reader()) == first)
        #expect(try sources.add(first.path, line: 7, label: first.label, reader: reader()).number == 2)

        let read = try AITools.read("@1", from: nil, to: nil, step: 3, in: snapshot)
        #expect(read.output.hasPrefix("@1 · lines 150–249 of 300 · third-party: dep-1.0/src/lib.rs\n150\tline 150\n"))
        #expect(read.output.contains("read(\"@1\", start_line: 250) continues"))
        #expect(read.evidence.first?.source == 1 && read.evidence.first?.path == "dep-1.0/src/lib.rs")
        #expect(try AITools.read("@1", from: 1, to: 300, step: 3, in: snapshot).count == AITools.maxReadLines)
        #expect(!read.output.contains("/deps/"))

        for path in ["@3", "@0", "@99999999999999999999", "/deps/dep-1.0/src/lib.rs", "dep-1.0/src/lib.rs"] {
            #expect(throws: AIToolError.self, "\(path)") { try AITools.read(path, from: nil, to: nil, step: 1, in: snapshot) }
        }
        #expect(throws: AIToolError.self) { try AITools.file("@1", in: snapshot) }
        // Journeys do not offer them; their steps cite project lines only.
        #expect(throws: AIToolError.self) {
            try AITools.read("@1", from: nil, to: nil, step: 1, in: snapshot.forJourney())
        }
        // A project file of that name is the project's.
        let own = self.snapshot(files: ["@1"])
        _ = try own.sources?.add("/deps/x.rs", line: 1, label: "x.rs", reader: reader())
        #expect(try AITools.read("@1", from: nil, to: nil, step: 1, in: own).output.contains("project"))
    }

    @Test func aDependencyThatMayHoldSecretsIsWithheld() throws {
        let sources = AISources()
        #expect(throws: AIToolError.self) {
            try sources.add("/deps/pkg/.env", line: 1, label: ".env", reader: reader())
        }
        // The name the link leads to counts too.
        #expect(throws: AIToolError.self) {
            try sources.add("/deps/pkg/index.d.ts", line: 1, label: "index.d.ts", reader: reader(leadingTo: "/deps/pkg/server.key"))
        }
        #expect(sources[1] == nil)
    }

    /// Its line numbers belong to the text it was numbered in.
    @Test func aChangedOrMissingSourceIsNotRead() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dep-\(UUID().uuidString).rs")
        defer { try? FileManager.default.removeItem(at: file) }
        try "fn a() {}\n".write(to: file, atomically: true, encoding: .utf8)
        let disk = DependencyReader(isLocal: false) { ($0, Array(try Data(contentsOf: URL(fileURLWithPath: $0)))) }
        let sources = AISources()
        let old = try sources.add(file.path, line: 1, label: "dep.rs", reader: disk)
        #expect(try sources.bytes(of: old) == Array("fn a() {}\n".utf8))

        try "\nfn a() {}\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: AIToolError.self) { try sources.bytes(of: old) }
        let new = try sources.add(file.path, line: 1, label: "dep.rs", reader: disk)
        #expect(new.number == 2)
        #expect(try sources.bytes(of: new) == Array("\nfn a() {}\n".utf8))

        // The model reads the reason; the path on this Mac is not its business.
        try FileManager.default.removeItem(at: file)
        do {
            _ = try sources.bytes(of: new)
            Issue.record("a missing file was read")
        } catch {
            #expect(!"\(error)".contains(file.lastPathComponent), "\(error)")
        }
    }

    @Test func citationsAreFoundInProseButNotInVersionsOrAddresses() {
        func found(_ text: String) -> [String] {
            AISourceCitation.all(in: text).map { "\($0.number)|\($0.start ?? 0)|\($0.end ?? 0)" }
        }
        #expect(found("See `@1`, @2:30 and （@3:4-9）.") == ["1|0|0", "2|30|0", "3|4|9"])
        #expect(found("react@18 a@1.2 @1.2 @2x me@3 @types/node @@4 @5a") == [])
        #expect(AISourceCitation.exactly("@1:2-3") != nil)
        #expect(AISourceCitation.exactly("see @1") == nil)
    }

    @Test func aDraftMayCiteOnlySourcesOfItsRun() throws {
        let sources = AISources()
        let dep = try sources.add("/deps/dep.rs", line: 5, label: "dep.rs", reader: reader())
        let good = AIGuideModel.checkSources(in: "Locks (`@1`).\nWaits (`@1:290-300`).", against: sources)
        #expect(good.sources == [dep] && good.errors.isEmpty)
        let bad = AIGuideModel.checkSources(in: "ok\nInvented (`@7`), too far (@1:301), reversed (@1:9-3).", against: sources)
        #expect(bad.sources.isEmpty && bad.errors.count == 3 && bad.errors.allSatisfy { $0.hasPrefix("L2:") }, "\(bad.errors)")
        #expect(AIGuideModel.checkSources(in: "`@7`", against: nil).errors.count == 1)
    }

    /// Steps and roles are about the guided file: a source there is refused.
    @Test func componentAnchorsNameProjectCode() {
        let file = GuideFile(path: "a.swift", lineCount: 9, symbols: [], snapshot: snapshot())
        guard case .invalid(let problem, _) = file.resolveStrictly("@1") else {
            Issue.record("a source was accepted as an anchor"); return
        }
        #expect(problem.contains("outside the project"))
        #expect(file.resolve("@1") == .code)
    }

    @Test func aCitedSourceIsStaleOnceItsFileChanges() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dep-\(UUID().uuidString).rs")
        defer { try? FileManager.default.removeItem(at: file) }
        try "fn a() {}\n".write(to: file, atomically: true, encoding: .utf8)
        func numbered(isLocal: Bool) throws -> AISource {
            try AISources().add(file.path, line: 1, label: "dep.rs", reader: DependencyReader(isLocal: isLocal) {
                ($0, Array(try Data(contentsOf: URL(fileURLWithPath: $0))))
            })
        }
        let local = try numbered(isLocal: true), remote = try numbered(isLocal: false)
        #expect(!local.hasChanged && !remote.hasChanged)
        #expect(try JSONDecoder().decode(AISource.self, from: JSONEncoder().encode(local)) == local)
        try "fn b() {}\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(local.hasChanged && !remote.hasChanged)
        try FileManager.default.removeItem(at: file)
        #expect(local.hasChanged && !remote.hasChanged)
    }

    /// A library's documentation is often the answer; the project's own
    /// symbols can be read instead.
    @Test func aLibrarysHoverKeepsMoreLines() {
        let markdown = (1...100).map { "doc \($0)" }.joined(separator: "\n")
        #expect(AITools.signatureText(markdown, external: false)?.components(separatedBy: "\n").count == 9)
        #expect(AITools.signatureText(markdown, external: true)?.components(separatedBy: "\n").count == 61)
    }

    @Test func labelsStartAtThePackage() {
        for (path, label) in [
            ("/u/me/.cargo/registry/src/index-1/tokio-1.38.0/src/lib.rs", "tokio-1.38.0/src/lib.rs"),
            ("/u/me/go/pkg/mod/golang.org/x/sync@v0.7.0/errgroup/errgroup.go", "golang.org/x/sync@v0.7.0/errgroup/errgroup.go"),
            ("/usr/local/go/src/fmt/print.go", "go/fmt/print.go"),
            ("/opt/homebrew/Cellar/go/1.25.0/libexec/src/fmt/print.go", "go/fmt/print.go"),
            ("/opt/python/lib/python3.12/json/decoder.py", "python3.12/json/decoder.py"),
            ("/p/.venv/lib/python3.12/site-packages/requests/api.py", "requests/api.py"),
        ] {
            #expect(AITools.outsidePath(path) == label)
        }
    }
}
