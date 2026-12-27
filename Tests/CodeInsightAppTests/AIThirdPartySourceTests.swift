import AppKit
@testable import CodeInsightAI
@testable import CodeInsightApp
@testable import CodeInsightAppModel
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import CodeInsightReaderUI
import Foundation
import Testing

/// From a use in the project to the library's source: the language server's
/// answer gets a number only where the dependency directories hold it, and
/// that number is then readable, cited and linked.
@MainActor
@Test(arguments: [true, false])
func aThirdPartyDefinitionIsNumberedWhenItsDirectoryIsKnown(known: Bool) async throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("AISource-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    let project = base.appendingPathComponent("project")
    let registry = base.appendingPathComponent("registry/src")
    let dependency = registry.appendingPathComponent("index/dep-1.0/src/lib.rs")
    for directory in [project, dependency.deletingLastPathComponent()] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    try "[package]\nname='uses'\nversion='0.1.0'\n".write(
        to: project.appendingPathComponent("Cargo.toml"), atomically: true, encoding: .utf8)
    try "fn alpha() { helper(); }\n".write(to: project.appendingPathComponent("lib.rs"), atomically: true, encoding: .utf8)
    try "//! docs\n\npub fn helper() {}\n".write(to: dependency, atomically: true, encoding: .utf8)
    let provider = InProcessExactProvider(
        location: nil, externalFile: "lib.rs", externalOffset: 13,
        externalLocation: ExactLocation(file: dependency.path, byteOffset: 17, line: 3, column: 8))
    if known { provider.dependencyRoots = [registry] }
    let coordinator = ExactCoordinator(
        providerFactory: { _, _ in provider }, sandboxAvailable: { true },
        trustRegistry: TrustRegistry(fileURL: base.appendingPathComponent("trust.json")),
        checkoutStore: CheckoutStore(parentURL: base.appendingPathComponent("cache")))
    defer { coordinator.shutdown() }
    let model = AppModel(sessionURL: base.appendingPathComponent("session.json"), exactCoordinator: coordinator)
    await model.openProject(root: project).value
    let deadline = Date(timeIntervalSinceNow: 30)
    while coordinator.readiness != .ready, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let snapshot = try #require(AISnapshot(model: model))
    // Another analysis reads other directories: its reader is not handed out.
    let coverage = try #require(coordinator.coverage)
    #expect(coordinator.dependencyReader(for: coverage) != nil)
    #expect(coordinator.dependencyReader(for: .init(
        unitPrefix: coverage.unitPrefix, unitName: coverage.unitName, provider: coverage.provider,
        generation: coverage.generation + 1)) == nil)

    let answer = try await AITools.symbol("helper", path: "lib.rs", line: 1, relation: nil, step: 1, in: snapshot)
    #expect(!answer.output.contains(base.path))
    guard known else {
        #expect(answer.output.contains("dep-1.0/src/lib.rs:3 (outside the project, not readable: not in a known dependency directory)"),
                "\(answer.output)")
        #expect(snapshot.sources?[1] == nil && answer.evidence.isEmpty)
        return
    }
    #expect(answer.output.contains("dep-1.0/src/lib.rs:3 (outside the project, source @1)"), "\(answer.output)")
    #expect(answer.evidence.first?.source == 1)
    #expect(try AITools.read("@1", from: nil, to: nil, step: 2, in: snapshot).output.contains("3\tpub fn helper() {}"))

    let text = NSMutableAttributedString(string: "It locks @1, not @2 or @1:9.")
    AITurnView.linkCitations(in: text, snapshot: snapshot, color: .red)
    func link(at place: String) -> URL? {
        text.attribute(.link, at: (text.string as NSString).range(of: place).location, effectiveRange: nil) as? URL
    }
    #expect(link(at: "@1,")?.absoluteString == "cairn-ai://source/@1:3-3")
    #expect(link(at: "@2") == nil && link(at: "@1:9") == nil)
}

