import Foundation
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
