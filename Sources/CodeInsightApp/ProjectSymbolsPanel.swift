import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import CodeInsightReaderUI
import Observation

/// What the panel asks of its window: navigation and the reader's commands.
@MainActor
protocol ProjectSymbolsPanelHost: AnyObject {
    /// Preview (`focusReader == false`) or keep open and focus the reader.
    func openProjectSymbol(path: String, nameRange: ByteRange, contentID: ContentID, focusReader: Bool)
    func openProjectSymbolToSide(path: String, offset: UInt32)
    func showProjectSymbolRelations(path: String, offset: UInt32, direction: RelationTreeModel.Direction)
    func toggleProjectSymbolHighlight(name: String)
    func revealProjectSymbolFile(path: String)
    /// Context's target, else the caret: (path, byte offset).
    func currentSymbolLocation() -> (path: String, offset: UInt32)?
    func returnFocusToReader()
}

/// The project symbols panel (B2–B6): every indexed declaration by kind or
/// by module, filtered by text, kind, visibility and directory.
@MainActor
final class ProjectSymbolsPanel: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate,
    NSSearchFieldDelegate, NSMenuDelegate
{
    let model: ProjectSymbolsPanelModel
    weak var host: ProjectSymbolsPanelHost?

    private let filterField = NSSearchField()
    private let organization = NSSegmentedControl()
    private let filterButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let locateButton = NSButton()
    private let helpButton = NSButton()
    private let banner = NSTextField(wrappingLabelWithString: "")
    private let message = NSTextField(wrappingLabelWithString: "")
    private let outlineView = KeyboardOutlineView()
    private let scrollView = NSScrollView()
    private let placeholder = NSTextField(wrappingLabelWithString: "")
    private let footer = NSTextField(labelWithString: "")
    private var theme = ReaderTheme(settings: ReaderSettings())
    private var items: [Int: NodeItem] = [:]
    private var renderedRevision: UInt64 = .max
    /// B6.2: rows drop owner and path only near the 180pt minimum width.
    private var isNarrow: Bool { view.bounds.width < 200 }
    private var renderedNarrow: Bool?
    private var isSyncing = false
    private var filterTask: Task<Void, Never>?
    private var messageTask: Task<Void, Never>?

    private final class NodeItem: NSObject {
        let node: Int
        init(_ node: Int) { self.node = node }
    }

    init(model: ProjectSymbolsPanelModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard renderedNarrow != isNarrow else { return }
        let firstLayout = renderedNarrow == nil
        renderedNarrow = isNarrow
        guard !firstLayout else { return }
        let visible = outlineView.rows(in: outlineView.visibleRect)
        guard visible.length > 0 else { return }
        outlineView.reloadData(
            forRowIndexes: IndexSet(integersIn: visible.location..<NSMaxRange(visible)),
            columnIndexes: [0]
        )
    }

    override func loadView() {
        let root = NSView()
        filterField.placeholderString = localized("panel.symbols.filter")
        filterField.delegate = self
        filterField.controlSize = .small
        filterField.font = .systemFont(ofSize: 12)
        filterField.setAccessibilityLabel(localized("panel.symbols.filter"))
        // The field's × clears the text; Return applies it at once.
        filterField.act(on: self, #selector(filterAction(_:)))

        organization.segmentCount = 2
        organization.setLabel(localized("panel.symbols.byKind"), forSegment: 0)
        organization.setLabel(localized("panel.symbols.byModule"), forSegment: 1)
        organization.controlSize = .small
        organization.act(on: self, #selector(changeOrganization(_:)))
        organization.setAccessibilityLabel(localized("panel.symbols.organization"))

        filterButton.configure(help: localized("panel.symbols.filters"), size: 11, bordered: false, small: true)
        filterButton.menu = NSMenu()
        filterButton.menu?.addItem(NSMenuItem(localized("panel.symbols.filters")))
        filterButton.menu?.delegate = self
        filterButton.resists(compression: .defaultLow)
        locateButton.configure(
            symbol: "scope", help: localized("panel.symbols.locate"), bordered: false, small: true,
            target: self, action: #selector(locateCurrentSymbol(_:))
        )
        helpButton.configure(
            symbol: "questionmark.circle", help: localized("panel.symbols.help.title"), bordered: false, small: true,
            target: self, action: #selector(showHelp(_:))
        )
        let controls = NSStackView(
            .horizontal, [organization, filterButton, NSView(), locateButton, helpButton], spacing: 6
        )
        controls.setHuggingPriority(.defaultLow, for: .horizontal)

        for label in [banner, message, placeholder, footer] { label.font = .systemFont(ofSize: 11) }
        for label in [banner, message, placeholder] { label.isHidden = true }
        footer.lineBreakMode = .byTruncatingTail
        placeholder.alignment = .center

        outlineView.makeList("symbol", label: localized("panel.symbols"), owner: self)
        outlineView.rowHeight = 22
        outlineView.indentationPerLevel = 13
        outlineView.backgroundColor = .clear
        outlineView.target = self
        outlineView.doubleAction = #selector(openClickedRow(_:))
        outlineView.onReturn = { [weak self] in self?.openSelected(focusReader: true) }
        outlineView.onEscape = { [weak self] in self?.escape() }
        outlineView.menu = NSMenu()
        outlineView.menu?.delegate = self
        scrollView.show(outlineView, autohides: true)
        scrollView.setContentHuggingPriority(.init(1), for: .vertical)

        let rows = [filterField, controls, banner, message, scrollView, footer]
        let stack = NSStackView(
            .vertical, rows, spacing: 4, alignment: .leading,
            insets: NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        )
        stack.setCustomSpacing(2, after: scrollView)
        root.fill(with: stack)
        stack.stretch(rows, inset: 16)
        root.place(placeholder, sides: 16)
        placeholder.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor).isActive = true
        view = root
        observe()
        render()
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        guard isViewLoaded else { return }
        view.appearance = cairnAppearance(for: theme.variant)
        view.paint(theme.chromeColor)
        for label in [banner, message, placeholder, footer] { label.textColor = theme.chromeSecondaryColor }
        for button in [locateButton, helpButton] { button.contentTintColor = theme.chromeSecondaryColor }
        renderedRevision = .max
        render()
    }

    // MARK: Focus and commands

    var filterHasFocus: Bool {
        guard let editor = view.window?.firstResponder as? NSTextView else { return false }
        return editor.delegate as? NSSearchField === filterField
    }

    /// The filter or the list: Escape belongs to this panel.
    var hasFocus: Bool { filterHasFocus || view.window?.firstResponder === outlineView }

    func focusFilter() {
        view.window?.makeFirstResponder(filterField)
    }

    func locate() { locateCurrentSymbol(nil) }

    @objc private func locateCurrentSymbol(_ sender: Any?) {
        guard let location = host?.currentSymbolLocation() else {
            show(message: localized("panel.symbols.locate.none"))
            return
        }
        switch model.locate(path: location.path, offset: location.offset) {
        case let .found(node):
            reveal(node)
        case .hiddenByFilter:
            show(message: localized("panel.symbols.locate.filtered"))
        case .notFound:
            show(message: localized("panel.symbols.locate.none"))
        }
    }

    private func show(message text: String) {
        message.stringValue = text
        message.isHidden = false
        messageTask?.cancel()
        messageTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            self?.message.isHidden = true
        }
    }

    @objc private func showHelp(_ sender: NSButton) {
        let label = NSTextField(wrappingLabelWithString: localized("panel.symbols.help"))
        label.font = .systemFont(ofSize: 11.5)
        label.preferredMaxLayoutWidth = 300
        label.fix(width: 300)
        let container = NSView()
        container.fill(with: label, inset: 12)
        NSPopover(container).show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private func escape() {
        if !filterField.stringValue.isEmpty {
            filterField.stringValue = ""
            applyFilterText()
        } else {
            host?.returnFocusToReader()
        }
    }

    // MARK: Filter controls

    func controlTextDidChange(_ notification: Notification) {
        filterTask?.cancel()
        filterTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.applyFilterText()
        }
    }

    @objc private func filterAction(_ sender: NSSearchField) { applyFilterText() }

    private func applyFilterText() {
        filterTask?.cancel()
        model.setFilterText(filterField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            applyFilterText()
            render()
            view.window?.makeFirstResponder(outlineView)
            if outlineView.selectedRow < 0, outlineView.numberOfRows > 0 {
                outlineView.selectRowIndexes([firstSymbolRow() ?? 0], byExtendingSelection: false)
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            escape()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            applyFilterText()
            return true
        default:
            return false
        }
    }

    private func firstSymbolRow() -> Int? {
        (0..<outlineView.numberOfRows).first { row in
            guard let item = outlineView.item(atRow: row) as? NodeItem,
                  case .symbol = model.node(item.node)?.content else { return false }
            return true
        }
    }

    @objc private func changeOrganization(_ sender: NSSegmentedControl) {
        model.setOrganization(sender.selectedSegment == 1 ? .module : .kind)
    }

    @objc private func toggleGroup(_ sender: NSMenuItem) {
        guard let group = sender.representedObject as? ProjectSymbolGroup else { return }
        model.setGroup(group, enabled: !model.enabledGroups.contains(group))
    }

    @objc private func togglePublicOnly(_ sender: NSMenuItem) {
        model.setPublicOnly(!model.publicOnly)
    }

    @objc private func chooseScope(_ sender: NSMenuItem) {
        if let scope = sender.representedObject as? ProjectSymbolScope { model.setScope(scope) }
    }

    // MARK: Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === filterButton.menu {
            fillFilterMenu(menu)
        } else {
            fillContextMenu(menu)
        }
    }

    private func fillFilterMenu(_ menu: NSMenu) {
        let publicItem = NSMenuItem(
            localized("panel.symbols.publicOnly"), #selector(togglePublicOnly(_:)), target: self, on: model.publicOnly
        )
        publicItem.toolTip = localized("panel.symbols.publicOnly.help")
        menu.autoenablesItems = false
        menu.items = [NSMenuItem(filterTitle), .sectionHeader(title: localized("panel.symbols.kinds"))]  // pull-down title first
            + ProjectSymbolGroup.allCases.map {
                NSMenuItem(Self.title(of: $0), #selector(toggleGroup(_:)), target: self, value: $0,
                           on: model.enabledGroups.contains($0))
            }
            + [.separator(), publicItem, .separator(), .sectionHeader(title: localized("panel.symbols.scope"))]
            + ProjectSymbolScope.allCases.map {
                NSMenuItem(
                    $0 == .project ? localized("panel.symbols.scope.project") : localized("panel.symbols.scope.directory"),
                    #selector(chooseScope(_:)), target: self, value: $0, on: model.scope == $0,
                    enabled: $0 == .project || model.currentDirectory != nil
                )
            }
    }

    private var filterTitle: String {
        var parts: [String] = []
        if model.enabledGroups.count < ProjectSymbolGroup.allCases.count { parts.append(localized("panel.symbols.kinds.short")) }
        if model.publicOnly { parts.append(localized("panel.symbols.publicOnly.short")) }
        if model.scope == .currentDirectory { parts.append(localized("panel.symbols.scope.directory.short")) }
        return parts.isEmpty ? localized("panel.symbols.filters") : parts.joined(separator: " · ")
    }

    private enum ContextAction: Int {
        case open, openToSide, callers, callees, references, implementations, highlight, reveal, copyName
    }

    private func fillContextMenu(_ menu: NSMenu) {
        let row = outlineView.clickedRow >= 0 ? outlineView.clickedRow : outlineView.selectedRow
        guard !model.isStale, row >= 0, let item = outlineView.item(atRow: row) as? NodeItem,
              case let .symbol(rowIndex, _) = model.node(item.node)?.content,
              let symbol = model.row(rowIndex)
        else { return }
        let shape = symbol.kind.shape
        let entries: [(ContextAction, String, Bool)] = [
            (.open, localized("panel.symbols.menu.open"), true),
            (.openToSide, localized("app.menu.open.to.side"), true),
            (.callers, localized("panel.symbols.menu.callers"), shape == .function),
            (.callees, localized("panel.symbols.menu.callees"), shape == .function),
            (.references, localized("panel.symbols.menu.references"), true),
            (.implementations, localized("panel.symbols.menu.implementations"), shape == .trait || shape.family == .type),
            (.highlight, localized("main.highlight.toggle"), true),
            (.reveal, localized("panel.symbols.menu.reveal"), true),
            (.copyName, localized("panel.symbols.menu.copyName"), true),
        ]
        for (index, entry) in entries.enumerated() {
            if [2, 6].contains(index) { menu.addItem(.separator()) }
            let menuItem = NSMenuItem(
                entry.1, #selector(runContextAction(_:)), target: self, value: rowIndex, enabled: entry.2
            )
            menuItem.tag = entry.0.rawValue
            menu.addItem(menuItem)
        }
        menu.autoenablesItems = false
    }

    @objc private func runContextAction(_ sender: NSMenuItem) {
        guard let action = ContextAction(rawValue: sender.tag), !model.isStale,
              let rowIndex = sender.representedObject as? Int, let row = model.row(rowIndex)
        else { return }
        let offset = row.symbol.nameRange.lowerBound
        func relations(_ direction: RelationTreeModel.Direction) {
            host?.showProjectSymbolRelations(path: row.path, offset: offset, direction: direction)
        }
        switch action {
        case .open:
            host?.openProjectSymbol(path: row.path, nameRange: row.symbol.nameRange, contentID: row.contentID, focusReader: true)
        case .openToSide: host?.openProjectSymbolToSide(path: row.path, offset: offset)
        case .callers: relations(.callers)
        case .callees: relations(.calls)
        case .references: relations(.references)
        case .implementations: relations(.implementations)
        case .highlight: host?.toggleProjectSymbolHighlight(name: row.name)
        case .reveal: host?.revealProjectSymbolFile(path: row.path)
        case .copyName:
            if let name = model.qualifiedName(ofRow: rowIndex) { NSPasteboard.copy(name) }
        }
    }

    // MARK: Opening

    @objc private func openClickedRow(_ sender: Any?) {
        guard outlineView.clickedRow >= 0 else { return }
        openSelected(focusReader: true)
    }

    private func openSelected(focusReader: Bool) {
        guard let target = model.selectedTarget else { return }
        host?.openProjectSymbol(path: target.path, nameRange: target.nameRange, contentID: target.contentID, focusReader: focusReader)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isSyncing else { return }
        let item = outlineView.item(atRow: outlineView.selectedRow) as? NodeItem
        model.select(node: item?.node)
        openSelected(focusReader: false)
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !isSyncing, model.filterText.isEmpty,
              let item = notification.userInfo?["NSObject"] as? NodeItem else { return }
        model.expandedKeys.insert(model.key(of: item.node))
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !isSyncing, model.filterText.isEmpty,
              let item = notification.userInfo?["NSObject"] as? NodeItem else { return }
        model.expandedKeys.remove(model.key(of: item.node))
    }

    // MARK: Data source (children materialize only when asked)

    private func item(_ node: Int) -> NodeItem {
        if let item = items[node] { return item }
        let item = NodeItem(node)
        items[node] = item
        return item
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        model.visibleChildren(of: (item as? NodeItem)?.node ?? model.rootNode).count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        self.item(model.visibleChildren(of: (item as? NodeItem)?.node ?? model.rootNode)[index])
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let item = item as? NodeItem else { return false }
        return !model.visibleChildren(of: item.node).isEmpty
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let item = item as? NodeItem, case .symbol = model.node(item.node)?.content else { return false }
        return true
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? NodeItem, let node = model.node(item.node) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("ProjectSymbolCell")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? SymbolCell ?? SymbolCell(identifier: identifier)
        let narrow = isNarrow
        cell.detail.isHidden = narrow
        cell.mark.isHidden = true
        cell.icon.isHidden = false
        cell.title.alphaValue = model.isDimmed(item.node) ? 0.5 : 1
        cell.icon.alphaValue = cell.title.alphaValue
        cell.detail.textColor = theme.chromeTertiaryColor
        // Reused cells must not keep the previous row's help or value.
        cell.toolTip = nil
        cell.setAccessibilityValue(nil)
        switch node.content {
        case let .symbol(rowIndex, merged):
            guard let row = model.row(rowIndex) else { return cell }
            configureSymbol(cell, row: row, node: node, merged: merged, narrow: narrow)
        default:
            cell.icon.image = NSImage(symbol: Self.containerIcon(node.content))
            cell.icon.contentTintColor = theme.chromeSecondaryColor
            let title = containerTitle(node.content)
            let count = model.count(of: item.node)
            let text = NSMutableAttributedString()
            text.append(title, .systemFont(ofSize: 12, weight: .semibold), theme.foregroundColor)
            text.append("  \(count.formatted())", .systemFont(ofSize: 11), theme.chromeTertiaryColor)
            cell.title.attributedStringValue = text
            cell.detail.stringValue = ""
            cell.setAccessibilityLabel("\(title) \(count)")
        }
        return cell
    }

    private func configureSymbol(_ cell: SymbolCell, row: ProjectSymbolRow, node: ProjectSymbolNode, merged: Bool, narrow: Bool) {
        let kind = OutlineKind(row.kind, isMethod: row.group == .method)
        cell.icon.image = NSImage(symbol: SidebarViewController.symbolName(for: kind))
        cell.icon.contentTintColor = SidebarViewController.symbolColor(for: kind, theme: theme)
        if let visibility = row.visibility {
            cell.mark.isHidden = false
            cell.mark.image = NSImage(symbol: Self.visibilityIcon(visibility))
            cell.mark.contentTintColor = theme.chromeSecondaryColor
        }
        let text = NSMutableAttributedString()
        func add(_ aside: String) { text.append(aside, .systemFont(ofSize: 11), theme.chromeTertiaryColor) }
        if model.isMultiLanguage { add(Self.languageTag(row.kind.language) + " ") }
        // The owner shows only where the row stands alone in its group.
        let parentIsGroup = node.parent.flatMap(model.node).map { if case .group = $0.content { true } else { false } } ?? false
        if !narrow, parentIsGroup, let owner = row.parentRow.flatMap(model.row)?.name ?? row.symbol.receiverTypeName,
           row.group == .method || row.group == .field || row.group == .enumMember {
            add(owner + row.kind.qualifiedNameSeparator)
        }
        let name = row.kind == .rustImpl
            ? row.symbol.implTraitName.map { "impl \($0) for \(row.name)" } ?? "impl \(row.name)" : row.name
        let nameText = NSMutableAttributedString()
        nameText.append(name, .systemFont(ofSize: 12), theme.foregroundColor)
        let offset = row.kind == .rustImpl ? (name as NSString).range(of: row.name, options: .backwards).location : 0
        for range in model.matchRanges(for: row.name) where offset != NSNotFound {
            let nsRange = NSRange(location: range.lowerBound + offset, length: range.count)
            if NSMaxRange(nsRange) <= nameText.length {
                nameText.addAttribute(.font, value: NSFont.systemFont(ofSize: 12, weight: .bold), range: nsRange)
            }
        }
        text.append(nameText)
        if merged { add("  " + localized("panel.symbols.mergedByName")) }
        cell.title.attributedStringValue = text
        cell.detail.stringValue = "\(displayPath(row)):\(row.symbol.line)"
        let visibility = row.visibility.map(Self.visibilityTitle) ?? ""
        cell.setAccessibilityLabel([visibility, Self.title(of: row.group), name].filter { !$0.isEmpty }.joined(separator: " "))
        cell.setAccessibilityValue(cell.detail.stringValue)
        cell.toolTip = merged ? localized("panel.symbols.mergedByName.help") : nil
    }

    private func displayPath(_ row: ProjectSymbolRow) -> String {
        guard let listing = model.listing(row.unit), listing.unitRoot != ".",
              row.path.hasPrefix(listing.unitRoot + "/") else { return row.path }
        return String(row.path.dropFirst(listing.unitRoot.count + 1))
    }

    private func containerTitle(_ content: ProjectSymbolNode.Content) -> String {
        switch content {
        case let .group(group): Self.title(of: group)
        case let .unit(unit):
            model.listing(unit).map { "\($0.language.displayName) · \($0.unitRoot)" } ?? ""
        case let .crate(path): path
        case let .module(name): name
        case .unmounted: localized("panel.symbols.unmounted")
        case let .file(path): path
        case .root, .symbol: ""
        }
    }

    static func title(of group: ProjectSymbolGroup) -> String {
        localized("panel.symbols.kind.\(group.rawValue)")
    }

    private static func containerIcon(_ content: ProjectSymbolNode.Content) -> String {
        switch content {
        case .group: "square.stack.3d.up"
        case .unit: "shippingbox"
        case .crate: "cube"
        case .module: "folder"
        case .unmounted: "questionmark.folder"
        case .file: "doc"
        case .root, .symbol: "circle"
        }
    }

    private static func visibilityIcon(_ visibility: DeclarationVisibility) -> String {
        switch visibility {
        case .public: "circle.fill"
        case .restricted: "circle.lefthalf.filled"
        case .private: "circle"
        }
    }

    private static func visibilityTitle(_ visibility: DeclarationVisibility) -> String {
        switch visibility {
        case .public: localized("panel.symbols.visibility.public")
        case .restricted: localized("panel.symbols.visibility.restricted")
        case .private: localized("panel.symbols.visibility.private")
        }
    }

    private static func languageTag(_ language: LanguageID) -> String {
        switch language {
        case .rust: "rs"
        case .python: "py"
        case .typescript: "ts"
        case .javascript: "js"
        case .go: "go"
        case .swift: "swift"
        }
    }

    // MARK: Rendering

    private func observe() {
        observing {
            _ = model.revision; _ = model.isStale; _ = model.status; _ = model.selectedRow
            _ = model.unavailableReason
            _ = model.organization; _ = model.publicOnly; _ = model.scope; _ = model.enabledGroups
        } changed: { [weak self] in
            self?.observe()
            self?.render()
        }
    }

    func render() {
        guard isViewLoaded else { return }
        organization.selectedSegment = model.organization == .module ? 1 : 0
        filterButton.item(at: 0)?.title = filterTitle
        banner.stringValue = localized("panel.symbols.stale")
        banner.isHidden = !model.isStale
        outlineView.alphaValue = model.isStale ? 0.55 : 1
        switch model.status {
        case .indexing:
            placeholder.stringValue = localized("panel.symbols.indexing")
        case .empty:
            placeholder.stringValue = model.unavailableReason ?? localized("panel.symbols.empty")
        case .ready:
            placeholder.stringValue = localized("panel.symbols.noMatch")
        }
        let summary = model.summary
        placeholder.isHidden = model.status == .ready && model.visibleChildren(of: model.rootNode).count > 0
        let languages = summary.languages.map(\.displayName).joined(separator: localized("panel.symbols.listSeparator"))
        footer.stringValue = model.status == .ready
            ? (summary.filtered
                ? localizedFormat("panel.symbols.footer.filtered", Int64(summary.shown), Int64(summary.total), Int64(summary.files), languages)
                : localizedFormat("panel.symbols.footer", Int64(summary.total), Int64(summary.files), languages))
            : ""
        if renderedRevision != model.revision {
            renderedRevision = model.revision
            reloadTree()
        }
        syncSelection()
    }

    private func reloadTree() {
        isSyncing = true
        defer { isSyncing = false }
        items = [:]
        outlineView.reloadData()
        let roots = model.visibleChildren(of: model.rootNode)
        if !model.filterText.isEmpty {
            // Containers kept for their matches open themselves (B3.1).
            func expandKept(_ node: Int) {
                for child in model.visibleChildren(of: node) {
                    let content = model.node(child)?.content
                    let isSymbol: Bool = if case .symbol = content { true } else { false }
                    guard !model.visibleChildren(of: child).isEmpty, !isSymbol || model.isDimmed(child) else { continue }
                    outlineView.expandItem(item(child))
                    expandKept(child)
                }
            }
            expandKept(model.rootNode)
        } else {
            func restore(_ node: Int) {
                for child in model.visibleChildren(of: node) where model.expandedKeys.contains(model.key(of: child)) {
                    outlineView.expandItem(item(child))
                    restore(child)
                }
            }
            restore(model.rootNode)
            if roots.count == 1 { outlineView.expandItem(item(roots[0])) }
        }
    }

    private func syncSelection() {
        isSyncing = true
        defer { isSyncing = false }
        guard let row = model.selectedRow, let node = model.node(forRow: row), model.isVisible(node) else {
            outlineView.deselectAll(nil)
            return
        }
        let index = outlineView.row(forItem: items[node])
        if index >= 0, outlineView.selectedRow != index {
            outlineView.selectRowIndexes([index], byExtendingSelection: false)
        }
    }

    /// Expands the ancestors of `node`, selects and scrolls to it.
    private func reveal(_ node: Int) {
        isSyncing = true
        defer { isSyncing = false }
        var chain: [Int] = []
        var current = model.node(node)?.parent
        while let index = current, index != model.rootNode {
            chain.append(index)
            current = model.node(index)?.parent
        }
        for ancestor in chain.reversed() {
            outlineView.expandItem(item(ancestor))
            if model.filterText.isEmpty { model.expandedKeys.insert(model.key(of: ancestor)) }
        }
        let row = outlineView.row(forItem: item(node))
        guard row >= 0 else { return }
        outlineView.selectRowIndexes([row], byExtendingSelection: false)
        outlineView.scrollRowToVisible(row)
        view.window?.makeFirstResponder(outlineView)
    }
}

/// Icon, name and a right-aligned `path:line`; a 9pt visibility mark leads.
private final class SymbolCell: NSTableCellView {
    let mark = NSImageView()
    let icon = NSImageView()
    let title = NSTextField.label(truncating: .byTruncatingTail)
    let detail = NSTextField.label(size: 11, truncating: .byTruncatingHead)

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        mark.symbolConfiguration = .init(pointSize: 7, weight: .regular)
        detail.alignment = .right
        title.resists(compression: .defaultHigh, hugging: .defaultLow)
        detail.resists(compression: .defaultLow, hugging: .defaultHigh)
        mark.fix(width: 9)
        icon.fix(width: 14, height: 14)
        place(NSStackView(.horizontal, [mark, icon, title, detail], spacing: 4, alignment: .centerY),
              leading: 2, trailing: 4, centerY: 0)
        textField = title
        imageView = icon
        for view in [mark, icon, title, detail] { view.setAccessibilityElement(false) }
        setAccessibilityElement(true)
        setAccessibilityRole(.cell)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}
