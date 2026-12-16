import CodeInsightCore
import CodeInsightReaderCore
import UIKit

extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(red: CGFloat((rgb >> 16) & 255) / 255,
                  green: CGFloat((rgb >> 8) & 255) / 255,
                  blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}

final class CodeTextView: UITextView, UITextViewDelegate, UIGestureRecognizerDelegate {
    var onSelect: ((Int, Int) -> Void)?
    var onAsk: ((String) -> Void)?
    var onBookmark: ((Int) -> Void)?
    var bookmarks: Set<Int> = []
    var toggleFold: ((FoldID) -> Void)?
    var expandFolds: ((Set<FoldID>) -> Void)?
    var navigate: ((Int) -> Void)?
    var onVisible: ((ClosedRange<Int>) -> Void)?
    var onHighlight: ((String, Int?) -> Void)?
    var onColorRows: (([Int: [Int]]) -> Void)?
    var showMessage: ((String) -> Void)?
    var colors: [String: Int] = [:]
    private var paintedColors: [String: Int] = [:]
    private var persistent: [NSRange] = []
    private var annotations: [Int: BlockEndAnnotation] = [:]
    private var pressedByte: UInt32?
    private var pendingSelection: CodeInsightCore.ByteRange?
    private var indexing: Task<Void, Never>?
    private var lastVisible: ClosedRange<Int>?
    private var viewportTask: Task<Void, Never>?
    var findRequest = 0
    var onPosition: ((Int) -> Void)?
    private(set) var jumpID = 0
    private(set) var line: Int?
    private var document: ReaderDocument?
    private var identifiers: IdentifierIndex?
    private var highlights: [NSRange] = []
    private var projection: ReaderProjection?
    private var map: SkeletonLineMap?
    private var settings: CodeInsightReaderCore.ReaderSettings?
    private var dark = false
    private var wrap = true
    private var folds: Set<FoldID> = []
    private var headers: [Int: FoldID] = [:]
    private let foldWidth: CGFloat = 22
    private var lineColor = UIColor.secondarySystemBackground
    private var numberColor = UIColor.secondaryLabel
    private var numberFont = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private var target: NSRange?

