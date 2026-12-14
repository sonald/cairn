@preconcurrency import AppKit
import CodeInsightReaderCore
@preconcurrency import libxml2

/// Colors code-like excerpts with the reader's syntax palette.
@MainActor
package enum CodeTextPreviewStyler {
    /// Colors spans over an attributed string whose UTF-16 offsets start at
    /// `offset`; `emphasisFont` marks section headers.
    package static func apply(
        _ spans: [TextFormatSpan],
        to string: NSMutableAttributedString,
        offset: Int = 0,
        theme: ReaderTheme,
        emphasisFont: NSFont?
    ) {
        guard !spans.isEmpty else { return }
        var colors: [HighlightKind: NSColor] = [:]
        let characters = string.string as NSString
        let holeColor = theme.chromeHeaderColor
        var holeStart: Int?
        string.beginEditing()
        for span in spans {
            let range = NSRange(location: offset + span.range.lowerBound, length: span.range.count)
            guard NSMaxRange(range) <= string.length else { continue }
            // Template holes (`{{ }}`, `{% %}`) read as chips within prose.
            if span.kind == .macro, range.length > 0 {
                if characters.character(at: range.location) == 0x7B {
                    holeStart = range.location
                } else if let start = holeStart, characters.character(at: NSMaxRange(range) - 1) == 0x7D {
                    string.addAttribute(.backgroundColor, value: holeColor,
                                        range: NSRange(location: start, length: NSMaxRange(range) - start))
                    holeStart = nil
                }
            }
            let color = colors[span.kind] ?? theme.color(for: span.kind)
            colors[span.kind] = color
            string.addAttribute(.foregroundColor, value: color, range: range)
            if span.kind == .declarationTitle, let emphasisFont {
                string.addAttribute(.font, value: emphasisFont, range: range)
            }
        }
        string.endEditing()
    }
}

