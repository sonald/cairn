import CodeInsightReaderCore
import Foundation

/// What a shared journey holds: the text its author released and the code it
/// quotes, with nothing about the Mac it was made on. The page carries it as
/// JSON, so a later Cairn can reopen the route.
struct SharedJourney: Codable, Equatable, Sendable {
    struct Step: Codable, Equatable, Sendable {
        var title: String
        let path: String
        let startLine: Int
        let endLine: Int
        var explanation: String
        /// In the last step, the answer to the question.
        var connection: String
        let followUp: String?
        var source: String
        /// SHA-256 of the whole file.
        let contentID: String
        var checked = false
    }

    var version = 1
    var question: String
    var steps: [Step]
    var answerChecked = false
    /// The author's own addition.
    var note = ""
    /// `owner/name` on GitHub, only when anyone can see `revision` there.
    var repository: String?
    /// The commit that holds every quoted file as quoted.
    var revision: String?
    let model: String
    let createdAt: Date

    var answer: String {
        get { steps.last?.connection ?? "" }
        set { if !steps.isEmpty { steps[steps.count - 1].connection = newValue } }
    }

    /// The steps and the answer.
    var checkCount: Int { steps.count + 1 }
    var checkedCount: Int { steps.filter(\.checked).count + (answerChecked ? 1 : 0) }
}

/// One self-contained page: it loads nothing and runs no script.
enum JourneyPage {
    /// UTF-16 offsets within a step's source.
    struct Highlight: Equatable, Sendable {
        let range: Range<Int>
        let kind: HighlightKind
    }

    static let dataID = "cairn-journey"

