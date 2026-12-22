import AppKit
@testable import CodeInsightAI
import CodeInsightReaderCore
import Testing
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

/// The rule after "New conversation" reaches the panel's edge.
@MainActor
@Test
func aiConversationDividerSpansTheRow() throws {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let view = AITurnView(theme: ReaderTheme(settings: ReaderSettings()))
    window.contentView = view
    view.widthAnchor.constraint(equalToConstant: 400).isActive = true
    let snapshot = AISnapshot(root: URL(fileURLWithPath: "/"), revision: nil, id: nil, files: [], source: nil, sessions: [])
    view.show(.init(id: 1, question: "q", selection: nil, snapshot: snapshot, startsConversation: true, startedAt: Date()), divided: true)
    view.layoutSubtreeIfNeeded()
    let row = try #require(view.arrangedSubviews.first as? NSStackView)
    let line = try #require(row.arrangedSubviews.last as? NSBox)
    #expect(line.frame.maxX == 400)
}
