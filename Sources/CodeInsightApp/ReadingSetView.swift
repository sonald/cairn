@preconcurrency import AppKit
import CodeInsightAppModel
import CodeInsightReaderCore
import CodeInsightReaderUI

@MainActor
private final class ReadingSetDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class ReadingSetView: NSView {
    var onEdit: ((Int, Int?) -> Void)?
    var onOpen: ((Int) -> Void)?
    var onExpand: ((Int) -> Void)?
    var onViewEvidence: ((Int) -> Void)?
    var onScroll: ((Double) -> Void)?

    private let scrollView = NSScrollView()
    private let documentView = ReadingSetDocumentView()
    private let content = NSStackView(.vertical, [], spacing: 14, alignment: .width)
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField.label(size: 11)
    private let emptyLabel = NSTextField(wrappingLabelWithString: localized("readingSet.empty"))
    private var cards: [ReadingSetExcerptView] = []
    private var theme = ReaderTheme(settings: ReaderSettings())
    private var settings = ReaderSettings()
    private var fontEnvironmentRevision: UInt64?
    private var isStopped = false
    private var layoutPending = false
    private var updatingLayout = false
    private var lastWidth: CGFloat = -1
    private var anchor: (card: Int, location: Int?, offset: CGFloat, bottom: Bool)?
    nonisolated(unsafe) private var scrollEventMonitor: Any?
    nonisolated(unsafe) private var scrollObserver: NSObjectProtocol?