    func configure(dependency: Bool) {
        _ = layoutManager // Use TextKit 1 for glyph geometry and UTF-16 mapping.
        isEditable = false
        isSelectable = true
        isFindInteractionEnabled = true
        alwaysBounceVertical = true
        delegate = self
        accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: readerString("Toggle fold")) { [weak self] _ in
                self?.toggleCurrentFold()
                return true
            },
            UIAccessibilityCustomAction(name: readerString("Select inside brackets")) { [weak self] _ in
                self?.selectInside()
                return true
            }
        ]
        if !dependency {
            accessibilityCustomActions?.append(UIAccessibilityCustomAction(name: readerString("Toggle bookmark")) { [weak self] _ in
                guard let self, map == nil else { return false }
                var row = viewportLine() ?? line
                if selectedRange.length > 0,
                   let first = projection?.sourceRanges(forDisplay: selectedRange)?.first,
                   let position = document?.lineTable.lineColumn(at: first.lowerBound) {
                    row = map?.sourceLine(ofRow: Int(position.line) - 1) ?? Int(position.line)
                }
                guard let row else { return false }
                onBookmark?(row)
                let message = bookmarks.contains(row) ? "Removed bookmark at line %d" : "Bookmarked line %d"
                UIAccessibility.post(notification: .announcement, argument: String(format: readerString(message), row))
                return true
            })
        }
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        for other in gestureRecognizers ?? [] {
            if let double = other as? UITapGestureRecognizer, double.numberOfTapsRequired == 2 {
                tap.require(toFail: double)
            }
        }
        addGestureRecognizer(tap)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    func install(_ doc: ReaderDocument, map: SkeletonLineMap?,
                 settings: CodeInsightReaderCore.ReaderSettings, dark: Bool, folds: Set<FoldID>, line: Int, jumpID: Int, wrap: Bool) {
        let changed = document !== doc
        let jump = line != self.line || self.jumpID != jumpID
        if jump {
            if findInteraction?.isFindNavigatorVisible == true { findInteraction?.dismissFindNavigator() }
            clearHighlights()
            pressedByte = nil
            pendingSelection = nil
            selectedTextRange = nil
            target = nil
        }
        self.jumpID = jumpID
        let requestedLine = jump ? line : (changed || self.folds != folds ? viewportLine() : nil)
        if changed || self.settings != settings || self.dark != dark || self.folds != folds || self.wrap != wrap {
            guard let plan = ReaderProjection(document: doc, renderedFoldIDs: ReadingPlan.maximalFoldIDs(folds, in: doc))
            else { return }
            let previousOffset = contentOffset
            if changed {
                identifiers = nil
                pressedByte = nil
                pendingSelection = nil
                lastVisible = nil
                indexing?.cancel()
                if map == nil, doc.languageMode.language != .javascript, doc.analysisKey.phase != .plain {
                    let worker = Task.detached(priority: .userInitiated) { try? IdentifierIndex(document: doc) }
                    indexing = Task { [weak self] in
                        let index = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                        guard !Task.isCancelled, let self, document === doc else { return }
                        identifiers = index
                        paintColors()
                    }
                }
            }
            clearHighlights()
            document = doc
            projection = plan
            self.map = map
            self.settings = settings
            self.dark = dark
            if self.wrap != wrap {
                self.wrap = wrap
                textContainer.widthTracksTextView = wrap
                if !wrap {
                    textContainer.size = CGSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude)
                }
                alwaysBounceHorizontal = !wrap
            }
            self.folds = folds
            headers.removeAll(keepingCapacity: true)
            for region in doc.foldRegions {
                if let n = doc.foldTopology?.headerLine(for: region.id), headers[n] == nil { headers[n] = region.id }
            }
            annotations.removeAll(keepingCapacity: true)
            if settings.blockEndAnnotations {
                for annotation in BlockEndAnnotations.compute(for: doc) {
                    if let row = doc.lineTable.lineColumn(at: annotation.closingBrace)?.line,
                       case .visible = plan.displayPosition(ofByte: annotation.closingBrace),
                       case .visible = plan.displayPosition(ofByte: annotation.headerOffset) {
                        annotations[Int(row)] = annotation
                    }
                }
            }
            persistent.removeAll()
            paintedColors = [:]
            render(doc, plan: plan, theme: ReaderTheme(settings: settings))
            if !jump { setContentOffset(previousOffset, animated: false) }
        }
        if paintedColors != colors { paintColors() }
        self.line = line
        if let pendingSelection, let projection, !jump, projection.project(byteRange: pendingSelection)?.folds.isEmpty == true {
            self.pendingSelection = nil
            DispatchQueue.main.async { [weak self] in
                guard self?.projection?.identity == projection.identity, self?.jumpID == jumpID else { return }
                self?.reveal(pendingSelection)
            }
        } else if let requestedLine {
            let row = map.flatMap { $0.row(forSourceLine: requestedLine) }.map { $0 + 1 } ?? requestedLine
            if let byte = doc.lineTable.byteOffset(line: UInt32(clamping: row), column: 1),
               case .visible(let location) = projection?.displayPosition(ofByte: byte) {
                target = NSRange(location: location, length: 0)
                if jump {
                    pressedByte = byte
                    selectedRange = NSRange(location: location, length: 0)
                }
                setNeedsLayout()
            }
        }
        setNeedsDisplay()
    }

    private func viewportLine(bottom: Bool = false) -> Int? {
        guard let document, let projection, layoutManager.numberOfGlyphs > 0 else { return nil }
        let y = bottom ? bounds.maxY - adjustedContentInset.bottom - textContainerInset.top - 1
                       : bounds.minY + adjustedContentInset.top - textContainerInset.top + 1
        let glyph = layoutManager.glyphIndex(for: CGPoint(x: 0, y: max(0, y)), in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs,
              case .source(let byte) = projection.sourcePosition(ofDisplay: layoutManager.characterIndexForGlyph(at: glyph)),
              let point = document.lineTable.lineColumn(at: byte) else { return nil }
        let row = Int(point.line)
        if bottom, let map, map.ranges.indices.contains(row - 1), let last = map.ranges[row - 1]?.upperBound {
            return last
        }
        return map?.sourceLine(ofRow: row - 1) ?? row
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pressedByte = nil
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        scheduleVisibleRange()
    }

    private func scheduleVisibleRange() {
        guard onVisible != nil else { return }
        viewportTask?.cancel()
        viewportTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            guard let self, window != nil, let start = viewportLine() else { return }
            let visible = start...max(start, viewportLine(bottom: true) ?? start)
            guard visible != lastVisible else { return }
            lastVisible = visible
            onVisible?(visible)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        if let row = viewportLine() { onPosition?(row) }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate, let row = viewportLine() { onPosition?(row) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scheduleVisibleRange()
        if let target, bounds.height > 0 {
            self.target = nil
            if target.location < textStorage.length {
                let glyph = layoutManager.glyphIndexForCharacter(at: target.location)
                let rect = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let top = -adjustedContentInset.top
                let end = contentSize.height - bounds.height + adjustedContentInset.bottom
                let y = target.location == 0 ? top : rect.minY + textContainerInset.top + top
                setContentOffset(CGPoint(x: 0, y: max(top, min(end, y))), animated: false)
            } else {
                scrollRangeToVisible(target)
            }
        }
    }

    private func render(_ doc: ReaderDocument, plan: ReaderProjection, theme: ReaderTheme) {
        let size = UIFontMetrics(forTextStyle: .body).scaledValue(for: theme.fontSize)
        var code = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        if case .postScriptName(let name) = theme.codeFont, let custom = UIFont(name: name, size: size) {
            code = custom
        }
        numberFont = .monospacedDigitSystemFont(ofSize: size * 0.84, weight: .regular)
        lineColor = UIColor(rgb: theme.currentLineRGB(isDark: dark))
        numberColor = UIColor(rgb: theme.lineNumberRGB(isDark: dark))
        backgroundColor = UIColor(rgb: theme.backgroundRGB(isDark: dark))
        tintColor = UIColor(rgb: theme.accentRGB(isDark: dark))
        let finalLine = map?.ranges.reversed().lazy.compactMap { $0?.upperBound }.first ?? doc.lineTable.lineStarts.count
        let digits = max(3, String(finalLine).count)
        let width = settings?.lineNumbers == true ? max(32, CGFloat(digits) * size * 0.55 + 11) + foldWidth : 6
        textContainerInset = UIEdgeInsets(top: 12, left: width, bottom: 32, right: 6)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = theme.lineHeightMultiple
        paragraph.lineBreakMode = .byCharWrapping
        paragraph.tabStops = []
        paragraph.defaultTabInterval = ("    " as NSString).size(withAttributes: [.font: code]).width
        let output = NSMutableAttributedString(string: plan.materialize(), attributes: [
            .font: code, .paragraphStyle: paragraph,
            .foregroundColor: UIColor(rgb: theme.foregroundRGB(isDark: dark)),
            .ligature: theme.codeLigatures == .disabled ? 0 : 1
        ])
        output.beginEditing()
        var styles: [HighlightKind: [NSAttributedString.Key: Any]] = [:]
        for kind in Set(doc.highlightSpans.map(\.kind)) {
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor(rgb: theme.rgb(for: kind, isDark: dark))]
            if theme.syntaxFormatting && [.functionName, .declarationEmphasis, .declarationTitle].contains(kind) {
                attributes[.font] = UIFont.monospacedSystemFont(ofSize: size, weight: .semibold)
            } else if theme.humanistComments && kind == .comment {
                attributes[.font] = UIFont.systemFont(ofSize: size)
            }
            styles[kind] = attributes
        }
        let plain = plan.segments.count == 1 && folds.isEmpty
        for span in doc.highlightSpans {
            guard let attributes = styles[span.kind] else { continue }
            if plain, let range = doc.byteUTF16Map.nsRange(byteLowerBound: Int(span.range.lowerBound),
                                                          byteUpperBound: Int(span.range.upperBound)) {
                output.addAttributes(attributes, range: range)
            } else {
                for range in plan.project(byteRange: span.range)?.visible ?? [] {
                    output.addAttributes(attributes, range: range)
                }
            }
        }
        for placeholder in plan.foldPlaceholders {
            let range = NSRange(location: placeholder.offset, length: 1)
            output.replaceCharacters(in: range, with: "…")
            output.addAttribute(.backgroundColor, value: tintColor.withAlphaComponent(0.18), range: range)
        }
        output.endEditing()
        attributedText = output
    }

    override func draw(_ rect: CGRect) {
        super.draw(rect)
        guard let doc = document, let projection else { return }
        let inset = textContainerInset
        let visible = rect.intersection(bounds).offsetBy(dx: -inset.left, dy: -inset.top)
        let glyphs = layoutManager.glyphRange(forBoundingRect: visible, in: textContainer)
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { [self] fragment, _, _, range, _ in
            let start = layoutManager.characterIndexForGlyph(at: range.location)
            guard case .source(let byte) = projection.sourcePosition(ofDisplay: start),
                  let position = doc.lineTable.lineColumn(at: byte) else { return }
            decorate(fragment, row: Int(position.line), first: position.column == 1)
            if position.column == 1, let note = annotations[Int(position.line)],
               let frame = annotationFrame(note, glyph: range.location) {
                ("‹ " + note.label as NSString).draw(at: frame.origin, withAttributes: [
                    .font: numberFont, .foregroundColor: numberColor
                ])
            }
        }
        // A trailing newline leaves one empty line with no glyphs.
        if layoutManager.extraLineFragmentTextContainer != nil {
            decorate(layoutManager.extraLineFragmentRect, row: doc.lineTable.lineStarts.count, first: true)
        }
    }

    private func annotationFrame(_ note: BlockEndAnnotation, glyph: Int) -> CGRect? {
        guard note.closingBrace > 0,
              case .visible = projection?.displayPosition(ofByte: note.closingBrace - 1) else { return nil }
        let used = layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
        let size = ("‹ " + note.label as NSString).size(withAttributes: [.font: numberFont])
        let x = textContainerInset.left + used.maxX + 8
        guard x + size.width < bounds.width - 8 else { return nil }
        return CGRect(x: x, y: textContainerInset.top + used.midY - size.height / 2, width: size.width, height: size.height)
    }

    private func decorate(_ fragment: CGRect, row: Int, first: Bool) {
        if map != nil && map?.label(ofRow: row - 1) == nil { return }
        let label = map?.label(ofRow: row - 1) ?? row
        let inset = textContainerInset
        let rect = CGRect(x: 0, y: inset.top + fragment.minY, width: bounds.width, height: fragment.height)
        if label == line {
            lineColor.setFill()
            UIRectFill(rect)
        }
        guard first, settings?.lineNumbers == true else { return }
        let marked = bookmarks.contains(label)
        let accent = tintColor ?? numberColor
        if marked {
            accent.setFill()
            let tab = CGRect(x: 1, y: rect.minY + 1, width: inset.left - foldWidth - 2, height: rect.height - 2)
            UIBezierPath(roundedRect: tab, cornerRadius: 4).fill()
        }
        let ink = marked ? (backgroundColor ?? .systemBackground) : (label == line ? accent : numberColor)
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: ink]
        let relative = settings?.relativeLineNumbers == true && line != label
        let value = String(relative ? abs(label - (line ?? 0)) : label) as NSString
        let x = inset.left - foldWidth - 5 - value.size(withAttributes: attrs).width
        let y = rect.midY - numberFont.lineHeight / 2
        value.draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
        if let id = headers[row] {
            let icon = (folds.contains(id) ? "▸" : "▾") as NSString
            icon.draw(at: CGPoint(x: inset.left - 14, y: y), withAttributes: [.font: numberFont, .foregroundColor: numberColor])
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool { true }

    private func clearHighlights() {
        guard !highlights.isEmpty else { return }
        textStorage.beginEditing()
        for range in highlights {
            textStorage.removeAttribute(.backgroundColor, range: range)
        }
        highlights.removeAll()
        textStorage.endEditing()
    }

    @objc private func tapped(_ sender: UITapGestureRecognizer) {
        let point = sender.location(in: self)
        let location = CGPoint(x: max(0, point.x - textContainerInset.left), y: point.y - textContainerInset.top)
        guard let doc = document, let projection, location.y >= 0,
              location.y < layoutManager.usedRect(for: textContainer).maxY else { return }
        let gutter = settings?.lineNumbers == true && point.x < textContainerInset.left
        if gutter, layoutManager.extraLineFragmentTextContainer != nil,
           layoutManager.extraLineFragmentRect.contains(location) {
            onBookmark?(doc.lineTable.lineStarts.count)
            return
        }
        let glyph = layoutManager.glyphIndex(for: location, in: textContainer)
        guard glyph < layoutManager.numberOfGlyphs else { return }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        switch projection.sourcePosition(ofDisplay: index) {
        case .placeholder(let id): toggleFold?(id)
        case .source(let byte):
            guard let position = doc.lineTable.lineColumn(at: byte) else { return }
            let row = Int(position.line)
            let sourceLine = map?.sourceLine(ofRow: row - 1) ?? row
            if map != nil {
                navigate?(sourceLine)
                return
            }
            if gutter {
                if point.x >= textContainerInset.left - foldWidth, let id = headers[row] { toggleFold?(id) }
                else { onBookmark?(sourceLine) }
                return
            }
            if let note = annotations[row], annotationFrame(note, glyph: glyph)?.insetBy(dx: -4, dy: -4).contains(point) == true,
               let header = doc.lineTable.lineColumn(at: note.headerOffset) {
                navigate?(Int(header.line))
                return
            }
            clearHighlights()
            pressedByte = byte
            guard selectedRange.length == 0,
                  layoutManager.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).contains(location),
                  doc.languageMode.language != .javascript else { return }

            if let identifiers {
                if let pair = identifiers.brackets.bracket(at: byte), let partner = pair.partner {
                    highlights = [byte, partner].compactMap {
                        projection.project(byteRange: .init(lowerBound: $0, upperBound: $0 + 1))?.visible.first
                    }
                } else {
                    highlights = identifiers.occurrences(at: byte).compactMap {
                        projection.project(byteRange: $0)?.visible.first
                    }
                }
                if let name = identifiers.name(at: byte), colors[name] != nil { highlights.removeAll() }
                textStorage.beginEditing()
                for range in highlights {
                    textStorage.addAttribute(.backgroundColor, value: tintColor.withAlphaComponent(0.24),
                                                        range: range)
                }
                textStorage.endEditing()
                guard identifiers.name(at: byte) != nil else { return }
            }
            onSelect?(sourceLine, Int(position.column))
        case nil: break
        }
    }

    private func sourceText(_ range: NSRange) -> String? {
        guard let document, let ranges = projection?.sourceRanges(forDisplay: range), !ranges.isEmpty else { return nil }
        return ranges.map { String(decoding: document.bytes[Int($0.lowerBound)..<Int($0.upperBound)], as: UTF8.self) }.joined()
    }

    override func copy(_ sender: Any?) {
        if let source = sourceText(selectedRange) { UIPasteboard.general.string = source }
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                  suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard let source = sourceText(range), let first = projection?.sourceRanges(forDisplay: range)?.first,
              let position = document?.lineTable.lineColumn(at: first.lowerBound) else { return nil }
        let row = Int(position.line)
        let n = map?.sourceLine(ofRow: row - 1) ?? row
        let column = Int(position.column)
        if map != nil {
            let show = UIAction(title: readerString("Show source")) { [weak self] _ in self?.navigate?(n) }
            return UIMenu(children: [show] + suggestedActions)
        }
        var actions: [UIMenuElement] = onBookmark == nil ? [] : [
            UIAction(title: readerString("Ask AI"), image: UIImage(systemName: "sparkles")) { [weak self] _ in self?.onAsk?(source) },
            UIAction(title: readerString("Context"), image: UIImage(systemName: "scope")) { [weak self] _ in self?.onSelect?(n, column) },
            UIAction(title: readerString(bookmarks.contains(n) ? "Remove bookmark" : "Bookmark"), image: UIImage(systemName: "bookmark")) { [weak self] _ in self?.onBookmark?(n) }
        ]
        actions.append(UIAction(title: readerString("Select inside brackets")) { [weak self] _ in self?.selectInside() })
        if let name = identifiers?.name(at: first.lowerBound) {
            actions.append(UIAction(title: readerString(colors[name] == nil ? "Highlight name" : "Remove highlight")) {
                [weak self] _ in self?.onHighlight?(name, nil)
            })
            let choices = (0..<Int(ReaderTheme.highlightSlotCount)).map { slot in
                let image = UIImage(systemName: "circle.fill")?.withTintColor(highlightColor(slot), renderingMode: .alwaysOriginal)
                return UIAction(title: String(slot + 1), image: image) { [weak self] _ in self?.onHighlight?(name, slot) }
            }
            actions.append(UIMenu(title: readerString("Highlight color"), children: choices))
        }
        return UIMenu(children: actions + suggestedActions)
    }
}