/// A TextKit 1 view (text blocks and tables need it) that centers a
/// readable column instead of stretching prose across wide windows.
///
/// Headings fold their section, up to the next heading of the same or a
/// higher level. The view keeps the whole rendered document and shows it
/// without folded sections; selection, copy and anchors map back to it.
/// (Hiding glyphs instead breaks text blocks: hidden line breaks no longer
/// break lines, so the next heading lands inside the folded block.)
@MainActor
package final class MarkdownPreviewTextView: NSTextView {
    package static let readableWidth: CGFloat = 780
    package static let minimumInset: CGFloat = 28

    /// The whole rendered document; the storage shows it minus `foldedSections`.
    package private(set) var document = NSAttributedString()
    /// Folded headings, by where their paragraph starts in `document`.
    package private(set) var foldedHeadings: Set<Int> = []
    /// Folded sections in `document`, sorted and disjoint.
    private var foldedSections: [NSRange] = []
    private var hoveredHeading: Int?
    private var hoverArea: NSTrackingArea?

    package convenience init() {
        self.init(usingTextLayoutManager: false)
    }

    override package func setFrameSize(_ newSize: NSSize) {
        let horizontal = max(Self.minimumInset, (newSize.width - Self.readableWidth) / 2)
        if abs(textContainerInset.width - horizontal) > 0.5 {
            textContainerInset = NSSize(width: horizontal, height: 28)
        }
        super.setFrameSize(newSize)
    }

    /// Shows a rendered document; a restyle of the same text keeps folds
    /// and selection.
    package func show(_ attributed: NSAttributedString) {
        let restyle = attributed.string == document.string
        let selection = restyle ? selectedRanges.map { documentRange(of: $0.rangeValue) } : []
        if !restyle { foldedHeadings = [] }
        document = attributed
        refold(selecting: selection)
    }

    /// The heading whose section holds the shown character `index`.
    package func heading(containing index: Int) -> Int? {
        let location = min(documentIndex(of: index, afterFold: false), document.length - 1)
        guard location >= 0 else { return nil }
        var found: Int?
        document.enumerateAttribute(.markdownHeadingLevel, in: NSRange(location: 0, length: location + 1),
                                    options: .reverse) { value, range, stop in
            // A caret at a fold point belongs to the folded heading, not to
            // a heading hidden inside its section.
            guard value != nil, !foldedSections.contains(where: { NSLocationInRange(range.location, $0) })
            else { return }
            found = paragraphStart(range.location)
            stop.pointee = true
        }
        return found
    }

    @discardableResult
    package func toggleHeadingFold(at start: Int) -> Bool {
        guard let section = sectionRange(ofHeadingAt: start), section.length > 0 else { return false }
        if foldedHeadings.remove(start) == nil { foldedHeadings.insert(start) }
        refold(selecting: selectedRanges.map { documentRange(of: $0.rangeValue) })
        return true
    }

    /// Unfolds what hides the heading `fragment` names and returns its shown
    /// range.
    package func revealAnchor(_ fragment: String) -> NSRange? {
        guard let range = MarkdownPreviewRenderer.anchorRange(for: fragment, in: document) else { return nil }
        let hiding = foldedHeadings.filter { sectionRange(ofHeadingAt: $0).map { NSLocationInRange(range.location, $0) } ?? false }
        if !hiding.isEmpty {
            foldedHeadings.subtract(hiding)
            refold(selecting: selectedRanges.map { documentRange(of: $0.rangeValue) })
        }
        return shownRange(of: range)
    }

    /// Copy takes folded sections inside the selection from the document.
    override package func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard !foldedSections.isEmpty else { return super.writeSelection(to: pboard, types: types) }
        let text = NSMutableAttributedString()
        for value in selectedRanges where value.rangeValue.length > 0 {
            if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
            text.append(document.attributedSubstring(from: documentRange(of: value.rangeValue)))
        }
        guard text.length > 0 else { return false }
        pboard.clearContents()
        if let rtf = text.rtf(from: NSRange(location: 0, length: text.length)) {
            pboard.setData(rtf, forType: .rtf)
        }
        return pboard.setString(text.string, forType: .string)
    }

    private func refold(selecting selection: [NSRange]) {
        var merged: [NSRange] = []
        for range in foldedHeadings.compactMap(sectionRange(ofHeadingAt:)).sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, range.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else {
                merged.append(range)
            }
        }
        foldedSections = merged
        let shown = NSMutableAttributedString(attributedString: document)
        for range in foldedSections.reversed() { shown.deleteCharacters(in: range) }
        textStorage?.setAttributedString(shown)
        let ranges = selection.map { NSValue(range: shownRange(of: $0)) }
        if !ranges.isEmpty { setSelectedRanges(ranges, affinity: .downstream, stillSelecting: false) }
        needsDisplay = true
        // Attachments moved: restart from their new places.
        for token in playingImages.values { token.cancelled = true }
        playingImages = [:]
        updateAnimations()
    }

    // MARK: Animated images

    private final class AnimationToken { var cancelled = false }
    /// Animations playing, by attachment; a cancelled one stops at its next frame.
    private var playingImages: [ObjectIdentifier: AnimationToken] = [:]

    /// Plays the animated images on screen and stops the rest. ImageIO decodes
    /// one frame at a time, so a long animation costs one frame of memory.
    func updateAnimations() {
        var wanted: [ObjectIdentifier: (attachment: PreviewImageAttachment, location: Int)] = [:]
        if let window, window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor,
           !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let layoutManager, let textContainer, let storage = textStorage {
            let rect = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
            let glyphs = layoutManager.glyphRange(forBoundingRect: rect, in: textContainer)
            let characters = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            storage.enumerateAttribute(.attachment, in: characters) { value, range, _ in
                guard let attachment = value as? PreviewImageAttachment, attachment.animation != nil else { return }
                wanted[ObjectIdentifier(attachment)] = (attachment, range.location)
            }
        }
        for (key, token) in playingImages where wanted[key] == nil {
            token.cancelled = true
            playingImages[key] = nil
        }
        for (key, item) in wanted where playingImages[key] == nil {
            playingImages[key] = play(item.attachment, at: item.location)
        }
    }

    private func play(_ attachment: PreviewImageAttachment, at location: Int) -> AnimationToken {
        let token = AnimationToken()
        guard let data = attachment.animation else { return token }
        let options = [kCGImageAnimationStartIndex as String: attachment.frameIndex] as CFDictionary
        // ImageIO calls the block on the main queue, at the file's frame delays.
        CGAnimateImageDataWithBlock(data as CFData, options) { [weak self] index, frame, stop in
            guard !token.cancelled, let self else {
                stop.pointee = true
                return
            }
            attachment.show(frame: frame, at: index)
            self.layoutManager?.invalidateDisplay(forCharacterRange: NSRange(location: location, length: 1))
        }
        return token
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSView.boundsDidChangeNotification, object: nil)
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window, let clipView = enclosingScrollView?.contentView {
            clipView.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(animationVisibilityChanged),
                               name: NSView.boundsDidChangeNotification, object: clipView)
            center.addObserver(self, selector: #selector(animationVisibilityChanged),
                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        updateAnimations()
    }

    override package func viewDidHide() {
        super.viewDidHide()
        updateAnimations()
    }

    override package func viewDidUnhide() {
        super.viewDidUnhide()
        updateAnimations()
    }

    @objc private func animationVisibilityChanged() {
        updateAnimations()
    }

    /// Text after the heading's paragraph, up to the next heading of the
    /// same or a higher level.
    private func sectionRange(ofHeadingAt start: Int) -> NSRange? {
        guard start < document.length,
              let level = document.attribute(.markdownHeadingLevel, at: start, effectiveRange: nil) as? Int
        else { return nil }
        let body = NSMaxRange((document.string as NSString).paragraphRange(for: NSRange(location: start, length: 0)))
        var end = document.length
        document.enumerateAttribute(.markdownHeadingLevel,
                                    in: NSRange(location: body, length: document.length - body)) { value, range, stop in
            guard let next = value as? Int, next <= level else { return }
            end = paragraphStart(range.location)
            stop.pointee = true
        }
        return NSRange(location: body, length: end - body)
    }

    private func paragraphStart(_ index: Int) -> Int {
        (document.string as NSString).paragraphRange(for: NSRange(location: index, length: 0)).location
    }

    /// A document index shown at `index`; at a fold point, `afterFold`
    /// picks the end of the folded section rather than its start.
    private func documentIndex(of index: Int, afterFold: Bool) -> Int {
        var result = index
        for range in foldedSections {
            guard range.location < result || (afterFold && range.location == result) else { break }
            result += range.length
        }
        return result
    }

    private func documentRange(of range: NSRange) -> NSRange {
        let lower = documentIndex(of: range.location, afterFold: false)
        let upper = range.length == 0 ? lower : documentIndex(of: NSMaxRange(range), afterFold: true)
        return NSRange(location: lower, length: upper - lower)
    }

    /// Where a document index shows; folded text collapses to its fold point.
    private func shownIndex(of index: Int) -> Int {
        var removed = 0
        for range in foldedSections {
            if NSMaxRange(range) <= index {
                removed += range.length
            } else {
                if range.location < index { removed += index - range.location }
                break
            }
        }
        return index - removed
    }

    private func shownRange(of range: NSRange) -> NSRange {
        let lower = shownIndex(of: range.location)
        return NSRange(location: lower, length: shownIndex(of: NSMaxRange(range)) - lower)
    }

    // MARK: Fold chevrons in the left margin

    /// The heading whose first line holds `y`, with that line's rect.
    func headingLine(atY y: CGFloat) -> (start: Int, rect: NSRect)? {
        guard let layoutManager, let textContainer, layoutManager.numberOfGlyphs > 0 else { return nil }
        let point = NSPoint(x: 0, y: y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: point, in: textContainer)
        let line = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        let index = documentIndex(of: layoutManager.characterIndexForGlyph(at: glyph), afterFold: true)
        guard line.minY <= point.y, point.y < line.maxY, index < document.length,
              document.attribute(.markdownHeadingLevel, at: index, effectiveRange: nil) != nil
        else { return nil }
        let start = paragraphStart(index)
        guard let rect = firstLineRect(ofHeadingAt: start), rect.minY == line.minY + textContainerOrigin.y
        else { return nil }
        return (start, rect)
    }

    func firstLineRect(ofHeadingAt start: Int) -> NSRect? {
        guard let layoutManager, let storage = textStorage,
              !foldedSections.contains(where: { NSLocationInRange(start, $0) }) else { return nil }
        let shown = shownIndex(of: start)
        guard shown < storage.length else { return nil }
        return layoutManager.lineFragmentUsedRect(
            forGlyphAt: layoutManager.glyphIndexForCharacter(at: shown), effectiveRange: nil
        ).offsetBy(dx: textContainerOrigin.x, dy: textContainerOrigin.y)
    }

    private func chevronRect(for line: NSRect) -> NSRect {
        NSRect(x: textContainerOrigin.x - 20, y: line.midY - 7, width: 14, height: 14)
    }

    /// Chevrons sit in the margin, under no text, so the background pass
    /// draws them.
    override package func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        var starts = foldedHeadings
        if let hoveredHeading { starts.insert(hoveredHeading) }
        for start in starts {
            guard let line = firstLineRect(ofHeadingAt: start) else { continue }
            let rect = chevronRect(for: line)
            guard rect.intersects(dirtyRect) else { continue }
            let collapsed = foldedHeadings.contains(start)
            let path = NSBezierPath()
            path.lineWidth = 1.4
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            if collapsed {
                path.move(to: NSPoint(x: rect.midX - 2, y: rect.midY - 3))
                path.line(to: NSPoint(x: rect.midX + 2, y: rect.midY))
                path.line(to: NSPoint(x: rect.midX - 2, y: rect.midY + 3))
            } else {
                path.move(to: NSPoint(x: rect.midX - 3, y: rect.midY - 2))
                path.line(to: NSPoint(x: rect.midX, y: rect.midY + 2))
                path.line(to: NSPoint(x: rect.midX + 3, y: rect.midY - 2))
            }
            (collapsed ? NSColor.secondaryLabelColor : NSColor.tertiaryLabelColor).setStroke()
            path.stroke()
        }
    }

    override package func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override package func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let next = headingLine(atY: convert(event.locationInWindow, from: nil).y)?.start
        guard next != hoveredHeading else { return }
        hoveredHeading = next
        needsDisplay = true
    }

    override package func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        guard hoveredHeading != nil else { return }
        hoveredHeading = nil
        needsDisplay = true
    }

    override package func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if point.x < textContainerOrigin.x, let heading = headingLine(atY: point.y),
           chevronRect(for: heading.rect).insetBy(dx: -6, dy: -4).contains(point) {
            toggleHeadingFold(at: heading.start)
            return
        }
        super.mouseDown(with: event)
    }
}