    override var isFlipped: Bool { true }
    private(set) var selfTestDrawCount = 0

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        selfTestDrawCount += 1
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        scrollView.show(documentView, autohides: true)
        titleLabel.font = cairnSerifFont(ofSize: 22, weight: .medium)
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        [titleLabel, subtitleLabel, emptyLabel].forEach(content.addArrangedSubview)
        fill(with: scrollView)
        documentView.fill(with: content, inset: 18)
        documentView.fix()
        documentView.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor).isActive = true
        emptyLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        setAccessibilityElement(false)
        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                if let self, !isStopped { onScroll?(scrollOffset) }
            }
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown]) { [weak self] event in
            MainActor.assumeIsolated {
                if event.window === self?.window { self?.anchor = nil }
            }
            return event
        }
        apply(settings: ReaderSettings())
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let scrollEventMonitor { NSEvent.removeMonitor(scrollEventMonitor) }
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    }

    func display(
        title: String,
        excerpts: [ReadingSetExcerpt],
        canOpen: Bool = true,
        canExpand: Bool = true,
        canViewEvidence: Bool = true,
        openAvailability: [Bool]? = nil,
        expandAvailability: [Bool]? = nil,
        skippedReasons: [String] = []
    ) {
        guard !isStopped else { return }
        anchor = nil
        titleLabel.stringValue = localizedFormat("readingSet.title", title)
        var subtitle = localizedFormat("readingSet.count", Int64(excerpts.count))
        if !skippedReasons.isEmpty {
            var order: [String] = []
            var counts: [String: Int] = [:]
            for reason in skippedReasons {
                if counts[reason] == nil { order.append(reason) }
                counts[reason, default: 0] += 1
            }
            let reasons = order.map { reason in
                let count = counts[reason, default: 0]
                let text = localizedReadingSetText(reason)
                return count == 1 ? text : "\(text) ×\(count)"
            }.joined(separator: "; ")
            subtitle += localizedFormat("readingSet.skipped", Int64(skippedReasons.count), reasons)
        }
        subtitleLabel.stringValue = subtitle
        cards.forEach { $0.removeFromSuperview() }
        cards = excerpts.enumerated().map { index, excerpt in
            let card = ReadingSetExcerptView(index: index)
            func allowed(_ availability: [Bool]?) -> Bool {
                availability.map { $0.indices.contains(index) && $0[index] } ?? true
            }
            if canOpen && allowed(openAvailability) { card.onOpen = { [weak self] in self?.onOpen?(index) } }
            if canExpand && allowed(expandAvailability) { card.onExpand = { [weak self] in self?.onExpand?(index) } }
            if canViewEvidence { card.onViewEvidence = { [weak self] in self?.onViewEvidence?(index) } }
            card.onEdit = { [weak self] move in self?.onEdit?(index, move) }
            card.display(excerpt, settings: settings)
            content.addArrangedSubview(card)
            return card
        }
        content.stretch(cards)
        requestLayout()
        emptyLabel.isHidden = !excerpts.isEmpty
        setAccessibilityLabel(localizedFormat("readingSet.titleAX", title))
        let skipped = skippedReasons.isEmpty
            ? "" : localizedFormat("readingSet.skippedAX", Int64(skippedReasons.count))
        setAccessibilityValue(localizedFormat("readingSet.countAX", Int64(excerpts.count), skipped))
    }

    func apply(settings: ReaderSettings) {
        guard !isStopped else { return }
        let revision = ReaderFontResolver.shared.fontEnvironmentRevision
        guard self.settings != settings || fontEnvironmentRevision != revision else { return }
        let metricsChanged = ReaderTypographyKey(settings: self.settings) != ReaderTypographyKey(settings: settings)
            || self.settings.wrapLines != settings.wrapLines
            || fontEnvironmentRevision != revision
        if metricsChanged { captureAnchor() }
        fontEnvironmentRevision = revision
        self.settings = settings
        theme = ReaderTheme(settings: settings)
        // Cards sit on the chrome well so each frozen excerpt reads as a page.
        paint(theme.chromeColor)
        titleLabel.textColor = theme.foregroundColor
        subtitleLabel.textColor = theme.chromeSecondaryColor
        emptyLabel.textColor = theme.chromeSecondaryColor
        cards.forEach { $0.apply(settings: settings) }
        if metricsChanged { requestLayout() }
        needsDisplay = true
    }

    func restoreScrollOffset(_ offset: Double?) {
        guard !isStopped, let offset else { return }
        anchor = nil
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, offset)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    override var isHidden: Bool {
        didSet {
            if isHidden { anchor = nil }
            else { requestLayout() }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize.width != frame.width { captureAnchor() }
        super.setFrameSize(newSize)
    }

    override func layout() {
        super.layout()
        let width = scrollView.contentView.bounds.width
        if width != lastWidth && !updatingLayout {
            captureAnchor()
            requestLayout()
        }
    }

    private func captureAnchor() {
        guard !isStopped, anchor == nil, !updatingLayout, !isHidden, cards.contains(where: { $0.measurements > 0 }) else { return }
        anchor = viewportAnchor()
    }

    private func viewportAnchor() -> (card: Int, location: Int?, offset: CGFloat, bottom: Bool)? {
        let top = scrollView.contentView.bounds.minY
        guard let index = cards.firstIndex(where: { $0.convert($0.bounds, to: documentView).maxY > top }) else { return nil }
        let card = cards[index]
        let point = card.convert(NSPoint(x: 0, y: top), from: documentView)
        if let row = card.row(at: point.y) {
            let y = card.convert(NSPoint(x: 0, y: row.y), to: documentView).y
            return (index, row.location, y - top, false)
        }
        let bottom = point.y > card.codeView.convert(card.codeView.bounds, to: card).maxY
        let reference = NSPoint(x: 0, y: bottom ? card.bounds.height : 0)
        return (index, nil, card.convert(reference, to: documentView).y - top, bottom)
    }

    /// Terminal host teardown. Keep frozen cards and the final scroll position
    /// readable for checkpointing, but never resume queued layout or publication.
    func stopPendingLayout() {
        isStopped = true
        layoutPending = false
        anchor = nil
        onScroll = nil
        if let scrollObserver {
            NotificationCenter.default.removeObserver(scrollObserver)
            self.scrollObserver = nil
        }
        if let scrollEventMonitor {
            NSEvent.removeMonitor(scrollEventMonitor)
            self.scrollEventMonitor = nil
        }
    }

    private func requestLayout() {
        guard !isStopped, !layoutPending else { return }
        layoutPending = true
        DispatchQueue.main.async { [weak self] in self?.selfTestFlushLayout() }
    }

    func selfTestFlushLayout() {
        guard !isStopped, layoutPending, !updatingLayout else { return }
        layoutPending = false
        guard bounds.width > 0 else { return }
        updatingLayout = true
        layoutSubtreeIfNeeded()
        scrollView.tile()
        lastWidth = scrollView.contentView.bounds.width
        for card in cards { card.measure() }
        layoutSubtreeIfNeeded()
        if let saved = anchor, cards.indices.contains(saved.card), !isHidden {
            let y = documentY(of: saved) - saved.offset
            let maxY = max(0, documentView.bounds.height - scrollView.contentView.bounds.height)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), maxY)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        updatingLayout = false
        if scrollView.contentView.bounds.width != lastWidth { requestLayout() }
        needsDisplay = true
    }

    private func documentY(of saved: (card: Int, location: Int?, offset: CGFloat, bottom: Bool)) -> CGFloat {
        let card = cards[saved.card]
        let y = saved.location.flatMap { card.y(for: $0) } ?? (saved.bottom ? card.bounds.height : 0)
        return card.convert(NSPoint(x: 0, y: y), to: documentView).y
    }

    var selfTestGutterLabels: [[String]] { cards.map { $0.gutterLabels } }
    var selfTestCodeViews: [NSTextView] { cards.map(\.codeView) }
    var selfTestTextViews: [NSTextView] { selfTestCodeViews }
    var selfTestCodeScrollViews: [NSScrollView] { cards.map(\.codeScroll) }
    var selfTestScrollView: NSScrollView { scrollView }
    var selfTestMeasurementCount: Int { cards.reduce(0) { $0 + $1.measurements } }
    var selfTestLayoutPending: Bool { layoutPending }
    var selfTestViewportAnchor: (card: Int, location: Int?, offset: CGFloat)? {
        guard let saved = anchor ?? viewportAnchor(), cards.indices.contains(saved.card) else { return nil }
        return (saved.card, saved.location, documentY(of: saved) - scrollView.contentView.bounds.minY)
    }
    var selfTestLayoutState: [(measurements: Int, heightConstraints: Int, contentBottom: CGFloat, documentHeight: CGFloat)] {
        // The scroll view also owns constraints for its scroller/clip children.
        cards.map { card in
            (card.measurements, card.codeScroll.constraints.filter {
                $0.firstItem === card.codeScroll && $0.firstAttribute == .height
                    && $0.relation == .equal && $0.secondItem == nil && $0.isActive
            }.count, card.textBottom + 10, card.codeDocument.bounds.height)
        }
    }

    var scrollOffset: Double { Double(scrollView.contentView.bounds.minY) }

    var selfTestCardCount: Int { cards.count }
    var selfTestCardFrames: [NSRect] {
        layoutSubtreeIfNeeded()
        return cards.map { $0.convert($0.bounds, to: documentView) }
    }
    var selfTestCodeGeometry: [(String, Bool, Bool)] { cards.map(\.selfTestCodeGeometry) }
    var selfTestActionState: [[(String, Bool, Bool)]] { cards.map(\.selfTestActionState) }
}