extension CodeTextView {
    private var activeByte: UInt32? {
        if selectedRange.length > 0, let start = projection?.sourceRanges(forDisplay: selectedRange)?.first {
            return start.lowerBound
        }
        if let pressedByte { return pressedByte }
        if let row = viewportLine() ?? line {
            return document?.lineTable.byteOffset(line: UInt32(clamping: row), column: 1)
        }
        return nil
    }

    func scope(in source: ReaderDocument? = nil) -> OutlineFacet? {
        guard let doc = source ?? document else { return nil }
        var offset = activeByte
        if let map {
            var row = viewportLine()
            if selectedRange.length > 0, let start = activeByte,
               let position = document?.lineTable.lineColumn(at: start) {
                row = map.sourceLine(ofRow: Int(position.line) - 1)
            }
            offset = row.flatMap { doc.lineTable.byteOffset(line: UInt32(clamping: $0), column: 1) }
        }
        guard let byte = offset else { return nil }
        if let scope = ReadingPlan.focusTarget(at: byte, in: doc)?.facet
            ?? ReadingPlan.enclosingAssociatedFacets(at: byte, in: doc).last { return scope }
        // Without a selection the top line may be a doc comment or blank.
        guard selectedRange.length == 0, let bottom = viewportLine(bottom: true) else { return nil }
        return doc.foldTopology?.associatedFacets.first { facet in
            guard facet.nameRange.lowerBound >= byte,
                  let position = doc.lineTable.lineColumn(at: facet.nameRange.lowerBound) else { return false }
            return Int(position.line) <= bottom
        }
    }

