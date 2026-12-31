import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import Foundation
import Testing
@testable import CodeInsightApp

@MainActor
@Suite(.serialized)
struct JourneyLinkTests {
    private static let main = "fn main() {\n    stop();\n}\n", stop = "// Ends the run.\nfn stop() {}\n"

    private func step(_ title: String, _ path: String, _ source: String, _ text: String, lines: ClosedRange<Int> = 1...2,
                      checked: Bool = false) -> SharedJourney.Step {
        .init(title: title, path: path, startLine: lines.lowerBound, endLine: lines.upperBound, explanation: "Explains \(title).",
              connection: "After \(title).", followUp: nil, source: source,
              contentID: ContentID.sha256(of: Array(text.utf8)).transferHex, checked: checked)
    }

    private func journey(revision: String? = String(repeating: "a1", count: 20), repository: String? = "sonald/cairn") -> SharedJourney {
        SharedJourney(
            question: "How does \"main\" <stop>?",
            steps: [step("Main", "src/main.rs", "fn main() {\n    stop();\n", Self.main, checked: true),
                    step("停止", "src/stop.rs", Self.stop, Self.stop)],
            note: "Tried it.", repository: repository, revision: revision,
            model: "fixture", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func links(in page: String) -> [URL] {
        page.matches(of: #/href="(cairn:[^"]+)"/#).compactMap {
            URL(string: $0.1.replacingOccurrences(of: "&amp;", with: "&"))
        }
    }

    private func link(json: Data) throws -> URL {
        let packed = try (json as NSData).compressed(using: .zlib) as Data
        let text = packed.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return try #require(URL(string: "cairn://journey?data=\(text)"))
    }

    @Test func aPageAndItsLinksOpenTheSameRoute() throws {
        let shared = journey()
        let page = try JourneyPage.html(shared, highlights: [])
        let links = links(in: page)
        // One at the top, one at every step.
        try #require(links.count == 3)
        #expect(try links.map { try SharedJourney.read(link: $0).step } == [0, 0, 1])
        let read = try SharedJourney.read(page: Data(page.utf8))
        #expect(read == shared)
        let linked = try SharedJourney.read(link: links[2]).journey
        #expect(linked.steps.map(\.title) == ["Main", "停止"] && linked.steps.allSatisfy(\.source.isEmpty))
        #expect(linked.contentIDs == shared.contentIDs)

        let route = try linked.route(at: 1, revision: shared.revision)
        #expect(try route.id == read.route(at: 0, revision: shared.revision).id)
        #expect(route.index == 1 && route.revision == shared.revision)
        #expect(route.shared == .init(checked: [true, false], answerChecked: false, note: "Tried it."))
        var edited = shared
        edited.question = "Another"
        #expect(try edited.route(at: 0, revision: nil).id != route.id)
    }

    @Test func onlyCodeInACommitIsLinked() throws {
        let page = try JourneyPage.html(journey(revision: nil, repository: nil), highlights: [])
        #expect(!page.contains("cairn://"))
        #expect(try SharedJourney.read(page: Data(page.utf8)).revision == nil)
        #expect(throws: SharedJourney.Unreadable.self) {
            try SharedJourney.read(link: link(json: journey(revision: nil, repository: nil).encoded()))
        }
        // Text that does not compress into a link still makes a page.
        var long = journey()
        var random = SystemRandomNumberGenerator()
        long.note = String((0..<50_000).map { _ in "abcdefghijklmnopqrstuvwxyz0123456789".randomElement(using: &random)! })
        #expect(long.linkPayload == nil)
        #expect(try links(in: JourneyPage.html(long, highlights: [])).isEmpty)
    }

    @Test func untrustedDataIsBoundedAndChecked() throws {
        func isRefused(_ change: (inout [String: Any]) -> Void) throws -> Bool {
            var object = try #require(try JSONSerialization.jsonObject(with: journey().encoded()) as? [String: Any])
            change(&object)
            let url = try link(json: JSONSerialization.data(withJSONObject: object))
            do { _ = try SharedJourney.read(link: url) } catch SharedJourney.Unreadable.notAJourney { return true }
            return false
        }
        func changeStep(_ key: String, _ value: Any) -> (inout [String: Any]) -> Void {
            { object in
                var steps = object["steps"] as! [[String: Any]]
                steps[1][key] = value
                object["steps"] = steps
            }
        }
        #expect(try !isRefused { _ in })
        for path in ["../stop.rs", "/etc/passwd", "src/../../x", "src//x", "a\\b", ""] {
            #expect(try isRefused(changeStep("path", path)), "\(path)")
        }
        #expect(try isRefused(changeStep("startLine", 0)))
        #expect(try isRefused(changeStep("endLine", 0)))
        #expect(try isRefused(changeStep("contentID", "zz")))
        // Two digests for one file.
        #expect(try isRefused(changeStep("path", "src/main.rs")))
        #expect(try isRefused { $0["steps"] = [Any]() })
        #expect(try isRefused { $0["steps"] = Array(repeating: ($0["steps"] as! [Any])[0], count: 25) })
        #expect(try isRefused { $0["revision"] = "main" })
        for name in ["sonald/..", "a/b/c", "-x", "https://example.org/a/b", "a/b?c"] {
            #expect(try isRefused { $0["repository"] = name }, "\(name)")
        }

        var later = try #require(try JSONSerialization.jsonObject(with: journey().encoded()) as? [String: Any])
        later["version"] = 2
        later["steps"] = "something else"
        let newer = try link(json: JSONSerialization.data(withJSONObject: later))
        do {
            _ = try SharedJourney.read(link: newer)
            Issue.record("A later version was read")
        } catch SharedJourney.Unreadable.newer {}

        for text in ["cairn://journey", "cairn://journey?data=", "cairn://journey?data=%21", "cairn://other?data=abcd",
                     "https://journey?data=abcd"] {
            #expect(throws: SharedJourney.Unreadable.self, "\(text)") { try SharedJourney.read(link: URL(string: text)!) }
        }
        // A few kilobytes that unpack to 64 MB.
        let bomb = try link(json: Data(count: 1 << 26))
        #expect(throws: SharedJourney.Unreadable.self) { try SharedJourney.read(link: bomb) }
        #expect(throws: SharedJourney.Unreadable.self) { try SharedJourney.read(page: Data("<html></html>".utf8)) }
    }

    /// `src/` at one commit, and changed by the next.
    private func repository(in scratch: URL) throws -> (root: URL, commit: String) {
        let root = scratch.appendingPathComponent("origin", isDirectory: true)
        let source = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try selfTestGit(root, "init", "-q")
        try selfTestGit(root, "config", "user.name", "Test")
        try selfTestGit(root, "config", "user.email", "test@example.org")
        try selfTestGit(root, "config", "uploadpack.allowAnySHA1InWant", "true")
        // Attributes that would change files on checkout.
        try Data("*.rs text eol=crlf\n".utf8).write(to: root.appendingPathComponent(".gitattributes"))
        try Data(Self.main.utf8).write(to: source.appendingPathComponent("main.rs"))
        try Data(Self.stop.utf8).write(to: source.appendingPathComponent("stop.rs"))
        try selfTestGit(root, "add", ".")
        try selfTestGit(root, "commit", "-qm", "first")
        let commit = try selfTestGit(root, "rev-parse", "HEAD")
        try Data("fn main() {}\n".utf8).write(to: source.appendingPathComponent("main.rs"))
        try selfTestGit(root, "commit", "-qam", "second")
        return (root, commit)
    }

    private func scratchDirectory() -> URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("JourneyLink-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func codeIsFoundHereOrDownloadedOnceTheReaderAgrees() async throws {
        let scratch = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (origin, commit) = try repository(in: scratch)
        let shared = journey(revision: commit)
        let other = scratch.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)

        let opener = JourneyOpener()
        opener.downloads = scratch.appendingPathComponent("downloads", isDirectory: true)
        opener.ask = { _, _, _ in Issue.record("Asked for code that is here"); return .cancel }
        #expect(await opener.locate(shared, among: [other, origin], over: nil) == .init(root: origin, revision: commit))

        opener.download = { [origin] repository, commit, destination in
            #expect(repository == "sonald/cairn")
            try await CommitDownload.fetch(commit, from: origin.absoluteString, to: destination, over: "file")
        }
        let expected = opener.downloads.appendingPathComponent(String(commit.prefix(12))).appendingPathComponent("cairn")
        var problems: [String?] = []
        opener.ask = { _, destination, problem in
            #expect(destination?.path == expected.path)
            problems.append(problem)
            return problems.count == 1 ? .folder(other) : .download
        }
        let place = try #require(await opener.locate(shared, among: [other], over: nil))
        #expect(place.root.path == expected.path && place.revision == commit)
        #expect(problems.count == 2 && problems[0] == nil && problems[1]?.contains("other") == true)
        // As committed, whatever the repository's attributes ask for.
        #expect(try String(contentsOf: expected.appendingPathComponent("src/main.rs"), encoding: .utf8) == Self.main)
        #expect(try selfTestGit(expected, "status", "--porcelain").isEmpty)
        #expect(try selfTestGit(expected, "rev-list", "--count", "HEAD") == "1")
        #expect(try FileManager.default.contentsOfDirectory(atPath: expected.deletingLastPathComponent().path) == ["cairn"])

        opener.ask = { _, _, _ in Issue.record("Asked again"); return .cancel }
        #expect(await opener.locate(shared, among: [], over: nil)?.root.path == expected.path)

        // A failed download says why, and leaves nothing behind.
        let missing = journey(revision: String(repeating: "0", count: 40))
        var failure: String?
        opener.ask = { _, _, problem in
            failure = problem
            return problem == nil ? .download : .cancel
        }
        #expect(await opener.locate(missing, among: [], over: nil) == nil)
        #expect(failure?.isEmpty == false)
        let leftover = opener.downloads.appendingPathComponent(String(repeating: "0", count: 12))
        #expect(try FileManager.default.contentsOfDirectory(atPath: leftover.path).isEmpty)
    }

