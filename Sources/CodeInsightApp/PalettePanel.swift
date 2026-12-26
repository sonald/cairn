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
    let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField.label(size: 12)
    private let hintLabel = NSTextField.label(size: 10.5, truncating: .byTruncatingTail)
    private let footerLabel = NSTextField.label(size: 10.5)
    private var theme: ReaderTheme
    private(set) var rows: [Row] = []
    private(set) var selectedIndex: Int? {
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
    private(set) weak var originalResponder: NSResponder?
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
        content.paint(theme.backgroundColor)
        content.layer?.borderColor = theme.chromeDividerColor.cgColor
        for label in [footerLabel, hintLabel, emptyLabel, modeLabel] { label.textColor = theme.chromeTertiaryColor }
        tableView.backgroundColor = theme.backgroundColor
        previewScroll.backgroundColor = theme.chromeColor
        updatePreview()
        tableView.reloadData()
    }

    func refreshProjectState() {
        guard window?.isVisible == true else { return }
        refreshRows()
    }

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
        let text = NSMutableAttributedString()
        text.append(hint, .systemFont(ofSize: 10.5), theme.chromeTertiaryColor)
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
    var emptyMessageForTesting: String { emptyLabel.stringValue }
    var inputFrameForTesting: NSRect { input.frameInWindow }
    var footerForTesting: String { footerLabel.stringValue }

    func setQueryForTesting(_ query: String) {
        input.stringValue = query
        refreshRows()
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
        let title = NSTextField.label(
            value.title, size: 12.5, weight: .medium,
            color: value.isSelectable ? theme.foregroundColor : theme.chromeTertiaryColor,
            truncating: .byTruncatingMiddle
        )
        cell.place(title, centerY: 0)
        title.resists(compression: .defaultHigh)
        cell.textField = title
        var titleLeading = cell.leadingAnchor
        var titleInset: CGFloat = 12
        if let kind = value.kind {
            let colors = kind.colors(theme)
            let tag = NSTextField(labelWithString: kind.label)
            tag.font = .monospacedSystemFont(ofSize: 9.5, weight: .semibold)
            tag.textColor = colors.text
            tag.alignment = .center
            tag.paint(colors.fill, cornerRadius: 4)
            tag.identifier = NSUserInterfaceItemIdentifier("PaletteKindTag")
            cell.place(tag, leading: 12, centerY: 0, width: 22, height: 16)
            titleLeading = tag.trailingAnchor
            titleInset = 8
        }
        cell.toolTip = switch value.payload {
        case .file(let file): file.path
        case .location(let file, _, _): file.path + " · " + value.detail
        default: value.title
        }
        title.leadingAnchor.constraint(equalTo: titleLeading, constant: titleInset).isActive = true

        var trailingAnchor = cell.trailingAnchor
        if !value.shortcut.isEmpty {
            let shortcut = NSTextField(labelWithString: value.shortcut)
            shortcut.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            shortcut.textColor = theme.chromeTertiaryColor
            shortcut.alignment = .right
            shortcut.resists(compression: .required)
            cell.place(shortcut, trailing: 12, centerY: 0)
            trailingAnchor = shortcut.leadingAnchor
        }
        if !value.detail.isEmpty {
            let detail = NSTextField.label(
                value.detail, size: 11, color: theme.chromeTertiaryColor, truncating: .byTruncatingHead
            )
            detail.alignment = .right
            detail.resists(compression: .defaultLow)
            cell.place(detail, centerY: 0)
            NSLayoutConstraint.activate([
                detail.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 12),
                detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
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
        tableView.themedRow(theme.chromeSelectionColor)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if let row = selectable(tableView.selectedRow) { selectedIndex = row }
    }

    private func selectable(_ row: Int) -> Int? {
        rows.indices.contains(row) && rows[row].isSelectable ? row : nil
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
        guard let row = selectable(tableView.clickedRow) else { return }
        selectedIndex = row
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
        if let status { text.append(status + "\n", .systemFont(ofSize: 11), theme.chromeSecondaryColor) }
        let width = String(lines.map(\.number).max() ?? 0).count
        for line in lines {
            let number = String(line.number)
            let gutter = String(repeating: " ", count: width - number.count) + number + "  "
            let row = NSMutableAttributedString()
            row.append(gutter, .monospacedSystemFont(ofSize: 11, weight: .regular), theme.chromeTertiaryColor)
            row.append(
                line.text + "\n", .monospacedSystemFont(ofSize: 11, weight: line.isTarget ? .semibold : .regular),
                line.isTarget ? theme.foregroundColor : theme.chromeSecondaryColor
            )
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

        input.placeholderString = localized("panel.palette.open")
        input.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.delegate = self
        input.setAccessibilityLabel(localized("panel.palette.quickOpen"))

        let separator = NSBox()
        separator.boxType = .separator

        tableView.makeList("PaletteResult", label: localized("panel.palette.results"), owner: self)
        tableView.target = self
        tableView.doubleAction = #selector(openClickedRow(_:))
        tableView.refusesFirstResponder = true
        tableView.rowHeight = Self.rowHeight

        scrollView.show(tableView, vertical: false, autohides: true)
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = .init()
        scrollView.horizontalScrollElasticity = .none

        emptyLabel.setAccessibilityLabel(localized("panel.palette.status"))
        footerLabel.alignment = .right
        footerLabel.resists(compression: .required)
        footerLabel.setAccessibilityLabel(localized("panel.palette.limit"))

        previewText.isEditable = false
        previewText.isSelectable = false
        previewText.drawsBackground = false
        previewText.textContainerInset = NSSize(width: 6, height: 6)
        previewText.textContainer?.lineFragmentPadding = 0
        // Code keeps its lines: long ones run off the edge instead of wrapping.
        previewText.isHorizontallyResizable = true
        previewText.textContainer?.widthTracksTextView = false
        let unbounded = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        previewText.textContainer?.containerSize = unbounded
        previewText.maxSize = unbounded
        previewText.setAccessibilityLabel(localized("panel.palette.preview"))
        previewScroll.documentView = previewText
        previewScroll.wantsLayer = true
        previewScroll.layer?.cornerRadius = 6
        previewScroll.isHidden = true

        content.place(modeLabel, trailing: 20, width: 44)
        content.place(input, top: 11, leading: 20, height: 22)
        content.place(separator, top: 44, sides: 0, height: 1)
        content.place(scrollView, below: separator, top: 8, leading: 8)
        content.place(emptyLabel)
        content.place(hintLabel, leading: 20, bottom: 8, height: 16)
        content.place(footerLabel, trailing: 20)
        content.place(previewScroll, below: separator, top: 8, trailing: 8)
        resultsFullWidth = scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -8)
        resultsBesidePreview = scrollView.trailingAnchor.constraint(equalTo: previewScroll.leadingAnchor, constant: -8)
        resultsFullWidth?.isActive = true
        NSLayoutConstraint.activate([
            previewScroll.bottomAnchor.constraint(equalTo: hintLabel.topAnchor, constant: -8),
            previewScroll.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.42),
            input.trailingAnchor.constraint(equalTo: modeLabel.leadingAnchor, constant: -12),
            modeLabel.centerYAnchor.constraint(equalTo: input.centerYAnchor),
            scrollView.bottomAnchor.constraint(equalTo: hintLabel.topAnchor, constant: -8),
            emptyLabel.leadingAnchor.constraint(equalTo: input.leadingAnchor),
            emptyLabel.trailingAnchor.constraint(equalTo: input.trailingAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            hintLabel.trailingAnchor.constraint(lessThanOrEqualTo: footerLabel.leadingAnchor, constant: -8),
            footerLabel.centerYAnchor.constraint(equalTo: hintLabel.centerYAnchor),
        ])
    }

    func prepare(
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
        let (mode, query) = Mode.parse(input.stringValue)
        let (shortcut, prompt) = switch mode {
        case .file: ("⌘P", localized("panel.palette.open"))
        case .command: ("⇧⌘P", localized("panel.palette.command"))
        case .currentSymbol: ("@", localized("panel.palette.fileSymbol"))
        case .projectSymbol: ("⌘T", localized("panel.palette.projectSymbol"))
        case .line: ("⌘L", localized("panel.palette.line"))
        }
        modeLabel.stringValue = shortcut
        input.placeholderString = prompt
        hintLabel.attributedStringValue = Self.modeHint(localized("panel.palette.hint"), active: mode, theme: theme)
        if mode != .projectSymbol || query.isEmpty { symbolModel.reset() }
        switch mode {
        case .file:
            let tabs = appModel.tabStrip.tabs.compactMap(\.fileURL)
            install(
                Self.fileRows(query: query, tree: appModel.fileTree, tabs: tabs),
                emptyMessage: appModel.fileTree == nil
                    ? localized("panel.palette.noProject") : localized("panel.palette.noFiles")
            )
        case .command:
            install(Self.filterCommandRows(capturedCommands, query: query), emptyMessage: localized("panel.palette.noCommands"))
        case .currentSymbol, .line:
            guard let document = appModel.tabStrip.activeDocument, let file = appModel.selectedFile else {
                install([], emptyMessage: fileModeUnavailableMessage)
                return
            }
            if mode == .line {
                let result = Self.lineRows(query: query, document: document, file: file)
                install(result.rows, emptyMessage: result.message)
            } else {
                install(
                    Self.currentSymbolRows(query: query, document: document, file: file),
                    emptyMessage: query.isEmpty
                        ? localized("panel.palette.enterSymbol") : localized("panel.palette.noSymbols")
                )
            }
        case .projectSymbol:
            guard !query.isEmpty else {
                install([], emptyMessage: localized("panel.palette.enterProjectSymbol"))
                return
            }
            let sessions = appModel.querySessions
            if sessions.isEmpty {
                symbolModel.updateQuery(query, projectState: appModel.projectState, currentPath: selectedProjectPath)
            } else {
                symbolModel.updateQuery(query, sessions: sessions, currentPath: selectedProjectPath)
            }
            installProjectSymbolRows()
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
        let previousIdentity = selectedIndex.map { rows[$0].identity }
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
        if let selectedIndex { showSelection(selectedIndex) } else { tableView.deselectAll(nil) }
    }

    private func showSelection(_ row: Int) {
        tableView.selectRowIndexes([row], byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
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
        // `install` selects a row whenever one can be selected.
        let selectable = rows.indices.filter { rows[$0].isSelectable }
        guard let position = selectable.firstIndex(where: { $0 == selectedIndex }) else { return }
        let row = selectable[(position + delta + selectable.count) % selectable.count]
        selectedIndex = row
        showSelection(row)
    }

    func openSelection() {
        guard let selectedIndex, let payload = rows[selectedIndex].payload else { return }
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
        if let revalidateForTesting { revalidateForTesting(item) } else { item.menu?.update() }
        guard !item.isHidden, item.isEnabled, let action = item.action else { return }
        if let sendActionForTesting {
            sendActionForTesting(action, item.target, item)
        } else {
            NSApp.sendAction(action, to: item.target, from: item)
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
        observing {
            _ = symbolModel.rows
            _ = symbolModel.selectedIndex
        } changed: { [weak self] in
            guard let self else { return }
            if Mode.parse(input.stringValue).mode == .projectSymbol { installProjectSymbolRows() }
            observeSymbolModel()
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
            let parents: ArraySlice<Substring>
        }
        let root = tree.root.resolvingSymlinksInPath()
        let entries = flatten(tree.children).map { file in
            let path = relativePath(file, resolvedRoot: root)
            return Entry(
                file: file, standardized: file.standardizedFileURL, path: path,
                parents: path.split(separator: "/").dropLast()
            )
        }
        var open: [Entry] = []
        var others = entries
        if query.isEmpty {
            var closed = Dictionary(entries.map { ($0.standardized, $0) }) { first, _ in first }
            open = tabs.compactMap { closed.removeValue(forKey: $0.standardizedFileURL) }
            others.removeAll { closed[$0.standardized] == nil }
        } else {
            others.removeAll { !contains($0.path, query: query) }
        }
        let ordered = open + others
            .map { ($0, (rank($0.file.lastPathComponent, query: query), $0.parents.count, $0.path)) }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
        // Files that share a name show as much of their directory as tells them apart.
        let namesakes = Dictionary(grouping: ordered, by: \.standardized.lastPathComponent)
        return ordered.map { entry in
            let parents = entry.parents
            let siblings = namesakes[entry.standardized.lastPathComponent] ?? []
            let depth = siblings.count < 2 ? nil : (1...max(1, parents.count)).first { depth in
                siblings.count { $0.parents.suffix(depth) == parents.suffix(depth) } == 1
            }
            let directory = parents.suffix(depth ?? parents.count)
            return Row(
                title: entry.file.lastPathComponent,
                detail: directory.isEmpty ? "./" : directory.joined(separator: "/") + "/",
                shortcut: "",
                identity: "file:\(entry.standardized.path)",
                payload: .file(query.isEmpty ? entry.standardized : entry.file)
            )
        }
    }

    static func currentSymbolRows(
        query: String,
        document: ReaderDocument,
        file: URL
    ) -> [Row] {
        guard !query.isEmpty else { return [] }
        let kindOrder: [OutlineKind] = [
            .mod, .trait, .impl, .struct, .class, .enum, .typeAlias, .const, .static, .fn, .method,
        ]
        func order(_ facet: OutlineFacet) -> (Int, Int, String, UInt32) {
            (rank(facet.name, query: query), kindOrder.firstIndex(of: facet.kind) ?? .max, facet.name, facet.range.lowerBound)
        }
        return document.outlineFacets.filter {
            contains($0.name, query: query)
        }.sorted { order($0) < order($1) }.map { facet in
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
        return ([Row(
            title: localizedFormat("panel.palette.goToLine", Int64(line)),
            detail: requested > last
                ? localizedFormat("panel.palette.pastEnd", Int64(requested), Int64(last))
                : localizedFormat("panel.palette.lineNumber", Int64(line)),
            shortcut: "↩",
            identity: "line:\(line)",
            payload: .location(file, document.lineTable.lineStarts[line - 1], expectedContentID: nil)
        )], "")
    }

    static func commandRows(in menu: NSMenu?) -> [Row] {
        guard let menu else { return [] }
        var result: [Row] = []
        collectCommands(in: menu, path: [], into: &result)
        return result.sorted { commandOrder($0) < commandOrder($1) }
    }

    static func filterCommandRows(_ rows: [Row], query: String) -> [Row] {
        guard !query.isEmpty else { return rows }
        return rows.filter { contains($0.title, query: query) }
            .sorted { commandOrder($0, query: query) < commandOrder($1, query: query) }
    }

    private static func commandOrder(_ row: Row, query: String = "") -> (Int, Int, String) {
        let path = row.title.components(separatedBy: " ▸ ")
        return (rank(path.last ?? row.title, query: query), path.count, row.title)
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

    private static func contains(_ value: String, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return (try? literalRanges(
            Array(query.utf8), in: Array(value.utf8), caseSensitive: false, maximumMatches: 1
        ))?.isEmpty == false
    }

    /// Names that start with the query sort ahead of those that only contain it.
    private static func rank(_ name: String, query: String) -> Int {
        name.utf8.starts(with: query.utf8) { asciiFold($0) == asciiFold($1) } ? 0 : 1
    }
}