@MainActor
private final class ReadingSetExcerptView: NSView {
    var onEdit: ((Int?) -> Void)?
    var onOpen: (() -> Void)?
    var onExpand: (() -> Void)?
    var onViewEvidence: (() -> Void)?

    override var isFlipped: Bool { true }

    private let index: Int
    private let roleLabel = NSTextField.label(size: 9.5, weight: .bold)
    private let symbolLabel = NSTextField(labelWithString: "")
    private let pathLabel = NSTextField(labelWithString: "")
    private let badge = ReadingSetChipView()
    private let caveat = ReadingSetChipView()
    private let provenance = ReadingSetChipView()
    let codeScroll = NSScrollView()
    let codeDocument = ReadingSetDocumentView()
    private let lineNumbers = ReadingSetGutterView()
    let codeView = NSTextView(usingTextLayoutManager: true)
    private let openButton = NSButton()
    private let expandButton = NSButton()
    private let evidenceButton = NSButton()
    private var excerpt: ReadingSetExcerpt?
    private var theme = ReaderTheme(settings: ReaderSettings())
    private var codeHeight: CGFloat = 40
    private var settings = ReaderSettings()
    private struct ExcerptLayoutKey: Equatable {
        let width: CGFloat
        let wrap: Bool
        let font: ResolvedFontKey
        let lineHeight: Double
        let gutterWidth: CGFloat
        let scrollerStyle: NSScroller.Style
    }
    private var signature: ExcerptLayoutKey?
    private var resolvedFont: ResolvedCodeFont?
    private var measuredGutterWidth: CGFloat?
    private var rows: [(range: NSRange, rect: NSRect)] = []
    private var sourceLabels: [(offset: Int, label: String)] = []
    private var unwrappedX: CGFloat = 0
    private var codeScrollHeightConstraint: NSLayoutConstraint!
    private let paragraphLayout = ReaderParagraphLayout()
    private(set) var measurements = 0
    private(set) var textBottom: CGFloat = 0

