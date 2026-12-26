import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import CodeInsightReaderUI
import Observation
import PDFKit
import WebKit

@MainActor
final class ContextWindowViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    var selfTestReaderDrawCount: Int { miniReader.backgroundDrawCount }
    var onOpen: ((ContextWindowModel.Candidate) -> Void)?
    /// R5.2: open the enclosing scope at its signature line.
    var onOpenEnclosing: ((String, UInt32) -> Void)?
    /// Fired after the tracking control changes, so the window can feed the
    /// current caret to the enclosing mode right away.
    var onTrackingChange: (() -> Void)?

    private let model: ContextWindowModel
    private let modeControl = NSSegmentedControl(
        labels: [localized("lens.trackSymbol"), localized("lens.trackEnclosing")],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    /// R6.1: the pin is an independent button next to the two-segment
    /// tracking control.
    private let pinButton = NSButton()
    /// R5: the enclosing mode's header — kind badge, serif name, path.
    private let enclosingKindLabel = NSTextField.label(size: 11, weight: .semibold)
    private let enclosingNameLabel = NSTextField.label(truncating: .byTruncatingTail)
    /// R4.3: the "caret on no symbol" corner note.
    private let previousTokenNoteLabel = NSTextField.label(localized("lens.previousTokenNote"), size: 10)
    /// R5.2: the fade + body-size line under the mini reader.
    private let enclosingBodyNoteLabel = NSTextField.label(size: 11)
    private let previousButton = NSButton(title: "‹", target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")
    private let nextButton = NSButton(title: "›", target: nil, action: nil)
    private let pathLabel = NSTextField.label(truncating: .byTruncatingMiddle)
    private let symbolLabel = NSTextField.label(truncating: .byTruncatingTail)
    /// One-hop label (P1.5): `viaText → TypeName (T: Read)`, both ends
    /// clickable to switch the displayed side.
    private let typeHopViaButton = NSButton()
    private let typeHopArrowLabel = NSTextField.label("→", size: 12)
    private let typeHopTargetButton = NSButton()
    private let typeHopBoundLabel = NSTextField(labelWithString: "")
    private lazy var typeHopLabel = NSStackView(.horizontal, [
        typeHopViaButton, typeHopArrowLabel, typeHopTargetButton, typeHopBoundLabel,
    ], spacing: 4, alignment: .firstBaseline)
    private let stones = CertaintyStonesView(
        certainty: .possible, theme: ReaderTheme(settings: ReaderSettings()), size: 14
    )
    private let candidateLabel = NSTextField.label(size: 12, weight: .medium, truncating: .byTruncatingTail)
    private let candidateBadge = NSView()
    private let placeholderLabel = NSTextField.label(size: 12, truncating: .byWordWrapping)
    private let scrollView = NSScrollView()
    private let miniReader: ReaderTextView
    private var isClosing = false
    private let container = NSView()
    private let headerSurface = NSView()
    private var theme = ReaderTheme(settings: ReaderSettings())
    /// The left column: every candidate, so choosing is a click rather than
    /// stepping with ‹ ›. Shown only when there is more than one.
    private let candidateTable = NSTableView()
    private let candidateScroll = NSScrollView()
    private var listedCandidates: [ContextWindowModel.Candidate] = []
    private var excerptBesideList: NSLayoutConstraint?
    private var excerptFullWidth: NSLayoutConstraint?
    private var isSyncingListSelection = false
    private static let candidateListWidth: CGFloat = 240

    func setHighlightedNames(_ names: [String: UInt8]) {
        miniReader.setHighlightedNames(names)
    }

    init(model: ContextWindowModel, derivedDataStore: ReaderDerivedDataStore = ReaderDerivedDataStore()) {
        miniReader = ReaderTextView(derivedDataStore: derivedDataStore)
        self.model = model
        super.init(nibName: nil, bundle: nil)
        miniReader.onIdentifierPreparationChanged = { [weak miniReader] state in
            let notice = readerIdentifierPreparationNotice(state)
            miniReader?.view.setAccessibilityHelp(notice)
            miniReader?.view.toolTip = notice
        }
    }

    /// Terminal window teardown: later model observations must not redisplay the excerpt.
    func cancelDerivedDataSubscription() {
        isClosing = true
        miniReader.stopPendingReaderWork()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        miniReader.apply(settings: settings)
        guard isViewLoaded else { return }
        container.paint(theme.chromeColor)
        applyHeaderStyle()
        // Rows and the type hop bake theme colours into their content.
        renderTypeHopLabel()
        renderCandidateList()
        stones.update(certainty: stones.certainty, theme: theme)
        view.needsDisplay = true
    }

    /// Pinned is a state the reader must not forget: the header turns amber.
    private func applyHeaderStyle() {
        let pinned = model.isPinned
        headerSurface.paint(pinned ? theme.amberSoftColor : theme.chromeHeaderColor)
        modeControl.selectedSegmentBezelColor = theme.accentColor
        pinButton.image = NSImage(symbol: pinned ? "pin.fill" : "pin", localized("lens.togglePin"))
        pinButton.contentTintColor = pinned ? theme.amberMarkColor : theme.chromeSecondaryColor
        for label in [symbolLabel, enclosingNameLabel] { label.textColor = theme.foregroundColor }
        for label in [pathLabel, countLabel, placeholderLabel, enclosingKindLabel, enclosingBodyNoteLabel] {
            label.textColor = theme.chromeSecondaryColor
        }
        for label in [typeHopArrowLabel, typeHopBoundLabel, previousTokenNoteLabel] {
            label.textColor = theme.chromeTertiaryColor
        }
        let (fill, text) = switch model.displayedCandidate?.certainty {
        case .exact: (theme.mossSoftColor, theme.verifiedColor)
        case .strong: (theme.slateSoftColor, theme.inferredColor)
        case .possible: (theme.amberSoftColor, theme.warningColor)
        default: (theme.chipBackgroundColor, theme.chipForegroundColor)
        }
        candidateBadge.paint(fill, cornerRadius: 4)
        candidateLabel.textColor = text
    }

    func selfTestSetPinned(_ pinned: Bool) {
        loadViewIfNeeded()
        pinButton.state = pinned ? .on : .off
        togglePin(pinButton)
    }

    var selfTestSummary: String? {
        loadViewIfNeeded()
        return pathLabel.stringValue.isEmpty ? nil : pathLabel.stringValue
    }

    var selfTestProvenance: String? {
        loadViewIfNeeded()
        return candidateLabel.stringValue.isEmpty ? nil : candidateLabel.stringValue
    }

    var selfTestProvenanceTooltip: String? {
        loadViewIfNeeded()
        return candidateLabel.toolTip
    }

    var selfTestCandidateCount: Int {
        loadViewIfNeeded()
        return Int(countLabel.stringValue.split(separator: "/").last ?? "") ?? 0
    }

    var selfTestPinned: Bool {
        loadViewIfNeeded()
        return pinButton.state == .on
    }

    /// P3.3 self-test readouts.
    var selfTestTracking: String {
        loadViewIfNeeded()
        return modeControl.selectedSegment == 1 ? "enclosing" : "symbol"
    }

    var selfTestEnclosingTitle: String? {
        loadViewIfNeeded()
        return enclosingNameLabel.stringValue.isEmpty ? nil : enclosingNameLabel.stringValue
    }

    var selfTestPlaceholderText: String? {
        loadViewIfNeeded()
        return placeholderLabel.stringValue
    }
    var selfTestPlaceholderVisible: Bool {
        loadViewIfNeeded()
        return placeholderLabel.selfTestIsVisibleInWindow
    }
    var selfTestReaderVisible: Bool {
        loadViewIfNeeded()
        return scrollView.selfTestIsVisibleInWindow
    }

    override func loadView() {
        modeControl.act(on: self, #selector(trackingChanged(_:)))
        pinButton.setButtonType(.toggle)
        pinButton.configure(
            title: "", label: localized("lens.togglePin"), bezel: .texturedRounded,
            target: self, action: #selector(togglePin(_:))
        )
        pinButton.imagePosition = .imageOnly
        previousButton.act(on: self, #selector(selectPrevious(_:)))
        nextButton.act(on: self, #selector(selectNext(_:)))
        pathLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        pathLabel.resists(compression: .defaultLow)
        let titleFont = cairnSerifFont(ofSize: 15, weight: .medium)
        symbolLabel.font = titleFont
        symbolLabel.resists(compression: .defaultLow + 1)
        enclosingNameLabel.font = titleFont
        for (button, action) in [
            (typeHopViaButton, #selector(showTypeHopDeclaration(_:))), (typeHopTargetButton, #selector(showTypeHopType(_:))),
        ] {
            button.setButtonType(.momentaryChange)
            button.configure(title: "", bordered: false, target: self, action: action)
            button.imagePosition = .noImage
            button.lineBreakMode = .byTruncatingTail
        }
        typeHopBoundLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        typeHopLabel.resists(compression: .defaultLow + 1)
        previousTokenNoteLabel.alignment = .right
        countLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        candidateLabel.cell?.truncatesLastVisibleLine = true
        candidateLabel.cell?.wraps = false
        // Long provenance must truncate, not demand pane width.
        candidateLabel.resists(compression: .defaultLow, hugging: .defaultLow)
        candidateBadge.place(candidateLabel, top: 2, sides: 6, bottom: 2)

        // Two rows so a side-zone panel keeps the symbol and its type hop
        // readable: the controls above, what is shown below.
        let rows = [
            [modeControl, pinButton, previousButton, countLabel, nextButton],
            [symbolLabel, typeHopLabel, enclosingKindLabel, enclosingNameLabel, pathLabel, stones, candidateBadge],
        ].map { NSStackView(.horizontal, $0, spacing: 8, alignment: .centerY) }
        let header = NSStackView(.vertical, rows, spacing: 4, alignment: .leading)
        for row in rows { row.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor).isActive = true }
        headerSurface.place(header, sides: 8, centerY: 0)

        scrollView.documentView = miniReader.view
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true

        candidateTable.makeList("candidate", label: localized("main.lens.candidates"), owner: self)
        candidateTable.backgroundColor = .clear
        candidateScroll.show(candidateTable)

        placeholderLabel.alignment = .center
        placeholderLabel.maximumNumberOfLines = 2

        container.paint(theme.chromeColor)
        container.place(headerSurface, top: 0, sides: 0, height: 58)
        container.place(candidateScroll, below: headerSurface, leading: 0, bottom: 0, width: Self.candidateListWidth)
        container.place(scrollView, below: headerSurface, trailing: 0, bottom: 0)
        container.place(placeholderLabel)
        container.place(previousTokenNoteLabel, trailing: 8)
        container.place(enclosingBodyNoteLabel, leading: 8, bottom: 6)
        excerptBesideList = scrollView.leadingAnchor.constraint(equalTo: candidateScroll.trailingAnchor, constant: 1)
        excerptFullWidth = scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor)
        excerptFullWidth?.isActive = true
        NSLayoutConstraint.activate([
            previousTokenNoteLabel.bottomAnchor.constraint(equalTo: headerSurface.bottomAnchor, constant: 14),
            placeholderLabel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            placeholderLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            placeholderLabel.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 16),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
        ])
        view = container
        miniReader.onClick = { [weak self] _, modifiers in
            guard let self else { return }
            // ⌘+click opens (K0a: resolved through reader.gesture.definition,
            // not a hardcoded modifier check).
            let meaningful = modifiers.intersection([.command, .option, .control, .shift])
            guard meaningful == appKeyBindingTable().definitionClickFlags else { return }
            self.openSelection()
        }
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(openSelection))
        doubleClick.numberOfClicksRequired = 2
        miniReader.view.addGestureRecognizer(doubleClick)
        render()
        observe()
    }

    @objc func openSelection() {
        if let candidate = model.displayedCandidate {
            onOpen?(candidate)
        } else if let scope = model.activeEnclosingScope {
            onOpenEnclosing?(scope.path, scope.nameOffset)
        }
    }

    func selfTestChooseTracking(_ tracking: ContextWindowModel.Tracking) {
        loadViewIfNeeded()
        modeControl.selectedSegment = tracking == .enclosing ? 1 : 0
        trackingChanged(modeControl)
    }

    @objc private func trackingChanged(_ sender: NSSegmentedControl) {
        model.setTracking(sender.selectedSegment == 1 ? .enclosing : .symbol)
        onTrackingChange?()
        render()
    }

    @objc private func togglePin(_ sender: NSButton) {
        model.setPinned(sender.state == .on)
        render()
    }

    @objc private func selectPrevious(_ sender: Any?) {
        model.selectPrevious()
    }

    @objc private func selectNext(_ sender: Any?) {
        model.selectNext()
    }

    private func observe() {
        guard !isClosing else { return }
        observing {
            _ = model.mode
            _ = model.tracking
            _ = model.stage
            _ = model.unavailableReason
        } changed: { [weak self] in
            self?.render()
            self?.observe()
        }
    }

    private func render() {
        guard !isClosing else { return }
        modeControl.selectedSegment = model.tracking == .enclosing ? 1 : 0
        pinButton.state = model.isPinned ? .on : .off
        applyHeaderStyle()
        // R5: the enclosing mode shows a kind badge, serif name and path, no
        // stones (R5.4); its body is the doc comment through the signature plus
        // the first body line, fading into the "⋯ N lines" note.
        let scope = model.activeEnclosingScope
        let candidate = model.displayedCandidate
        renderTypeHopLabel()
        // "Keeping the previous" only makes sense with something on screen.
        previousTokenNoteLabel.isHidden = !model.isShowingPreviousToken
            || (scope == nil && candidate == nil)

        pathLabel.stringValue = scope?.path ?? candidate.map { "\($0.path):\($0.line):\($0.column)" } ?? ""
        symbolLabel.stringValue = candidate.flatMap { Self.declaredName(in: $0.excerpt) } ?? ""
        symbolLabel.isHidden = symbolLabel.stringValue.isEmpty || model.activeTypeHop != nil
        enclosingKindLabel.stringValue = scope.map { Self.enclosingKindText(for: $0.kind) } ?? ""
        enclosingNameLabel.stringValue = scope?.name ?? ""
        enclosingBodyNoteLabel.stringValue = scope.map { scope in
            scope.methodCount.map {
                localizedFormat("lens.enclosing.implNote", Int64($0), Int64(scope.bodyLineCount))
            } ?? localizedFormat("lens.enclosing.bodyNote", Int64(scope.bodyLineCount))
        } ?? ""
        for label in [enclosingKindLabel, enclosingNameLabel, enclosingBodyNoteLabel] { label.isHidden = scope == nil }

        // §3.2: the header keeps a short status; the full provider, tool
        // version, trust, limitations, commit, and features move to the
        // tooltip and accessibility value instead of widening the pane.
        let provenance = candidate.map {
            [$0.provenanceBadge, $0.bindingKind].compactMap { $0 }.joined(separator: " · ")
        }
        candidateLabel.stringValue = candidate.map {
            Self.shortProvenanceLabel($0.provenanceBadge, bindingKind: $0.bindingKind)
        } ?? ""
        candidateLabel.toolTip = provenance
        candidateLabel.setAccessibilityLabel(provenance)
        candidateBadge.isHidden = candidate == nil
        stones.isHidden = candidate == nil
        if let candidate { stones.update(certainty: candidate.certainty, theme: theme) }
        // No count while a type hop waits for its targets ("1/0").
        countLabel.stringValue = candidate != nil && model.candidateCount > 0
            ? "\((model.selectedIndex ?? 0) + 1)/\(model.candidateCount)" : ""
        previousButton.isEnabled = model.candidateCount > 1
        nextButton.isEnabled = model.candidateCount > 1
        renderCandidateList()

        let isEmpty = scope == nil && candidate == nil
        placeholderLabel.stringValue = model.unavailableReason ?? (model.tracking == .enclosing
            ? localized("lens.enclosing.placeholder")
            : localized("main.click.a.symbol.to.see.its.definition.here.click.jumps.to.it"))
        placeholderLabel.isHidden = !isEmpty
        scrollView.isHidden = isEmpty
        let document = scope.map { onEnclosingSlice?($0) } ?? candidate.flatMap { readerDocument($0.excerpt) }
        if let document { miniReader.display(document: document) } else { miniReader.clear() }
    }

    /// Slices the displayed document to the scope's display lines (doc
    /// comment start through the first body line). The owner supplies the
    /// bytes because only it knows the active reader's document.
    var onEnclosingSlice: ((ContextWindowModel.EnclosingScope) -> ReaderDocument?)?

    static func enclosingKindText(for kind: OutlineKind) -> String {
        switch kind {
        case .fn: localized("lens.enclosing.fn")
        case .method: localized("lens.enclosing.method")
        case .impl: "impl"
        case .struct: localized("lens.enclosing.struct")
        case .enum: localized("lens.enclosing.enum")
        case .trait: localized("lens.enclosing.trait")
        case .class: localized("lens.enclosing.class")
        case .mod: "mod"
        default: kind.rawValue
        }
    }

    /// What the one-hop label actually renders: the button titles and their
    /// laid-out widths (zero means the text never reached the screen).
    var selfTestRenderedTypeHop: (via: String, target: String, viaWidth: CGFloat, targetWidth: CGFloat)? {
        guard model.activeTypeHop != nil, !typeHopLabel.isHiddenOrHasHiddenAncestor else { return nil }
        view.layoutSubtreeIfNeeded()
        return (
            typeHopViaButton.attributedTitle.string,
            typeHopTargetButton.attributedTitle.string,
            typeHopViaButton.frame.width,
            typeHopTargetButton.frame.width
        )
    }

    var selfTestTypeHop: (via: String, target: String?, showing: String)? {
        guard let hop = model.activeTypeHop else { return nil }
        let target: String?
        if hop.showing == .type, let displayed = model.displayedCandidate,
           displayed.targetByteOffset != hop.via.targetByteOffset
        {
            target = Self.declaredName(in: displayed.excerpt)
        } else {
            target = hop.targets.first.flatMap { Self.declaredName(in: $0.excerpt) }
        }
        return (
            via: hop.viaText,
            target: target,
            showing: hop.showing == .type ? "type" : "declaration"
        )
    }

    /// P1.5: the inline one-hop label — `ps: &S → S (T: Read)`. The side the
    /// window displays is bold; the other side dims and stays clickable.
    private func renderTypeHopLabel() {
        guard let hop = model.activeTypeHop else {
            typeHopLabel.isHidden = true
            return
        }
        typeHopLabel.isHidden = false
        let showingType = hop.showing == .type
        // P2: without targets the syntax spelled no type and the Exact layer is
        // pending (resolving), answered with nothing, or unable to answer.
        let targetShownName = hop.targets.isEmpty
            ? hop.unresolvedText
            : Self.declaredName(in: (showingType ? model.displayedCandidate : hop.targets[0])?.excerpt ?? "") ?? ""
        typeHopViaButton.attributedTitle = NSAttributedString(string: hop.viaText, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: showingType ? .regular : .semibold),
            .foregroundColor: showingType ? theme.chromeSecondaryColor : theme.foregroundColor,
        ])
        typeHopViaButton.toolTip = hop.viaKind + " · " + modelText("model.typehop.showDeclarationHint")
        typeHopTargetButton.attributedTitle = NSAttributedString(
            string: targetShownName.isEmpty ? "…" : targetShownName,
            attributes: [
                .font: cairnSerifFont(ofSize: 15, weight: showingType ? .semibold : .medium),
                .foregroundColor: showingType ? theme.foregroundColor : theme.chromeTertiaryColor,
            ]
        )
        typeHopTargetButton.toolTip = modelText("model.typehop.showTypeHint")
        typeHopBoundLabel.stringValue = hop.boundNote.map { "(\($0))" } ?? ""
        typeHopBoundLabel.isHidden = hop.boundNote == nil
        typeHopLabel.setAccessibilityLabel(modelTextFormat(
            "model.typehop.accessibility", hop.viaText, hop.viaKind, targetShownName
        ))
    }

    @objc private func showTypeHopDeclaration(_ sender: Any?) {
        model.showTypeHop(.declaration)
        render()
    }

    @objc private func showTypeHopType(_ sender: Any?) {
        model.showTypeHop(.type)
        render()
    }

    private func renderCandidateList() {
        if case let .candidates(candidates, _) = model.stage, candidates.count > 1 {
            listedCandidates = candidates
        } else if case let .typeHop(hop, _) = model.stage, hop.targets.count > 1 {
            listedCandidates = hop.targets
        } else {
            listedCandidates = []
        }
        let showsList = !listedCandidates.isEmpty
        candidateScroll.isHidden = !showsList
        excerptFullWidth?.isActive = !showsList
        excerptBesideList?.isActive = showsList
        candidateTable.reloadData()
        isSyncingListSelection = true
        if let selected = model.selectedIndex, showsList {
            candidateTable.selectRowIndexes([selected], byExtendingSelection: false)
            candidateTable.scrollRowToVisible(selected)
        } else {
            candidateTable.deselectAll(nil)
        }
        isSyncingListSelection = false
    }

    func numberOfRows(in tableView: NSTableView) -> Int { listedCandidates.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 38 }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.themedRow(theme.chromeSelectionColor)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard listedCandidates.indices.contains(row) else { return nil }
        let candidate = listedCandidates[row]
        let stones = CertaintyStonesView(certainty: candidate.certainty, theme: theme, size: 12)
        let name = NSTextField.label(
            Self.declaredName(in: candidate.excerpt) ?? candidate.label,
            color: theme.foregroundColor, truncating: .byTruncatingTail
        )
        name.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        let location = NSTextField.label(
            "\(URL(fileURLWithPath: candidate.path).lastPathComponent):\(candidate.line)",
            color: theme.chromeSecondaryColor, truncating: .byTruncatingMiddle
        )
        location.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        location.toolTip = "\(candidate.path):\(candidate.line)"
        for label in [name, location] { label.resists(compression: .defaultLow) }
        let labels = NSStackView(.vertical, [name, location], spacing: 1, alignment: .leading)
        let cell = NSTableCellView()
        cell.place(NSStackView(
            .horizontal, [stones, labels], spacing: 8, alignment: .centerY,
            insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        ), sides: 0, centerY: 0)
        cell.setAccessibilityLabel("\(name.stringValue), \(location.toolTip ?? "")")
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncingListSelection, candidateTable.selectedRow >= 0 else { return }
        model.select(at: candidateTable.selectedRow)
    }

    var selfTestCandidateList: (visible: Bool, rows: [String], selected: Int?, excerptLeading: CGFloat) {
        loadViewIfNeeded()
        view.layoutSubtreeIfNeeded()
        let rows = (0..<candidateTable.numberOfRows).compactMap {
            candidateTable.view(atColumn: 0, row: $0, makeIfNecessary: true)?.accessibilityLabel()
        }
        return (
            candidateScroll.selfTestIsVisibleInWindow,
            rows,
            candidateTable.selectedRow >= 0 ? candidateTable.selectedRow : nil,
            scrollView.frame.minX
        )
    }

    var selfTestCandidateSelectionColor: NSColor? {
        guard candidateTable.selectedRow >= 0 else { return nil }
        return (candidateTable.rowView(atRow: candidateTable.selectedRow, makeIfNecessary: true)
            as? ThemedRowView)?.selectionColor
    }

    func selfTestClickCandidate(_ row: Int) {
        candidateTable.selectRowIndexes([row], byExtendingSelection: false)
    }

    /// The name a definition excerpt declares on its first code line, or nil
    /// when it is not a recognizable declaration (the Lens then shows no title
    /// rather than guessing).
    static func declaredName(in excerpt: String) -> String? {
        let keywords: Set<String> = [
            "fn", "struct", "enum", "trait", "type", "union", "mod", "const", "static",
            "def", "class", "function", "interface", "let", "var",
        ]
        for line in excerpt.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("@") { continue }
            let words = trimmed.split { !($0.isLetter || $0.isNumber || $0 == "_") }
            guard let keyword = words.firstIndex(where: { keywords.contains(String($0)) }),
                  words.index(after: keyword) < words.endIndex
            else { return nil }
            let name = String(words[words.index(after: keyword)])
            return name.first.map { $0.isLetter || $0 == "_" } == true ? name : nil
        }
        return nil
    }

    /// Short header label for a full provenance badge: keeps the certainty
    /// status (Exact/Strong/Possible/…) and the binding kind; provider, tool
    /// version, trust, limitations, commit, and features move to the
    /// tooltip. Unresolved and other states keep their distinguishing word.
    static func shortProvenanceLabel(_ full: String, bindingKind: String?) -> String {
        let status = full.components(separatedBy: " · ")[0]
        guard !status.isEmpty else { return String(full.prefix(40)) }
        return bindingKind.map { "\(status) · \($0)" } ?? status
    }

    private func readerDocument(_ source: String) -> ReaderDocument? {
        guard let mode = model.selectedLanguageMode else { return nil }
        return try? DocumentLoader().loadSyntax(for: ReaderDocument(bytes: Array(source.utf8), languageMode: mode))
    }
}

/// Keep identifier preparation separate from focus and syntax-load notices.
func readerIdentifierPreparationNotice(_ state: ReaderIdentifierState) -> String? {
    switch state {
    case .notRequested, .ready: nil
    case .building: localized("reader.identifiers.preparing")
    case .unavailable: localized("reader.identifiers.unavailable")
    }
}
