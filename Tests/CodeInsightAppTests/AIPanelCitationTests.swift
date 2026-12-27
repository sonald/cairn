import AppKit
@testable import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import Testing
import WebKit
@testable import CodeInsightApp

/// Markdown links the model writes around a citation open the cited file.
@MainActor
@Test
func aiMarkdownLinkCitationsNameAFileAndLine() throws {
    func cited(_ href: String) -> String? {
        AIPanelController.citation(in: URL(string: href)!).map { "\($0.path)|\($0.line.map(String.init) ?? "-")" }
    }
    #expect(cited("src/freehand/session.py:581-583") == "src/freehand/session.py|581")
    #expect(cited("session.py:581") == "session.py|581")
    #expect(cited("src/a.py#L12-L20") == "src/a.py|12")
    #expect(cited("src/a.py") == "src/a.py|-")
    #expect(cited("src/%E6%96%87%E4%BB%B6.md:3") == "src/文件.md|3")
}

/// The model writes both the text and the address of a web link: the whole
/// address shows before it opens, query included, and a look-alike host in
/// its encoded form.
@MainActor
@Test
func aiWebLinksShowTheirWholeAddressBeforeOpening() throws {
    let address = "https://example.com/page?q=" + String(repeating: "secret", count: 40)
    let alert = AIPanelController.linkAlert(try #require(URL(string: address)))
    #expect(alert.informativeText == address)
    #expect(alert.messageText.contains("example.com"))
    #expect(alert.buttons.count == 2)
    let lookalike = AIPanelController.linkAlert(try #require(URL(string: "https://\u{0430}pple.com/")))
    #expect(lookalike.informativeText.contains("xn--"))
}

/// A question from a file guide names its file; one that arrives after
/// another file came to the front is dropped, not asked about that file.
@MainActor
@Test
func guideQuestionsNameTheirFileAndNoOther() throws {
    final class Click: WKScriptMessage {
        override var body: Any { ["ask": "Why is there a cache?"] }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("guide-ask-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let snapshot = AISnapshot(root: root, revision: nil, id: nil, files: ["a.rs", "b.rs"], source: nil, sessions: [])
    for (path, question) in [("a.rs", "Why is there a cache?"), ("b.rs", "Who calls this?")] {
        try "fn f() {}\n".write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        let guide = AIGuideModel.Guide(path: path, contentHash: "", promptVersion: "", model: "",
                                       draft: "```ask\n\(question)\n```\n", createdAt: Date())
        let key = AIGuideModel.hash(Array((root.resolvingSymlinksInPath().standardizedFileURL.path + "\n" + path).utf8))
        try JSONEncoder().encode(guide).write(to: root.appendingPathComponent(key + ".json"))
    }
    let guides = AIGuideModel(hasKey: { false }, directory: root)
    let controller = GuidePanelController(guides: guides, appModel: AppModel())
    controller.loadViewIfNeeded()
    var asked: [String] = []
    controller.onAsk = { asked.append($0) }

    guides.show(path: "a.rs", in: snapshot)
    try #require(guides.guide != nil)
    controller.userContentController(WKUserContentController(), didReceive: Click())
    #expect(asked == ["a.rs\nWhy is there a cache?"])

    guides.show(path: "b.rs", in: snapshot)
    try #require(guides.guide != nil)
    controller.userContentController(WKUserContentController(), didReceive: Click())
    #expect(asked.count == 1)
}

/// Under an answer whose code reads differently in the version showing: what
/// differs, and its question again. A question that follows another means
/// little on its own, so it is not offered.
@MainActor
@Test
func anAnswerWhoseCodeDiffersSaysSoAndOffersItsQuestionAgain() throws {
    let view = AITurnView(theme: ReaderTheme(settings: ReaderSettings()))
    var asked = 0
    view.onAskAgain = { asked += 1 }
    func shown<T: NSControl>(_ type: T.Type, _ text: (T) -> String) -> [T] {
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        return all(view).compactMap { $0 as? T }.filter { text($0).contains("5823243") && !$0.isHiddenOrHasHiddenAncestor }
    }
    var difference = AICitedCode.Difference(snapshot: SnapshotID(rawValue: UUID()))
    view.show(difference, in: "5823243", canAskAgain: true)
    #expect(shown(NSTextField.self, \.stringValue).isEmpty && shown(NSButton.self, \.title).isEmpty)

    difference.changed = ["one", "two", "three", "four", "five", "six"]
    difference.missing = ["gone"]
    view.show(difference, in: "5823243", canAskAgain: true)
    let text = try #require(shown(NSTextField.self, \.stringValue).first).stringValue
    #expect(text.contains("four") && !text.contains("five") && text.contains("2") && text.contains("gone"))
    try #require(shown(NSButton.self, \.title).first).performClick(nil)
    #expect(asked == 1)

    view.show(difference, in: "5823243", canAskAgain: false)
    #expect(shown(NSTextField.self, \.stringValue).count == 1 && shown(NSButton.self, \.title).isEmpty)
    view.show(nil, in: "5823243", canAskAgain: true)
    #expect(shown(NSTextField.self, \.stringValue).isEmpty)
}

/// The questions an answer offers are buttons that say all of it, over the place they are about.
@MainActor
@Test
func offeredQuestionsAreButtonsThatWrapToThePanel() throws {
    let view = AITurnView(theme: ReaderTheme(settings: ReaderSettings()))
    let long = AINextQuestion(text: String(repeating: "Who else writes to this cache? ", count: 6), place: "Sources/App/Cache.swift:12")
    let short = AINextQuestion(text: "Why?", place: "a.swift:3")
    var asked: [AINextQuestion] = []
    view.onAskNext = { asked.append($0) }
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    func button(_ next: AINextQuestion) -> NSButton? {
        all(view).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == next.text && !$0.isHiddenOrHasHiddenAncestor }
    }
    view.show(next: [long, short])
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 900))
    host.place(view, top: 0, sides: 0)
    host.layoutSubtreeIfNeeded()
    let first = try #require(button(long)), second = try #require(button(short))
    #expect(first.frame.width == second.frame.width && first.frame.width > 300 && first.frame.height > second.frame.height + 30)
    let labels = all(first).compactMap { $0 as? NSTextField }
    #expect(labels.map(\.stringValue) == [long.text, "Cache.swift:12"] && first.toolTip == long.place)
    #expect(labels.allSatisfy { first.bounds.contains($0.convert($0.bounds, to: first)) })
    // A click on the words is one on the button.
    let words = try #require(labels.first)
    #expect(host.hitTest(words.convert(NSPoint(x: 5, y: 5), to: host)) === first)
    first.performClick(nil)
    #expect(asked == [long])

    view.show(next: [])
    #expect(button(long) == nil && button(short) == nil)
}
