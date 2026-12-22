import Foundation
@preconcurrency import libxml2

/// One entry of a documentation page as plain text: what the documentation
/// panel shows there, without navigation, images or anything hidden; a closed
/// `<details>`, such as Go's examples, opens there with a click. The OS
/// parser reads the page; nothing it refers to is loaded or run.
enum DocumentationText {
    static let columns = 100
    /// Far deeper than any documentation page; the walk is recursive.
    private static let maxDepth = 400

    private typealias Node = UnsafeMutablePointer<xmlNode>

    /// `fragment` is the address's as written, not decoded: Dash stores it so
    /// in the page (`//dash_ref_example%2DGetenv/Sample/Getenv/0`). Without
    /// one, or for the page's own title, the text is the whole page.
    /// `isMissing`: the page has no such anchor; the text is the whole page.
    static func extract(_ page: Data, fragment: String?) -> (text: String, isMissing: Bool)? {
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue
            | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_NODEFDTD.rawValue
        // Otherwise the page names its encoding.
        let encoding = String(data: page, encoding: .utf8) == nil ? nil : "UTF-8"
        guard let length = Int32(exactly: page.count),
              let document = page.withUnsafeBytes({
                  htmlReadMemory($0.bindMemory(to: CChar.self).baseAddress, length, nil, encoding, Int32(options))
              })
        else { return nil }
        defer { xmlFreeDoc(document) }
        guard let root = xmlDocGetRootElement(document) else { return nil }

        var isMissing = false
        if let fragment, !fragment.isEmpty {
            let names = [fragment, fragment.removingPercentEncoding ?? fragment]
            if let anchor = first(in: root, where: { node in
                names.contains { $0 == attribute("id", node) || $0 == attribute("name", node) }
            }) {
                if let entry = entry(at: anchor) {
                    var writer = Writer()
                    for node in entry { writer.write(node) }
                    if let text = writer.text { return (text, false) }
                }
            } else {
                isMissing = true
            }
        }
        let main = first(in: root) { name($0) == "main" || attribute("role", $0) == "main" }
        var writer = Writer()
        // Around the main part there is only the site's own furniture.
        if main == nil { writer.skipped.formUnion(["header", "aside"]) }
        writer.write(main ?? first(in: root) { name($0) == "body" } ?? root)
        return writer.text.map { ($0, isMissing) }
    }

    // MARK: Finding the entry

    /// The elements that make up what `anchor` names; nil for the whole page.
    /// Dash puts an empty `<a>` before or into the entry's first element;
    /// other docsets put the id on that element.
    private static func entry(at anchor: Node) -> [Node]? {
        var start = anchor
        while true {
            let isBlank = isBlank(start), next = nextElement(start)
            // rustdoc: a variant or field, then its description.
            if !isBlank, let next, attribute("class", next)?.split(separator: " ").contains("docblock") == true {
                return [start, next]
            }
            guard isBlank || !blocks.contains(name(start)) else { break }
            guard let further = (isBlank ? next : nil) ?? parent(start) else { return nil }
            start = further
        }
        // rustdoc: `<details><summary>signature</summary>description</details>`.
        var ancestor = parent(start)
        while let at = ancestor {
            if name(at) == "summary" { return parent(at).map { [$0] } }
            ancestor = parent(at)
        }
        switch name(start) {
        case "html", "body", "main", "h1": return nil
        case "dt":
            // A term's descriptions, up to the next term.
            var entry = [start], described = false
            for node in followingElements(start) {
                if name(node) == "dt", described { break }
                described = described || name(node) == "dd"
                entry.append(node)
            }
            return entry
        case "td", "th":
            return parent(start).map { [$0] }
        default:
            guard let level = headingLevel(start) else { return [start] }
            // What follows, up to the next heading of its rank.
            var heading = start
            while true {
                let section = followingElements(heading).prefix { node in
                    first(in: node, where: { headingLevel($0) != nil }).flatMap(headingLevel).map { $0 > level } ?? true
                }
                if section.contains(where: { !isBlank($0) }) { return [heading] + section }
                guard let wrapper = parent(heading), !["html", "body", "main"].contains(name(wrapper)) else { return [start] }
                heading = wrapper
            }
        }
    }

    private static func followingElements(_ node: Node) -> [Node] {
        var elements: [Node] = [], next = node.pointee.next
        while let at = next {
            if at.pointee.type == XML_ELEMENT_NODE { elements.append(at) }
            next = at.pointee.next
        }
        return elements
    }

    /// The element right after `node`, nil when text comes first.
    private static func nextElement(_ node: Node) -> Node? {
        var next = node.pointee.next
        while let at = next {
            if at.pointee.type == XML_ELEMENT_NODE { return at }
            if at.pointee.type == XML_TEXT_NODE, !isBlank(at) { return nil }
            next = at.pointee.next
        }
        return nil
    }

    private static func parent(_ node: Node) -> Node? {
        node.pointee.parent.flatMap { $0.pointee.type == XML_ELEMENT_NODE ? $0 : nil }
    }

    /// In document order, `root` included. Not recursive.
    private static func first(in root: Node, where matches: (Node) -> Bool) -> Node? {
        var node = root
        while true {
            if matches(node) { return node }
            if node.pointee.type == XML_ELEMENT_NODE, let child = node.pointee.children {
                node = child
                continue
            }
            while node != root, node.pointee.next == nil {
                guard let up = node.pointee.parent else { return nil }
                node = up
            }
            guard node != root, let next = node.pointee.next else { return nil }
            node = next
        }
    }

    private static func isBlank(_ node: Node) -> Bool {
        first(in: node) { $0.pointee.type == XML_TEXT_NODE && !content($0).allSatisfy(\.isWhitespace) } == nil
    }

