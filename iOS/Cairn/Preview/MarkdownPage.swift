import CodeInsightReaderCore
import Foundation

/// Encode Foundation's block hierarchy as semantic, selectable markup. The same
/// offline WebKit policy applies to embedded HTML and to standalone documents.
enum MarkdownPage {
    static func render(_ source: String) -> String {
        let (front, body) = frontMatter(source)
        // Match the Mac reader's flanking punctuation rule for **“引”**后.
        // Remove the temporary punctuation before rendering code and links.
        let sentinel = "\u{2E31}"
        var markdown = body
        if body.contains("**"), !body.contains(sentinel) {
            let cjk = #"[\p{Han}\p{Hangul}\p{Katakana}\p{Hiragana}]"#
            let mark = #"[[\p{P}\p{S}]&&[^*\\]]"#
            markdown = body
                .replacingOccurrences(of: "(?<=\(cjk))(\\*{2,})(?=\(mark))", with: sentinel + "$1", options: .regularExpression)
                .replacingOccurrences(of: "(?<=\(mark))(\\*{2,})(?=\(cjk))", with: "$1" + sentinel, options: .regularExpression)
        }
        guard let text = try? AttributedString(markdown: markdown,
            options: .init(failurePolicy: .returnPartiallyParsedIfPossible)) else { return "<pre>\(escape(source))</pre>" }
        let adjusted = markdown != body
        var html = front.map { "<pre>\(highlighted($0, hint: "yaml"))</pre>" } ?? ""
        var containers: [(id: Int, end: String)] = []
        var sections: [Int] = []
        var slugs: [String: Int] = [:]
        var titles: [Int: String] = [:]
        for run in text.runs {
            if let first = run.presentationIntent?.components.first, case .header = first.kind {
                titles[first.identity, default: ""] += String(text[run.range].characters)
            }
        }

        for run in text.runs {
            if Task.isCancelled { return "" }
            let parts = Array((run.presentationIntent?.components ?? []).reversed())
            let common = zip(containers, parts).prefix { $0.id == $1.identity }.count
            while containers.count > common { html += containers.removeLast().end }
            for part in parts.dropFirst(common) {
                let tag: String
                switch part.kind {
                case .header(let level) where parts.count == 1:
                    while let previous = sections.last, previous >= level {
                        html += "</details>"
                        sections.removeLast()
                    }
                    let base = slug(titles[part.identity] ?? "")
                    let count = slugs[base, default: 0]
                    slugs[base] = count + 1
                    let anchor = count == 0 ? base : "\(base)-\(count)"
                    sections.append(level)
                    html += "<details open id=\"\(anchor)\"><summary><h\(level)>"
                    containers.append((part.identity, "</h\(level)></summary>"))
                    continue
                case .header(let level): tag = "h\(level)"
                case .paragraph: tag = "p"
                case .blockQuote: tag = "blockquote"
                case .orderedList: tag = "ol"
                case .unorderedList: tag = "ul"
                case .listItem: tag = "li"
                case .table: tag = "table"
                case .tableRow, .tableHeaderRow: tag = "tr"
                case .tableCell: tag = parts.contains { if case .tableHeaderRow = $0.kind { return true }; return false } ? "th" : "td"
                case .thematicBreak: html += "<hr>"; continue
                case .codeBlock: tag = "pre"
                default: tag = "div"
                }
                html += "<\(tag)>"
                containers.append((part.identity, "</\(tag)>"))
            }
            var value = String(text[run.range].characters)
            if adjusted { value = value.replacingOccurrences(of: sentinel, with: "") }
            if case .codeBlock(let hint) = parts.last?.kind {
                html += highlighted(value, hint: hint ?? "")
            } else if parts.isEmpty {
                html += value
            } else {
                html += inline(value, run: run)
            }
        }
        return html + containers.reversed().map(\.end).joined() + String(repeating: "</details>", count: sections.count)
    }

    private static func frontMatter(_ source: String) -> (String?, String) {
        guard source.hasPrefix("---\n") || source.hasPrefix("---\r\n") else { return (nil, source) }
        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard let end = lines.indices.dropFirst().first(where: {
            ["---", "..."].contains(lines[$0].trimmingCharacters(in: .whitespaces))
        }), lines[1..<end].contains(where: { $0.contains(":") }) else { return (nil, source) }
        return (lines[1..<end].joined(separator: "\n"), lines.dropFirst(end + 1).joined(separator: "\n"))
    }

    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func slug(_ title: String) -> String {
        title.lowercased().replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: #"[^\p{L}\p{N}\p{M}\p{Pc}-]"#, with: "", options: .regularExpression)
    }

    private static func inline(_ value: String, run: AttributedString.Runs.Run) -> String {
        let style = run.inlinePresentationIntent ?? []
        if style.contains(.lineBreak) { return "<br>" }
        if style.contains(.inlineHTML) { return value }
        var html = escape(value)
        if let url = run.imageURL {
            if url.scheme == nil && url.host == nil || url.scheme == "data" {
                html = "<img src=\"\(escape(url.absoluteString))\" alt=\"\(html)\">"
            }
        } else {
            if style.contains(.code) { html = "<code>\(html)</code>" }
            if style.contains(.stronglyEmphasized) { html = "<strong>\(html)</strong>" }
            if style.contains(.emphasized) { html = "<em>\(html)</em>" }
            if style.contains(.strikethrough) { html = "<del>\(html)</del>" }
        }
        if let url = run.link, url.scheme == nil, url.host == nil {
            html = "<a href=\"\(escape(url.absoluteString))\">\(html)</a>"
        }
        return html
    }

    private static func highlighted(_ code: String, hint: String) -> String {
        let spans = CodeSnippetHighlighter.spans(for: code, languageHint: hint)
        guard !spans.isEmpty else { return escape(code) }
        let text = code as NSString
        var html = ""
        var offset = 0
        for span in spans where span.range.lowerBound >= offset && span.range.upperBound <= text.length {
            html += escape(text.substring(with: NSRange(offset..<span.range.lowerBound)))
            html += "<span class=\"s\(span.kind.rawValue)\">"
            html += escape(text.substring(with: NSRange(span.range))) + "</span>"
            offset = span.range.upperBound
        }
        return html + escape(text.substring(from: offset))
    }
}
