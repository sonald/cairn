import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import CodeInsightReaderUI
import Observation

@MainActor
final class PalettePanel: NSWindowController, NSTextFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate
{
    enum Mode: Equatable {
        case file
        case command
        case currentSymbol
        case projectSymbol
        case line

        static func parse(_ input: String) -> (mode: Self, query: String) {
            guard let first = input.first else { return (.file, "") }
            let query = String(input.dropFirst())
                .trimmingCharacters(in: .whitespaces)
            return switch first {
            case ">": (.command, query)
            case "@": (.currentSymbol, query)
            case "#": (.projectSymbol, query)
            case ":": (.line, query)
            default: (.file, input.trimmingCharacters(in: .whitespaces))
            }
        }
    }

    enum Payload {
        case file(URL)
        /// `expectedContentID` carries the indexed identity for project-symbol
        /// locations; rows produced from the displayed document pass nil.
        case location(URL, UInt32, expectedContentID: ContentID?)
        case command(NSMenuItem)
    }

    /// The design's symbol-kind block: a two-letter tag colored by family.
    struct KindTag: Equatable {
        typealias Family = DeclarationFamily
        let label: String
        let family: Family

        init?(_ kind: OutlineKind) {
            self.init(kind.shape)
        }

        init?(_ kind: DeclarationKind) {
            self.init(kind.shape)
        }

        init(_ shape: DeclarationShape) {
            label = switch shape {
            case .function: "fn"
            case .struct: "st"
            case .enum: "en"
            case .class: "cl"
            case .typeAlias: "ty"
            case .trait: "tr"
            case .impl: "im"
            case .module: "md"
            case .macro: "ma"
            case .value: "va"
            }
            family = shape.family
        }

        @MainActor func colors(_ theme: ReaderTheme) -> (text: NSColor, fill: NSColor) {
            switch family {
            case .function: (theme.verifiedColor, theme.mossSoftColor)
            case .type: (theme.inferredColor, theme.slateSoftColor)
            case .trait: (theme.warningColor, theme.amberSoftColor)
            case .container, .value: (theme.chipForegroundColor, theme.chipBackgroundColor)
            }
        }
    }

    struct Row {
        let title: String
        let detail: String
        let shortcut: String
        let identity: String
        let payload: Payload?
        var kind: KindTag? = nil

        var isSelectable: Bool { payload != nil }
    }