/// A documentation entry is cited like source; it has no line to show.
@MainActor
@Test
func aDocumentationEntryIsLinkedAndListedByItsDocset() {
    var snapshot = AISnapshot(root: URL(fileURLWithPath: "/p"), revision: nil, id: nil, files: [], source: nil, sessions: [])
    let sources = AISources()
    snapshot.sources = sources
    let source = sources.add(documentation: "os.getenv", docset: "Python", query: "os.getenv",
                             page: URL(string: "http://127.0.0.1:1/Dash/x/os.html#a")!, text: "os.getenv(key)\nReturns it.\n")
    let text = NSMutableAttributedString(string: "See @1:2 or @1:3.")
    AITurnView.linkCitations(in: text, snapshot: snapshot, color: .red)
    #expect((text.attribute(.link, at: 4, effectiveRange: nil) as? URL)?.absoluteString == "cairn-ai://source/@1:2-2")
    #expect(text.attribute(.toolTip, at: 4, effectiveRange: nil) as? String == "os.getenv · Python")
    #expect(text.attribute(.link, at: 12, effectiveRange: nil) == nil)
    let page = GuideHTML.page(GuideDraft(title: "", blocks: []), resolve: { _ in nil },
                              theme: ReaderTheme(settings: ReaderSettings()), sources: [source])
    #expect(page.contains("os.getenv · Python</li>") && !page.contains("127.0.0.1"))
    #expect(AITurnView.describe(AIToolStep(kind: .docs, subject: "os.getenv", count: 1)).contains("os.getenv"))
}

@MainActor
@Test
func aGuidePageLinksAndListsItsThirdPartySources() throws {
    let sources = AISources()
    let source = try sources.add("/deps/<dep>.rs", line: 3, label: "<dep>.rs", reader: DependencyReader(isLocal: false) {
        ($0, Array("a\nb\nc\nd\n".utf8))
    })
    var guide = AIGuideModel.Guide(path: "a.rs", contentHash: "", promptVersion: "", model: "", draft: "", createdAt: Date())
    guide.sources = [source]
    #expect(guide.sourceTarget("@1:2-4") == GuideTarget(path: "<dep>.rs", start: 2, end: 4, source: 1))
    #expect(guide.sourceTarget("@1:5") == nil && guide.sourceTarget("@2") == nil && guide.sourceTarget("a") == nil)
    let draft = GuideDraft(title: "", blocks: [.markdown(["Uses `@1:2-4`, not `@2`."])])
    let page = GuideHTML.page(draft, resolve: guide.sourceTarget, theme: ReaderTheme(settings: ReaderSettings()),
                              sources: [source])
    #expect(page.contains("data-start=\"2\" data-end=\"4\" data-source=\"1\" title=\"&lt;dep&gt;.rs\""))
    #expect(page.contains("not <code>@2</code>"))
    #expect(page.contains("&lt;dep&gt;.rs:3</li>") && !page.contains("<dep>"))
}

/// A web page is cited with its whole address, and a search that waits for a
/// yes shows its exact words.
@MainActor
@Test
func aWebPageIsNamedByItsAddressAndASearchByItsWords() throws {
    var snapshot = AISnapshot(root: URL(fileURLWithPath: "/p"), revision: nil, id: nil, files: [], source: nil, sessions: [])
    let sources = AISources()
    snapshot.sources = sources
    let page = sources.add(web: "Notes", page: URL(string: "https://example.com/n?q=1")!, text: "a\n", at: Date(timeIntervalSince1970: 0))
    let text = NSMutableAttributedString(string: "See @1.")
    AITurnView.linkCitations(in: text, snapshot: snapshot, color: .red)
    #expect(text.attribute(.toolTip, at: 4, effectiveRange: nil) as? String == "Notes, https://example.com/n?q=1 (1970-01-01)")
    var turn = AIConversationModel.Turn(id: 1, question: "q", selection: nil, snapshot: snapshot, startsConversation: true, startedAt: Date())
    turn.written = "See @1."
    #expect(turn.answerWithSources.hasSuffix("- @1: \(page.reference)"))

    let view = AITurnView(theme: ReaderTheme(settings: ReaderSettings()))
    func fields(_ view: NSView) -> [NSTextField] {
        view.isHidden ? [] : view.subviews.flatMap { ($0 as? NSTextField).map { [$0] } ?? fields($0) }
    }
    let words = "tokio " + String(repeating: "word ", count: 30)
    let request = AIWebRequest(query: words)
    view.show(turn, divided: false, pendingSearch: request)
    #expect(fields(view).contains { $0.stringValue == words && $0.maximumNumberOfLines == 0 })
    view.show(turn, divided: false)
    #expect(!fields(view).contains { $0.stringValue == words })
    for kind in [AIToolStep.Kind.webSearch, .webOpen] {
        #expect(AITurnView.describe(AIToolStep(kind: kind, subject: "x", count: 1)).contains("x"))
        #expect(!AITurnView.describe(AIToolStep(kind: kind, subject: "x", count: 1)).contains("ai.step"))
    }
}