package extension NSAttributedString.Key {
    /// A heading's GitHub-style id, for `#fragment` links.
    static let markdownAnchor = NSAttributedString.Key("CairnMarkdownAnchor")
    /// A heading's level, 1–6, over its text; folding reads sections from it.
    static let markdownHeadingLevel = NSAttributedString.Key("CairnMarkdownHeadingLevel")
}

/// Renders CommonMark/GFM (via Foundation's parser) into a native reading
/// layout: typographic hierarchy, highlighted fenced code, quote bars, real
/// tables, task lists, front matter and images (remote ones fetched in the background).
@MainActor
package struct MarkdownPreviewRenderer {
    package let theme: ReaderTheme
    package let baseURL: URL?
    private let bodyPointSize: CGFloat?
    private let compactHeadings: Bool
    private let loadsImages: Bool

    /// `bodyPointSize` overrides the preview's reading size and
    /// `compactHeadings` keeps headings near body size without rules, for
    /// compact hosts such as the symbol documentation card, where rustdoc's
    /// `# Examples` is a section label rather than a page title.
    /// `loadsImages: false` shows every image as its alt text, for text whose
    /// author is not trusted (a model's answer).
    package init(
        theme: ReaderTheme,
        baseURL: URL?,
        bodyPointSize: CGFloat? = nil,
        compactHeadings: Bool = false,
        loadsImages: Bool = true
    ) {
        self.theme = theme
        self.baseURL = baseURL
        self.bodyPointSize = bodyPointSize
        self.compactHeadings = compactHeadings
        self.loadsImages = loadsImages
    }

    private var body: CGFloat { bodyPointSize ?? max(14, CGFloat(theme.fontSize) + 2) }

    /// Text blocks have no intrinsic width: without one, TextKit lays their
    /// content out one glyph per line.
    private static func fullWidthBlock() -> NSTextBlock {
        let block = NSTextBlock()
        block.setValue(100, type: .percentageValueType, for: .width)
        return block
    }

    package func render(_ source: String) -> NSAttributedString? {
        let (frontMatter, rawMarkdown) = Self.splitFrontMatter(source)
        let markdownSource = Self.cjkFriendlyEmphasis(rawMarkdown)
        guard let markdown = try? AttributedString(
            markdown: markdownSource,
            options: .init(failurePolicy: .returnPartiallyParsedIfPossible),
            baseURL: baseURL
        ) else { return nil }
        let output = NSMutableAttributedString()
        if let frontMatter {
            appendCode(frontMatter, language: "yaml", quoteDepth: [], into: output, isLast: false)
        }
        let blocks = Self.blocks(of: markdown)
        var state = RenderState()
        for (index, block) in blocks.enumerated() {
            let next = index + 1 < blocks.count ? blocks[index + 1] : nil
            renderBlock(block, next: next, markdown: markdown, state: &state, into: output)
        }
        if markdownSource != rawMarkdown {
            let text = output.string as NSString
            var range = NSRange(location: text.length, length: 0)
            while true {
                range = text.range(of: Self.flankSentinel, options: .backwards,
                                   range: NSRange(location: 0, length: range.location))
                guard range.location != NSNotFound else { break }
                output.deleteCharacters(in: range)
            }
        }
        while output.string.hasSuffix("\n") {
            output.deleteCharacters(in: NSRange(location: output.length - 1, length: 1))
        }
        return output
    }

    /// CommonMark only lets `**` close when it is not wedged between
    /// punctuation and a letter, so `**命令`code`**继续` and `**“引”**后`
    /// stay literal in Chinese prose. A punctuation sentinel on the CJK side
    /// makes such a run both-flanking; `render` removes it afterwards.
    private static let flankSentinel = "\u{2E31}"

    static func cjkFriendlyEmphasis(_ source: String) -> String {
        let scalars = Array(source.unicodeScalars)
        let sentinel = flankSentinel.unicodeScalars.first!
        guard scalars.contains("*"), !scalars.contains(sentinel) else { return source }
        func isCJK(_ c: Unicode.Scalar) -> Bool {
            switch c.value {
            case 0x1100...0x11FF, 0x3040...0x30FF, 0x3130...0x318F, 0x3400...0x4DBF,
                 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0x20000...0x3134F: true
            default: false
            }
        }
        func isPunctuation(_ c: Unicode.Scalar) -> Bool {
            switch c.properties.generalCategory {
            case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
                 .initialPunctuation, .finalPunctuation, .otherPunctuation,
                 .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol: true
            default: false
            }
        }
        var result = String.UnicodeScalarView()
        var i = 0
        while i < scalars.count {
            let c = scalars[i]
            if c == "\\" {
                result.append(contentsOf: scalars[i..<min(i + 2, scalars.count)])
                i += 2
                continue
            }
            guard c == "*" else { result.append(c); i += 1; continue }
            var end = i
            while end < scalars.count, scalars[end] == "*" { end += 1 }
            let before = i > 0 ? scalars[i - 1] : nil
            let after = end < scalars.count ? scalars[end] : nil
            if let before, let after, isCJK(before), isPunctuation(after) { result.append(sentinel) }
            result.append(contentsOf: scalars[i..<end])
            if let before, let after, isPunctuation(before), isCJK(after) { result.append(sentinel) }
            i = end
        }
        return String(result)
    }

    // MARK: Block model

    private struct Block {
        var intent: PresentationIntent?
        var runs: [AttributedString.Runs.Run]
        var components: [PresentationIntent.IntentType] { intent?.components ?? [] }
        var leaf: PresentationIntent.Kind? { components.first?.kind }
        var identity: Int? { components.first?.identity }
    }

    private struct RenderState {
        var seenListItems: Set<Int> = []
        var tables: [Int: NSTextTable] = [:]
        var quoteBlocks: [Int: NSTextBlock] = [:]
        var codeBlockCount = 0
        var anchorCounts: [String: Int] = [:]
    }

    private static func blocks(of markdown: AttributedString) -> [Block] {
        var result: [Block] = []
        for run in markdown.runs {
            let intent = run.presentationIntent
            let identity = intent?.components.first?.identity
            if let last = result.last, last.identity == identity, identity != nil {
                result[result.count - 1].runs.append(run)
            } else {
                result.append(Block(intent: intent, runs: [run]))
            }
        }
        return result
    }

    private static func splitFrontMatter(_ source: String) -> (String?, String) {
        guard source.hasPrefix("---\n") || source.hasPrefix("---\r\n") else { return (nil, source) }
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        for index in 1..<lines.count where lines[index].trimmingCharacters(in: .whitespaces) == "---"
            || lines[index].trimmingCharacters(in: .whitespaces) == "..."
        {
            guard index > 1 else { return (nil, source) }
            let matter = lines[1..<index].joined(separator: "\n")
            // Front matter is YAML mappings; anything else is a thematic break.
            guard matter.split(separator: "\n").contains(where: { $0.contains(":") }) else {
                return (nil, source)
            }
            return (matter, lines[(index + 1)...].joined(separator: "\n"))
        }
        return (nil, source)
    }

    // MARK: Rendering

    private func renderBlock(
        _ block: Block,
        next: Block?,
        markdown: AttributedString,
        state: inout RenderState,
        into output: NSMutableAttributedString
    ) {
        let components = block.components
        let quoteBlocks = quoteTextBlocks(for: components, state: &state)
        let isLastInContainer = next.map { !sharesContainer(block, $0) } ?? true

        guard let leaf = block.leaf else {
            renderHTMLBlock(block, markdown: markdown, quoteBlocks: quoteBlocks, state: &state, into: output)
            return
        }
        switch leaf {
        case .codeBlock(let hint):
            var code = block.runs.map { String(markdown[$0.range].characters) }.joined()
            if code.hasSuffix("\n") { code.removeLast() }
            appendCode(code, language: hint ?? "", quoteDepth: quoteBlocks, into: output, isLast: isLastInContainer)
        case .thematicBreak:
            let rule = Self.fullWidthBlock()
            rule.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
            rule.setBorderColor(theme.chromeDividerColor, for: .maxY)
            rule.setWidth(body * 0.6, type: .absoluteValueType, for: .margin, edge: .maxY)
            rule.setWidth(body * 0.4, type: .absoluteValueType, for: .margin, edge: .minY)
            let style = paragraphStyle(blocks: quoteBlocks + [rule], spacing: 0)
            output.append(NSAttributedString(string: "\u{00A0}\n", attributes: [
                .font: NSFont.systemFont(ofSize: 2),
                .paragraphStyle: style,
            ]))
        case .tableCell(let column):
            renderTableCell(block, column: column, markdown: markdown, quoteBlocks: quoteBlocks,
                            state: &state, into: output)
        default:
            renderTextBlock(block, leaf: leaf, markdown: markdown, quoteBlocks: quoteBlocks,
                            isLast: isLastInContainer, state: &state, into: output)
        }
    }

    private func sharesContainer(_ a: Block, _ b: Block) -> Bool {
        let listA = a.components.first { if case .listItem = $0.kind { true } else { false } }
        let listB = b.components.first { if case .listItem = $0.kind { true } else { false } }
        guard listA != nil, listB != nil else { return false }
        let containerA = a.components.first {
            switch $0.kind { case .orderedList, .unorderedList: true; default: false }
        }
        let containerB = b.components.first {
            switch $0.kind { case .orderedList, .unorderedList: true; default: false }
        }
        return containerA?.identity == containerB?.identity
            || b.components.contains { $0.identity == containerA?.identity }
            || a.components.contains { $0.identity == containerB?.identity }
    }

    private func quoteTextBlocks(
        for components: [PresentationIntent.IntentType],
        state: inout RenderState
    ) -> [NSTextBlock] {
        // Outermost first: components are ordered leaf-first.
        components.reversed().compactMap { component in
            guard case .blockQuote = component.kind else { return nil }
            if let existing = state.quoteBlocks[component.identity] { return existing }
            let block = Self.fullWidthBlock()
            block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
            block.setBorderColor(theme.chromeDividerColor, for: .minX)
            block.setWidth(14, type: .absoluteValueType, for: .padding, edge: .minX)
            block.setWidth(2, type: .absoluteValueType, for: .padding, edge: .minY)
            block.setWidth(2, type: .absoluteValueType, for: .padding, edge: .maxY)
            block.setWidth(body * 0.75, type: .absoluteValueType, for: .margin, edge: .maxY)
            state.quoteBlocks[component.identity] = block
            return block
        }
    }

    private func paragraphStyle(
        blocks: [NSTextBlock],
        spacing: CGFloat,
        before: CGFloat = 0
    ) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.textBlocks = blocks
        style.paragraphSpacing = spacing
        style.paragraphSpacingBefore = before
        return style
    }

    private func renderTextBlock(
        _ block: Block,
        leaf: PresentationIntent.Kind,
        markdown: AttributedString,
        quoteBlocks: [NSTextBlock],
        isLast: Bool,
        state: inout RenderState,
        into output: NSMutableAttributedString
    ) {
        let inQuote = !quoteBlocks.isEmpty
        var baseFont = NSFont.systemFont(ofSize: body)
        var color = inQuote ? theme.chromeSecondaryColor : theme.foregroundColor
        let style = paragraphStyle(blocks: quoteBlocks, spacing: body * 0.8)
        style.lineHeightMultiple = 1.18

        var headingLevel: Int?
        if case .header(let level) = leaf {
            headingLevel = level
            baseFont = formatHeading(level, style: style, first: output.length == 0)
            if level >= 6 { color = theme.chromeSecondaryColor }
        }

        // Lists: hanging indent with a tab after the marker.
        var marker: String?
        var taskState: Bool?
        let listDepth = components(block, matching: {
            switch $0 { case .orderedList, .unorderedList: true; default: false }
        })
        if listDepth > 0, let item = block.components.first(where: {
            if case .listItem = $0.kind { true } else { false }
        }) {
            let step: CGFloat = body * 1.5
            let indent = step * CGFloat(listDepth - 1)
            let markerWidth: CGFloat = body * 1.5
            style.firstLineHeadIndent = indent
            style.headIndent = indent + markerWidth
            style.tabStops = [NSTextTab(textAlignment: .left, location: indent + markerWidth)]
            style.paragraphSpacing = isLast ? body * 0.8 : body * 0.3
            if !state.seenListItems.contains(item.identity) {
                state.seenListItems.insert(item.identity)
                let ordered = block.components.first {
                    switch $0.kind { case .orderedList: true; case .unorderedList: true; default: false }
                }
                if case .orderedList = ordered?.kind, case .listItem(let ordinal) = item.kind {
                    marker = "\(ordinal)."
                } else {
                    marker = ["•", "◦", "▪︎"][(listDepth - 1) % 3]
                }
                if let first = block.runs.first {
                    let prefix = String(markdown[first.range].characters.prefix(4))
                    if prefix == "[ ] " { taskState = false }
                    if prefix == "[x] " || prefix == "[X] " { taskState = true }
                }
                if let taskState { marker = taskState ? "☑︎" : "☐" }
            } else {
                style.firstLineHeadIndent = indent + markerWidth
            }
        }

        let paragraph = NSMutableAttributedString()
        if let marker {
            let markerColor = listDepth > 0 && marker.first?.isNumber == true
                ? theme.chromeSecondaryColor : theme.chromeTertiaryColor
            paragraph.append(NSAttributedString(string: marker + "\t", attributes: [
                .font: marker.first?.isNumber == true
                    ? NSFont.monospacedDigitSystemFont(ofSize: body, weight: .regular)
                    : NSFont.systemFont(ofSize: body),
                .foregroundColor: taskState == nil ? markerColor : theme.accentColor,
            ]))
        }
        for (index, run) in block.runs.enumerated() {
            var text = String(markdown[run.range].characters)
            if index == 0, taskState != nil { text = String(text.dropFirst(4)) }
            appendInline(text, run: run, baseFont: baseFont, color: color,
                         imageInset: max(style.headIndent, style.firstLineHeadIndent), into: paragraph)
        }
        if taskState == true {
            paragraph.addAttribute(.foregroundColor, value: theme.chromeSecondaryColor,
                                   range: NSRange(location: 2, length: max(0, paragraph.length - 2)))
        }
        appendParagraph(paragraph, style: style, font: baseFont, headingLevel: headingLevel, state: &state, into: output)
    }

    private func formatHeading(_ level: Int, style: NSMutableParagraphStyle, first: Bool) -> NSFont {
        let scale: [CGFloat] = compactHeadings
            ? [1.1, 1.05, 1.0, 1.0, 0.92, 0.9]
            : [1.9, 1.5, 1.25, 1.08, 1.0, 0.92]
        style.lineHeightMultiple = 1.05
        if compactHeadings {
            style.paragraphSpacingBefore = first ? 0 : body * 0.5
            style.paragraphSpacing = body * 0.3
        } else {
            style.paragraphSpacingBefore = first ? 0 : body * (level <= 2 ? 1.3 : 0.9)
            style.paragraphSpacing = body * (level <= 2 ? 0.7 : 0.45)
            if level <= 2, !style.textBlocks.contains(where: { $0 is NSTextTableBlock }) {
                let rule = Self.fullWidthBlock()
                rule.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
                rule.setBorderColor(theme.chromeDividerColor, for: .maxY)
                rule.setWidth(body * 0.3, type: .absoluteValueType, for: .padding, edge: .maxY)
                style.textBlocks += [rule]
            }
        }
        return NSFont.systemFont(ofSize: body * scale[min(max(level, 1), 6) - 1], weight: .semibold)
    }

    private func appendParagraph(
        _ paragraph: NSMutableAttributedString,
        style: NSParagraphStyle,
        font: NSFont,
        headingLevel: Int? = nil,
        state: inout RenderState,
        into output: NSMutableAttributedString
    ) {
        let range = NSRange(location: 0, length: paragraph.length)
        paragraph.addAttribute(.paragraphStyle, value: style, range: range)
        if let headingLevel {
            paragraph.addAttribute(.markdownHeadingLevel, value: headingLevel, range: range)
            var slug = Self.headingSlug(paragraph.string)
            let count = state.anchorCounts[slug, default: 0]
            state.anchorCounts[slug] = count + 1
            if count > 0 { slug += "-\(count)" }
            paragraph.addAttribute(.markdownAnchor, value: slug, range: range)
        }
        paragraph.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style, .font: font]))
        output.append(paragraph)
    }

    /// GitHub's heading ids: lowercase, drop punctuation other than `-` and
    /// `_`, spaces become hyphens; repeats get `-1`, `-2` in `render`.
    static func headingSlug(_ text: String) -> String {
        var slug = String.UnicodeScalarView()
        for scalar in text.lowercased().unicodeScalars {
            if scalar == " " || scalar == "-" {
                slug.append("-")
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil
                || scalar.properties.generalCategory == .connectorPunctuation
                || scalar.properties.generalCategory == .nonspacingMark
                || scalar.properties.generalCategory == .spacingMark
            {
                slug.append(scalar)
            }
        }
        return String(slug)
    }

    /// The heading a `#fragment` link points at, matched as GitHub does,
    /// case-insensitively.
    package static func anchorRange(for fragment: String, in text: NSAttributedString) -> NSRange? {
        let target = (fragment.removingPercentEncoding ?? fragment).lowercased()
        var found: NSRange?
        text.enumerateAttribute(.markdownAnchor, in: NSRange(location: 0, length: text.length)) { value, range, stop in
            guard (value as? String)?.lowercased() == target else { return }
            found = range
            stop.pointee = true
        }
        return found
    }

    private func components(_ block: Block, matching predicate: (PresentationIntent.Kind) -> Bool) -> Int {
        block.components.reduce(0) { $0 + (predicate($1.kind) ? 1 : 0) }
    }

    private func appendInline(
        _ rawText: String,
        run: AttributedString.Runs.Run?,
        baseFont: NSFont,
        color: NSColor,
        imageInset: CGFloat = 0,
        into paragraph: NSMutableAttributedString
    ) {
        let inline = run?.inlinePresentationIntent ?? []
        var text = rawText
        if inline.contains(.lineBreak) { text = "\u{2028}" }
        if inline.contains(.inlineHTML) {
            // Only line breaks survive from inline tags; other tags wrap text.
            let tag = text.lowercased().replacingOccurrences(of: " ", with: "")
            guard tag.hasPrefix("<br") else { return }
            text = "\u{2028}"
        }
        if let imageURL = run?.imageURL {
            text = "🖼 " + text
            let alt = NSAttributedString(string: text, attributes: [
                .font: NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask),
                .foregroundColor: theme.chromeSecondaryColor,
            ])
            if let attachment = imageAttachment(imageURL, width: nil, inset: imageInset, alt: alt) {
                let image = NSMutableAttributedString(attachment: attachment)
                if let link = run?.link {
                    image.addAttribute(.link, value: link, range: NSRange(location: 0, length: image.length))
                }
                paragraph.append(image)
                return
            }
        }
        var font = baseFont
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]
        if inline.contains(.code) {
            font = ReaderFontResolver.shared.resolve(theme: theme, size: baseFont.pointSize * 0.88).font
            attributes[.backgroundColor] = theme.chromeHeaderColor
        }
        if inline.contains(.stronglyEmphasized) {
            font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        }
        if inline.contains(.emphasized) {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        if inline.contains(.strikethrough) {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attributes[.foregroundColor] = theme.chromeSecondaryColor
        }
        if run?.imageURL != nil {
            attributes[.foregroundColor] = theme.chromeSecondaryColor
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        if let link = run?.link {
            attributes[.link] = link
            attributes[.foregroundColor] = theme.accentColor
        }
        attributes[.font] = font
        paragraph.append(NSAttributedString(string: text, attributes: attributes))
    }

    private func appendCode(
        _ code: String,
        language: String,
        quoteDepth quoteBlocks: [NSTextBlock],
        into output: NSMutableAttributedString,
        isLast: Bool
    ) {
        let block = Self.fullWidthBlock()
        block.backgroundColor = theme.chromeColor
        block.setWidth(1, type: .absoluteValueType, for: .border)
        block.setBorderColor(theme.chromeDividerColor)
        block.setWidth(14, type: .absoluteValueType, for: .padding, edge: .minX)
        block.setWidth(14, type: .absoluteValueType, for: .padding, edge: .maxX)
        block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .minY)
        block.setWidth(10, type: .absoluteValueType, for: .padding, edge: .maxY)
        // TextKit paints a block's background under its margins too, so the
        // spacing lives on a transparent outer block.
        let spacing = Self.fullWidthBlock()
        spacing.setWidth(body * 0.9, type: .absoluteValueType, for: .margin, edge: .maxY)
        spacing.setWidth(2, type: .absoluteValueType, for: .margin, edge: .minY)
        let style = NSMutableParagraphStyle()
        style.textBlocks = quoteBlocks + [spacing, block]
        style.lineHeightMultiple = CGFloat(max(1.15, theme.lineHeightMultiple * 0.95))
        let resolved = ReaderFontResolver.shared.resolve(theme: theme, size: body * 0.86)
        let space = (" " as NSString).size(withAttributes: [.font: resolved.font]).width
        style.defaultTabInterval = space * 4
        style.tabStops = []
        var attributes = resolved.attributes
        attributes[.foregroundColor] = theme.foregroundColor
        attributes[.paragraphStyle] = style
        let start = output.length
        output.append(NSAttributedString(string: code + "\n", attributes: attributes))
        let spans = CodeSnippetHighlighter.spans(for: code, languageHint: language)
        let emphasis = ReaderFontResolver.shared.resolve(theme: theme, size: body * 0.86, weight: .semibold).font
        CodeTextPreviewStyler.apply(spans, to: output, offset: start, theme: theme, emphasisFont: emphasis)
    }

    private func renderTableCell(
        _ block: Block,
        column: Int,
        markdown: AttributedString,
        quoteBlocks: [NSTextBlock],
        state: inout RenderState,
        into output: NSMutableAttributedString
    ) {
        var tableIdentity = 0
        var columns: [PresentationIntent.TableColumn] = []
        var row = 0
        var header = false
        for component in block.components {
            switch component.kind {
            case .table(let tableColumns):
                tableIdentity = component.identity
                columns = tableColumns
            case .tableHeaderRow:
                header = true
            case .tableRow(let rowIndex):
                row = rowIndex
            default:
                break
            }
        }
        let table: NSTextTable
        if let existing = state.tables[tableIdentity] {
            table = existing
        } else {
            table = makeTable(columns: max(1, columns.count), layout: .automaticLayoutAlgorithm)
            state.tables[tableIdentity] = table
        }
        let cell = makeCell(in: table, row: row, column: column, header: header)
        let style = paragraphStyle(blocks: quoteBlocks + [cell], spacing: 0)
        if column < columns.count {
            switch columns[column].alignment {
            case .center: style.alignment = .center
            case .right: style.alignment = .right
            default: style.alignment = .natural
            }
        }
        let baseFont = header
            ? NSFont.systemFont(ofSize: body * 0.93, weight: .semibold)
            : NSFont.systemFont(ofSize: body * 0.93)
        let paragraph = NSMutableAttributedString()
        for run in block.runs {
            appendInline(String(markdown[run.range].characters), run: run,
                         baseFont: baseFont, color: theme.foregroundColor, into: paragraph)
        }
        paragraph.append(NSAttributedString(string: "\n", attributes: [.font: baseFont]))
        paragraph.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: paragraph.length))
        output.append(paragraph)
    }

    private func makeTable(columns: Int, layout: NSTextTable.LayoutAlgorithm) -> NSTextTable {
        let table = NSTextTable()
        table.setValue(100, type: .percentageValueType, for: .width)
        table.numberOfColumns = columns
        table.layoutAlgorithm = layout
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.setWidth(body * 0.9, type: .absoluteValueType, for: .margin, edge: .maxY)
        return table
    }

    private func makeCell(
        in table: NSTextTable, row: Int, column: Int, rows: Int = 1, columns: Int = 1, header: Bool
    ) -> NSTextTableBlock {
        let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: rows,
                                    startingColumn: column, columnSpan: columns)
        cell.setWidth(1, type: .absoluteValueType, for: .border)
        cell.setBorderColor(theme.chromeDividerColor)
        cell.setWidth(6, type: .absoluteValueType, for: .padding, edge: .minY)
        cell.setWidth(6, type: .absoluteValueType, for: .padding, edge: .maxY)
        cell.setWidth(12, type: .absoluteValueType, for: .padding, edge: .minX)
        cell.setWidth(12, type: .absoluteValueType, for: .padding, edge: .maxX)
        if header { cell.backgroundColor = theme.chromeColor }
        return cell
    }

    // MARK: HTML blocks

    private typealias HTMLNode = UnsafeMutablePointer<xmlNode>

    private func renderHTMLBlock(
        _ block: Block,
        markdown: AttributedString,
        quoteBlocks: [NSTextBlock],
        state: inout RenderState,
        into output: NSMutableAttributedString
    ) {
        let html = block.runs.map { String(markdown[$0.range].characters) }.joined()
        renderHTMLFragment(html, blocks: quoteBlocks, state: &state, into: output)
    }

    private func renderHTMLFragment(
        _ html: String, blocks: [NSTextBlock], state: inout RenderState, into output: NSMutableAttributedString
    ) {
        // Parse inert HTML with the OS parser. Only the native text and image paths below render it.
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue
            | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_NODEFDTD.rawValue
        guard let length = Int32(exactly: html.utf8.count),
              let document = html.withCString({ htmlReadMemory($0, length, nil, "UTF-8", Int32(options)) })
        else { return }
        defer { xmlFreeDoc(document) }
        guard let root = xmlDocGetRootElement(document),
              let body = Self.htmlChildren(root).first(where: { Self.htmlName($0) == "body" })
        else { return }
        renderHTMLChildren(body, blocks: blocks, alignment: .natural, state: &state, into: output)
    }

    private func renderHTMLChildren(
        _ node: HTMLNode,
        blocks: [NSTextBlock],
        alignment: NSTextAlignment,
        state: inout RenderState,
        into output: NSMutableAttributedString
    ) {
        let name = Self.htmlName(node)
        let headingLevel = name.count == 2 && name.hasPrefix("h")
            ? name.last?.wholeNumberValue.flatMap { (1...6).contains($0) ? $0 : nil } : nil
        let alignment = Self.htmlAlignment(node) ?? alignment
        let inCell = blocks.last is NSTextTableBlock
        let style = paragraphStyle(blocks: blocks, spacing: body * (inCell ? 0.4 : 0.8))
        style.alignment = alignment
        style.lineHeightMultiple = 1.18
        let font: NSFont
        if let headingLevel {
            font = formatHeading(headingLevel, style: style, first: output.length == 0)
        } else {
            font = NSFont.systemFont(ofSize: body, weight: name == "th" ? .semibold : .regular)
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.foregroundColor]
        let paragraph = NSMutableAttributedString()

        func flush() {
            while paragraph.length > 0,
                  [0x20, 0x2028].contains(paragraph.mutableString.character(at: paragraph.length - 1)) {
                paragraph.deleteCharacters(in: NSRange(location: paragraph.length - 1, length: 1))
            }
            guard paragraph.length > 0 else { return }
            appendParagraph(paragraph, style: style, font: font, headingLevel: headingLevel, state: &state, into: output)
            paragraph.deleteCharacters(in: NSRange(location: 0, length: paragraph.length))
        }

        for child in Self.htmlChildren(node) {
            let tag = Self.htmlName(child)
            switch tag {
            case "table":
                flush()
                renderHTMLTable(child, blocks: blocks, alignment: alignment, state: &state, into: output)
            case "p", "h1", "h2", "h3", "h4", "h5", "h6", "div", "center", "section", "article",
                 "figure", "figcaption", "blockquote", "details", "summary", "ul", "ol", "li", "pre":
                flush()
                renderHTMLChildren(child, blocks: blocks, alignment: alignment, state: &state, into: output)
            default:
                appendHTMLInline(child, attributes: attributes, into: paragraph)
            }
        }
        flush()
    }

    private func renderHTMLTable(
        _ node: HTMLNode,
        blocks: [NSTextBlock],
        alignment: NSTextAlignment,
        state: inout RenderState,
        into output: NSMutableAttributedString
    ) {
        let rows = Self.htmlChildren(node).flatMap { child -> [HTMLNode] in
            switch Self.htmlName(child) {
            case "tr": [child]
            case "thead", "tbody", "tfoot": Self.htmlChildren(child).filter { Self.htmlName($0) == "tr" }
            default: []
            }
        }
        let alignment = Self.htmlAlignment(node) ?? alignment
        if let caption = Self.htmlChildren(node).first(where: { Self.htmlName($0) == "caption" }) {
            renderHTMLChildren(caption, blocks: blocks, alignment: alignment, state: &state, into: output)
        }
        var occupiedThrough: [Int: Int] = [:]
        var cells: [(node: HTMLNode, row: Int, column: Int, rows: Int, columns: Int)] = []
        var columnCount = 0
        for (row, rowNode) in rows.enumerated() {
            var column = 0
            for cell in Self.htmlChildren(rowNode) where ["td", "th"].contains(Self.htmlName(cell)) {
                let rowspan = min(rows.count - row, max(1, Int(Self.htmlAttribute("rowspan", cell) ?? "") ?? 1))
                let colspan = min(1000, max(1, Int(Self.htmlAttribute("colspan", cell) ?? "") ?? 1))
                while let occupied = (column..<(column + colspan)).first(where: { occupiedThrough[$0, default: 0] > row }) {
                    column = occupied + 1
                }
                cells.append((cell, row, column, rowspan, colspan))
                if rowspan > 1 {
                    for index in column..<(column + colspan) { occupiedThrough[index] = row + rowspan }
                }
                column += colspan
                columnCount = max(columnCount, column)
            }
        }
        guard columnCount > 0 else { return }
        let table = makeTable(columns: columnCount, layout: .fixedLayoutAlgorithm)
        for info in cells {
            let header = Self.htmlName(info.node) == "th"
            let cell = makeCell(in: table, row: info.row, column: info.column,
                                rows: info.rows, columns: info.columns, header: header)
            cell.verticalAlignment = .middleAlignment
            if let percentage = Self.htmlPercentage(Self.htmlAttribute("width", info.node)) {
                cell.setValue(percentage, type: .percentageValueType, for: .width)
            }
            let start = output.length
            let cellAlignment = Self.htmlAlignment(rows[info.row]) ?? (header ? .center : alignment)
            let cellBlocks = blocks + [cell]
            renderHTMLChildren(info.node, blocks: cellBlocks, alignment: cellAlignment, state: &state, into: output)
            if output.length == start {
                appendParagraph(NSMutableAttributedString(string: "\u{00A0}"),
                                style: paragraphStyle(blocks: cellBlocks, spacing: 0),
                                font: NSFont.systemFont(ofSize: body), state: &state, into: output)
            }
        }
    }

    private func appendHTMLInline(
        _ node: HTMLNode, attributes: [NSAttributedString.Key: Any], into paragraph: NSMutableAttributedString
    ) {
        if node.pointee.type == XML_TEXT_NODE, let content = node.pointee.content {
            appendHTMLText(String(cString: content), attributes: attributes, into: paragraph)
            return
        }
        guard node.pointee.type == XML_ELEMENT_NODE else { return }
        var attributes = attributes
        let font = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: body)
        switch Self.htmlName(node) {
        case "script", "style", "iframe", "object", "embed", "template", "textarea", "noscript", "head":
            return
        case "img":
            let width = Self.htmlAttribute("width", node)
            var altAttributes = attributes
            altAttributes[.foregroundColor] = theme.chromeSecondaryColor
            altAttributes[.link] = nil
            let alt = NSAttributedString(string: Self.htmlAttribute("alt", node) ?? "", attributes: altAttributes)
            if let source = Self.htmlAttribute("src", node), !source.isEmpty,
               let url = URL(string: source, relativeTo: baseURL),
               let attachment = imageAttachment(url, width: width.flatMap(Double.init).map { CGFloat($0) },
                                                percentage: Self.htmlPercentage(width), alt: alt) {
                let image = NSMutableAttributedString(attachment: attachment)
                if let link = attributes[.link] {
                    image.addAttribute(.link, value: link, range: NSRange(location: 0, length: image.length))
                }
                paragraph.append(image)
            } else if let alt = Self.htmlAttribute("alt", node) {
                attributes[.foregroundColor] = theme.chromeSecondaryColor
                appendHTMLText(alt, attributes: attributes, into: paragraph)
            }
            return
        case "br":
            paragraph.append(NSAttributedString(string: "\u{2028}", attributes: attributes))
            return
        case "a":
            if let href = Self.htmlAttribute("href", node), !href.isEmpty,
               let url = URL(string: href, relativeTo: baseURL),
               url.scheme == nil || ["file", "https", "http"].contains(url.scheme?.lowercased() ?? "") {
                attributes[.link] = url
                attributes[.foregroundColor] = theme.accentColor
            }
        case "strong", "b":
            attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        case "em", "i":
            attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        case "sub", "sup":
            attributes[.font] = NSFontManager.shared.convert(font, toSize: font.pointSize * 0.82)
        case "code", "kbd":
            attributes[.font] = ReaderFontResolver.shared.resolve(theme: theme, size: font.pointSize * 0.88).font
            attributes[.backgroundColor] = theme.chromeHeaderColor
        case "del", "s":
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        default:
            break
        }
        for child in Self.htmlChildren(node) {
            appendHTMLInline(child, attributes: attributes, into: paragraph)
        }
    }

    private func appendHTMLText(
        _ text: String, attributes: [NSAttributedString.Key: Any], into paragraph: NSMutableAttributedString
    ) {
        let whitespace: Set<Character> = [" ", "\t", "\r", "\n", "\r\n", "\u{000C}"]
        guard let first = text.first, let last = text.last else { return }
        let lastCharacter = paragraph.length == 0 ? 0 : paragraph.mutableString.character(at: paragraph.length - 1)
        let leading = whitespace.contains(first) && ![0, 0x20, 0x2028].contains(lastCharacter)
        let words = text.split(whereSeparator: { whitespace.contains($0) }).joined(separator: " ")
        let trailing = !words.isEmpty && whitespace.contains(last)
        let collapsed = (leading ? " " : "") + words + (trailing ? " " : "")
        if !collapsed.isEmpty {
            paragraph.append(NSAttributedString(string: collapsed, attributes: attributes))
        }
    }

    private static func htmlChildren(_ node: HTMLNode) -> [HTMLNode] {
        var children: [HTMLNode] = []
        var child = node.pointee.children
        while let current = child {
            children.append(current)
            child = current.pointee.next
        }
        return children
    }

    private static func htmlName(_ node: HTMLNode) -> String {
        guard node.pointee.type == XML_ELEMENT_NODE, let name = node.pointee.name else { return "" }
        return String(cString: name)
    }

    private static func htmlAttribute(_ name: String, _ node: HTMLNode) -> String? {
        guard let value = name.withCString({ xmlGetProp(node, UnsafeRawPointer($0).assumingMemoryBound(to: UInt8.self)) })
        else { return nil }
        defer { xmlFree(value) }
        return String(cString: value)
    }

    private static func htmlAlignment(_ node: HTMLNode) -> NSTextAlignment? {
        if htmlName(node) == "center" { return .center }
        switch htmlAttribute("align", node)?.lowercased() {
        case "center": return .center
        case "right": return .right
        case "left": return .left
        case "justify": return .justified
        default: return nil
        }
    }

    private static func htmlPercentage(_ value: String?) -> CGFloat? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), value.hasSuffix("%"),
              let number = Double(value.dropLast()), number.isFinite, number > 0
        else { return nil }
        return CGFloat(min(100, number))
    }

    /// Local images, base64 data URLs and remote images. A remote image not fetched yet, or that
    /// failed, shows `alt` drawn as an image, so the text stays the same when the bytes arrive and
    /// hosts can restyle in place (folds and selection kept).
    private func imageAttachment(
        _ url: URL, width: CGFloat?, percentage: CGFloat? = nil, inset: CGFloat = 0, alt: NSAttributedString
    ) -> NSTextAttachment? {
        guard loadsImages else { return nil }
        let data: Data?
        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            guard let remote = RemotePreviewImages.data(for: url), let image = NSImage(data: remote),
                  image.size.width.isFinite, image.size.height.isFinite, image.size.width > 0, image.size.height > 0
            else {
                let placeholder = NSImage(size: alt.size(), flipped: false) { rect in
                    alt.draw(in: rect)
                    return true
                }
                return PreviewImageAttachment(image: placeholder, animation: nil, width: nil, percentage: nil,
                                              inset: inset)
            }
            data = remote
        } else if url.scheme == "data" {
            let string = url.absoluteString
            data = string.utf8.count < 27_000_000
                ? string.range(of: ";base64,").flatMap { Data(base64Encoded: String(string[$0.upperBound...])) }
                : nil
        } else {
            let file = url.absoluteURL
            data = file.isFileURL
                && ((try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? .max) < 20_000_000
                ? try? Data(contentsOf: file) : nil
        }
        guard let data, let image = NSImage(data: data), image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0 else { return nil }
        let frames = CGImageSourceCreateWithData(data as CFData, nil).map(CGImageSourceGetCount) ?? 0
        return PreviewImageAttachment(image: image, animation: frames > 1 ? data : nil,
                                      width: width, percentage: percentage, inset: inset)
    }
}

