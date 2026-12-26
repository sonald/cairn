import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import CodeInsightReaderUI

@MainActor
/// Owns the file tree and symbol outline: data, selection sync and project
/// placeholders. Their views are two independent panels (`filesController`,
/// `outlineController`); this controller's own view is never shown.
final class SidebarViewController: NSViewController,
    NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuItemValidation
{
    var onOpenFile: ((URL) -> Void)?
    var onOpenFileInSecondary: ((URL) -> Void)?
    var canCompareVersions: (() -> Bool)?
    /// “Open to the Side”: the split reference pane.
    var onOpenFileToSide: ((URL) -> Void)?
    var onOpenFileInNewTab: ((URL) -> Void)?
    var onOpenOutline: ((UInt32) -> Void)?
    /// Opens the project's exclusion rules editor.
    var onEditExclusionRules: (() -> Void)?
    /// Files header: how many paths the project's rules removed.
    private let exclusionButton = NSButton()
    var onChooseProject: (() -> Void)?
    let fileOutlineView = NSOutlineView()
    let symbolOutlineView = NSOutlineView()
    let filesController = NSViewController()
    let outlineController = NSViewController()
    /// Title-bar buttons of each panel (exclusion count, collapse all).
    private(set) var filesAccessories: [NSButton] = []
    private(set) var outlineAccessories: [NSButton] = []
    let fileScrollView = NSScrollView()
    let symbolScrollView = NSScrollView()
    let filePlaceholder = NSStackView()
    let filePlaceholderLabel = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let filePlaceholderButton = NSButton()
    let fileLoadingIndicator = NSProgressIndicator()
    let outlinePlaceholder = NSTextField.label(size: 11, color: .secondaryLabelColor)
    private let outlineModel = OutlinePanelModel()
    private var tree: FileTreeModel?
    private var facetRows: [NSNumber] = []
    private var outlineFile: URL?
    private var collapsedOutlineKeys: [URL: Set<UInt32>] = [:]
    private var isSynchronizingOutlineSelection = false
    private var isSynchronizingFileSelection = false
    private var synchronizedFile: URL?
    private var hasSelectedFile = false
    private var theme = ReaderTheme(settings: ReaderSettings())

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        guard isViewLoaded else { return }
        isSynchronizingFileSelection = true
        isSynchronizingOutlineSelection = true
        defer {
            isSynchronizingFileSelection = false
            isSynchronizingOutlineSelection = false
        }
        fileOutlineView.backgroundColor = theme.chromeColor
        symbolOutlineView.backgroundColor = theme.chromeColor
        for body in [filesController.view, outlineController.view] { body.paint(theme.chromeColor) }
        fileOutlineView.reloadData()
        symbolOutlineView.reloadData()
    }

    /// Panel heights (title bar included) and placeholder centering.
    var selfTestGeometry: (
        filesPaneHeight: CGFloat,
        outlinePaneHeight: CGFloat,
        filePlaceholderHeight: CGFloat,
        filePlaceholderCenterOffset: CGFloat,
        outlinePlaceholderCenterOffset: CGFloat
    ) {
        loadViewIfNeeded()
        filesController.view.superview?.layoutSubtreeIfNeeded()
        outlineController.view.superview?.layoutSubtreeIfNeeded()
        return (
            filesController.view.superview?.frame.height ?? 0,
            outlineController.view.superview?.frame.height ?? 0,
            filePlaceholder.frame.height,
            abs(filePlaceholder.frame.midY - fileScrollView.frame.midY),
            abs(outlinePlaceholder.frame.midY - symbolScrollView.frame.midY)
        )
    }

    override func loadView() {
        fileOutlineView.target = self
        fileOutlineView.doubleAction = #selector(openFileInNewTab(_:))
        symbolOutlineView.act(on: self, #selector(openOutlineRow(_:)))

        let fileMenu = NSMenu(title: localized("main.open.file"))
        fileMenu.items = [
            NSMenuItem(localized("main.open.in.left.reader"), #selector(openFileInLeftReader(_:)), target: self),
            NSMenuItem(localized("main.open.in.new.tab"), #selector(openFileInNewTab(_:)), target: self),
            NSMenuItem(localized("main.open.in.right.reader.compare"), #selector(openFileInRightReader(_:)), target: self),
            NSMenuItem(localized("main.open.to.side"), #selector(openFileToSide(_:)), target: self),
        ]
        fileOutlineView.menu = fileMenu

        filePlaceholderButton.configure(
            title: localized("main.open.project"), size: 11, bordered: false,
            target: self, action: #selector(chooseProject(_:))
        )
        filePlaceholderButton.contentTintColor = .linkColor
        fileLoadingIndicator.style = .spinning
        fileLoadingIndicator.controlSize = .small
        fileLoadingIndicator.isDisplayedWhenStopped = false
        filePlaceholder.orientation = .vertical
        filePlaceholder.alignment = .centerX
        filePlaceholder.spacing = 4
        filePlaceholder.setViews([fileLoadingIndicator, filePlaceholderLabel, filePlaceholderButton], in: .top)
        exclusionButton.configure(
            title: "", symbol: "eye.slash", size: 10.5, bordered: false, small: true,
            target: self, action: #selector(showExcludedPaths(_:))
        )
        exclusionButton.imagePosition = .imageLeading
        exclusionButton.isHidden = true

        filesController.view = pane(fileOutlineView, "File", localized("main.files"), fileScrollView, filePlaceholder)
        outlineController.view = pane(
            symbolOutlineView, "Symbol", localized("main.outline"), symbolScrollView, outlinePlaceholder
        )
        filesAccessories = [exclusionButton, collapseButton(localized("main.files"), tag: 0)]
        outlineAccessories = [collapseButton(localized("main.outline"), tag: 1)]
        addChild(filesController)
        addChild(outlineController)
        view = NSView()
        updateFilePlaceholder(isIndexing: false)
        updateOutlinePlaceholder()
    }

    func display(_ tree: FileTreeModel?) {
        loadViewIfNeeded()
        var expanded: Set<URL> = []
        func remember(_ nodes: [FileTreeNode]) {
            for node in nodes where node.isDirectory {
                if fileOutlineView.isItemExpanded(node) { expanded.insert(node.url) }
                remember(node.children)
            }
        }
        remember(self.tree?.children ?? [])
        let selected = (fileOutlineView.item(atRow: fileOutlineView.selectedRow) as? FileTreeNode)?.url
        if self.tree?.root != tree?.root { synchronizedFile = nil }
        isSynchronizingFileSelection = true
        defer { isSynchronizingFileSelection = false }
        self.tree = tree
        // Rule-excluded and unreadable paths share the one count button.
        let excluded = tree?.ruleExcludedPaths.count ?? 0
        let unreadable = tree?.unreadablePaths.count ?? 0
        exclusionButton.isHidden = excluded == 0 && unreadable == 0
        exclusionButton.title = [excluded, unreadable].filter { $0 > 0 }.map(String.init)
            .joined(separator: " · ")
        let help = [
            excluded > 0 ? localizedFormat("main.rules.excluded", Int64(excluded)) : nil,
            unreadable > 0 ? localizedFormat("main.unreadable.files", Int64(unreadable)) : nil,
        ].compactMap { $0 }.joined(separator: "\n")
        exclusionButton.toolTip = help
        exclusionButton.setAccessibilityLabel(help)
        fileOutlineView.reloadData()
        func restore(_ nodes: [FileTreeNode]) {
            for node in nodes where node.isDirectory {
                if expanded.contains(node.url) { fileOutlineView.expandItem(node) }
                restore(node.children)
            }
        }
        restore(tree?.children ?? [])
        if let selected, let node = tree?.selectionPath(for: selected)?.last {
            let row = fileOutlineView.row(forItem: node)
            if row >= 0 { fileOutlineView.selectRowIndexes([row], byExtendingSelection: false) }
        }
    }

    /// Lists what the rules removed and what could not be read; editing
    /// happens in the rules sheet.
    @objc private func showExcludedPaths(_ sender: NSButton) {
        var views: [NSView] = []
        func section(_ titleText: String, _ paths: [String]) {
            guard !paths.isEmpty else { return }
            let title = NSTextField.label(titleText, size: 12, weight: .semibold)
            let list = NSTextField(wrappingLabelWithString: paths.prefix(50).joined(separator: "\n")
                + (paths.count > 50 ? "\n" + localizedFormat("main.rules.more", Int64(paths.count - 50)) : ""))
            list.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            list.textColor = theme.chromeSecondaryColor
            list.isSelectable = true
            views += [title, list]
        }
        let excluded = tree?.ruleExcludedPaths ?? []
        let unreadable = tree?.unreadablePaths ?? []
        section(localizedFormat("main.rules.excluded", Int64(excluded.count)), excluded)
        section(localizedFormat("main.unreadable.files", Int64(unreadable.count)), unreadable)
        let edit = NSButton(title: localized("main.rules.edit"), target: self, action: #selector(editRulesFromPopover(_:)))
        edit.bezelStyle = .rounded
        let stack = NSStackView(
            .vertical, views + [edit], spacing: 8, alignment: .leading,
            insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        )
        stack.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
        let popover = NSPopover(stack)
        exclusionPopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private var exclusionPopover: NSPopover?

    @objc private func editRulesFromPopover(_ sender: Any?) {
        exclusionPopover?.close()
        onEditExclusionRules?()
    }

    func setProjectState(_ state: ProjectState) {
        loadViewIfNeeded()
        updateFilePlaceholder(isIndexing: if case .indexing = state { true } else { false })
    }

    func setSelectedFile(_ file: URL?) {
        loadViewIfNeeded()
        hasSelectedFile = file != nil
        if file == nil, !facetRows.isEmpty {
            outlineModel.setDocument([])
            facetRows = []
            symbolOutlineView.reloadData()
        }
        updateOutlinePlaceholder()
    }

    @discardableResult
    func synchronizeFileSelection(to file: URL?, reveal: Bool = false) -> Bool {
        loadViewIfNeeded()
        let file = file?.standardizedFileURL
        guard reveal || file != synchronizedFile else { return true }
        isSynchronizingFileSelection = true
        defer { isSynchronizingFileSelection = false }
        if tree?.selectionPath(for: file)?.last == nil {
            fileOutlineView.deselectAll(nil)
        } else if let row = expandedRow(of: file) {
            if fileOutlineView.selectedRow != row {
                fileOutlineView.selectRowIndexes([row], byExtendingSelection: false)
            }
            fileOutlineView.scrollRowToVisible(row)
        } else {
            fileOutlineView.deselectAll(nil)
            return false
        }
        if !reveal { synchronizedFile = file }
        return true
    }

    func selectFile(_ file: URL) -> Bool {
        loadViewIfNeeded()
        guard let row = expandedRow(of: file) else { return false }
        fileOutlineView.selectRowIndexes([row], byExtendingSelection: false)
        return true
    }

    /// The file's row, with its folders expanded.
    private func expandedRow(of file: URL?) -> Int? {
        guard let path = tree?.selectionPath(for: file), let node = path.last else { return nil }
        for parent in path.dropLast() { fileOutlineView.expandItem(parent) }
        let row = fileOutlineView.row(forItem: node)
        return row >= 0 ? row : nil
    }

    func revealPath(_ url: URL) {
        loadViewIfNeeded()
        if url.standardizedFileURL == tree?.root.standardizedFileURL {
            fileOutlineView.deselectAll(nil)
            fileOutlineView.scroll(.zero)
        } else {
            _ = synchronizeFileSelection(to: url, reveal: true)
            if let node = tree?.selectionPath(for: url)?.last, node.isDirectory {
                fileOutlineView.expandItem(node)
            }
        }
        fileOutlineView.window?.makeFirstResponder(fileOutlineView)
    }

    var selectedFile: URL? {
        loadViewIfNeeded()
        return file(atRow: fileOutlineView.selectedRow)
    }

    func setOutline(_ nodes: [OutlineNode], file: URL? = nil) {
        loadViewIfNeeded()
        if let previous = outlineFile, !outlineModel.nodes.isEmpty {
            collapsedOutlineKeys[previous] = Set(outlineModel.nodes.indices.compactMap { index in
                !outlineModel.childIndices[index].isEmpty
                    && !symbolOutlineView.isItemExpanded(facetRows[index])
                    ? outlineModel.nodes[index].key : nil
            })
        }
        outlineFile = file
        outlineModel.setDocument(nodes)
        facetRows = outlineModel.nodes.indices.map { NSNumber(value: $0) }
        isSynchronizingOutlineSelection = true
        symbolOutlineView.reloadData()
        symbolOutlineView.expandItem(nil, expandChildren: true)
        if let file, let collapsed = collapsedOutlineKeys[file] {
            for index in outlineModel.nodes.indices
            where collapsed.contains(outlineModel.nodes[index].key) {
                symbolOutlineView.collapseItem(facetRows[index])
            }
        }
        symbolOutlineView.deselectAll(nil)
        isSynchronizingOutlineSelection = false
        updateOutlinePlaceholder()
    }

    func highlightOutline(at byteOffset: UInt32) {
        isSynchronizingOutlineSelection = true
        defer { isSynchronizingOutlineSelection = false }
        let index = outlineModel.highlight(at: byteOffset)
        guard let index else {
            symbolOutlineView.deselectAll(nil)
            return
        }
        var visibleIndex = index
        while symbolOutlineView.row(forItem: facetRows[visibleIndex]) < 0,
              let parent = outlineModel.parentIndices[visibleIndex] {
            visibleIndex = parent
        }
        let row = symbolOutlineView.row(forItem: facetRows[visibleIndex])
        guard row >= 0, symbolOutlineView.selectedRow != row else { return }
        symbolOutlineView.selectRowIndexes([row], byExtendingSelection: false)
        let rowRect = symbolOutlineView.rect(ofRow: row)
        if !symbolScrollView.contentView.documentVisibleRect.contains(rowRect) {
            symbolOutlineView.scrollRowToVisible(row)
        }
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        numberOfChildrenOfItem item: Any?
    ) -> Int {
        if outlineView === symbolOutlineView {
            return (item as? NSNumber).map { outlineModel.childIndices[$0.intValue].count }
                ?? outlineModel.rootIndices.count
        }
        return (item as? FileTreeNode)?.children.count ?? tree?.children.count ?? 0
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        child index: Int,
        ofItem item: Any?
    ) -> Any {
        if outlineView === symbolOutlineView {
            let indices = (item as? NSNumber).map { outlineModel.childIndices[$0.intValue] }
                ?? outlineModel.rootIndices
            return facetRows[indices[index]]
        }
        return (item as? FileTreeNode)?.children[index] ?? tree!.children[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        if outlineView === symbolOutlineView {
            return (item as? NSNumber).map { !outlineModel.childIndices[$0.intValue].isEmpty } ?? false
        }
        return (item as? FileTreeNode)?.isDirectory == true
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        heightOfRowByItem item: Any
    ) -> CGFloat {
        22
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        viewFor tableColumn: NSTableColumn?,
        item: Any
    ) -> NSView? {
        if outlineView === symbolOutlineView {
            guard let number = item as? NSNumber,
                  outlineModel.nodes.indices.contains(number.intValue)
            else { return nil }
            return outlineCell(for: outlineModel.nodes[number.intValue])
        }
        guard let node = item as? FileTreeNode else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("FileTreeCell")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? NSTableCellView ?? {
            let cell = NSTableCellView()
            cell.identifier = identifier
            let image = NSImageView()
            let label = NSTextField.label(size: 12, truncating: .byTruncatingTail)
            cell.imageView = image
            cell.textField = label
            cell.place(image, leading: 2, centerY: 0, width: 16, height: 16)
            cell.place(label, leading: 23, trailing: 4, centerY: 0)
            return cell
        }()
        cell.textField?.stringValue = node.name
        cell.textField?.textColor = theme.foregroundColor
        cell.imageView?.image = fileIcon(for: node)
        cell.imageView?.contentTintColor = fileIconColor(for: node)
        cell.toolTip = node.url.path
        return cell
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        rowViewForItem item: Any
    ) -> NSTableRowView? {
        outlineView.themedRow(theme.chromeSelectionColor)
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let outlineView = notification.object as? NSOutlineView else { return }
        if outlineView === symbolOutlineView {
            if let event = NSApp.currentEvent,
               event.type == .leftMouseDown || event.type == .leftMouseUp { return }
            guard !isSynchronizingOutlineSelection,
                  outlineView.selectedRow >= 0,
                  let row = outlineView.item(atRow: outlineView.selectedRow) as? NSNumber,
                  let offset = outlineModel.open(row.intValue)
            else { return }
            onOpenOutline?(offset)
        } else {
            guard !isSynchronizingFileSelection else { return }
            selectedFile.map { onOpenFile?($0) }
        }
    }

    @objc private func openOutlineRow(_ sender: NSOutlineView) {
        let index = sender.clickedRow >= 0 ? sender.clickedRow : sender.selectedRow
        guard index >= 0,
              let row = sender.item(atRow: index) as? NSNumber,
              let offset = outlineModel.open(row.intValue)
        else { return }
        onOpenOutline?(offset)
    }

    @objc private func openFileInLeftReader(_ sender: Any?) {
        contextMenuFile().map { onOpenFile?($0) }
    }

    @objc private func openFileToSide(_ sender: Any?) {
        contextMenuFile().map { onOpenFileToSide?($0) }
    }

    @objc private func openFileInRightReader(_ sender: Any?) {
        contextMenuFile().map { onOpenFileInSecondary?($0) }
    }

    @objc func openFileInNewTab(_ sender: Any?) {
        contextMenuFile().map { onOpenFileInNewTab?($0) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(openFileInRightReader(_:)) || canCompareVersions?() != false
    }

    private func contextMenuFile() -> URL? {
        file(atRow: fileOutlineView.clickedRow >= 0 ? fileOutlineView.clickedRow : fileOutlineView.selectedRow)
    }

    private func file(atRow row: Int) -> URL? {
        guard row >= 0, let node = fileOutlineView.item(atRow: row) as? FileTreeNode, !node.isDirectory else { return nil }
        return node.url
    }

    /// A panel's body: its list, with a placeholder over it.
    private func pane(
        _ outlineView: NSOutlineView, _ column: String, _ title: String, _ scrollView: NSScrollView, _ placeholder: NSView
    ) -> NSView {
        outlineView.makeList(column, label: title, owner: self)
        outlineView.backgroundColor = .clear
        outlineView.indentationPerLevel = 13
        outlineView.rowHeight = 22
        scrollView.show(outlineView, autohides: true)
        scrollView.scrollerStyle = .overlay
        let body = NSView()
        body.paint(theme.chromeColor)
        body.fill(with: scrollView)
        body.place(placeholder, centerX: 0, centerY: 0)
        NSLayoutConstraint.activate([
            placeholder.leadingAnchor.constraint(greaterThanOrEqualTo: body.leadingAnchor, constant: 8),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -8),
        ])
        return body
    }

    private func collapseButton(_ title: String, tag: Int) -> NSButton {
        let button = NSButton()
        button.configure(
            title: "", symbol: "chevron.up.chevron.down", help: localizedFormat("main.collapse.all", title.lowercased()),
            bordered: false, small: true, target: self, action: #selector(collapseSidebarTree(_:))
        )
        button.tag = tag
        return button
    }

    private func updateFilePlaceholder(isIndexing: Bool) {
        let showsPlaceholder = isIndexing || tree == nil
        filePlaceholder.isHidden = !showsPlaceholder
        fileScrollView.isHidden = showsPlaceholder
        filePlaceholderLabel.stringValue = isIndexing
            ? localized("main.loading.files") : localized("main.no.project.open")
        filePlaceholderButton.isHidden = isIndexing
        fileLoadingIndicator.isHidden = !isIndexing
        if isIndexing { fileLoadingIndicator.startAnimation(nil) } else { fileLoadingIndicator.stopAnimation(nil) }
    }

    private func updateOutlinePlaceholder() {
        outlinePlaceholder.stringValue = hasSelectedFile
            ? localized("main.no.symbols.in.this.file")
            : localized("main.no.file.open")
        let showsPlaceholder = !hasSelectedFile || facetRows.isEmpty
        outlinePlaceholder.isHidden = !showsPlaceholder
        symbolScrollView.isHidden = showsPlaceholder
    }

    @objc private func chooseProject(_ sender: Any?) {
        onChooseProject?()
    }

    @objc private func collapseSidebarTree(_ sender: NSButton) {
        let outline = sender.tag == 0 ? fileOutlineView : symbolOutlineView
        outline.collapseItem(nil, collapseChildren: true)
        outline.window?.makeFirstResponder(outline)
    }

    private func outlineCell(for node: OutlineNode) -> NSView {
        let identifier = NSUserInterfaceItemIdentifier("OutlineFacetCell")
        let cell = symbolOutlineView.makeView(withIdentifier: identifier, owner: self) as? NSStackView ?? {
            let image = NSImageView()
            image.fix(width: 14, height: 14)
            let label = NSTextField.label(size: 12, truncating: .byTruncatingTail)
            label.resists(compression: .defaultHigh)
            let detail = NSTextField.label(size: 11, truncating: .byTruncatingTail)
            detail.resists(compression: .defaultLow, hugging: .defaultLow)
            let cell = NSStackView(
                .horizontal, [image, label, detail], spacing: 4, alignment: .centerY,
                insets: NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 4)
            )
            cell.identifier = identifier
            for part in cell.arrangedSubviews { part.setAccessibilityElement(false) }
            cell.setAccessibilityElement(true)
            cell.setAccessibilityChildren([])
            return cell
        }()
        let image = cell.arrangedSubviews[0] as! NSImageView
        let label = cell.arrangedSubviews[1] as! NSTextField
        let detail = cell.arrangedSubviews[2] as! NSTextField
        image.contentTintColor = Self.symbolColor(for: node.kind, theme: theme)
        label.textColor = theme.foregroundColor
        image.image = NSImage(symbol: Self.symbolName(for: node.kind))
        label.stringValue = node.title
        detail.stringValue = node.detail
        detail.textColor = theme.chromeSecondaryColor
        detail.isHidden = node.detail.isEmpty
        let kind = switch node.kind {
        case .fn: localized("main.function")
        case .method: localized("main.method")
        case .struct: localized("main.struct")
        case .class: localized("main.class")
        case .enum: localized("main.enum")
        case .trait: localized("main.trait")
        case .impl: localized("main.implementation")
        case .mod: localized("main.module")
        case .const: localized("main.constant")
        case .static: localized("main.static")
        case .typeAlias: localized("main.type.alias")
        case .field: localized("main.field")
        case .enumMember: localized("main.enum.case")
        case .macro: localized("main.macro")
        case .variable: localized("main.variable")
        }
        cell.toolTip = [kind, node.title, node.detail].filter { !$0.isEmpty }.joined(separator: " ")
        cell.setAccessibilityLabel("\(kind) \(node.title)")
        cell.setAccessibilityValue(node.detail)
        return cell
    }

    static func symbolName(for kind: OutlineKind) -> String {
        switch kind {
        case .fn: "function"
        case .method: "m.square"
        case .struct, .class: "shippingbox"
        case .enum: "list.bullet"
        case .trait: "point.3.connected.trianglepath.dotted"
        case .impl: "hammer"
        case .mod: "folder"
        case .const: "c.square"
        case .static: "s.square"
        case .typeAlias: "t.square"
        case .field: "shippingbox"
        case .enumMember: "list.bullet.indent"
        case .macro: "number.square"
        case .variable: "v.square"
        }
    }

    static func symbolColor(for kind: OutlineKind, theme: ReaderTheme) -> NSColor {
        switch kind {
        case .struct, .class, .trait, .typeAlias: theme.color(for: .typeName)
        case .enum, .enumMember, .const, .static, .variable: theme.color(for: .number)
        case .macro: theme.color(for: .macro)
        case .fn, .method: theme.color(for: .functionName)
        case .field, .impl, .mod: theme.chromeSecondaryColor
        }
    }

    private func fileIcon(for node: FileTreeNode) -> NSImage? {
        let symbol = if node.isDirectory {
            "folder"
        } else if LanguageMode.classify(path: node.url.path) != nil {
            "curlybraces"
        } else {
            switch node.url.pathExtension.lowercased() {
            case "json", "toml", "yaml", "yml", "lock": "slider.horizontal.3"
            case "md", "txt", "rst", "ipynb": "doc.text"
            case "png", "jpg", "jpeg", "svg": "photo"
            case "swift": "swift"
            default: "doc"
            }
        }
        return NSImage(symbol: symbol, node.isDirectory ? localized("main.folder") : localized("main.file"))
    }

    private func fileIconColor(for node: FileTreeNode) -> NSColor {
        guard !node.isDirectory else { return theme.chromeSecondaryColor }
        return switch LanguageMode.classify(path: node.url.path)?.language {
        case .rust: theme.color(for: .string)
        case .python: theme.color(for: .number)
        case .typescript: theme.color(for: .functionName)
        case .go, .swift: theme.color(for: .typeName)
        default: theme.chromeSecondaryColor
        }
    }
}