    init(index: Int) {
        self.index = index
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        symbolLabel.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        pathLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        pathLabel.lineBreakMode = .byTruncatingMiddle
        let spacer = NSView()
        spacer.resists(hugging: .defaultLow)
        codeScroll.show(codeDocument, vertical: false, horizontal: true, autohides: true)
        codeView.isEditable = false
        codeView.isSelectable = true
        codeView.isRichText = false
        codeView.drawsBackground = false
        codeView.textContainerInset = .zero
        codeView.isVerticallyResizable = false
        codeView.isHorizontallyResizable = true
        codeView.textContainer?.widthTracksTextView = false
        codeView.textContainer?.heightTracksTextView = false
        codeView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        codeView.setAccessibilityLabel(localized("readingSet.source"))
        codeDocument.addSubview(lineNumbers)
        codeDocument.addSubview(codeView)
        func set(_ button: NSButton, _ title: String, _ action: Selector) {
            button.configure(title: title, size: 11, weight: .medium, bezel: .inline, target: self, action: action)
        }
        set(openButton, localized("readingSet.open"), #selector(open(_:)))
        set(expandButton, localized("readingSet.expand"), #selector(expand(_:)))
        set(evidenceButton, localized("readingSet.evidence"), #selector(evidence(_:)))
        let edits = [("↑", -1), ("↓", 1), (localized("main.delete"), 0)].map { title, move in
            let button = NSButton()
            set(button, title, #selector(edit(_:)))
            button.tag = move
            if move != 0 { button.toolTip = move < 0 ? localized("readingSet.up") : localized("readingSet.down") }
            return button
        }
        let insets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        let header = NSStackView(
            .horizontal, [roleLabel, symbolLabel, pathLabel, spacer, badge, caveat, provenance],
            spacing: 8, alignment: .centerY, insets: insets
        )
        let actions = NSStackView(
            .horizontal, [openButton, expandButton, evidenceButton] + edits,
            spacing: 12, alignment: .centerY, insets: insets
        )
        header.fix(height: 34)
        actions.fix(height: 32)
        fill(with: NSStackView(.vertical, [header, codeScroll, actions], spacing: 0, alignment: .width))
        codeScrollHeightConstraint = codeScroll.heightAnchor.constraint(equalToConstant: 40)
        codeScrollHeightConstraint.isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func display(_ excerpt: ReadingSetExcerpt, settings: ReaderSettings) {
        paragraphLayout.reset()
        self.excerpt = excerpt
        roleLabel.stringValue = localizedReadingSetText(excerpt.role).uppercased()
        symbolLabel.stringValue = excerpt.symbol
        pathLabel.stringValue = "\(excerpt.path):\(excerpt.line)"
        let ai = excerpt.sourceKind == .aiAnswer
        let manual = ai || excerpt.role == "SOURCE"
        pathLabel.isHidden = ai
        badge.isHidden = manual
        evidenceButton.isHidden = manual
        expandButton.isHidden = ai
        codeView.string = ai ? excerpt.symbol + "\n\n" + excerpt.sourceText : excerpt.sourceText
        var nextLine = excerpt.firstLine
        var offset = 0
        sourceLabels = ai ? [] : excerpt.sourceText.components(separatedBy: "\n").map { line in
            defer { offset += line.utf16.count + 1 }
            guard line != "…" && line != "…\r" else { return (offset, "") }
            defer { nextLine &+= 1 }
            return (offset, String(nextLine))
        }
        signature = nil
        measuredGutterWidth = nil
        openButton.isHidden = ai || excerpt.sourceKind == .dependencyCaptured
        openButton.isEnabled = onOpen != nil
        expandButton.isEnabled = onExpand != nil
        evidenceButton.isEnabled = onViewEvidence != nil
        setAccessibilityLabel(
            localizedFormat("readingSet.excerptAX", localizedReadingSetText(excerpt.role), excerpt.symbol, excerpt.path, Int64(excerpt.line))
        )
        setAccessibilityValue(
            "\(localized("readingSet." + excerpt.inspector.badge.rawValue.lowercased())), \(provenanceText(excerpt))"
        )
        apply(settings: settings)
    }

    func apply(settings: ReaderSettings) {
        let metricsChanged = resolvedFont == nil
            || ReaderTypographyKey(settings: self.settings) != ReaderTypographyKey(settings: settings)
            || resolvedFont?.key.fontEnvironmentRevision != ReaderFontResolver.shared.fontEnvironmentRevision
        self.settings = settings
        let theme = ReaderTheme(settings: settings)
        if signature == nil || self.theme != theme { codeView.textColor = theme.foregroundColor }
        self.theme = theme
        paint(theme.backgroundColor, cornerRadius: 10)
        layer?.borderColor = theme.chromeDividerColor.cgColor
        symbolLabel.textColor = theme.foregroundColor
        pathLabel.textColor = theme.chromeSecondaryColor
        if metricsChanged {
            resolvedFont = ReaderFontResolver.shared.resolve(theme: theme)
            lineNumbers.font = .monospacedDigitSystemFont(ofSize: theme.fontSize, weight: .regular)
            measuredGutterWidth = nil
        }
        lineNumbers.textColor = theme.chromeTertiaryColor
        lineNumbers.needsDisplay = true
        guard let excerpt else {
            roleLabel.textColor = theme.accentColor
            return
        }
        // The role eyebrow speaks in the same color as its provenance badge.
        let (text, color, fill, border): (String, NSColor, NSColor, NSColor) = switch excerpt.inspector.badge {
        case .verified: (localized("readingSet.verified"), theme.verifiedColor, theme.mossSoftColor, theme.mossSoftColor)
        case .inferred: (localized("readingSet.inferred"), theme.inferredColor, theme.slateSoftColor, theme.slateSoftColor)
        case .unresolved: (localized("readingSet.unresolved"), theme.unresolvedColor, .clear, theme.unresolvedBorderColor)
        }
        roleLabel.textColor = color
        badge.display(text, foreground: color, background: fill, border: border)
        caveat.display(
            excerpt.caveat.map(localizedReadingSetText), foreground: theme.warningColor, background: .clear,
            border: theme.warningColor
        )
        let dependency = excerpt.sourceKind == .dependencyCaptured
        provenance.display(
            provenanceText(excerpt),
            foreground: dependency ? theme.chromeSecondaryColor : theme.accentColor,
            background: .clear,
            border: dependency ? theme.chromeTertiaryColor : theme.accentColor,
            dashed: dependency
        )
        for button in [openButton, expandButton, evidenceButton] {
            button.contentTintColor = theme.accentColor
        }
    }

    private func provenanceText(_ excerpt: ReadingSetExcerpt) -> String {
        switch excerpt.sourceKind {
        case .projectCommit:
            localizedFormat("readingSet.project", excerpt.revision.map { String($0.prefix(7)) } ?? localized("readingSet.captured"))
        case .worktreeCaptured: localized("readingSet.worktree")
        case .aiAnswer: localized("ai.answer")
        case .dependencyCaptured: localized("readingSet.dependency")
        }
    }

    @objc private func open(_ sender: Any?) { onOpen?() }
    @objc private func edit(_ sender: NSButton) { onEdit?(sender.tag == 0 ? nil : sender.tag) }
    @objc private func expand(_ sender: Any?) { onExpand?() }
    @objc private func evidence(_ sender: Any?) { onViewEvidence?() }

    func measure() {
        guard bounds.width > 0, let resolvedFont, let manager = codeView.textLayoutManager,
              let content = manager.textContentManager else { return }
        let wrap = excerpt?.sourceKind == .aiAnswer || settings.wrapLines
        let font = resolvedFont.font
        let gutterWidth = measuredGutterWidth ?? ceil(sourceLabels.map {
            ($0.label as NSString).size(withAttributes: [.font: lineNumbers.font]).width
        }.max() ?? 0) + 8
        measuredGutterWidth = gutterWidth
        let nextSignature = ExcerptLayoutKey(
            width: bounds.width, wrap: wrap, font: resolvedFont.key,
            lineHeight: settings.lineHeightMultiple, gutterWidth: gutterWidth,
            scrollerStyle: codeScroll.scrollerStyle
        )
        guard nextSignature != signature else { return }
        measurements += 1
        let selected = codeView.selectedRanges
        let affinity = codeView.selectionAffinity
        defer {
            if codeView.selectedRanges != selected || codeView.selectionAffinity != affinity {
                codeView.setSelectedRanges(selected, affinity: affinity, stillSelecting: false)
            }
        }
        if codeScroll.hasHorizontalScroller {
            unwrappedX = codeScroll.contentView.bounds.minX
        }
        codeScroll.hasHorizontalScroller = !wrap
        codeScroll.tile()
        let available = max(1, codeScroll.contentSize.width - gutterWidth - 12)
        codeView.isHorizontallyResizable = !wrap
        codeView.autoresizingMask = wrap ? [.width] : []
        codeView.textContainer?.widthTracksTextView = wrap
        codeView.frame.size.width = available
        codeView.textContainer?.containerSize = NSSize(width: wrap ? available : CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        guard let storage = codeView.textStorage else { return }
        let previousSignature = signature
        signature = nil
        content.performEditingTransaction {
            storage.beginEditing()
            let range = NSRange(location: 0, length: storage.length)
            if previousSignature?.font != nextSignature.font {
                paragraphLayout.reset()
                storage.removeAttribute(.ligature, range: range)
                storage.removeAttribute(.kern, range: range)
                storage.addAttributes(resolvedFont.attributes, range: range)
            }
            if previousSignature?.lineHeight != nextSignature.lineHeight {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineHeightMultiple = CGFloat(settings.lineHeightMultiple)
                paragraph.lineBreakMode = .byWordWrapping
                storage.addAttribute(.paragraphStyle, value: paragraph, range: range)
            }
            paragraphLayout.apply(to: storage, wrap: wrap,
                width: available - 2 * (codeView.textContainer?.lineFragmentPadding ?? 0), font: font)
            storage.endEditing()
        }
        manager.invalidateLayout(for: content.documentRange)
        manager.ensureLayout(for: content.documentRange)
        rows = []
        var usedWidth: CGFloat = 0
        textBottom = 0
        manager.enumerateTextLayoutFragments(from: content.documentRange.location, options: [.ensuresLayout, .ensuresExtraLineFragment]) { fragment in
            let start = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments {
                let rect = line.typographicBounds.offsetBy(dx: fragment.layoutFragmentFrame.minX, dy: fragment.layoutFragmentFrame.minY)
                self.rows.append((NSRange(location: start + line.characterRange.location, length: line.characterRange.length), rect))
                usedWidth = max(usedWidth, rect.maxX)
                self.textBottom = max(self.textBottom, rect.maxY)
            }
            return true
        }
        guard textBottom.isFinite, usedWidth.isFinite,
              codeView.string.isEmpty || (!rows.isEmpty && textBottom > 0) else { return }
        let textHeight = max(ceil(textBottom), ceil(font.ascender - font.descender))
        let textWidth = wrap ? available : max(available, ceil(usedWidth) + 2 * (codeView.textContainer?.lineFragmentPadding ?? 5))
        codeView.frame = NSRect(x: gutterWidth + 12, y: 10, width: textWidth, height: textHeight)
        codeDocument.frame = NSRect(x: 0, y: 0, width: max(codeScroll.contentSize.width, gutterWidth + 12 + textWidth), height: textHeight + 20)
        lineNumbers.frame = NSRect(x: 0, y: 10, width: gutterWidth, height: textHeight)
        lineNumbers.labels = sourceLabels.compactMap { source in
            guard !source.label.isEmpty, let row = rows.first(where: { $0.range.location == source.offset }) else { return nil }
            return (source.label, row.rect)
        }
        lineNumbers.needsDisplay = true
        codeScroll.tile()
        let scrollerHeight = max(0, codeScroll.bounds.height - codeScroll.contentSize.height)
        codeHeight = textHeight + 20 + scrollerHeight
        codeScrollHeightConstraint.constant = codeHeight
        signature = nextSignature
        let x = wrap ? 0 : min(unwrappedX, max(0, codeDocument.bounds.width - codeScroll.contentSize.width))
        codeScroll.contentView.scroll(to: NSPoint(x: x, y: 0))
        codeScroll.reflectScrolledClipView(codeScroll.contentView)
    }

    func row(at y: CGFloat) -> (location: Int, y: CGFloat)? {
        let local = codeView.convert(NSPoint(x: 0, y: y), from: self).y
        guard local >= 0, local <= codeView.bounds.height,
              let row = rows.first(where: { $0.rect.maxY > local }) else { return nil }
        return (row.range.location, codeView.convert(NSPoint(x: 0, y: row.rect.minY), to: self).y)
    }

    func y(for location: Int) -> CGFloat? {
        guard let row = rows.first(where: { NSLocationInRange(location, $0.range) || ($0.range.length == 0 && $0.range.location == location) }) else { return nil }
        return codeView.convert(NSPoint(x: 0, y: row.rect.minY), to: self).y
    }

    var gutterLabels: [String] { lineNumbers.labels.map(\.0) }

    var selfTestCodeGeometry: (String, Bool, Bool) {
        (
            sourceLabels.map(\.label).joined(separator: "\n"),
            codeView.textContainer?.widthTracksTextView == false,
            codeScroll.hasHorizontalScroller
        )
    }

    var selfTestActionState: [(String, Bool, Bool)] {
        [openButton, expandButton, evidenceButton].map {
            ($0.title, $0.isHidden, $0.isEnabled)
        }
    }
}

@MainActor
private final class ReadingSetGutterView: NSView {
    var labels: [(String, NSRect)] = []
    var font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    var textColor = NSColor.secondaryLabelColor
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for (label, row) in labels where row.intersects(dirtyRect) {
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor]
            let size = (label as NSString).size(withAttributes: attributes)
            (label as NSString).draw(at: NSPoint(x: bounds.width - size.width - 4, y: row.minY + (row.height - size.height) / 2), withAttributes: attributes)
        }
    }
}

@MainActor
private final class ReadingSetChipView: NSStackView {
    private let label = NSTextField.label(size: 9.5, weight: .medium)
    private let dashedBorder = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .horizontal
        alignment = .centerY
        edgeInsets = NSEdgeInsets(top: 1, left: 5, bottom: 1, right: 5)
        wantsLayer = true
        addArrangedSubview(label)
        dashedBorder.fillColor = NSColor.clear.cgColor
        dashedBorder.lineWidth = 1
        dashedBorder.lineDashPattern = [3, 2]
        layer?.addSublayer(dashedBorder)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func display(
        _ text: String?, foreground: NSColor, background: NSColor, border: NSColor, dashed: Bool = false
    ) {
        label.stringValue = text ?? ""
        label.textColor = foreground
        paint(background, cornerRadius: 4)
        layer?.borderColor = border.cgColor
        layer?.borderWidth = dashed ? 0 : 1
        dashedBorder.strokeColor = border.cgColor
        dashedBorder.isHidden = !dashed
        isHidden = text == nil
    }

    override func layout() {
        super.layout()
        dashedBorder.frame = bounds
        dashedBorder.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 4, cornerHeight: 4, transform: nil
        )
    }
}