/// Remote images in previews, fetched once per launch (and through `URLCache`). Until the bytes
/// arrive previews show the alt text; then `didLoad` asks hosts to render again.
@MainActor
package enum RemotePreviewImages {
    package static let didLoad = Notification.Name("CairnRemotePreviewImageDidLoad")
    // ponytail: a failed fetch is cached empty and not retried until the cache evicts it or the app relaunches.
    private static let cache = NSCache<NSURL, NSData>()
    private static var pending: Set<URL> = []
    private static var notifyScheduled = false

    /// The bytes if they arrived (empty after a failure); otherwise starts the fetch and returns nil.
    static func data(for url: URL) -> Data? {
        if let data = cache.object(forKey: url as NSURL) { return data as Data }
        guard pending.insert(url).inserted else { return nil }
        Task {
            let request = URLRequest(url: url, timeoutInterval: 15)
            let data = try? await URLSession.shared.data(for: request)
            let ok = (data?.1 as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            let bytes = ok && (data?.0.count ?? .max) < 20_000_000 ? data?.0 : nil
            pending.remove(url)
            cache.setObject((bytes ?? Data()) as NSData, forKey: url as NSURL)
            // One re-render for images that arrive together, not one each.
            guard bytes != nil, !notifyScheduled else { return }
            notifyScheduled = true
            try? await Task.sleep(for: .milliseconds(150))
            notifyScheduled = false
            NotificationCenter.default.post(name: didLoad, object: nil)
        }
        return nil
    }
}

final class PreviewImageAttachment: NSTextAttachment, @unchecked Sendable {
    private let requestedWidth: CGFloat?
    private let widthFraction: CGFloat?
    private let inset: CGFloat
    /// The encoded file of an animated image (GIF, APNG, WebP), which `MarkdownPreviewTextView` plays.
    let animation: Data?
    /// The frame shown last, where playback resumes.
    var frameIndex = 0

    init(image: NSImage, animation: Data?, width: CGFloat?, percentage: CGFloat?, inset: CGFloat) {
        requestedWidth = width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        widthFraction = percentage.flatMap { $0.isFinite && $0 > 0 ? min($0 / 100, 1) : nil }
        self.inset = inset
        self.animation = animation
        super.init(data: nil, ofType: nil)
        self.image = image
    }

    required init?(coder: NSCoder) {
        requestedWidth = nil
        widthFraction = nil
        inset = 0
        animation = nil
        super.init(coder: coder)
    }

    func show(frame: CGImage, at index: Int) {
        frameIndex = index
        image = NSImage(cgImage: frame, size: image?.size ?? .zero)
    }

    /// AppKit asks for this on every mouse move inside a selection that holds the image (sharing-service
    /// items) and builds it by re-encoding `image` as PNG, uncached: an animated 7 MB WebP took 16 s and
    /// 4 GB each time on the main thread.
    /// ponytail: images drop out of copied RTFD; return the source bytes here if that is ever wanted.
    override var fileWrapper: FileWrapper? {
        get { nil }
        set {}
    }

    override func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment line: NSRect,
        glyphPosition: NSPoint,
        characterIndex: Int
    ) -> NSRect {
        guard let size = image?.size, size.width > 0 else { return .zero }
        // The line fragment already accounts for text blocks, including table cells.
        let available = max(0, line.width - 2 * (textContainer?.lineFragmentPadding ?? 0) - inset)
        let width = min(available, widthFraction.map { available * $0 } ?? requestedWidth ?? size.width)
        return NSRect(x: 0, y: 0, width: width, height: size.height * (width / size.width))
    }
}