    func toggleCurrentFold() {
        guard let document, let byte = activeByte, let row = document.lineTable.lineColumn(at: byte)?.line,
              let id = headers[Int(row)] ?? document.foldTopology?.containing(byte).last?.id
        else { showMessage?(readerString("No enclosing declaration.")); return }
        toggleFold?(id)
    }

    private func reveal(_ range: CodeInsightCore.ByteRange) {
        guard let projected = projection?.project(byteRange: range) else { return }
        if !projected.folds.isEmpty {
            pendingSelection = range
            let hidden = folds.filter { id in
                document?.foldTopology?.region(for: id)?.bodyRange.overlaps(range) == true
            }
            expandFolds?(hidden)
            return
        }
        guard let display = projected.visible.first else { return }
        pressedByte = range.lowerBound
        becomeFirstResponder()
        selectedRange = display
        scrollRangeToVisible(display)
        if let row = document?.lineTable.lineColumn(at: range.lowerBound)?.line {
            onPosition?(map?.sourceLine(ofRow: Int(row) - 1) ?? Int(row))
        }
    }

    func matchBracket() {
        guard let byte = activeByte, let pairs = identifiers?.brackets,
              let partner = (pairs.bracket(at: byte) ?? (byte > 0 ? pairs.bracket(at: byte - 1) : nil))?.partner
        else { showMessage?(readerString("No matching bracket.")); return }
        reveal(.init(lowerBound: partner, upperBound: partner + 1))
    }