    private static let resultLimit = 20
    private static let rowHeight: CGFloat = 30
    private static let resultsChromeHeight: CGFloat = 85
    private let appModel: AppModel
    private let symbolModel = SymbolSearchPanelModel()
    private let onOpen: (URL, UInt32?, ContentID?) -> Void
    private let input = NSTextField()
    private let modeLabel = NSTextField(labelWithString: "⌘P")
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "")
    private let footerLabel = NSTextField(labelWithString: "")
    private var theme: ReaderTheme
    private var rows: [Row] = []
    private var selectedIndex: Int? {
        didSet { updatePreview() }
    }
    /// Seek preview: a few lines around the selected location, read from the
    /// snapshot being read; hidden for files and commands.
    private let previewText = NSTextView()
    private let previewScroll = NSScrollView()
    private var resultsBesidePreview: NSLayoutConstraint?
    private var resultsFullWidth: NSLayoutConstraint?
    private var capturedCommands: [Row] = []
    private weak var ownerWindow: NSWindow?
    private weak var originalResponder: NSResponder?
    var restoreFocusForTesting: (() -> Void)?
    var revalidateForTesting: ((NSMenuItem) -> Void)?
    var sendActionForTesting: ((Selector, AnyObject?, NSMenuItem) -> Void)?

    init(
        appModel: AppModel,
        settings: ReaderSettings,
        onOpen: @escaping (URL, UInt32?, ContentID?) -> Void
    ) {
        self.appModel = appModel
        self.onOpen = onOpen
        theme = ReaderTheme(settings: settings)
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 325),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.hasShadow = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        super.init(window: panel)
        panel.delegate = self
        configureView()
        apply(settings: settings)
        observeSymbolModel()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show(
        prefill: String,
        relativeTo owner: NSWindow?
    ) {
        prepare(
            prefill: prefill,
            owner: owner,
            commands: Self.commandRows(in: NSApp.mainMenu)
        )
        guard let panel = window else { return }
        positionPanel()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(input)
        if let editor = input.currentEditor() as? NSTextView {
            editor.setSelectedRange(NSRange(
                location: input.stringValue.utf16.count,
                length: 0
            ))
        }
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        window?.appearance = cairnAppearance(for: theme.variant)
        guard let content = window?.contentView else { return }
        content.layer?.backgroundColor = theme.backgroundColor.cgColor
        content.layer?.borderColor = theme.chromeDividerColor.cgColor
        footerLabel.textColor = theme.chromeTertiaryColor
        hintLabel.textColor = theme.chromeTertiaryColor
        emptyLabel.textColor = theme.chromeTertiaryColor
        modeLabel.textColor = theme.chromeTertiaryColor
        tableView.backgroundColor = theme.backgroundColor
        previewScroll.backgroundColor = theme.chromeColor
        updatePreview()
        tableView.reloadData()
    }

    func refreshProjectState() {
        guard window?.isVisible == true else { return }
        refreshRows()
    }

    var rowsForTesting: [Row] { rows }
    var hintForTesting: NSAttributedString { hintLabel.attributedStringValue }

    static func prefix(for mode: Mode) -> Character? {
        switch mode {
        case .file: nil
        case .command: ">"
        case .currentSymbol: "@"
        case .projectSymbol: "#"
        case .line: ":"
        }
    }

    /// Seek's prefix legend with the active mode's segment in the accent color,
    /// so switching by typing a prefix is visible where the hint already sits.
    static func modeHint(_ hint: String, active: Mode, theme: ReaderTheme) -> NSAttributedString {
        let text = NSMutableAttributedString(string: hint, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5),
            .foregroundColor: theme.chromeTertiaryColor,
        ])
        guard let prefix = prefix(for: active) else { return text }
        let ns = hint as NSString
        let start = ns.range(of: "\(prefix) ")
        guard start.location != NSNotFound else { return text }
        let rest = NSRange(location: start.location, length: ns.length - start.location)
        let gap = ns.range(of: "  ", options: [], range: rest)
        let end = gap.location == NSNotFound ? ns.length : gap.location
        text.addAttributes([
            .font: NSFont.systemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: theme.accentColor,
        ], range: NSRange(location: start.location, length: end - start.location))
        return text
    }
    var tableViewForTesting: NSTableView { tableView }
    var emptyMessageForTesting: String { emptyLabel.stringValue }
    var inputFrameForTesting: NSRect { input.convert(input.bounds, to: nil) }
    var footerForTesting: String { footerLabel.stringValue }
    var selectedIndexForTesting: Int? { selectedIndex }
    var originalResponderForTesting: NSResponder? { originalResponder }
    var inputSelectionForTesting: NSRange? {
        (input.currentEditor() as? NSTextView)?.selectedRange()
    }

    func setQueryForTesting(_ query: String) {
        input.stringValue = query
        refreshRows()
    }

    func selectForTesting(_ index: Int) {
        guard rows.indices.contains(index), rows[index].isSelectable else { return }
        selectedIndex = index
        tableView.selectRowIndexes([index], byExtendingSelection: false)
    }

    func openSelectionForTesting() {
        openSelection()
    }

    func prepareForTesting(
        prefill: String,
        owner: NSWindow?,
        commands: [Row]
    ) {
        prepare(
            prefill: prefill,
            owner: owner,
            commands: commands
        )
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let value = rows[row]
        let cell = NSTableCellView()
        let title = NSTextField(labelWithString: value.title)
        title.font = .systemFont(ofSize: 12.5, weight: .medium)
        title.textColor = value.isSelectable
            ? theme.foregroundColor
            : theme.chromeTertiaryColor
        title.lineBreakMode = .byTruncatingMiddle
        title.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(title)

        title.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        cell.textField = title
        var titleLeading = cell.leadingAnchor
        var titleInset: CGFloat = 12
        if let kind = value.kind {
            let colors = kind.colors(theme)
            let tag = NSTextField(labelWithString: kind.label)
            tag.font = .monospacedSystemFont(ofSize: 9.5, weight: .semibold)
            tag.textColor = colors.text
            tag.alignment = .center
            tag.wantsLayer = true
            tag.layer?.backgroundColor = colors.fill.cgColor
            tag.layer?.cornerRadius = 4
            tag.identifier = NSUserInterfaceItemIdentifier("PaletteKindTag")
            tag.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tag)
            NSLayoutConstraint.activate([
                tag.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
                tag.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                tag.widthAnchor.constraint(equalToConstant: 22),
                tag.heightAnchor.constraint(equalToConstant: 16),
            ])
            titleLeading = tag.trailingAnchor
            titleInset = 8
        }
        cell.toolTip = switch value.payload {
        case .file(let file): file.path
        case .location(let file, _, _): file.path + " · " + value.detail
        default: value.title
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: titleLeading, constant: titleInset),
            title.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])

        var trailingAnchor = cell.trailingAnchor
        if !value.shortcut.isEmpty {
            let shortcut = NSTextField(labelWithString: value.shortcut)
            shortcut.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            shortcut.textColor = theme.chromeTertiaryColor
            shortcut.alignment = .right
            shortcut.setContentCompressionResistancePriority(.required, for: .horizontal)
            shortcut.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(shortcut)
            NSLayoutConstraint.activate([
                shortcut.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                shortcut.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            ])
            trailingAnchor = shortcut.leadingAnchor
        }
        if !value.detail.isEmpty {
            let detail = NSTextField(labelWithString: value.detail)
            detail.font = .systemFont(ofSize: 11)
            detail.textColor = theme.chromeTertiaryColor
            detail.alignment = .right
            detail.lineBreakMode = .byTruncatingHead
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            detail.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(detail)
            NSLayoutConstraint.activate([
                detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
                detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                detail.centerYAnchor.constraint(equalTo: title.centerYAnchor),
                detail.widthAnchor.constraint(lessThanOrEqualTo: cell.widthAnchor, multiplier: 0.5),
            ])
        } else {
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12).isActive = true
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        Self.rowHeight
    }

    func tableView(
        _ tableView: NSTableView,
        rowViewForRow row: Int
    ) -> NSTableRowView? {
        ThemedTableRowView(selectionColor: theme.chromeSelectionColor)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard tableView.selectedRow >= 0,
              rows.indices.contains(tableView.selectedRow),
              rows[tableView.selectedRow].isSelectable
        else { return }
        selectedIndex = tableView.selectedRow
    }

    func controlTextDidChange(_ notification: Notification) {
        refreshRows()
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(by: -1)
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(by: 1)
        case #selector(NSResponder.insertNewline(_:)):
            openSelection()
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
        default:
            return false
        }
        return true
    }

    func windowDidResignKey(_ notification: Notification) {
        dismiss(restoreFocus: false)
    }

    @objc private func openClickedRow(_ sender: Any?) {
        guard tableView.clickedRow >= 0,
              rows.indices.contains(tableView.clickedRow),
              rows[tableView.clickedRow].isSelectable
        else { return }
        selectedIndex = tableView.clickedRow
        openSelection()
    }

    private var previewTask: Task<Void, Never>?

    private func updatePreview() {
        previewTask?.cancel()
        previewTask = nil
        guard let selectedIndex, rows.indices.contains(selectedIndex),
              case let .location(url, offset, expectedContentID) = rows[selectedIndex].payload
        else { showPreview(nil); return }
        let inProject = appModel.projectRoot.map {
            url.standardizedFileURL.pathComponents.starts(with: $0.standardizedFileURL.pathComponents)
        } == true && !appModel.isDependencyFile(url)
        let source = inProject ? appModel.documentSource : appModel.dependencySource
        if appModel.remoteOrigin != nil, let source {
            showPreview(nil, status: localized("main.loading.files"))
            let generation = appModel.generation
            let snapshot = appModel.currentSnapshotID
            previewTask = Task { [weak self] in
                // Do not enqueue SSH reads while the user arrows through rows.
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                let result = await ReaderViewController.readRemote(url, source: source)
                guard !Task.isCancelled, let self, generation == self.appModel.generation,
                      snapshot == self.appModel.currentSnapshotID else { return }
                switch result {
                case .failure:
                    self.showPreview(nil, status: localizedFormat("main.open.failure", url.lastPathComponent))
                case .success(let bytes):
                    self.showPreview(self.previewLines(bytes, offset, expectedContentID),
                                     status: self.appModel.remoteDisconnectedNotice)
                }
            }
        } else {
            let read: DocumentLoader.ContentSource = source ?? { Array(try Data(contentsOf: $0)) }
            showPreview((try? read(url)).flatMap { previewLines($0, offset, expectedContentID) })
        }
    }

    private func showPreview(_ lines: [PreviewLine]?, status: String? = nil) {
        let shows = lines != nil || status != nil
        previewScroll.isHidden = !shows
        resultsFullWidth?.isActive = !shows
        resultsBesidePreview?.isActive = shows
        guard shows else { previewText.string = ""; return }
        let lines = lines ?? []
        let text = NSMutableAttributedString()
        if let status {
            text.append(NSAttributedString(string: status + "\n", attributes: [
                .foregroundColor: theme.chromeSecondaryColor,
                .font: NSFont.systemFont(ofSize: 11),
            ]))
        }
        let width = String(lines.map(\.number).max() ?? 0).count
        for line in lines {
            let number = String(line.number)
            let gutter = String(repeating: " ", count: width - number.count) + number + "  "
            let row = NSMutableAttributedString(string: gutter, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: theme.chromeTertiaryColor,
            ])
            row.append(NSAttributedString(string: line.text + "\n", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: line.isTarget ? .semibold : .regular),
                .foregroundColor: line.isTarget ? theme.foregroundColor : theme.chromeSecondaryColor,
            ]))
            if line.isTarget {
                row.addAttribute(.backgroundColor, value: theme.amberSoftColor,
                                 range: NSRange(location: 0, length: row.length))
            }
            text.append(row)
        }
        previewText.textStorage?.setAttributedString(text)
        previewText.scroll(.zero)
    }

    private struct PreviewLine {
        let number: Int
        let text: String
        let isTarget: Bool
    }

    /// Lines around a location row's target in the snapshot being read. Nil for
    /// files and commands, unreadable files, and indexed locations whose file
    /// no longer matches the index (the offset would point at the wrong code).
    private func previewLines(_ bytes: [UInt8], _ offset: UInt32, _ expectedContentID: ContentID?) -> [PreviewLine]? {
        guard bytes.count <= 4 * 1024 * 1024,
              Int(offset) <= bytes.count
        else { return nil }
        if let expectedContentID, ContentID.sha256(of: bytes) != expectedContentID { return nil }
        let targetLine = bytes[..<Int(offset)].reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        let all = String(decoding: bytes, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        guard all.indices.contains(targetLine) else { return nil }
        // One line of lead-in keeps the target near the top of a short panel.
        let range = max(0, targetLine - 1)...min(all.count - 1, targetLine + 10)
        return range.map {
            PreviewLine(number: $0 + 1, text: String(all[$0]), isTarget: $0 == targetLine)
        }
    }

    var selfTestPreview: (visible: Bool, text: String, target: String?, targetVisible: Bool, targetHeight: CGFloat) {
        window?.contentView?.layoutSubtreeIfNeeded()
        let visible = previewScroll.window != nil && !previewScroll.isHiddenOrHasHiddenAncestor
            && previewScroll.frame.width > 0
        let storage = previewText.textStorage
        var target: String?
        var targetRange: NSRange?
        storage?.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: storage?.length ?? 0)) { value, range, _ in
            if value != nil, target == nil {
                target = (storage!.string as NSString).substring(with: range)
                targetRange = range
            }
        }
        var targetVisible = false
        var targetHeight: CGFloat = 0
        if let targetRange, let layout = previewText.layoutManager, let container = previewText.textContainer {
            let glyphs = layout.glyphRange(forCharacterRange: targetRange, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: previewText.textContainerOrigin.x, dy: previewText.textContainerOrigin.y)
            targetVisible = previewScroll.documentVisibleRect.contains(NSPoint(x: rect.minX + 1, y: rect.maxY - 1))
            targetHeight = rect.height
        }
        return (visible, previewText.string, target?.trimmingCharacters(in: .whitespacesAndNewlines), targetVisible, targetHeight)
    }

    private func configureView() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true
        content.layer?.cornerRadius = 10
        content.layer?.borderWidth = 1
        content.layer?.masksToBounds = true

        modeLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        modeLabel.alignment = .center
        modeLabel.setAccessibilityLabel(localized("panel.palette.shortcut"))
        modeLabel.translatesAutoresizingMaskIntoConstraints = false

        input.placeholderString = localized("panel.palette.open")
        input.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.delegate = self
        input.setAccessibilityLabel(localized("panel.palette.quickOpen"))
        input.translatesAutoresizingMaskIntoConstraints = false

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        let column = NSTableColumn(identifier: .init("PaletteResult"))
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(openClickedRow(_:))
        tableView.refusesFirstResponder = true
        tableView.style = .plain
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = Self.rowHeight
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.intercellSpacing = .zero
        tableView.setAccessibilityLabel(localized("panel.palette.results"))

        scrollView.documentView = tableView
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = .init()
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.setAccessibilityLabel(localized("panel.palette.status"))

        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.lineBreakMode = .byTruncatingTail
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        footerLabel.font = .systemFont(ofSize: 10.5)
        footerLabel.alignment = .right
        footerLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        footerLabel.setAccessibilityLabel(localized("panel.palette.limit"))
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        previewText.isEditable = false
        previewText.isSelectable = false
        previewText.drawsBackground = false
        previewText.textContainerInset = NSSize(width: 6, height: 6)
        previewText.textContainer?.lineFragmentPadding = 0
        // Code keeps its lines: long ones run off the edge instead of wrapping.
        previewText.isHorizontallyResizable = true
        previewText.textContainer?.widthTracksTextView = false
        previewText.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude
        )
        previewText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        previewText.setAccessibilityLabel(localized("panel.palette.preview"))
        previewScroll.documentView = previewText
        previewScroll.hasVerticalScroller = false
        previewScroll.drawsBackground = true
        previewScroll.borderType = .noBorder
        previewScroll.wantsLayer = true
        previewScroll.layer?.cornerRadius = 6
        previewScroll.isHidden = true
        previewScroll.translatesAutoresizingMaskIntoConstraints = false

        for view in [modeLabel, input, separator, scrollView, emptyLabel, hintLabel, footerLabel, previewScroll] {
            content.addSubview(view)
        }
        resultsFullWidth = scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8)
        resultsBesidePreview = scrollView.trailingAnchor.constraint(equalTo: previewScroll.leadingAnchor, constant: -8)
        resultsFullWidth?.isActive = true
        NSLayoutConstraint.activate([
            previewScroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            previewScroll.bottomAnchor.constraint(equalTo: hintLabel.topAnchor, constant: -8),
            previewScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8),
            previewScroll.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.42),
        ])
        NSLayoutConstraint.activate([
            input.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            input.topAnchor.constraint(equalTo: content.topAnchor, constant: 11),
            input.heightAnchor.constraint(equalToConstant: 22),
            input.trailingAnchor.constraint(equalTo: modeLabel.leadingAnchor, constant: -12),
            modeLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            modeLabel.centerYAnchor.constraint(equalTo: input.centerYAnchor),
            modeLabel.widthAnchor.constraint(equalToConstant: 44),
            separator.topAnchor.constraint(equalTo: content.topAnchor, constant: 44),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            scrollView.bottomAnchor.constraint(equalTo: hintLabel.topAnchor, constant: -8),
            emptyLabel.leadingAnchor.constraint(equalTo: input.leadingAnchor),
            emptyLabel.trailingAnchor.constraint(equalTo: input.trailingAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            hintLabel.leadingAnchor.constraint(equalTo: input.leadingAnchor),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: footerLabel.leadingAnchor, constant: -8),
            hintLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            hintLabel.heightAnchor.constraint(equalToConstant: 16),
            footerLabel.trailingAnchor.constraint(equalTo: modeLabel.trailingAnchor),
            footerLabel.centerYAnchor.constraint(equalTo: hintLabel.centerYAnchor),
        ])
    }

    private func prepare(
        prefill: String,
        owner: NSWindow?,
        commands: [Row]
    ) {
        if let ownerWindow {
            NotificationCenter.default.removeObserver(self, name: nil, object: ownerWindow)
        }
        ownerWindow = owner
        if let owner {
            for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification,
                         NSWindow.didChangeScreenNotification] {
                NotificationCenter.default.addObserver(
                    self, selector: #selector(ownerGeometryChanged(_:)), name: name, object: owner
                )
            }
        }
        originalResponder = owner?.firstResponder
        capturedCommands = commands
        input.stringValue = prefill
        refreshRows()
    }

    private func refreshRows() {
        let parsed = Mode.parse(input.stringValue)
        modeLabel.stringValue = switch parsed.mode {
        case .file: "⌘P"
        case .command: "⇧⌘P"
        case .currentSymbol: "@"
        case .projectSymbol: "⌘T"
        case .line: "⌘L"
        }
        input.placeholderString = switch parsed.mode {
        case .file: localized("panel.palette.open")
        case .command: localized("panel.palette.command")
        case .currentSymbol: localized("panel.palette.fileSymbol")
        case .projectSymbol: localized("panel.palette.projectSymbol")
        case .line: localized("panel.palette.line")
        }
        hintLabel.attributedStringValue = Self.modeHint(
            localized("panel.palette.hint"), active: parsed.mode, theme: theme
        )
        switch parsed.mode {
        case .file:
            symbolModel.reset()
            install(Self.fileRows(
                query: parsed.query,
                tree: appModel.fileTree,
                tabs: appModel.tabStrip.tabs.compactMap(\.fileURL)
            ), emptyMessage: appModel.fileTree == nil ? localized("panel.palette.noProject") : localized("panel.palette.noFiles"))
        case .command:
            symbolModel.reset()
            install(Self.filterCommandRows(capturedCommands, query: parsed.query),
                    emptyMessage: localized("panel.palette.noCommands"))
        case .currentSymbol:
            symbolModel.reset()
            guard let document = appModel.tabStrip.activeDocument,
                  let file = appModel.selectedFile
            else {
                install([], emptyMessage: fileModeUnavailableMessage)
                return
            }
            install(Self.currentSymbolRows(
                query: parsed.query,
                document: document,
                file: file
            ), emptyMessage: parsed.query.isEmpty
                ? localized("panel.palette.enterSymbol")
                : localized("panel.palette.noSymbols"))
        case .projectSymbol:
            guard !parsed.query.isEmpty else {
                symbolModel.reset()
                install([], emptyMessage: localized("panel.palette.enterProjectSymbol"))
                return
            }
            let sessions = appModel.querySessions
            if sessions.isEmpty {
                symbolModel.updateQuery(
                    parsed.query,
                    projectState: appModel.projectState,
                    currentPath: selectedProjectPath
                )
            } else {
                symbolModel.updateQuery(
                    parsed.query,
                    sessions: sessions,
                    currentPath: selectedProjectPath
                )
            }
            installProjectSymbolRows()
        case .line:
            symbolModel.reset()
            guard let document = appModel.tabStrip.activeDocument,
                  let file = appModel.selectedFile
            else {
                install([], emptyMessage: fileModeUnavailableMessage)
                return
            }
            let result = Self.lineRows(
                query: parsed.query,
                document: document,
                file: file
            )
            install(result.rows, emptyMessage: result.message)
        }
    }

    private var fileModeUnavailableMessage: String {
        guard let tab = appModel.tabStrip.activeTab,
              tab.fileURL == nil
        else { return localized("panel.palette.noFile") }
        return localized("panel.palette.readingSetNoFile")
    }

    private func installProjectSymbolRows() {
        var built = 0
        let candidates: [Row] = symbolModel.rows.compactMap { row in
            guard case let .result(name, hit) = row,
                  let root = appModel.fileTree?.root
            else { return nil }
            built += 1
            // `install` keeps only the first `resultLimit` rows and counts
            // the rest, so only those pay for the manifest scan.
            let expectedContentID = built <= Self.resultLimit
                ? appModel.indexedContentID(forPath: hit.path)
                : nil
            return Row(
                title: name,
                detail: "\(hit.path):\(hit.line):\(hit.column)",
                shortcut: "",
                identity: "project:\(hit.path):\(hit.facet.nameRange.lowerBound)",
                payload: .location(
                    root.appendingPathComponent(hit.path),
                    hit.facet.nameRange.lowerBound,
                    expectedContentID: expectedContentID
                ),
                kind: KindTag(hit.facet.kind)
            )
        }
        let placeholder = symbolModel.rows.compactMap { row -> String? in
            if case let .placeholder(message) = row { return message }
            return nil
        }.first
        install(candidates, emptyMessage: placeholder ?? localized("panel.palette.noProjectSymbols"))
    }

    private func install(_ candidates: [Row], emptyMessage: String) {
        let previousIdentity = selectedIndex.flatMap {
            rows.indices.contains($0) ? rows[$0].identity : nil
        }
        let total = candidates.count
        rows = Array(candidates.prefix(Self.resultLimit))
        emptyLabel.stringValue = rows.isEmpty ? emptyMessage : ""
        emptyLabel.isHidden = !rows.isEmpty
        scrollView.isHidden = rows.isEmpty
        footerLabel.stringValue = total > Self.resultLimit
            ? localizedFormat("panel.palette.more", Int64(total - Self.resultLimit))
            : ""
        footerLabel.isHidden = footerLabel.stringValue.isEmpty
        selectedIndex = previousIdentity.flatMap { identity in
            rows.firstIndex { $0.identity == identity && $0.isSelectable }
        } ?? rows.firstIndex(where: \.isSelectable)
        tableView.reloadData()
        positionPanel()
        if let selectedIndex {
            tableView.selectRowIndexes([selectedIndex], byExtendingSelection: false)
            tableView.scrollRowToVisible(selectedIndex)
        } else {
            tableView.deselectAll(nil)
        }
    }

    /// Screen coordinates; resizing results keeps the input's top edge fixed.
    static func frame(relativeTo ownerContent: NSRect, visibleFrame: NSRect, height: CGFloat) -> NSRect {
        let safe = visibleFrame.insetBy(dx: 8, dy: 8)
        let intersection = ownerContent.intersection(visibleFrame)
        let area = intersection.isEmpty ? visibleFrame : intersection
        let width = min(max(1, area.width - 48), min(760, max(560, area.width * 0.5)))
        let minimumTop = safe.minY + min(safe.height, Self.resultsChromeHeight + Self.rowHeight)
        let top = min(safe.maxY, max(minimumTop, area.maxY - area.height * 0.15))
        let height = min(height, max(1, top - safe.minY))
        return NSRect(
            x: min(max(area.midX - width / 2, safe.minX), safe.maxX - width),
            y: top - height,
            width: width,
            height: height
        )
    }

    @objc private func ownerGeometryChanged(_ notification: Notification) {
        guard window?.isVisible == true else { return }
        positionPanel()
    }

    private func positionPanel() {
        guard let panel = window else { return }
        let visibleFrame = (ownerWindow?.screen ?? panel.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
        let ownerContent = ownerWindow.map { $0.convertToScreen($0.contentLayoutRect) }
            ?? visibleFrame
        let resultHeight = rows.isEmpty ? 48 : CGFloat(min(rows.count, 8)) * Self.rowHeight
        var frame = Self.frame(
            relativeTo: ownerContent,
            visibleFrame: visibleFrame,
            height: Self.resultsChromeHeight + resultHeight
        )
        if !rows.isEmpty {
            let fittingRows = max(1, floor((frame.height - Self.resultsChromeHeight) / Self.rowHeight))
            let height = Self.resultsChromeHeight + fittingRows * Self.rowHeight
            frame.origin.y += frame.height - height
            frame.size.height = height
        }
        scrollView.hasVerticalScroller = CGFloat(rows.count) * Self.rowHeight
            > frame.height - Self.resultsChromeHeight
        scrollView.verticalScrollElasticity = scrollView.hasVerticalScroller ? .automatic : .none
        panel.setFrame(frame, display: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        tableView.sizeLastColumnToFit()
    }

    private func moveSelection(by delta: Int) {
        let selectable = rows.indices.filter { rows[$0].isSelectable }
        guard !selectable.isEmpty else { return }
        guard let selectedIndex,
              let position = selectable.firstIndex(of: selectedIndex)
        else {
            self.selectedIndex = delta < 0 ? selectable.last : selectable.first
            return
        }
        self.selectedIndex = selectable[
            (position + delta + selectable.count) % selectable.count
        ]
        tableView.selectRowIndexes([self.selectedIndex!], byExtendingSelection: false)
        tableView.scrollRowToVisible(self.selectedIndex!)
    }

    private func openSelection() {
        guard let selectedIndex,
              rows.indices.contains(selectedIndex),
              let payload = rows[selectedIndex].payload
        else { return }
        switch payload {
        case .file(let file):
            dismiss()
            onOpen(file, nil, nil)
        case let .location(file, offset, expectedContentID):
            dismiss()
            onOpen(file, offset, expectedContentID)
        case .command(let item):
            execute(item)
        }
    }

    private func execute(_ item: NSMenuItem) {
        dismiss()
        if let revalidateForTesting {
            revalidateForTesting(item)
        } else {
            item.menu?.update()
        }
        guard !item.isHidden,
              item.action != nil,
              item.isEnabled
        else { return }
        if let sendActionForTesting {
            sendActionForTesting(item.action!, item.target, item)
        } else {
            NSApp.sendAction(item.action!, to: item.target, from: item)
        }
    }

    private func dismiss(restoreFocus: Bool = true) {
        previewTask?.cancel()
        previewTask = nil
        symbolModel.reset()
        window?.orderOut(nil)
        if restoreFocus, let restoreFocusForTesting {
            restoreFocusForTesting()
            return
        }
        guard restoreFocus, let ownerWindow else { return }
        NSApp.activate(ignoringOtherApps: true)
        ownerWindow.makeKeyAndOrderFront(nil)
        ownerWindow.makeFirstResponder(originalResponder)
    }

    private var selectedProjectPath: String? {
        guard let rawRoot = appModel.fileTree?.root,
              let rawFile = appModel.selectedFile
        else { return nil }
        let root = rawRoot.resolvingSymlinksInPath()
        let file = rawFile.resolvingSymlinksInPath()
        guard file.pathComponents.starts(with: root.pathComponents) else { return nil }
        return file.pathComponents.dropFirst(root.pathComponents.count)
            .joined(separator: "/")
    }

    private func observeSymbolModel() {
        withObservationTracking {
            _ = symbolModel.rows
            _ = symbolModel.selectedIndex
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if Mode.parse(self.input.stringValue).mode == .projectSymbol {
                    self.installProjectSymbolRows()
                }
                self.observeSymbolModel()
            }
        }
    }

    static func fileRows(
        query: String,
        tree: FileTreeModel?,
        tabs: [URL]
    ) -> [Row] {
        guard let tree else { return [] }
        // Runs per keystroke: resolve, standardize and split each path once,
        // not inside the sort comparator.
        struct Entry {
            let file: URL
            let standardized: URL
            let path: String
            let sortKey: (Int, String)
        }
        let root = tree.root.resolvingSymlinksInPath()
        let entries = flatten(tree.children).map { file in
            let path = relativePath(file, resolvedRoot: root)
            return Entry(
                file: file,
                standardized: file.standardizedFileURL,
                path: path,
                sortKey: fileSortKey(path)
            )
        }
        let relative = Dictionary(uniqueKeysWithValues: entries.map {
            ($0.standardized, $0.path)
        })
        let ordered: [Entry]
        if query.isEmpty {
            let byURL = Dictionary(uniqueKeysWithValues: entries.map { ($0.standardized, $0) })
            var seen: Set<URL> = []
            let open = tabs.map(\.standardizedFileURL).compactMap { url -> Entry? in
                guard let entry = byURL[url], seen.insert(url).inserted else { return nil }
                // Rows built from tabs carry the standardized URL.
                return Entry(file: url, standardized: url, path: entry.path, sortKey: entry.sortKey)
            }
            let remaining = entries.filter {
                seen.insert($0.standardized).inserted
            }.map {
                Entry(file: $0.standardized, standardized: $0.standardized, path: $0.path, sortKey: $0.sortKey)
            }.sorted { $0.sortKey < $1.sortKey }
            ordered = open + remaining
        } else {
            ordered = entries.filter { contains($0.path, query: query) }
                .map { ($0, hasPrefix($0.file.lastPathComponent, query: query)) }
                .sorted {
                    if $0.1 != $1.1 { return $0.1 }
                    return $0.0.sortKey < $1.0.sortKey
                }
                .map(\.0)
        }
        let disambiguation = parentDisambiguation(
            ordered.map(\.standardized),
            relativePaths: relative
        )
        return ordered.map { entry in
            Row(
                title: entry.file.lastPathComponent,
                detail: disambiguation[entry.standardized]
                    ?? parentPath(entry.path),
                shortcut: "",
                identity: "file:\(entry.standardized.path)",
                payload: .file(entry.file)
            )
        }
    }

    static func currentSymbolRows(
        query: String,
        document: ReaderDocument,
        file: URL
    ) -> [Row] {
        guard !query.isEmpty else { return [] }
        let kindOrder: [OutlineKind: Int] = Dictionary(uniqueKeysWithValues: [
            OutlineKind.mod, .trait, .impl, .struct, .class, .enum, .typeAlias,
            .const, .static, .fn, .method,
        ].enumerated().map { ($0.element, $0.offset) })
        return document.outlineFacets.filter {
            contains($0.name, query: query)
        }.sorted { lhs, rhs in
            let lhsPrefix = hasPrefix(lhs.name, query: query)
            let rhsPrefix = hasPrefix(rhs.name, query: query)
            if lhsPrefix != rhsPrefix { return lhsPrefix }
            let lhsKind = kindOrder[lhs.kind] ?? .max
            let rhsKind = kindOrder[rhs.kind] ?? .max
            if lhsKind != rhsKind { return lhsKind < rhsKind }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.range.lowerBound < rhs.range.lowerBound
        }.map { facet in
            let line = document.lineTable.lineColumn(at: facet.nameRange.lowerBound)?.line
            return Row(
                title: facet.name,
                detail: localizedFormat("panel.palette.symbolLine", localized("panel.symbol.kind." + facet.kind.rawValue), Int64(line ?? 1)),
                shortcut: "",
                identity: "current:\(facet.kind.rawValue):\(facet.nameRange.lowerBound)",
                payload: .location(file, facet.nameRange.lowerBound, expectedContentID: nil),
                kind: KindTag(facet.kind)
            )
        }
    }

    static func lineRows(
        query: String,
        document: ReaderDocument,
        file: URL
    ) -> (rows: [Row], message: String) {
        guard !query.isEmpty else { return ([], localized("panel.palette.enterLine")) }
        guard let requested = Int(query), requested > 0 else {
            return ([], localized("panel.palette.positiveLine"))
        }
        let last = document.lineTable.lineStarts.count
        let line = min(requested, last)
        let detail = requested > last
            ? localizedFormat("panel.palette.pastEnd", Int64(requested), Int64(last))
            : localizedFormat("panel.palette.lineNumber", Int64(line))
        return ([Row(
            title: localizedFormat("panel.palette.goToLine", Int64(line)),
            detail: detail,
            shortcut: "↩",
            identity: "line:\(line)",
            payload: .location(
                file,
                document.lineTable.lineStarts[line - 1],
                expectedContentID: nil
            )
        )], "")
    }

    static func commandRows(in menu: NSMenu?) -> [Row] {
        guard let menu else { return [] }
        var result: [Row] = []
        collectCommands(in: menu, path: [], into: &result)
        return result.sorted {
            let lhsDepth = $0.title.components(separatedBy: " ▸ ").count
            let rhsDepth = $1.title.components(separatedBy: " ▸ ").count
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            return $0.title < $1.title
        }
    }

    static func filterCommandRows(_ rows: [Row], query: String) -> [Row] {
        guard !query.isEmpty else { return rows }
        return rows.filter {
            contains($0.title, query: query)
        }.sorted {
            let lhsLeaf = $0.title.components(separatedBy: " ▸ ").last ?? $0.title
            let rhsLeaf = $1.title.components(separatedBy: " ▸ ").last ?? $1.title
            let lhsPrefix = hasPrefix(lhsLeaf, query: query)
            let rhsPrefix = hasPrefix(rhsLeaf, query: query)
            if lhsPrefix != rhsPrefix { return lhsPrefix }
            let lhsDepth = $0.title.components(separatedBy: " ▸ ").count
            let rhsDepth = $1.title.components(separatedBy: " ▸ ").count
            if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
            return $0.title < $1.title
        }
    }

    private static func collectCommands(
        in menu: NSMenu,
        path: [String],
        into result: inout [Row]
    ) {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        for item in menu.items where !item.isSeparatorItem && !item.isHidden {
            let component = if path.isEmpty, let submenu = item.submenu {
                submenu.title
            } else if item.title.isEmpty {
                item.submenu?.title ?? ""
            } else {
                item.title
            }
            let nextPath = component.isEmpty ? path : path + [component]
            if let submenu = item.submenu {
                collectCommands(in: submenu, path: nextPath, into: &result)
                continue
            }
            guard item.action != nil,
                  item.isEnabled,
                  !isEditingCommand(item)
            else { continue }
            let title = nextPath.joined(separator: " ▸ ")
            result.append(Row(
                title: title,
                detail: "",
                shortcut: shortcutText(for: item),
                identity: "command:\(title)",
                payload: .command(item)
            ))
        }
    }

    private static func isEditingCommand(_ item: NSMenuItem) -> Bool {
        let actions = [
            "cut:", "copy:", "paste:", "selectAll:",
            "deleteBackward:", "undo:", "redo:",
        ]
        return item.action.map { actions.contains(NSStringFromSelector($0)) } == true
    }

    private static func shortcutText(for item: NSMenuItem) -> String {
        guard !item.keyEquivalent.isEmpty else { return "" }
        let mask = item.keyEquivalentModifierMask
        var result = ""
        if mask.contains(.control) { result += "⌃" }
        if mask.contains(.option) { result += "⌥" }
        if mask.contains(.shift) { result += "⇧" }
        if mask.contains(.command) { result += "⌘" }
        let key = item.keyEquivalent
        result += key.count == 1 ? key.uppercased() : key
        return result
    }

    private static func flatten(_ nodes: [FileTreeNode]) -> [URL] {
        nodes.flatMap { $0.isDirectory ? flatten($0.children) : [$0.url] }
    }

    private static func relativePath(_ file: URL, resolvedRoot root: URL) -> String {
        let file = file.resolvingSymlinksInPath()
        return file.pathComponents.dropFirst(root.pathComponents.count)
            .joined(separator: "/")
    }

    private static func fileSortKey(_ path: String) -> (Int, String) {
        (path.split(separator: "/").count, path)
    }

    private static func parentPath(_ relativePath: String) -> String {
        let parent = relativePath.split(separator: "/").dropLast()
        return parent.isEmpty ? "./" : parent.joined(separator: "/") + "/"
    }

    private static func parentDisambiguation(
        _ files: [URL],
        relativePaths: [URL: String]
    ) -> [URL: String] {
        var result: [URL: String] = [:]
        for group in Dictionary(grouping: files, by: \.lastPathComponent).values {
            guard group.count > 1 else { continue }
            let parents = group.map { file in
                relativePaths[file.standardizedFileURL]!
                    .split(separator: "/").dropLast().map(String.init)
            }
            for (index, file) in group.enumerated() {
                if parents[index].isEmpty {
                    result[file.standardizedFileURL] = "./"
                    continue
                }
                for depth in 1...parents[index].count {
                    let suffix = parents[index].suffix(depth).joined(separator: "/")
                    let unique = parents.indices.filter { other in
                        parents[other].suffix(depth).joined(separator: "/") == suffix
                    }.count == 1
                    if unique || depth == parents[index].count {
                        result[file.standardizedFileURL] = suffix + "/"
                        break
                    }
                }
            }
        }
        return result
    }

    private static func contains(_ value: String, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return ((try? literalRanges(
            Array(query.utf8),
            in: Array(value.utf8),
            caseSensitive: false,
            maximumMatches: 1
        )) ?? []).isEmpty == false
    }

    private static func hasPrefix(_ value: String, query: String) -> Bool {
        let value = Array(value.utf8)
        let query = Array(query.utf8)
        guard query.count <= value.count else { return false }
        return query.indices.allSatisfy {
            asciiFold(value[$0]) == asciiFold(query[$0])
        }
    }
}

/// A table row whose selection uses a theme color instead of the system accent.
final class ThemedTableRowView: NSTableRowView {
    let selectionColor: NSColor

    init(selectionColor: NSColor) {
        self.selectionColor = selectionColor
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        selectionColor.setFill()
        bounds.fill()
    }
}
