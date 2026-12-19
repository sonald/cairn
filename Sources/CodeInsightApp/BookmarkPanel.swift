import AppKit
import CodeInsightAppModel
import CodeInsightReaderCore
import CodeInsightReaderUI

@MainActor
final class BookmarkPanel: NSWindowController, NSSearchFieldDelegate,
    NSTableViewDataSource, NSTableViewDelegate, NSTextViewDelegate, NSWindowDelegate
{
    private let appModel: AppModel
    private let onOpen: (BookmarkRecord) -> Void
    private let onLineOpen: (BookmarkRecord, UInt32) -> Void
    private let searchField = NSSearchField()
    private let statsLabel = NSTextField(labelWithString: "")
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let exportButton = NSButton(title: localized("panel.bookmark.rawExport"), target: nil, action: nil)
    private let tableView = NSTableView()
    private let noteView = NSTextView()
    private let noteLabel = NSTextField(labelWithString: localized("panel.bookmark.selectNote"))
    private let copyButton = NSButton(title: localized("panel.bookmark.copyMarkdown"), target: nil, action: nil)
    private let markdownExportButton = NSButton(title: localized("panel.bookmark.exportMarkdown"), target: nil, action: nil)
    private var rows: [BookmarkRecord] = []
    private var selectedID: UUID?
    private var lastCopiedMarkdown = ""
    private var theme = ReaderTheme(settings: ReaderSettings())

    init(
        appModel: AppModel,
        onOpen: @escaping (BookmarkRecord) -> Void,
        onLineOpen: @escaping (BookmarkRecord, UInt32) -> Void
    ) {
        self.appModel = appModel
        self.onOpen = onOpen
        self.onLineOpen = onLineOpen
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = localized("panel.bookmark.title")
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.contentMinSize = NSSize(width: 560, height: 460)
        panel.setContentSize(NSSize(width: 560, height: 460))
        super.init(window: panel)
        panel.delegate = self
        configureView()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(relativeTo owner: NSWindow?) {
        refresh()
        guard let panel = window else { return }
        if let visible = (owner?.screen ?? panel.screen ?? NSScreen.main)?.visibleFrame {
            let safe = visible.insetBy(dx: 8, dy: 8)
            let ownerContent = owner.map { $0.convertToScreen($0.contentLayoutRect) } ?? visible
            let intersection = ownerContent.intersection(visible)
            let area = intersection.isEmpty ? visible : intersection
            let width = min(panel.frame.width, safe.width)
            let height = min(panel.frame.height, safe.height)
            panel.setFrame(NSRect(
                x: min(max(area.midX - width / 2, safe.minX), safe.maxX - width),
                y: min(max(area.midY - height / 2, safe.minY), safe.maxY - height),
                width: width, height: height
            ), display: false)
        } else {
            panel.center()
        }
        panel.makeKeyAndOrderFront(nil)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.makeFirstResponder(searchField)
    }

    func closePanel() {
        finalizeNote()
        window?.orderOut(nil)
    }

    func refresh() {
        let root = appModel.projectRoot?.standardizedFileURL.path
        rows = root.map { appModel.bookmarkModel.filteredRecords(
            projectPath: $0,
            query: searchField.stringValue
        ) } ?? []
        let counts = root.map { appModel.bookmarkModel.statusCounts(
            projectPath: $0,
            status: appModel.bookmarkStatus(for:)
        ) } ?? [:]
        statsLabel.stringValue = localizedFormat("panel.bookmark.count", Int64(rows.count)) + counts.keys.sorted {
            $0.displayText < $1.displayText
        }.map { " · \($0.displayText): \(counts[$0] ?? 0)" }.joined()
        statsLabel.toolTip = statsLabel.stringValue
        let hasError = appModel.bookmarkModel.storageError != nil
        errorLabel.stringValue = hasError
            ? localized("panel.bookmark.readFailure")
            : ""
        errorLabel.isHidden = !hasError
        exportButton.isHidden = !hasError
        exportButton.isEnabled = appModel.bookmarkModel.rescueBytes != nil
        emptyLabel.stringValue = if hasError {
            localized("panel.bookmark.unavailable")
        } else if root == nil {
            localized("panel.bookmark.openProject")
        } else if !searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            localized("panel.bookmark.filteredEmpty")
        } else {
            localized("panel.bookmark.empty")
        }
        emptyLabel.isHidden = !rows.isEmpty
        tableView.reloadData()
        if let id = selectedID, let row = rows.firstIndex(where: { $0.id == id }) {
            tableView.selectRowIndexes([row], byExtendingSelection: false)
        } else {
            clearSelectedNote()
        }
    }

    var selfTestState: (
        visible: Bool,
        rows: Int,
        rowIDs: [String],
        accessibilityLabel: String,
        exportVisible: Bool,
        exportEnabled: Bool,
        exportAccessibilityLabel: String
    ) {
        (
            window?.isVisible == true,
            rows.count,
            rows.map { $0.id.uuidString },
            tableView.accessibilityLabel() ?? "",
            !exportButton.isHidden,
            exportButton.isEnabled,
            exportButton.accessibilityLabel() ?? ""
        )
    }

    var selfTestGeometry: (
        content: NSRect,
        table: NSRect,
        row: NSRect,
        copy: NSRect,
        markdownExport: NSRect,
        copyVisible: Bool,
        markdownExportVisible: Bool
    ) {
        window?.contentView?.layoutSubtreeIfNeeded()
        return (
            window?.contentView?.bounds ?? .zero,
            tableView.visibleRect,
            tableView.numberOfRows > 0 ? tableView.rect(ofRow: 0) : .zero,
            copyButton.alignmentRect(forFrame: copyButton.frame),
            markdownExportButton.alignmentRect(forFrame: markdownExportButton.frame),
            !copyButton.isHidden && copyButton.alphaValue > 0,
            !markdownExportButton.isHidden && markdownExportButton.alphaValue > 0
        )
    }

    func selfTestSetFilter(_ query: String) {
        searchField.stringValue = query
        controlTextDidChange(Notification(
            name: NSControl.textDidChangeNotification,
            object: searchField
        ))
    }

    @discardableResult
    func selfTestSelectFirstRow() -> Bool {
        guard !rows.isEmpty else { return false }
        tableView.selectRowIndexes([0], byExtendingSelection: false)
        tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: tableView))
        return selectedID != nil
    }

    func selfTestTypeNote(_ text: String) {
        noteView.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: noteView))
    }

    func selfTestClearSelection() {
        tableView.deselectAll(nil)
        tableViewSelectionDidChange(Notification(
            name: NSTableView.selectionDidChangeNotification,
            object: tableView
        ))
    }

    func selfTestFinalizeNote() { finalizeNote() }

    func selfTestPressCopyMarkdown() { selfTestPress(copyButton) }

    var selfTestLastCopiedMarkdown: String { lastCopiedMarkdown }

    func selfTestPressExportMarkdown() { selfTestPress(markdownExportButton) }

    @discardableResult
    func selfTestPressFirstOpen() -> Bool {
        guard !rows.isEmpty else { return false }
        return selfTestPressOpen(id: rows[0].id)
    }

    @discardableResult
    func selfTestPressOpen(id: UUID) -> Bool {
        selfTestPress(title: localized("panel.bookmark.open"), id: id)
    }

    @discardableResult
    func selfTestPressOpenLine(id: UUID) -> Bool {
        selfTestPress(title: localized("panel.bookmark.openLine"), id: id)
    }

    @discardableResult
    func selfTestPressReanchor(id: UUID) -> Bool {
        guard selfTestPress(title: localized("panel.bookmark.reanchor"), id: id),
              let window, let sheet = window.attachedSheet else { return false }
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        return true
    }

    func selfTestRowToolTip(id: UUID) -> String? {
        guard let row = rows.firstIndex(where: { $0.id == id }) else { return nil }
        let cell = tableView(tableView, viewFor: tableView.tableColumns.first, row: row)
        return cell?.subviews.compactMap { $0 as? NSTextField }
            .first(where: { $0.toolTip != nil })?.toolTip ?? cell?.toolTip
    }

    private func selfTestPress(title: String, id: UUID) -> Bool {
        guard let row = rows.firstIndex(where: { $0.id == id }) else { return false }
        tableView.reloadData()
        guard let cell = tableView.view(
            atColumn: 0,
            row: row,
            makeIfNecessary: true
        ), let button = buttons(in: cell).first(where: { $0.title == title })
        else { return false }
        selfTestPress(button)
        return true
    }

    /// Sends the button's action directly. `performClick` spins the event loop
    /// for its highlight and leaves a run-loop stop behind; in a test process
    /// that stops the main run loop and the runner exits 0 mid-run.
    private func selfTestPress(_ button: NSButton) {
        guard button.isEnabled else { return }
        _ = button.sendAction(button.action, to: button.target)
    }

    @discardableResult
    func selfTestPressExport() -> Bool {
        guard !exportButton.isHidden, exportButton.isEnabled else { return false }
        selfTestPress(exportButton)
        return true
    }

    var selfTestFirstRowToolTip: String? {
        rows.first.flatMap { selfTestRowToolTip(id: $0.id) }
    }

    func selfTestAXTree() -> [[String: String]] {
        var result: [[String: String]] = []
        func visit(_ view: NSView) {
            guard result.count < 64 else { return }
            let role = view.accessibilityRole().map(String.init(describing:)) ?? ""
            let label = view.accessibilityLabel() ?? ""
            let help = view.accessibilityHelp() ?? ""
            let value = view.accessibilityValue().map(String.init(describing:)) ?? ""
            if !role.isEmpty || !label.isEmpty || !help.isEmpty || !value.isEmpty {
                result.append(["role": role, "label": label, "help": help, "value": value])
            }
            view.subviews.forEach(visit)
        }
        if let content = window?.contentView { visit(content) }
        if !rows.isEmpty,
           let cell = tableView(
            tableView,
            viewFor: tableView.tableColumns.first,
            row: 0
           ) {
            visit(cell)
        }
        return result
    }

    @discardableResult
    func exportRawCopy(to url: URL) -> Bool {
        guard let bytes = appModel.bookmarkModel.rescueBytes else { return false }
        return export(bytes, to: url)
    }

    /// Writes an export; a failure is reported on this panel, never dropped.
    @discardableResult
    private func export(_ data: Data, to url: URL) -> Bool {
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            guard let window else { return false }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = localized("panel.bookmark.exportFailed")
            alert.informativeText = error.localizedDescription
            alert.beginSheetModal(for: window)
            return false
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let record = rows[row]
        let status = appModel.bookmarkModel.attemptMessage(for: record.id)
            ?? appModel.bookmarkStatus(for: record).displayText
        let cell = NSTableCellView()
        let title = NSTextField(labelWithString: appModel.bookmarkModel.title(for: record))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = theme.foregroundColor
        title.lineBreakMode = .byTruncatingMiddle
        title.toolTip = title.stringValue
        let detail = NSTextField(labelWithString: "")
        detail.attributedStringValue = styledDetail(
            path: record.path,
            snapshot: snapshotText(record),
            status: appModel.bookmarkModel.attemptMessage(for: record.id),
            statusColor: statusColor(appModel.bookmarkStatus(for: record)),
            historical: { if case .commit = record.snapshot { true } else { false } }()
        )
        detail.lineBreakMode = .byTruncatingMiddle
        detail.maximumNumberOfLines = 1
        detail.toolTip = detail.stringValue
        let note = NSTextField(labelWithString: record.note.replacingOccurrences(of: "\n", with: " "))
        note.font = cairnSerifFont(ofSize: 12)
        note.textColor = theme.foregroundColor
        note.lineBreakMode = .byTruncatingTail
        note.toolTip = record.note
        note.isHidden = record.note.isEmpty
        let open = button(localized("panel.bookmark.open"), action: #selector(openBookmark(_:)), record: record)
        let delete = button(localized("panel.bookmark.delete"), action: #selector(deleteBookmark(_:)), record: record)
        let actions = NSStackView(views: [open, delete])
        actions.orientation = .horizontal
        actions.spacing = 4
        if appModel.bookmarkStatus(for: record) == .drifted {
            actions.addArrangedSubview(button(
                localized("panel.bookmark.openLine"), action: #selector(openDriftedLine(_:)), record: record
            ))
            actions.addArrangedSubview(button(
                localized("panel.bookmark.reanchor"), action: #selector(reanchorBookmark(_:)), record: record
            ))
        }
        // Status reads as a badge beside the title; the attempt message, when
        // there is one, stays in the detail line.
        let statusValue = appModel.bookmarkStatus(for: record)
        let badge = CairnBadgeView(
            style: Self.badgeStyle(for: statusValue),
            text: statusValue.displayText,
            theme: theme
        )
        badge.identifier = NSUserInterfaceItemIdentifier("BookmarkStatusBadge")
        let titleRow = NSStackView(views: [title, badge])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 8
        let stack = NSStackView(views: [titleRow, detail, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        actions.translatesAutoresizingMaskIntoConstraints = false
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for label in [detail, note] {
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.trailingAnchor.constraint(equalTo: stack.trailingAnchor).isActive = true
        }
        // The actions keep their own width; the text column takes the rest.
        for action in actions.arrangedSubviews {
            action.setContentCompressionResistancePriority(.required, for: .horizontal)
            action.setContentHuggingPriority(.required, for: .horizontal)
        }
        actions.setHuggingPriority(.defaultHigh, for: .horizontal)
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.setContentHuggingPriority(.required, for: .horizontal)
        titleRow.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor).isActive = true
        cell.addSubview(stack)
        cell.addSubview(actions)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            stack.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -8),
            actions.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            actions.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.setAccessibilityLabel("\(title.stringValue), \(detail.stringValue), \(record.note)")
        cell.toolTip = status
        return cell
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 58 }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard rows.indices.contains(tableView.selectedRow) else {
            clearSelectedNote()
            return
        }
        let record = rows[tableView.selectedRow]
        selectedID = record.id
        noteView.string = record.note
        noteView.isEditable = true
        noteLabel.stringValue = localized("panel.bookmark.note")
    }

    @objc private func openBookmark(_ sender: NSButton) {
        guard let record = record(for: sender) else { return }
        onOpen(record)
    }

    @objc private func openDriftedLine(_ sender: NSButton) {
        guard let record = record(for: sender) else { return }
        onLineOpen(record, record.line)
    }

    @objc private func reanchorBookmark(_ sender: NSButton) {
        guard let record = record(for: sender), let window else { return }
        let alert = NSAlert()
        guard let document = appModel.bookmarkPreview(record) else {
            alert.messageText = localized("panel.bookmark.retryAnchor")
            alert.beginSheetModal(for: window)
            return
        }
        let lines = record.candidateLines(in: document)
        guard !lines.isEmpty else {
            alert.messageText = localized("panel.bookmark.noMatch")
            alert.beginSheetModal(for: window)
            return
        }
        alert.messageText = localized("panel.bookmark.review")
        alert.informativeText = "\(record.path):\(record.line)  \(record.symbolName ?? "")\n"
            + Self.previewText(record.context ?? [])
        let choices = NSPopUpButton(frame: .zero, pullsDown: false)
        for line in lines.prefix(32) {
            let context = BookmarkRecord.context(in: document, line: line)
            let symbol = BookmarkRecord.symbol(in: document, line: line)?.name
            choices.addItem(withTitle: "\(line)  \(symbol ?? context[1])")
            choices.lastItem?.representedObject = Self.previewText(context)
        }
        let preview = NSTextField(labelWithString: "")
        preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        preview.maximumNumberOfLines = 3
        preview.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [choices, preview])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame.size = NSSize(width: 380, height: 84)
        choices.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        preview.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        choices.target = self
        choices.action = #selector(previewCandidate(_:))
        previewCandidate(choices)
        alert.accessoryView = stack
        alert.addButton(withTitle: localized("panel.bookmark.reanchor"))
        alert.addButton(withTitle: localized("panel.bookmark.cancel"))
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn,
                  lines.indices.contains(choices.indexOfSelectedItem) else { return }
            let result = appModel.reanchorBookmark(
                record: record, expectedContentID: document.contentID,
                line: lines[choices.indexOfSelectedItem]
            )
            refresh()
            if result != .updated {
                let warning = NSAlert()
                warning.messageText = localized("panel.bookmark.retryAnchor")
                warning.beginSheetModal(for: window)
            }
        }
    }

    private static func previewText(_ context: [String]) -> String {
        context.enumerated().map { index, line in
            (index == 1 ? "→ " : "  ") + line
        }.joined(separator: "\n")
    }

    @objc private func previewCandidate(_ sender: NSPopUpButton) {
        guard let stack = sender.superview as? NSStackView,
              let preview = stack.arrangedSubviews.last as? NSTextField else { return }
        preview.stringValue = sender.selectedItem?.representedObject as? String ?? ""
        preview.toolTip = preview.stringValue
    }

    @objc private func deleteBookmark(_ sender: NSButton) {
        guard let record = record(for: sender) else { return }
        let delete = { [weak self] in
            guard self?.appModel.bookmarkModel.delete(id: record.id) == true else { return }
            if self?.selectedID == record.id { self?.clearSelectedNote() }
            self?.refresh()
        }
        guard !record.note.isEmpty else { delete(); return }
        let alert = NSAlert()
        alert.messageText = localized("panel.bookmark.confirmDelete")
        alert.informativeText = localized("panel.bookmark.deleteNote")
        alert.addButton(withTitle: localized("panel.bookmark.delete"))
        alert.addButton(withTitle: localized("panel.bookmark.cancel"))
        if let window {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { delete() }
            }
        }
    }

    @objc private func exportRawCopy(_ sender: Any?) {
        if let path = ProcessInfo.processInfo.environment[
            "CAIRN_BOOKMARK_RAW_EXPORT_PATH"
        ] {
            _ = exportRawCopy(to: URL(fileURLWithPath: path))
            return
        }
        let save = NSSavePanel()
        save.nameFieldStringValue = "bookmarks.raw.json"
        guard let window else { return }
        save.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = save.url else { return }
            _ = self?.exportRawCopy(to: url)
        }
    }

    @objc private func copyMarkdown(_ sender: Any?) {
        lastCopiedMarkdown = markdownText()
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(lastCopiedMarkdown, forType: .string)
    }

    @objc private func exportMarkdown(_ sender: Any?) {
        let data = Data(markdownText().utf8)
        if let path = ProcessInfo.processInfo.environment["CAIRN_BOOKMARK_MARKDOWN_EXPORT_PATH"] {
            export(data, to: URL(fileURLWithPath: path))
            return
        }
        let save = NSSavePanel()
        save.nameFieldStringValue = "bookmarks.md"
        guard let window else { return }
        save.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = save.url else { return }
            self?.export(data, to: url)
        }
    }

    func textDidChange(_ notification: Notification) {
        guard notification.object as? NSTextView === noteView, let selectedID,
              rows.contains(where: { $0.id == selectedID }),
              appModel.bookmarkModel.records.contains(where: { $0.id == selectedID })
        else {
            clearSelectedNote()
            return
        }
        _ = appModel.bookmarkModel.updateNote(id: selectedID, text: noteView.string)
        refresh()
    }

    func textDidEndEditing(_ notification: Notification) {
        guard notification.object as? NSTextView === noteView else { return }
        finalizeNote()
    }

    func windowWillClose(_ notification: Notification) { finalizeNote() }

    func controlTextDidChange(_ notification: Notification) { refresh() }

    private func configureView() {
        guard let content = window?.contentView else { return }
        content.wantsLayer = true
        searchField.placeholderString = localized("panel.bookmark.filter")
        searchField.delegate = self
        searchField.setAccessibilityLabel(localized("panel.bookmark.filter"))
        statsLabel.font = .systemFont(ofSize: 11)
        statsLabel.textColor = theme.chromeSecondaryColor
        statsLabel.lineBreakMode = .byTruncatingTail
        statsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.textColor = theme.chromeSecondaryColor
        emptyLabel.alignment = .center
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.textColor = theme.unresolvedColor
        errorLabel.setAccessibilityLabel(localized("panel.bookmark.storageError"))
        exportButton.target = self
        exportButton.action = #selector(exportRawCopy(_:))
        exportButton.setAccessibilityLabel(localized("panel.bookmark.rawExport"))
        noteView.delegate = self
        noteView.isRichText = false
        noteView.isEditable = false
        noteView.font = cairnSerifFont(ofSize: 14)
        noteView.textContainerInset = NSSize(width: 6, height: 6)
        noteView.isHorizontallyResizable = false
        noteView.autoresizingMask = [.width]
        noteView.textContainer?.widthTracksTextView = true
        noteView.setAccessibilityLabel(localized("panel.bookmark.noteAX"))
        noteLabel.font = .systemFont(ofSize: 11)
        noteLabel.textColor = theme.chromeSecondaryColor
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        copyButton.target = self
        copyButton.action = #selector(copyMarkdown(_:))
        copyButton.setAccessibilityLabel(localized("panel.bookmark.copyMarkdown"))
        copyButton.translatesAutoresizingMaskIntoConstraints = false
        markdownExportButton.target = self
        markdownExportButton.action = #selector(exportMarkdown(_:))
        markdownExportButton.setAccessibilityLabel(localized("panel.bookmark.exportMarkdown"))
        markdownExportButton.translatesAutoresizingMaskIntoConstraints = false
        let column = NSTableColumn(identifier: .init("bookmark"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.style = .plain
        tableView.intercellSpacing = .zero
        tableView.headerView = nil
        tableView.dataSource = self
        tableView.delegate = self
        tableView.setAccessibilityLabel(localized("panel.bookmark.title"))
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = .init()
        scroll.hasHorizontalScroller = false
        scroll.horizontalScrollElasticity = .none
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let noteScroll = NSScrollView()
        noteScroll.documentView = noteView
        noteScroll.hasVerticalScroller = true
        noteScroll.autohidesScrollers = true
        noteScroll.automaticallyAdjustsContentInsets = false
        noteScroll.contentInsets = .init()
        noteScroll.borderType = .bezelBorder
        noteScroll.translatesAutoresizingMaskIntoConstraints = false
        let header = NSStackView(views: [searchField, statsLabel, errorLabel, exportButton])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(header)
        content.addSubview(scroll)
        content.addSubview(emptyLabel)
        content.addSubview(noteLabel)
        content.addSubview(noteScroll)
        content.addSubview(copyButton)
        content.addSubview(markdownExportButton)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            searchField.widthAnchor.constraint(equalTo: header.widthAnchor),
            statsLabel.widthAnchor.constraint(equalTo: header.widthAnchor),
            errorLabel.widthAnchor.constraint(equalTo: header.widthAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: noteLabel.topAnchor, constant: -8),
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scroll.leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor, constant: -12),
            noteLabel.leadingAnchor.constraint(equalTo: noteScroll.leadingAnchor),
            noteLabel.bottomAnchor.constraint(equalTo: noteScroll.topAnchor, constant: -4),
            noteScroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            noteScroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            noteScroll.heightAnchor.constraint(equalToConstant: 88),
            noteScroll.bottomAnchor.constraint(equalTo: copyButton.topAnchor, constant: -6),
            copyButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            copyButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            markdownExportButton.leadingAnchor.constraint(equalTo: copyButton.trailingAnchor, constant: 8),
            markdownExportButton.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor),
            markdownExportButton.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
        ])
    }

    private func button(_ title: String, action: Selector, record: BookmarkRecord) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .inline
        button.identifier = .init(record.id.uuidString)
        button.setAccessibilityLabel(localizedFormat("panel.bookmark.actionAX", title))
        return button
    }

    private func record(for sender: NSButton) -> BookmarkRecord? {
        guard let id = sender.identifier?.rawValue else { return nil }
        return rows.first { $0.id.uuidString == id }
    }

    private func buttons(in view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons(in:))
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        window?.appearance = cairnAppearance(for: theme.variant)
        window?.backgroundColor = theme.chromeColor
        window?.contentView?.layer?.backgroundColor = theme.chromeColor.cgColor
        statsLabel.textColor = theme.chromeSecondaryColor
        emptyLabel.textColor = theme.chromeSecondaryColor
        errorLabel.textColor = theme.unresolvedColor
        noteLabel.textColor = theme.chromeSecondaryColor
        noteView.font = cairnSerifFont(ofSize: 14)
        noteView.textColor = theme.foregroundColor
        noteView.backgroundColor = theme.backgroundColor
        tableView.backgroundColor = theme.chromeColor
        tableView.reloadData()
    }

    static func badgeStyle(for status: BookmarkStatus) -> CairnBadgeView.Style {
        switch status {
        case .exactContent: .verified
        case .drifted: .limited
        case .revisionUnavailable, .fileAbsent, .offsetInvalid: .corrected
        case .notEvaluated: .captured
        }
    }

    func statusColor(_ status: BookmarkStatus) -> NSColor {
        switch status {
        case .exactContent: theme.verifiedColor
        case .drifted: theme.warningColor
        case .revisionUnavailable, .fileAbsent, .offsetInvalid: theme.unresolvedColor
        case .notEvaluated: theme.chromeSecondaryColor
        }
    }

    /// Keeps the plain text "path · snapshot · status" while coloring its parts.
    private func styledDetail(
        path: String, snapshot: String, status: String?,
        statusColor: NSColor, historical: Bool
    ) -> NSAttributedString {
        let muted: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: theme.chromeSecondaryColor,
        ]
        let text = NSMutableAttributedString(string: "\(path) · ", attributes: muted)
        var snapshotAttributes = muted
        if historical { snapshotAttributes[.foregroundColor] = theme.histColor }
        text.append(NSAttributedString(string: snapshot, attributes: snapshotAttributes))
        guard let status else { return singleLine(text) }
        text.append(NSAttributedString(string: " · ", attributes: muted))
        text.append(NSAttributedString(string: status, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: statusColor,
        ]))
        return singleLine(text)
    }

    /// Attributed strings override the field's line break mode, so truncation
    /// travels in the paragraph style.
    private func singleLine(_ text: NSMutableAttributedString) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        text.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: text.length))
        return text
    }

    private func snapshotText(_ record: BookmarkRecord) -> String {
        switch record.snapshot {
        case .worktree: localized("panel.bookmark.worktree")
        case let .commit(fullOID): localizedFormat("panel.bookmark.saved", String(fullOID.prefix(8)))
        }
    }

    private func markdownText() -> String {
        guard let root = appModel.projectRoot?.standardizedFileURL.path else { return "" }
        return appModel.bookmarkModel.markdown(
            projectPath: root,
            status: appModel.bookmarkStatus(for:)
        )
    }

    private func finalizeNote() {
        guard let selectedID,
              rows.contains(where: { $0.id == selectedID }),
              appModel.bookmarkModel.records.contains(where: { $0.id == selectedID })
        else {
            clearSelectedNote()
            return
        }
        _ = appModel.bookmarkModel.finalizeNote(id: selectedID)
        refresh()
    }

    private func clearSelectedNote() {
        selectedID = nil
        noteView.string = ""
        noteView.isEditable = false
        noteLabel.stringValue = localized("panel.bookmark.selectNote")
    }
}