    func selectInside() {
        guard let byte = activeByte, let pairs = identifiers?.brackets else { return }
        let end = projection?.sourceRanges(forDisplay: selectedRange)?.last?.upperBound ?? byte
        let pair: (open: UInt32, close: UInt32)?
        if let partner = pairs.bracket(at: byte)?.partner, end <= byte + 1, partner > byte {
            pair = (min(byte, partner), max(byte, partner))
        } else {
            pair = pairs.enclosingPair(lower: byte, upper: end)
        }
        guard let pair, pair.close > pair.open + 1 else { showMessage?(readerString("No matching bracket.")); return }
        reveal(.init(lowerBound: pair.open + 1, upperBound: pair.close))
    }

    private func highlightColor(_ slot: Int) -> UIColor {
        guard let settings else { return .systemYellow }
        return UIColor(rgb: ReaderTheme(settings: settings).highlightRGB(slot: UInt8(clamping: slot), isDark: dark))
    }

    private func paintColors() {
        clearHighlights()
        paintedColors = colors
        textStorage.beginEditing()
        defer { textStorage.endEditing() }
        for range in persistent { textStorage.removeAttribute(.backgroundColor, range: range) }
        persistent.removeAll(keepingCapacity: true)
        guard let identifiers, let projection, let document else { return }
        var rows: [Int: [Int]] = [:]
        for (name, slot) in colors {
            let color = highlightColor(slot)
            for hit in identifiers.occurrences(named: name) {
                if let line = document.lineTable.lineColumn(at: hit.lowerBound)?.line {
                    rows[slot, default: []].append(Int(line))
                }
                if let range = projection.project(byteRange: hit)?.visible.first {
                    persistent.append(range)
                    textStorage.addAttribute(.backgroundColor, value: color, range: range)
                }
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard self?.projection?.identity == projection.identity else { return }
            self?.onColorRows?(rows)
        }
    }

    func highlightName() {
        guard let byte = activeByte, let name = identifiers?.name(at: byte)
        else { showMessage?(readerString("Select an identifier first.")); return }
        onHighlight?(name, nil)
    }

    func nextOccurrence(of name: String, reverse: Bool = false) {
        guard let hits = identifiers?.occurrences(named: name), !hits.isEmpty else {
            showMessage?(readerString("No occurrences in this file."))
            return
        }
        let cursor = activeByte ?? 0
        let destination = reverse ? hits.last(where: { $0.lowerBound < cursor }) ?? hits.last
                                  : hits.first(where: { $0.lowerBound > cursor }) ?? hits.first
        if let destination { reveal(destination) }
    }
}
