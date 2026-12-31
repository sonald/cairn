import CodeInsightGit
import CodeInsightReaderCore
import Foundation
import Testing
@testable import CodeInsightApp

@MainActor
struct JourneyPageTests {
    private let commit = String(repeating: "a1", count: 20)

    private func journey() -> SharedJourney {
        SharedJourney(
            question: "Why <b>stop</b> & ask?",
            steps: [
                .init(title: "Stop", path: "src/a b#1.rs", startLine: 7, endLine: 8, explanation: "Calls `stop<T>()`.",
                      connection: "Then the page.", followUp: nil,
                      source: "    let a = \"</script><script>alert(1)</script>\";\n\tb();\n", contentID: "00", checked: true),
                .init(title: "Read", path: "docs/README.md", startLine: 3, endLine: 3, explanation: "One.\n\nTwo.",
                      connection: "It keeps the conversation.", followUp: "And then?", source: "text\n", contentID: "11"),
            ],
            model: "fixture", createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func embedded(in html: String) throws -> SharedJourney {
        let start = try #require(html.range(of: "id=\"\(JourneyPage.dataID)\">")?.upperBound)
        let end = try #require(html.range(of: "</script>", range: start..<html.endIndex)?.lowerBound)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(SharedJourney.self, from: Data(html[start..<end].utf8))
    }

    @Test func thePageRunsNothingAndCarriesTheRoute() throws {
        let html = try JourneyPage.html(journey(), highlights: [])
        #expect(try embedded(in: html) == journey())
        // The one script element is the data, whatever the quoted code says.
        #expect(html.components(separatedBy: "<script").count == 2)
        #expect(html.components(separatedBy: "</script>").count == 2)
        #expect(html.contains("default-src 'none'; style-src 'unsafe-inline'\""))
        #expect(html.contains("Why &lt;b&gt;stop&lt;/b&gt; &amp; ask?"))
        #expect(html.contains("<code>stop&lt;T&gt;()</code>"))
        #expect(html.contains("<p>One.</p><p>Two.</p>"))
        #expect(!html.contains("github.com"))
    }

    @Test func onlyAPublishedCommitIsLinked() throws {
        let draft = JourneyShareDraft(journey: journey())
        let source = PublishedSource(commit: commit, repository: "sonald/cairn")
        draft.origin = .published(source)
        var html = try draft.page()
        #expect(html.contains("https://github.com/sonald/cairn/blob/\(commit)/src/a%20b%231.rs#L7-L8"))
        #expect(html.contains("https://github.com/sonald/cairn/blob/\(commit)/docs/README.md?plain=1#L3\""))
        #expect(try embedded(in: html).repository == "sonald/cairn")

        // The name of a repository that may be private stays off the page.
        draft.origin = .unconfirmed(source)
        html = try draft.page()
        #expect(!html.contains("sonald/cairn"))
        #expect(try embedded(in: html).revision == commit)

        draft.origin = .uncommitted
        #expect(try embedded(in: draft.page()).revision == nil)
    }

    @Test func uncheckedPartsAreMarkedAndEditsStayInTheCopy() throws {
        let draft = JourneyShareDraft(journey: journey())
        let mark = "class=\"unchecked\""
        // The answer and the second step.
        #expect(try draft.page().components(separatedBy: mark).count == 3)
        #expect(draft.journey.checkedCount == 1 && draft.journey.checkCount == 3)
        draft.journey.answer = "Checked answer."
        draft.journey.answerChecked = true
        draft.journey.steps[1].checked = true
        draft.journey.note = "Tried it."
        let html = try draft.page()
        #expect(!html.contains(mark))
        #expect(html.contains("<p>Checked answer.</p>") && html.contains("<p>Tried it.</p>"))
        #expect(!html.contains("It keeps the conversation."))
        #expect(html.contains(localized("journey.page.allChecked")))
    }

    @Test func codeLosesSharedIndentationAndKeepsColors() {
        let source = "    if x {\r\n\n      \"é😀\"\n    }"
        let quote = 13 + 6
        let lines = JourneyPage.lines(source, spans: [
            .init(range: 4..<6, kind: .keyword), .init(range: 7..<8, kind: .parameter),
            .init(range: quote..<quote + 5, kind: .string),
        ])
        #expect(lines == ["<span class=\"k\">if</span> x {", "", "  <span class=\"s\">&quot;é😀&quot;</span>", "}"])
        // A comment over several lines is colored on each of them.
        #expect(JourneyPage.lines("/* a\n b */ c", spans: [.init(range: 0..<10, kind: .comment)])
            == ["<span class=\"c\">/* a</span>", "<span class=\"c\"> b */</span> c"])
    }

    @Test func theFileNameIsPlain() {
        var value = journey()
        value.question = "src/a.rs:3\nwhy?"
        #expect(JourneyShareDraft(journey: value).fileName == "src a.rs 3 why?.html")
    }

    /// `site/j/` rebuilds shared pages from what it knows, so it has to know all the app writes.
    @Test func theReadingPageKnowsWhatThePageUses() throws {
        let site = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../site/j").standardized
        let viewer = try String(contentsOf: site.appending(path: "viewer.js"), encoding: .utf8)
        let style = try String(contentsOf: site.appending(path: "page.css"), encoding: .utf8)
        let draft = JourneyShareDraft(journey: journey())
        draft.origin = .published(PublishedSource(commit: commit, repository: "sonald/cairn"))
        draft.journey.note = "Tried it."
        let html = try draft.page()
        let inline = try #require(html.firstMatch(of: #/<style>\s*([\s\S]*?)\s*<\/style>/#))
        #expect(style.trimmingCharacters(in: .whitespacesAndNewlines) == String(inline.1))
        let body = try #require(html.range(of: "<body>")).upperBound
        let known = Set(viewer.matches(of: #/[a-z0-9]+/#).map { String($0.0) })
        for match in html[body...].matches(of: #/<([a-z0-9]+)(?: [^>]*?class="([^"]*)")?/#) where match.1 != "script" {
            #expect(known.contains(String(match.1)), "element \(match.1)")
            for name in (match.2 ?? "").split(separator: " ") { #expect(known.contains(String(name)), "class \(name)") }
        }
    }
}
