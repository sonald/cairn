import AppKit
import CodeInsightAppModel
import CodeInsightReaderCore
import CodeInsightReaderUI
import CodeInsightGit
import Observation

@MainActor
final class CommitPickerPopover: NSViewController,
    NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate
{
    private let appModel: AppModel
    private let allowsWorktree: Bool
    private let selectedRevision: () -> String?
    private let onChoose: (CommitInfo?) -> Void
    private let popover = NSPopover()
    private let input = NSTextField()
    private let tableView = NSTableView()
    private let statusLabel = NSTextField.label(size: 11)
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    init(
        appModel: AppModel,
        allowsWorktree: Bool = true,
        selectedRevision: @escaping () -> String?,
        onChoose: @escaping (CommitInfo?) -> Void
    ) {
        self.appModel = appModel
        self.allowsWorktree = allowsWorktree
        self.selectedRevision = selectedRevision
        self.onChoose = onChoose
        super.init(nibName: nil, bundle: nil)
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 560, height: 480)
        popover.contentViewController = self
        observe()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var theme = ReaderTheme(settings: ReaderSettings())

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        guard isViewLoaded else { return }
        view.appearance = cairnAppearance(for: theme.variant)
        view.paint(theme.chromeColor)
        statusLabel.textColor = theme.chromeSecondaryColor
        tableView.reloadData()
    }

    override func loadView() {
        input.placeholderString = localized("panel.commit.search")
        input.delegate = self
        input.font = .systemFont(ofSize: 14)

        tableView.makeList("Commit", label: localized("panel.commit.search"), owner: self, plain: false)
        tableView.target = self
        tableView.action = #selector(chooseClickedRow(_:))
        tableView.refusesFirstResponder = true
        tableView.rowSizeStyle = .custom
        tableView.intercellSpacing = .zero
        let scrollView = NSScrollView()
        scrollView.show(tableView)
        statusLabel.textColor = theme.chromeSecondaryColor

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 480))
        content.paint(theme.chromeColor)
        content.place(input, top: 14, sides: 14, height: 30)
        content.place(scrollView, below: input, top: 10, sides: 0)
        content.place(statusLabel, below: scrollView, top: 6, leading: 14, bottom: 10, height: 16)
        statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14).isActive = true
        view = content
    }

    func show(relativeTo anchor: NSView) {
        loadViewIfNeeded()
        input.stringValue = ""
        keepSelectionOnRender = false
        appModel.commitPicker.setQuery("")
        render()
        popover.show(
            relativeTo: anchor.bounds,
            of: anchor,
            preferredEdge: .minY
        )
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            view.window?.makeFirstResponder(input)
        }
    }

    private enum Row {
        case worktree
        case resolved(CommitInfo)
        case commit(CommitInfo)
        case loadMore
    }

    /// Rebuilt on every render; the data source reads only this.
    private var rows: [Row] = []

    private func isCommit(_ commit: CommitInfo, _ revision: String?) -> Bool {
        commit.fullSHA == revision || commit.shortSHA == revision
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .worktree: return worktreeCell()
        case .resolved(let commit): return commitCell(commit, resolved: true)
        case .commit(let commit): return commitCell(commit)
        case .loadMore: return loadMoreCell()
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        guard rows.indices.contains(row) else { return 58 }
        return switch rows[row] {
        case .worktree: 48
        case .loadMore: appModel.commitPicker.loadMoreError == nil ? 44 : 58
        case .resolved, .commit: 58
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        appModel.commitPicker.setQuery(input.stringValue)
        render()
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
            choose(row: tableView.selectedRow)
        case #selector(NSResponder.cancelOperation(_:)):
            popover.performClose(nil)
        default:
            return false
        }
        return true
    }

    @objc private func chooseClickedRow(_ sender: NSTableView) {
        choose(row: sender.clickedRow)
    }

    private func moveSelection(by delta: Int) {
        guard !rows.isEmpty else { return }
        let next = (max(tableView.selectedRow, 0) + delta + rows.count) % rows.count
        tableView.selectRowIndexes([next], byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    private func choose(row: Int) {
        guard rows.indices.contains(row) else { return }
        tableView.selectRowIndexes([row], byExtendingSelection: false)
        switch rows[row] {
        case .worktree: onChoose(nil)
        case .resolved(let commit), .commit(let commit): onChoose(commit)
        case .loadMore:
            loadMore()
            return
        }
        popover.performClose(nil)
    }

    @objc private func loadMore() {
        keepSelectionOnRender = true
        appModel.commitPicker.loadMore()
    }

    /// Closes the popover when its owning window goes away (§7.1).
    func dismiss() {
        popover.performClose(nil)
    }

    func chooseCommit(_ revision: String) -> Bool {
        guard let commit = appModel.commitPicker.commits.first(where: { isCommit($0, revision) }) else { return false }
        onChoose(commit)
        return true
    }

    var selfTestGeometry: (
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        commitRowFrames: [NSRect],
        visibleCommitRows: Int,
        shown: Bool
    ) {
        let firstCommitRow = allowsWorktree ? 1 : 0
        let commitRowCount = min(2, appModel.commitPicker.filteredCommits.count)
        let frames = (firstCommitRow..<(firstCommitRow + commitRowCount)).map(tableView.rect(ofRow:))
        return (
            view.bounds.height,
            tableView.enclosingScrollView?.contentView.bounds.height ?? 0,
            frames,
            frames.count { !$0.intersection(tableView.visibleRect).isEmpty },
            popover.isShown
        )
    }

    private func render() {
        guard isViewLoaded else { return }
        let previousRow = tableView.selectedRow
        let picker = appModel.commitPicker
        rows = (allowsWorktree ? [.worktree] : [])
            + (picker.resolvedCommit.map { [Row.resolved($0)] } ?? [])
            + picker.filteredCommits.map(Row.commit)
            + (picker.hasMore ? [.loadMore] : [])
        tableView.reloadData()
        let worktreeRows = allowsWorktree ? 1 : 0
        let firstCommitRow = rows.count > worktreeRows ? worktreeRows : nil
        let selected = selectedRevision()
        let row: Int
        if keepSelectionOnRender, rows.indices.contains(previousRow) {
            // A page is being appended: stay where the user was (the former
            // load-more row becomes the first new commit).
            row = previousRow
            if !picker.isLoadingMore { keepSelectionOnRender = false }
        } else if !picker.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            row = firstCommitRow ?? (allowsWorktree ? 0 : -1)
        } else if let selected, let index = rows.firstIndex(where: {
            switch $0 {
            case .commit(let commit), .resolved(let commit): isCommit(commit, selected)
            default: false
            }
        }) {
            row = index
        } else {
            row = allowsWorktree ? 0 : (firstCommitRow ?? -1)
        }
        if row >= 0 {
            tableView.selectRowIndexes([row], byExtendingSelection: false)
            if row != previousRow { tableView.scrollRowToVisible(row) }
        } else {
            tableView.deselectAll(nil)
        }

        let listed = picker.filteredCommits.count + (picker.resolvedCommit == nil ? 0 : 1)
        statusLabel.stringValue = if picker.isLoading {
            localized("panel.commit.loading")
        } else if picker.errorMessage != nil {
            localized("panel.commit.unavailable")
        } else if !picker.query.isEmpty && listed == 0 {
            localized("panel.commit.empty")
        } else {
            localizedFormat("panel.commit.count", Int64(listed))
        }
    }

    /// Set while a page is being appended so render() keeps the user's row.
    private var keepSelectionOnRender = false

    private func observe() {
        observing {
            let picker = appModel.commitPicker
            _ = picker.filteredCommits
            _ = picker.resolvedCommit
            _ = picker.currentCommit
            _ = picker.isLoading
            _ = picker.errorMessage
            _ = picker.hasMore
            _ = picker.isLoadingMore
            _ = picker.loadMoreError
        } changed: { [weak self] in
            guard let self else { return }
            render()
            observe()
        }
    }

    private func worktreeCell() -> NSView {
        rowCell(checkmarked: selectedRevision() == nil, [
            NSTextField.label(localized("panel.commit.worktree"), size: 13, weight: .semibold, color: theme.foregroundColor),
            NSTextField.label(localized("panel.commit.onDisk"), size: 11, color: theme.chromeSecondaryColor),
        ], spacing: 1, historical: false)
    }

    private func loadMoreCell() -> NSView {
        let picker = appModel.commitPicker
        let button = NSButton()
        button.configure(
            title: localized(picker.isLoadingMore ? "panel.commit.loadingMore" : "panel.commit.loadMore"),
            size: 11, bezel: .rounded, small: true, target: self, action: #selector(loadMore)
        )
        button.isEnabled = !picker.isLoadingMore
        let error = picker.loadMoreError.map {
            NSTextField.label(
                localizedFormat("panel.commit.loadMore.failed", $0), size: 10,
                color: theme.chromeSecondaryColor, truncating: .byTruncatingTail
            )
        }
        return rowCell(checkmarked: false, [button] + (error.map { [$0] } ?? []), historical: false)
    }

    private func commitCell(_ commit: CommitInfo, resolved: Bool = false) -> NSView {
        let sha = NSTextField(labelWithString: commit.shortSHA)
        let selected = isCommit(commit, selectedRevision())
        sha.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        sha.textColor = selected ? theme.histColor : theme.chromeSecondaryColor
        sha.resists(hugging: .required)
        let summary = NSTextField.label(
            commit.summary, size: 13, color: theme.foregroundColor, truncating: .byTruncatingTail
        )
        summary.resists(compression: .defaultLow)
        let metadata = NSTextField.label(
            "\(dateFormatter.string(from: commit.date)) · \(commit.authorName)", size: 10, color: theme.chromeSecondaryColor
        )
        metadata.resists(compression: .defaultLow)

        let resolvedBadge = resolved
            ? [badge(localized("panel.commit.resolved"), color: theme.accentColor, fill: theme.histSoftColor)]
            : []
        let badges = resolvedBadge + commit.branchNames.map {
            badge("⎇ \($0)", color: theme.verifiedColor, fill: theme.mossSoftColor)
        } + commit.tagNames.map {
            badge(localizedFormat("panel.commit.tag", $0), color: theme.histColor, fill: theme.histSoftColor)
        }
        return rowCell(checkmarked: selected, [
            NSStackView(.horizontal, [sha, summary], spacing: 10, alignment: .centerY),
            NSStackView(.horizontal, [metadata] + badges, spacing: 5, alignment: .centerY),
        ], historical: true)
    }

    private func rowCell(checkmarked: Bool, _ lines: [NSView], spacing: CGFloat = 3, historical: Bool) -> NSView {
        let check = NSImageView(image: NSImage(
            symbol: checkmarked ? "checkmark" : "circle", checkmarked ? localized("panel.commit.current") : nil
        ) ?? NSImage())
        check.contentTintColor = checkmarked
            ? (historical ? theme.histColor : theme.accentColor) : .clear
        let cell = NSTableCellView()
        if checkmarked && historical { cell.paint(theme.histSoftColor, cornerRadius: 6) }
        cell.place(check, leading: 10, centerY: 0, width: 14, height: 14)
        cell.place(NSStackView(.vertical, lines, spacing: spacing, alignment: .leading), leading: 32, trailing: 10, centerY: 0)
        return cell
    }

    private func badge(_ value: String, color: NSColor, fill: NSColor) -> NSTextField {
        let label = NSTextField.label(" \(value) ", size: 9.5, weight: .semibold, color: color)
        label.drawsBackground = true
        label.backgroundColor = fill
        label.wantsLayer = true
        label.layer?.cornerRadius = 4
        label.layer?.masksToBounds = true
        label.resists(hugging: .required)
        return label
    }
}