    @Test func aChosenFolderNeedsOnlyTheQuotedFiles() async throws {
        let scratch = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = scratch.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(Self.main.utf8).write(to: source.appendingPathComponent("main.rs"))
        try Data(Self.stop.utf8).write(to: source.appendingPathComponent("stop.rs"))
        #expect(await JourneyOpener.find(journey(), in: [scratch], asIs: false) == nil)
        #expect(await JourneyOpener.find(journey(), in: [scratch], asIs: true) == .init(root: scratch, revision: nil))
        try Data("changed".utf8).write(to: source.appendingPathComponent("stop.rs"))
        #expect(await JourneyOpener.find(journey(), in: [scratch], asIs: true) == nil)
    }

    /// From a link to the quoted lines, in a project that is open at another version.
    @Test(arguments: [true, false])
    func theWindowGoesToTheStep(_ alreadyOpen: Bool) async throws {
        _ = NSApplication.shared
        let scratch = scratchDirectory()
        defer { try? FileManager.default.removeItem(at: scratch) }
        let (origin, commit) = try repository(in: scratch)
        let model = AppModel(sessionURL: scratch.appendingPathComponent("state/session.json"))
        let journeys = AIJourneyModel(helper: { nil }, apiKey: { nil }, hasKey: { false },
                                      directory: scratch.appendingPathComponent("journeys"))
        let window = MainWindowController(model: model, settings: ReaderSettings(), offscreen: true, journeys: journeys)
        defer { window.close() }
        window.openProject(root: origin)
        if alreadyOpen { try #require(await mainWindowWaitUntil(model.snapshotPhase == .fullReady)) }

        let page = try JourneyPage.html(journey(revision: commit), highlights: [])
        let (shared, step) = try SharedJourney.open(try #require(links(in: page).last))
        window.receive(JourneyArrival(route: try shared.route(at: step, revision: commit)))
        let file = origin.appendingPathComponent("src/stop.rs")
        try #require(await mainWindowWaitUntil(
            model.selectedFile?.path == file.path && window.guideController.readerNote != nil
                && window.readerController.selfTestJourneySelection != nil))
        #expect(model.currentRevision == commit)
        #expect(window.readerController.selfTestJourneySelection?.contains("fn stop()") == true)
        #expect(journeys.journey?.index == 1 && journeys.journeys.count == 1 && !journeys.isStale)
        #expect(window.isPanelShown(.guide))

        // The first link again: the same route, at its first step.
        let (again, first) = try SharedJourney.open(try #require(links(in: page).first))
        window.receive(JourneyArrival(route: try again.route(at: first, revision: commit)))
        try #require(await mainWindowWaitUntil(
            model.selectedFile?.lastPathComponent == "main.rs" && journeys.journey?.index == 0
                && window.guideController.readerNote != nil))
        #expect(journeys.journeys.count == 1)

        guard alreadyOpen, let folder = ProcessInfo.processInfo.environment["CAIRN_JOURNEY_SCREENSHOTS"] else { return }
        window.showWindow(nil)
        window.window?.setContentSize(NSSize(width: 1400, height: 860))
        let content = try #require(window.window?.contentView)
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let output = URL(fileURLWithPath: folder)
        try bitmap.representation(using: .png, properties: [:])?.write(to: output.appendingPathComponent("opened.png"))
        try Data(page.utf8).write(to: output.appendingPathComponent("linked.html"))
    }
}
