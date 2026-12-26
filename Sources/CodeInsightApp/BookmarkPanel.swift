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
    private let statsLabel = NSTextField.label(size: 11, truncating: .byTruncatingTail)
    private let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    let exportButton = NSButton(title: localized("panel.bookmark.rawExport"), target: nil, action: nil)
    let tableView = NSTableView()
    private let noteView = NSTextView()
    private let noteLabel = NSTextField.label(localized("panel.bookmark.selectNote"), size: 11)
    let copyButton = NSButton(title: localized("panel.bookmark.copyMarkdown"), target: nil, action: nil)
    let markdownExportButton = NSButton(title: localized("panel.bookmark.exportMarkdown"), target: nil, action: nil)
    private(set) var rows: [BookmarkRecord] = []
    private var selectedID: UUID?
    private(set) var lastCopiedMarkdown = ""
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
        let message = appModel.bookmarkModel.storageMessage
        let loadFailed = appModel.bookmarkModel.loadFailed
        errorLabel.stringValue = message ?? ""
        errorLabel.isHidden = message == nil
        exportButton.isHidden = !loadFailed
        exportButton.isEnabled = appModel.bookmarkModel.rescueBytes != nil
        emptyLabel.stringValue = if loadFailed {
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

    func selfTestSetFilter(_ query: String) {
        searchField.stringValue = query
        refresh()
    }

    /// Selects a row, or clears the selection.
    @discardableResult
    func selfTestSelect(row: Int?) -> Bool {
        if let row, !rows.indices.contains(row) { return false }
        tableView.selectRowIndexes(row.map { [$0] } ?? [], byExtendingSelection: false)
        tableViewSelectionDidChange(Notification(name: NSTableView.selectionDidChangeNotification, object: tableView))
        return selectedID != nil
    }

    func selfTestTypeNote(_ text: String) {
        noteView.string = text
        textDidChange(Notification(name: NSText.didChangeNotification, object: noteView))
    }

    @discardableResult
    func selfTestPressReanchor(id: UUID) -> Bool {
        guard selfTestPress(localized("panel.bookmark.reanchor"), id: id),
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

    func selfTestPress(_ title: String, id: UUID) -> Bool {
        guard let row = rows.firstIndex(where: { $0.id == id }) else { return false }
        tableView.reloadData()
        let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: true)
        return cell.flatMap { buttons(in: $0).first { $0.title == title } }.map(selfTestPress) ?? false
    }

    /// Sends the button's action directly. `performClick` spins the event loop
    /// for its highlight and leaves a run-loop stop behind; in a test process
    /// that stops the main run loop and the runner exits 0 mid-run.
    @discardableResult
    func selfTestPress(_ button: NSButton) -> Bool {
        !button.isHidden && button.isEnabled && button.sendAction(button.action, to: button.target)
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
        if let cell = tableView(tableView, viewFor: nil, row: 0) { visit(cell) }
        return result
    }

    /// Writes an export; a failure is reported on this panel, never dropped.
    @discardableResult
    func export(_ data: Data?, to url: URL) -> Bool {
        guard let data else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            warn(localized("panel.bookmark.exportFailed"), detail: error.localizedDescription)
            return false
        }
    }

    private func warn(_ message: String, detail: String = "") {
        if let window { NSAlert(message, detail: detail).beginSheetModal(for: window) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        let record = rows[row]
        let attempt = appModel.bookmarkModel.attemptMessage(for: record.id)
        let status = appModel.bookmarkStatus(for: record)
        let title = NSTextField.label(
            appModel.bookmarkModel.title(for: record), size: 13, weight: .semibold,
            color: theme.foregroundColor, truncating: .byTruncatingMiddle
        )
        title.toolTip = title.stringValue
        let detail = NSTextField.label(truncating: .byTruncatingMiddle)
        detail.attributedStringValue = styledDetail(record, status: attempt, statusColor: statusColor(status))
        detail.maximumNumberOfLines = 1
        detail.toolTip = detail.stringValue
        let note = NSTextField.label(
            record.note.replacingOccurrences(of: "\n", with: " "),
            color: theme.foregroundColor, truncating: .byTruncatingTail
        )
        note.font = cairnSerifFont(ofSize: 12)
        note.toolTip = record.note
        note.isHidden = record.note.isEmpty
        // Status reads as a badge beside the title; the attempt message, when
        // there is one, stays in the detail line.
        let badge = CairnBadgeView(style: Self.badgeStyle(for: status), text: status.displayText, theme: theme)
        badge.identifier = NSUserInterfaceItemIdentifier("BookmarkStatusBadge")
        let titleRow = NSStackView(.horizontal, [title, badge], spacing: 8, alignment: .centerY)
        let stack = NSStackView(.vertical, [titleRow, detail, note], spacing: 2, alignment: .leading)
        stack.stretch([detail, note])
        titleRow.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor).isActive = true
        // The actions keep their own width; the text column takes the rest.
        let buttons = [
            button(localized("panel.bookmark.open"), action: #selector(openBookmark(_:)), record: record),
            button(localized("panel.bookmark.delete"), action: #selector(deleteBookmark(_:)), record: record),
        ] + (status == .drifted ? [
            button(localized("panel.bookmark.openLine"), action: #selector(openDriftedLine(_:)), record: record),
            button(localized("panel.bookmark.reanchor"), action: #selector(reanchorBookmark(_:)), record: record),
        ] : [])
        for view in buttons + [badge] { view.resists(compression: .required, hugging: .required) }
        for label in [title, detail, note] { label.resists(compression: .defaultLow) }
        let actions = NSStackView(.horizontal, buttons, spacing: 4)
        actions.setHuggingPriority(.defaultHigh, for: .horizontal)
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        let cell = NSTableCellView()
        cell.place(stack, leading: 10, centerY: 0)
        cell.place(actions, trailing: 8, centerY: 0)
        stack.trailingAnchor.constraint(equalTo: actions.leadingAnchor, constant: -8).isActive = true
        cell.setAccessibilityLabel("\(title.stringValue), \(detail.stringValue), \(record.note)")
        cell.toolTip = attempt ?? status.displayText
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
        record(for: sender).map(onOpen)
    }

    @objc private func openDriftedLine(_ sender: NSButton) {
        if let record = record(for: sender) { onLineOpen(record, record.line) }
    }

    @objc private func reanchorBookmark(_ sender: NSButton) {
        guard let record = record(for: sender), let window else { return }
        guard let document = appModel.bookmarkPreview(record) else {
            warn(localized("panel.bookmark.retryAnchor"))
            return
        }
        let lines = record.candidateLines(in: document)
        guard !lines.isEmpty else {
            warn(localized("panel.bookmark.noMatch"))
            return
        }
        let alert = NSAlert(
            localized("panel.bookmark.review"),
            detail: "\(record.path):\(record.line)  \(record.symbolName ?? "")\n" + Self.previewText(record.context ?? []),
            buttons: localized("panel.bookmark.reanchor"), localized("panel.bookmark.cancel")
        )
        let choices = NSPopUpButton(frame: .zero, pullsDown: false)
        for line in lines.prefix(32) {
            let context = BookmarkRecord.context(in: document, line: line)
            let symbol = BookmarkRecord.symbol(in: document, line: line)?.name
            choices.addItem(withTitle: "\(line)  \(symbol ?? context[1])")
            choices.lastItem?.representedObject = Self.previewText(context)
        }
        let preview = NSTextField.label(truncating: .byTruncatingTail)
        preview.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        preview.maximumNumberOfLines = 3
        let stack = NSStackView(.vertical, [choices, preview], alignment: .leading)
        stack.frame.size = NSSize(width: 380, height: 84)
        stack.stretch([choices, preview])
        choices.act(on: self, #selector(previewCandidate(_:)))
        previewCandidate(choices)
        alert.accessoryView = stack
        alert.ask(in: window) { [weak self] in
            guard let self, lines.indices.contains(choices.indexOfSelectedItem) else { return }
            let result = appModel.reanchorBookmark(
                record: record, expectedContentID: document.contentID,
                line: lines[choices.indexOfSelectedItem]
            )
            refresh()
            if result != .updated { warn(localized("panel.bookmark.retryAnchor")) }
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
        NSAlert(
            localized("panel.bookmark.confirmDelete"), detail: localized("panel.bookmark.deleteNote"),
            buttons: localized("panel.bookmark.delete"), localized("panel.bookmark.cancel")
        ).ask(in: window, confirmed: delete)
    }

    @objc private func exportRawCopy(_ sender: Any?) {
        save(appModel.bookmarkModel.rescueBytes, as: "bookmarks.raw.json", override: "CAIRN_BOOKMARK_RAW_EXPORT_PATH")
    }

    @objc private func copyMarkdown(_ sender: Any?) {
        lastCopiedMarkdown = markdownText()
        NSPasteboard.copy(lastCopiedMarkdown)
    }

    @objc private func exportMarkdown(_ sender: Any?) {
        save(Data(markdownText().utf8), as: "bookmarks.md", override: "CAIRN_BOOKMARK_MARKDOWN_EXPORT_PATH")
    }

    /// Asks where to write `data`, unless the environment already names the file.
    private func save(_ data: Data?, as name: String, override: String) {
        if let path = ProcessInfo.processInfo.environment[override] {
            export(data, to: URL(fileURLWithPath: path))
            return
        }
        guard let window else { return }
        let save = NSSavePanel()
        save.nameFieldStringValue = name
        save.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = save.url else { return }
            self?.export(data, to: url)
        }
    }

    func textDidChange(_ notification: Notification) {
        editNote { appModel.bookmarkModel.updateNote(id: $0, text: noteView.string) }
    }

    /// Applies `edit` to the selected bookmark while it is still listed.
    private func editNote(_ edit: (UUID) -> Bool) {
        guard let selectedID,
              rows.contains(where: { $0.id == selectedID }),
              appModel.bookmarkModel.records.contains(where: { $0.id == selectedID })
        else {
            clearSelectedNote()
            return
        }
        _ = edit(selectedID)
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
        searchField.placeholderString = localized("panel.bookmark.filter")
        searchField.delegate = self
        searchField.setAccessibilityLabel(localized("panel.bookmark.filter"))
        statsLabel.resists(compression: .defaultLow)
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.alignment = .center
        errorLabel.setAccessibilityLabel(localized("panel.bookmark.storageError"))
        exportButton.act(on: self, #selector(exportRawCopy(_:)))
        copyButton.act(on: self, #selector(copyMarkdown(_:)))
        markdownExportButton.act(on: self, #selector(exportMarkdown(_:)))
        for button in [exportButton, copyButton, markdownExportButton] { button.setAccessibilityLabel(button.title) }
        noteView.delegate = self
        noteView.isRichText = false
        noteView.isEditable = false
        noteView.textContainerInset = NSSize(width: 6, height: 6)
        noteView.isHorizontallyResizable = false
        noteView.autoresizingMask = [.width]
        noteView.textContainer?.widthTracksTextView = true
        noteView.setAccessibilityLabel(localized("panel.bookmark.noteAX"))
        tableView.makeList("bookmark", label: localized("panel.bookmark.title"), owner: self)
        let scroll = NSScrollView()
        scroll.show(tableView, autohides: true)
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = .init()
        scroll.horizontalScrollElasticity = .none
        let noteScroll = NSScrollView()
        noteScroll.documentView = noteView
        noteScroll.hasVerticalScroller = true
        noteScroll.autohidesScrollers = true
        noteScroll.automaticallyAdjustsContentInsets = false
        noteScroll.contentInsets = .init()
        noteScroll.borderType = .bezelBorder
        let header = NSStackView(
            .vertical, [searchField, statsLabel, errorLabel, exportButton], spacing: 6, alignment: .leading
        )
        header.stretch([searchField, statsLabel, errorLabel])
        content.place(header, top: 12, sides: 12)
        content.place(scroll, below: header, top: 8, sides: 12)
        content.place(emptyLabel)
        content.place(noteLabel, below: scroll, top: 8, leading: 12)
        content.place(noteScroll, below: noteLabel, top: 4, sides: 12, height: 88)
        content.place(copyButton, below: noteScroll, top: 6, leading: 12, bottom: 10)
        content.place(markdownExportButton)
        NSLayoutConstraint.activate([
            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: scroll.leadingAnchor, constant: 12),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor, constant: -12),
            markdownExportButton.leadingAnchor.constraint(equalTo: copyButton.trailingAnchor, constant: 8),
            markdownExportButton.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor),
            markdownExportButton.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -12),
        ])
        apply(settings: ReaderSettings())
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
        window?.contentView?.paint(theme.chromeColor)
        for label in [statsLabel, emptyLabel, noteLabel] { label.textColor = theme.chromeSecondaryColor }
        errorLabel.textColor = theme.unresolvedColor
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
    private func styledDetail(_ record: BookmarkRecord, status: String?, statusColor: NSColor) -> NSAttributedString {
        // Attributed strings override the field's line break mode, so
        // truncation travels in the paragraph style.
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let font = NSFont.systemFont(ofSize: 11)
        let text = NSMutableAttributedString()
        text.append("\(record.path) · ", font, theme.chromeSecondaryColor, style)
        switch record.snapshot {
        case .worktree:
            text.append(localized("panel.bookmark.worktree"), font, theme.chromeSecondaryColor, style)
        case let .commit(fullOID):
            text.append(localizedFormat("panel.bookmark.saved", String(fullOID.prefix(8))), font, theme.histColor, style)
        }
        if let status {
            text.append(" · ", font, theme.chromeSecondaryColor, style)
            text.append(status, .systemFont(ofSize: 11, weight: .semibold), statusColor, style)
        }
        return text
    }

    private func markdownText() -> String {
        guard let root = appModel.projectRoot?.standardizedFileURL.path else { return "" }
        return appModel.bookmarkModel.markdown(
            projectPath: root,
            status: appModel.bookmarkStatus(for:)
        )
    }

    func finalizeNote() {
        editNote { appModel.bookmarkModel.finalizeNote(id: $0) }
    }

    private func clearSelectedNote() {
        selectedID = nil
        noteView.string = ""
        noteView.isEditable = false
        noteLabel.stringValue = localized("panel.bookmark.selectNote")
    }
}