    /// `highlights`: per step, the spans within its `source`.
    static func html(_ journey: SharedJourney, highlights: [[Highlight]]) throws -> String {
        // No `<` in the JSON: quoted code cannot close the element it is in.
        let data = String(decoding: try journey.encoded(), as: UTF8.self)
            .replacingOccurrences(of: "<", with: "\\u003c")
        let question = GuideHTML.escape(journey.question)
        let summary = GuideHTML.escape(journey.answer.replacingOccurrences(of: "`", with: ""))
        let payload = journey.linkPayload
        let crowded = journey.steps.count > 7
        let rail = journey.steps.enumerated().map { index, step in
            let title = GuideHTML.escape(step.title.replacingOccurrences(of: "`", with: ""))
            return "<li><a href=\"#s\(index + 1)\" title=\"\(title)\"><i>\(index + 1)</i>\(crowded ? "" : "<span>\(title)</span>")</a></li>"
        }.joined()
        let steps = journey.steps.enumerated().map { index, step in
            let last = index == journey.steps.count - 1
            let open = payload.map { opening($0, at: index) } ?? ""
            return """
            <li id="s\(index + 1)" class="step"><div class="say">\(stones(index + 1))<div>\
            <h2>\(inline(step.title))</h2>\(step.checked ? "" : unchecked)\(paragraphs(step.explanation))\
            \(last ? "" : paragraphs(step.connection, "next"))</div></div>\
            \(code(step, in: journey, spans: highlights.indices.contains(index) ? highlights[index] : [], open: open))</li>
            """
        }.joined(separator: "\n")
        let note = journey.note.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        <!doctype html>
        <html lang="\(localized("journey.page.lang"))"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <title>\(question)</title>
        <meta name="description" content="\(summary)">
        <meta property="og:title" content="\(question)"><meta property="og:description" content="\(summary)">
        <meta name="generator" content="Cairn">
        <style>\(style)</style></head><body>
        <header class="in"><a class="mark" href="https://cairn.sonald.me">\(stones(4))Cairn</a><span>\(text("journey.page.kind"))</span></header>
        <main><div class="in top"><h1>\(question)</h1>
        <div class="answer"><b>\(text("journey.page.answer"))</b>\(journey.answerChecked ? "" : unchecked)\(paragraphs(journey.answer))</div>
        <p class="status">\(status(journey))</p>\(payload.map { "<p class=\"open\">\(opening($0, at: 0))<span>\(getting)</span></p>" } ?? "")</div>
        <nav class="rail"><ol class="in">\(rail)</ol></nav>
        <ol class="in route">\(steps)</ol>
        \(note.isEmpty ? "" : "<section class=\"in note\"><h2>\(text("journey.page.note"))</h2>\(paragraphs(note))</section>")
        </main><footer class="in">\(origin(journey))</footer>
        <script type="application/json" id="\(dataID)">\(data)</script>
        </body></html>
        """
    }

    private static func text(_ key: String) -> String { GuideHTML.escape(localized(key)) }

    private static var unchecked: String { "<span class=\"unchecked\">\(text("journey.page.unchecked"))</span>" }

    private static func status(_ journey: SharedJourney) -> String {
        GuideHTML.escape(journey.checkedCount == journey.checkCount
            ? localized("journey.page.allChecked")
            : localizedFormat("journey.page.someChecked", journey.checkedCount, journey.checkCount))
    }

    private static func origin(_ journey: SharedJourney) -> String {
        var lines: [String] = []
        if let repository = journey.repository, let revision = journey.revision {
            let name = GuideHTML.escape(repository)
            lines.append(GuideHTML.escape(localized("journey.page.source")).replacingOccurrences(of: "%@",
                with: "<a href=\"https://github.com/\(name)/tree/\(revision)\">\(name) @ \(revision.prefix(12))</a>"))
        } else if let revision = journey.revision {
            lines.append(GuideHTML.escape(localizedFormat("journey.page.commit", String(revision.prefix(12)))))
        }
        lines.append(GuideHTML.escape(localizedFormat(
            "journey.page.made", journey.model, journey.createdAt.formatted(.iso8601.year().month().day()))))
        return lines.map { "<p>\($0)</p>" }.joined()
    }

    private static func opening(_ payload: String, at index: Int) -> String {
        "<a class=\"go\" href=\"\(SharedJourney.scheme)://journey?step=\(index + 1)&amp;data=\(payload)\">\(text("journey.page.open"))</a>"
    }

    /// The link does nothing on a Mac without Cairn.
    private static var getting: String {
        text("journey.page.get").replacingOccurrences(of: "%@",
            with: "<a href=\"https://cairn.sonald.me/download/\">\(text("journey.page.download"))</a>")
    }

    /// Only code spans are styled; the rest of the model's text stays inert.
    private static func inline(_ text: String) -> String {
        GuideHTML.escape(text).replacing(#/`([^`\n]+)`/#) { "<code>\($0.1)</code>" }
    }

    private static func paragraphs(_ text: String, _ name: String? = nil) -> String {
        text.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }
            .map { "<p\(name.map { " class=\"\($0)\"" } ?? "")>\(inline(String($0)))</p>" }.joined()
    }

    /// As many stones as steps so far, up to seven.
    private static func stones(_ count: Int) -> String {
        let count = min(count, 7), height = 10 * count + 2
        let ovals = (0..<count).map { index in
            "<ellipse cx=\"22\" cy=\"\(height - 6 - 10 * index)\" rx=\"\(20 - index * 2)\" ry=\"4.6\"\(index == count - 1 ? " class=\"cap\"" : "")/>"
        }.joined()
        return "<svg class=\"stones\" viewBox=\"0 0 44 \(height)\" aria-hidden=\"true\">\(ovals)</svg>"
    }

    // MARK: Code

    static func link(to step: SharedJourney.Step, in journey: SharedJourney) -> String? {
        guard let repository = journey.repository, let revision = journey.revision,
              let path = step.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        // GitHub shows a Markdown file laid out, without lines, unless asked.
        let plain = ["md", "markdown"].contains((step.path as NSString).pathExtension.lowercased()) ? "?plain=1" : ""
        let lines = step.startLine == step.endLine ? "#L\(step.startLine)" : "#L\(step.startLine)-L\(step.endLine)"
        return "https://github.com/\(repository)/blob/\(revision)/\(path)\(plain)\(lines)"
    }

    private static func code(_ step: SharedJourney.Step, in journey: SharedJourney, spans: [Highlight], open: String) -> String {
        let name = GuideHTML.escape(step.path).replacingOccurrences(of: "/", with: "/<wbr>") + "<b>:\(step.startLine)</b>"
        let caption = link(to: step, in: journey).map { "<a href=\"\(GuideHTML.escape($0))\">\(name)</a>" } ?? name
        let rows = lines(step.source, spans: spans).enumerated().map { index, line in
            "<div><em>\(step.startLine + index)</em><span>\(line.isEmpty ? " " : line)</span></div>"
        }.joined()
        return """
        <figure class="code"><figcaption><span>\(caption)</span>\(open)</figcaption>\
        <div class="scroll" tabindex="0" role="region" aria-label="\(GuideHTML.escape(step.path))"><div class="lines">\(rows)</div></div></figure>
        """
    }

    /// The lines of `source` as HTML, without the indentation they share.
    static func lines(_ source: String, spans: [Highlight]) -> [String] {
        let units = Array(source.utf16)
        var ranges: [Range<Int>] = [], start = 0
        for (index, unit) in units.enumerated() where unit == 0x0A {
            ranges.append(start..<(index > start && units[index - 1] == 0x0D ? index - 1 : index))
            start = index + 1
        }
        if start < units.count { ranges.append(start..<units.count) }
        func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }
        let filled = ranges.filter { !units[$0].allSatisfy(isSpace) }
        var shared = filled.first.map { Array(units[$0].prefix(while: isSpace)) } ?? []
        for range in filled { shared = zip(shared, units[range]).prefix { $0 == $1 }.map(\.0) }
        let spans = spans.sorted { $0.range.lowerBound < $1.range.lowerBound }

        return ranges.map { range in
            func piece(_ range: Range<Int>) -> String {
                GuideHTML.escape(String(decoding: units[range], as: UTF16.self))
            }
            var out = "", cursor = min(range.lowerBound + shared.count, range.upperBound)
            for span in spans where span.range.upperBound > cursor && span.range.lowerBound < range.upperBound {
                guard let name = style(of: span.kind) else { continue }
                let from = max(span.range.lowerBound, cursor), to = min(span.range.upperBound, range.upperBound)
                guard from < to else { continue }
                out += piece(cursor..<from) + "<span class=\"\(name)\">\(piece(from..<to))</span>"
                cursor = to
            }
            return out + piece(cursor..<range.upperBound)
        }
    }

    private static func style(of kind: HighlightKind) -> String? {
        switch kind {
        case .keyword: "k"
        case .comment, .commentFigure: "c"
        case .string: "s"
        case .number, .enumMember: "n"
        case .functionName, .functionCall, .declarationTitle: "f"
        case .typeName, .macro, .attribute: "t"
        case .declarationEmphasis, .property, .parameter, .localBinding: nil
        }
    }

    private static let style = """
    :root{color-scheme:light dark;
    --paper:light-dark(#ece6da,#1b1d19);--paper2:light-dark(#e3dccd,#23261f);--card:light-dark(#f6f2ea,#262921);--ink:light-dark(#1f211d,#ece6da);--muted:light-dark(#5f5e50,#aba793);
    --ochre:light-dark(#a0570f,#e0a05a);--line:light-dark(#cbc2ae,#3d4036);
    --kw:light-dark(#7a3f86,#cfa0da);--st:light-dark(#9a4b22,#e8a37c);--cm:light-dark(#6b6858,#9c9885);--fn:light-dark(#2c5a86,#93bbe0);--ty:light-dark(#33603f,#8fbf9b);--nu:light-dark(#8a5a00,#d9b36a);
    --serif:"Iowan Old Style","Palatino Linotype",Palatino,"Songti SC","Noto Serif CJK SC","Source Han Serif SC",Georgia,serif;
    --sans:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif;
    --mono:ui-monospace,"SF Mono",SFMono-Regular,Menlo,Consolas,"PingFang SC","Microsoft YaHei",monospace}
    *{box-sizing:border-box;min-width:0}
    html{scroll-behavior:smooth;scroll-padding-top:72px;-webkit-text-size-adjust:100%}
    body{margin:0;background:var(--paper);color:var(--ink);font:16px/1.7 var(--sans);overflow-x:clip;overflow-wrap:anywhere}
    .in{max-width:1180px;margin-inline:auto;padding-inline:max(16px,3vw)}
    a{color:inherit;text-decoration-color:var(--ochre);text-underline-offset:3px}
    :focus-visible{outline:3px solid var(--ochre);outline-offset:3px}
    h1,h2{font-family:var(--serif);font-weight:500;line-height:1.25;margin:0;text-wrap:balance}
    code{font-family:var(--mono);font-size:.92em}
    p{margin:0 0 12px}ol{margin:0;list-style:none}
    header{display:flex;justify-content:space-between;align-items:center;gap:16px;padding-block:18px;font-size:14px;color:var(--muted)}
    .mark{display:flex;align-items:center;gap:9px;font:600 21px var(--serif);color:var(--ink);text-decoration:none}
    .mark .stones{width:22px;margin:0}.stones{width:44px;height:auto;margin-top:6px;fill:var(--ink)}.cap{fill:var(--ochre)}
    .top{padding-block:clamp(10px,2.4vw,30px) clamp(22px,3vw,38px)}
    h1{font-size:clamp(27px,3.6vw,42px);max-width:24em}
    .answer{margin-top:20px;max-width:46em}.answer b{margin-right:10px}.answer p{margin:6px 0 0}
    .status{margin:16px 0 0;font-size:14px;color:var(--muted)}
    .open{display:flex;flex-wrap:wrap;align-items:center;gap:8px 16px;margin:16px 0 0;font-size:14px;color:var(--muted)}
    .go{flex:none;color:var(--ochre);font:600 13px/1.5 var(--sans);white-space:nowrap}
    .open .go{background:var(--ochre);color:var(--paper);border-radius:8px;padding:7px 16px;font-size:15px;text-decoration:none}
    .unchecked{display:inline-block;border:1px solid var(--ochre);color:var(--ochre);border-radius:99px;padding:0 9px;font:13px/1.6 var(--sans);margin-bottom:8px}
    .rail{position:sticky;top:0;z-index:2;background:var(--paper2);border-block:1px solid var(--line)}
    .rail ol{display:flex}.rail li{flex:1 1 0}
    .rail a{display:flex;align-items:center;justify-content:center;gap:8px;min-height:52px;padding-inline:6px;font-size:14px;color:var(--muted);text-decoration:none}
    .rail i{flex:none;font-style:normal;display:grid;place-items:center;width:26px;height:20px;border-radius:50%;background:var(--muted);color:var(--paper2);font-size:12px;font-weight:600}
    .rail span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.rail a:hover{color:var(--ink)}
    .step{display:grid;grid-template-columns:minmax(0,5fr) minmax(0,7fr);gap:clamp(20px,3.6vw,48px);padding-block:clamp(28px,4vw,52px);border-bottom:1px solid var(--line);align-items:start}
    .say{display:grid;grid-template-columns:44px minmax(0,1fr);gap:18px}
    .step h2,.note h2{font-size:clamp(21px,2.2vw,28px);margin-bottom:12px}
    .next{border-left:3px solid var(--ochre);padding-left:12px;color:var(--muted);font-size:15px}
    .say p:last-child{margin-bottom:0}
    figure{margin:0}.code{background:var(--card);border:1px solid var(--line);border-radius:12px;overflow:hidden}
    .code figcaption{display:flex;justify-content:space-between;gap:4px 16px;flex-wrap:wrap;padding:9px 16px;border-bottom:1px solid var(--line);font:13px/1.5 var(--mono)}.code figcaption b{font-weight:400;color:var(--muted)}
    .scroll{overflow:auto;max-height:36em}.lines{font:13px/1.65 var(--mono);padding-block:10px;min-width:100%;width:max-content;overflow-wrap:normal;tab-size:4}
    .lines div{display:grid;grid-template-columns:4.4em auto;white-space:pre;padding-right:18px}
    .lines em{font-style:normal;color:var(--cm);text-align:right;padding-right:1.2em;user-select:none;-webkit-user-select:none}
    .k{color:var(--kw)}.s{color:var(--st)}.c{color:var(--cm)}.f{color:var(--fn)}.t{color:var(--ty)}.n{color:var(--nu)}
    .note{padding-block:clamp(28px,4vw,52px)}.note p{max-width:46em}
    footer{font-size:14px;color:var(--muted);padding-block:24px 36px}footer p{margin:0 0 6px}
    @media(max-width:820px){.step{grid-template-columns:minmax(0,1fr)}.rail span{display:none}.say{grid-template-columns:34px minmax(0,1fr);gap:14px}.stones{width:34px}}
    @media(prefers-reduced-motion:reduce){html{scroll-behavior:auto}}
    @media print{.rail,.open,.go{display:none}.scroll{max-height:none;overflow:visible}.lines{width:auto}.lines div{white-space:pre-wrap}.step{break-inside:avoid}}
    """
}