    private static func headingLevel(_ node: Node) -> Int? {
        let name = name(node)
        guard name.count == 2, name.first == "h", let level = name.last?.wholeNumberValue, (1...6).contains(level) else { return nil }
        return level
    }

    private static func name(_ node: Node) -> String {
        guard node.pointee.type == XML_ELEMENT_NODE, let name = node.pointee.name else { return "" }
        return String(cString: name).lowercased()
    }

    private static func attribute(_ name: String, _ node: Node) -> String? {
        guard node.pointee.type == XML_ELEMENT_NODE, let value = xmlGetProp(node, name) else { return nil }
        defer { xmlFree(value) }
        return String(cString: value)
    }

    private static func content(_ node: Node) -> String {
        node.pointee.content.map { String(cString: $0) } ?? ""
    }

    private static let blocks: Set<String> = [
        "address", "article", "aside", "blockquote", "body", "caption", "center", "dd", "details", "div", "dl", "dt",
        "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hr", "html",
        "li", "main", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul",
    ]

    // MARK: Writing text

    private struct Writer {
        var skipped: Set<String> = [
            "head", "script", "style", "template", "noscript", "iframe", "object", "embed", "svg", "img", "video", "audio",
            "canvas", "button", "input", "select", "textarea", "nav", "footer",
        ]
        private var lines: [String] = []
        private var paragraph = ""
        private var indent = 0
        /// `- ` or `## ` before the next line written.
        private var marker = ""
        private var isInCode = false
        private var isInCell = false

        /// nil when nothing was written.
        var text: String? { lines.isEmpty ? nil : lines.joined(separator: "\n") + "\n" }

        mutating func write(_ node: Node) {
            write(node, depth: 0)
            flush()
        }

        private mutating func write(_ node: Node, depth: Int) {
            if node.pointee.type == XML_TEXT_NODE || node.pointee.type == XML_CDATA_SECTION_NODE {
                paragraph += content(node)
                return
            }
            let name = name(node)
            guard !name.isEmpty, depth < maxDepth, !skipped.contains(name), !isHidden(node) else { return }
            func writeChildren(_ writer: inout Writer) {
                var child = node.pointee.children
                while let at = child {
                    writer.write(at, depth: depth + 1)
                    child = at.pointee.next
                }
            }
            switch name {
            case "br" where !isInCell:
                flush()
            case "code" where !isInCode:
                isInCode = true
                paragraph += "`"
                writeChildren(&self)
                paragraph += "`"
                isInCode = false
            case "td", "th":
                let outer = isInCell
                isInCell = true
                writeChildren(&self)
                isInCell = outer
                if nextElement(node) != nil { paragraph += " | " }
            case _ where isInCell && blocks.contains(name):
                // A cell stays on its row's line.
                paragraph += " "
                writeChildren(&self)
                paragraph += " "
            case "pre":
                flush()
                isInCode = true
                writeChildren(&self)
                isInCode = false
                flushPreformatted()
            case "li":
                flush()
                marker = "- "
                indent += 2
                writeChildren(&self)
                flush()
                indent -= 2
                marker = ""
            case "dd", "blockquote":
                flush()
                indent += 2
                writeChildren(&self)
                flush()
                indent -= 2
            case _ where headingLevel(node) != nil:
                flush()
                // The heading itself is not code, however it is marked up.
                isInCode = true
                writeChildren(&self)
                isInCode = false
                if !paragraph.allSatisfy(\.isWhitespace) {
                    marker = String(repeating: "#", count: headingLevel(node)!) + " "
                }
                flush()
            case _ where blocks.contains(name):
                flush()
                writeChildren(&self)
                flush()
            default:
                // Sphinx puts the colon between a name and its type in its styles.
                if attribute("class", node) == "classifier" { paragraph += " : " }
                writeChildren(&self)
            }
        }

        /// What the panel does not show, and marks that only serve as links.
        private func isHidden(_ node: Node) -> Bool {
            if attribute("hidden", node) != nil { return true }
            if let style = attribute("style", node)?.lowercased().filter({ !$0.isWhitespace }),
               style.contains("display:none") || style.contains("visibility:hidden") { return true }
            guard name(node) == "a" else { return false }
            if attribute("class", node)?.split(separator: " ").contains("src") == true { return true }
            var text = ""
            _ = first(in: node) { if $0.pointee.type == XML_TEXT_NODE { text += content($0) }; return text.count > 8 }
            return ["¶", "§", "#"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        /// Zero-width and direction characters would reach the model unseen.
        private mutating func takeParagraph() -> String {
            defer { paragraph = "" }
            return String(String.UnicodeScalarView(paragraph.unicodeScalars.filter { $0.properties.generalCategory != .format }))
        }

        private mutating func flush() {
            let words = takeParagraph().split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty else { return }
            var line = margin()
            var isEmpty = true
            for word in words {
                if !isEmpty, line.count + 1 + word.count > columns {
                    lines.append(line)
                    line = String(repeating: " ", count: indent)
                    isEmpty = true
                }
                line += (isEmpty ? "" : " ") + word
                isEmpty = false
            }
            lines.append(line)
        }

        private mutating func flushPreformatted() {
            var code = takeParagraph().split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            while let last = code.last, last.allSatisfy(\.isWhitespace) { code.removeLast() }
            while let first = code.first, first.allSatisfy(\.isWhitespace) { code.removeFirst() }
            guard !code.isEmpty else { return }
            lines.append(margin() + "```")
            let margin = String(repeating: " ", count: indent)
            lines += code.map { margin + $0 }
            lines.append(margin + "```")
        }

        /// The indentation, with the marker hanging in it.
        private mutating func margin() -> String {
            defer { marker = "" }
            return String(repeating: " ", count: marker == "- " ? indent - 2 : indent) + marker
        }
    }
}
