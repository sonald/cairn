import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightExact
import CodeInsightReaderCore
import Observation

@MainActor
final class RelationWindowController: NSViewController,
    NSOutlineViewDataSource, NSOutlineViewDelegate, NSSplitViewDelegate
{
    typealias Node = RelationTreeModel.Node
    typealias Source = (
        contentID: ContentID,
        bytes: [UInt8],
        sourceKind: ReadingSetExcerpt.SourceKind,
        revision: String?
    )

    private enum InspectorMode {
        case live(Node)
        /// Goes away with the tree of its `generation`.
        case frozen(
            ReadingSetExcerpt.FrozenInspectorDisplay, generation: UInt64,
            onOpenFormerCandidate: (() -> Void)?
        )
    }

    private static let directions: [(direction: RelationTreeModel.Direction, title: String, empty: String)] = [
        (.callers, localized("relation.callers"), localized("relation.empty.callers")),
        (.calls, localized("relation.calls"), localized("relation.empty.calls")),
        (.implementations, localized("relation.implements"), localized("relation.empty.implementations")),
        (.references, localized("relation.references"), localized("relation.empty.references")),
    ]

    var onOpen: ((Node) -> Void)?
    var onTreeChange: (() -> Void)?
    var onOpenReadingSet: ((String, [ReadingSetExcerpt], [String]) -> Void)?

    private let model: RelationTreeModel
    let directionControl = NSSegmentedControl(
        labels: RelationWindowController.directions.map { $0.title }, trackingMode: .selectOne, target: nil, action: nil)
    let outlineView = RelationOutlineView()
    let scrollView = NSScrollView()
    private let headerSurface = NSView()
    private let contentSplit = NSSplitView()
    let listPane = NSView()
    let inspectorView = ResolutionInspectorView()
    let inspectButton = NSButton()
    let readingSetButton = NSButton()
    private let pathButton = NSButton()
    private weak var pinnedNode: Node?
    let placeholderLabel = NSTextField.label(size: 12, color: .secondaryLabelColor, truncating: .byWordWrapping)
    private var currentTarget: ReferenceTarget?
    private var currentDocument: ReaderDocument?
    private var theme = ReaderTheme(settings: ReaderSettings())
    private var inspectorMode: InspectorMode?
    private var inspectorReplacesList = false
    private var inspectorSplitFraction: CGFloat = 0.5
    private var adjustingInspectorSplit = false
    private let verificationReadiness: () -> ExactCoordinator.Readiness
    private let capturedSource: (String) -> Source?
    private let languageMode: (String) -> LanguageMode?

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        guard isViewLoaded else { return }
        applyColors()
        inspectorView.apply(theme: theme)
        for row in 0..<outlineView.numberOfRows {
            (outlineView.rowView(atRow: row, makeIfNecessary: false)
                as? ThemedRowView)?.selectionColor = theme.chromeSelectionColor
            guard let node = node(at: row) else { continue }
            (outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? RelationCellView)?
                .display(node, theme: theme)
        }
        view.needsDisplay = true
    }

    private func applyColors() {
        view.paint(theme.chromeColor)
        headerSurface.paint(theme.chromeHeaderColor)
        listPane.paint(theme.chromeColor)
        contentSplit.paint(theme.chromeDividerColor)
        directionControl.selectedSegmentBezelColor = theme.accentColor
        outlineView.backgroundColor = theme.chromeColor
    }

    // MARK: Self-test read points

    private(set) var layoutPassCount = 0
    private(set) var openSelectionCount = 0
    private(set) var wholeTreeReloadCount = 0
    private(set) var nodeReloadCount = 0
    var isInspectorFrozen: Bool { if case .frozen = inspectorMode { true } else { false } }
    var isInspectorShown: Bool { !inspectorView.isHidden && !inspectorView.frame.isEmpty }
    var selfTestVisibleRect: NSRect { scrollView.contentView.documentVisibleRect }
    var selfTestSelectedEdgeTitle: String? { selectedEdge?.title }

    /// The References group, or the possible matches that stand in for it.
    var selfTestReferenceGroup: Node? {
        nodes.first { $0.kind == .group && $0.title.hasPrefix(Self.directions[3].title) } ?? group(.possible)
    }

    var selfTestReferenceGroupFrame: NSRect {
        let frame = rowFrame(of: selfTestReferenceGroup)
        return frame == .zero ? rowFrame(of: selfTestEdges(inGroup: "References").first) : frame
    }

    /// Screen frames of the direction segments, as assistive tools see them.
    var selfTestSegmentFrames: [NSRect] {
        (directionControl.cell?.accessibilityChildren() ?? []).compactMap {
            ($0 as AnyObject).accessibilityFrame?()
        }
    }

    /// The row at `frame` is on screen over its whole height.
    func selfTestShows(_ frame: NSRect) -> Bool {
        let visible = selfTestVisibleRect.intersection(frame)
        return !scrollView.isHidden && !frame.isEmpty && visible.width > 0
            && visible.height >= frame.height - 0.5
    }

    func selfTestCell(for node: Node?) -> RelationCellView? {
        let row = node.map(outlineView.row(forItem:)) ?? -1
        guard row >= 0 else { return nil }
        return outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? RelationCellView
    }

    func selfTestCell(titled title: String) -> RelationCellView? {
        selfTestCell(for: selfTestEdges().first { $0.title == title })
    }

    /// The edges on screen in the group with this title, or of this
    /// certainty where the tree has no such group; "" is all of them.
    func selfTestEdges(inGroup title: String = "") -> [Node] {
        if !title.isEmpty, let group = nodes.first(where: { $0.kind == .group && $0.title.hasPrefix(title) }) {
            return (group.children ?? []).filter { $0.kind == .edge && outlineView.row(forItem: $0) >= 0 }
        }
        func members(of group: Node?) -> Set<ObjectIdentifier> {
            Set((group?.children ?? []).map(ObjectIdentifier.init))
        }
        let direct = members(of: model.root), possible = members(of: group(.possible))
        return nodes.filter { node in
            guard node.kind == .edge else { return false }
            return switch title {
            case "Exact": node.certainty == .exact
            case "Strong":
                node.certainty != .exact && node.certainty != .unresolved && direct.contains(ObjectIdentifier(node))
            case "References", Self.directions[3].title: model.direction == .references
            case "Possible", "Probable": possible.contains(ObjectIdentifier(node))
            default: true
            }
        }
    }

    func selfTestVisibleEdgeTitles(inGroup title: String) -> [String] {
        selfTestEdges(inGroup: title).map(\.title)
    }

    func selfTestVisibleEdgeFrames(inGroup title: String) -> [NSRect] {
        selfTestEdges(inGroup: title).map(rowFrame(of:))
    }

    func selfTestVisibleText() -> [String] {
        nodes.map { [$0.title, $0.subtitle, $0.badge].compactMap { $0 }.joined(separator: " ") }
    }

    func selfTestSelectEdge(titled title: String) -> Bool {
        guard let node = selfTestEdges().first(where: { $0.title == title }) else { return false }
        return selfTestSelect(node)
    }

    func selfTestSelect(_ node: Node) -> Bool {
        guard select(node) else { return false }
        selectSelection(nil)
        return true
    }

    func selfTestDeselect() {
        outlineView.deselectAll(nil)
        selectSelection(nil)
    }

    func selfTestExpandPossibleMatches() -> Bool {
        guard let group = group(.possible) else { return false }
        outlineView.expandItem(group)
        return outlineView.isItemExpanded(group)
    }

    func selfTestScrollPossibleMatchToVisible(at index: Int) -> Bool {
        guard let children = group(.possible)?.children, children.indices.contains(index),
              outlineView.row(forItem: children[index]) >= 0
        else { return false }
        outlineView.scrollRowToVisible(outlineView.row(forItem: children[index]))
        validateVisiblePossibleRows()
        return rowFrame(of: children[index]).intersects(selfTestVisibleRect)
    }

    func selfTestClickBadge(titled title: String) -> Bool {
        selfTestCell(titled: title)?.badge.onClick?() != nil
    }

    func selfTestPressKey(_ keyCode: UInt16, _ characters: String = "", _ modifiers: NSEvent.ModifierFlags = []) -> Bool {
        let typed = switch keyCode {
        case 125: String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case 126: String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case 36, 76: "\r"
        default: characters
        }
        guard let event = NSEvent.selfTestKeyDown(typed, code: keyCode, modifiers: modifiers, in: view.window)
        else { return false }
        view.window?.makeFirstResponder(outlineView)
        outlineView.keyDown(with: event)
        return true
    }

    func selfTestChangeDirection(_ direction: RelationTreeModel.Direction) {
        directionControl.selectedSegment = segment(for: direction)
        directionChanged(directionControl)
    }

    // MARK: Nodes and rows

    private var nodes: [Node] { (0..<outlineView.numberOfRows).compactMap(node(at:)) }
    private var selectedNode: Node? { node(at: outlineView.selectedRow) }
    private var selectedEdge: Node? { selectedNode.flatMap { $0.kind == .edge ? $0 : nil } }

    private func node(at row: Int) -> Node? { row < 0 ? nil : outlineView.item(atRow: row) as? Node }

    func group(_ kind: Node.CandidateGroup) -> Node? {
        model.root?.children?.first { $0.kind == .group && $0.candidateGroup == kind }
    }

    /// Zero for a node without a row.
    func rowFrame(of node: Node?) -> NSRect {
        let row = node.map(outlineView.row(forItem:)) ?? -1
        return row >= 0 ? outlineView.rect(ofRow: row) : .zero
    }

    /// False for a node without a row.
    @discardableResult
    private func select(_ node: Node) -> Bool {
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return false }
        outlineView.selectRowIndexes([row], byExtendingSelection: false)
        return true
    }

    private func segment(for direction: RelationTreeModel.Direction) -> Int {
        Self.directions.firstIndex { $0.direction == direction } ?? 0
    }

    // MARK: Set-up

    init(
        model: RelationTreeModel,
        verificationReadiness: @escaping () -> ExactCoordinator.Readiness = { .off("no project") },
        capturedSource: @escaping (String) -> Source? = { _ in nil },
        languageMode: @escaping (String) -> LanguageMode?
    ) {
        self.model = model
        self.verificationReadiness = verificationReadiness
        self.capturedSource = capturedSource
        self.languageMode = languageMode
        super.init(nibName: nil, bundle: nil)
        model.onNodeChange = { [weak self] node in
            guard let self else { return }
            reloadNode(node)
            updateDirectionCount()
            onTreeChange?()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = NSView()
        directionControl.selectedSegment = segment(for: model.direction)
        directionControl.act(on: self, #selector(directionChanged(_:)))
        directionControl.font = .systemFont(ofSize: 12)

        outlineView.makeList("Relation", label: localized("relation.title"), owner: self)
        outlineView.act(on: self, #selector(selectSelection(_:)))
        outlineView.doubleAction = #selector(openSelection(_:))
        outlineView.openSelection = { [weak self] in self?.openSelection(nil) }
        outlineView.inspectSelection = { [weak self] in self?.inspectSelection(nil) }
        outlineView.selectionChanged = { [weak self] in self?.selectSelection(nil) }
        outlineView.indentationPerLevel = 12
        scrollView.show(outlineView, autohides: true)
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(visibleBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView
        )
        placeholderLabel.alignment = .center
        placeholderLabel.maximumNumberOfLines = 0

        pathButton.configure(symbol: "pin", help: localized("relation.pin"), bezel: .accessoryBarAction,
                             target: self, action: #selector(togglePath))
        readingSetButton.configure(
            title: localized("relation.freeze"), symbol: "text.badge.plus", label: localized("relation.freeze.title"),
            help: localized("relation.freeze.help"), size: 12, weight: .semibold, bezel: .accessoryBarAction,
            target: self, action: #selector(openAsReadingSet(_:)))
        inspectButton.configure(
            title: localized("relation.inspector"), symbol: "info.circle", label: localized("relation.inspector.show"),
            help: localized("relation.inspector.shortcut"), size: 12, weight: .semibold, bezel: .accessoryBarAction,
            target: self, action: #selector(inspectSelection(_:)))
        readingSetButton.isEnabled = false
        inspectButton.isEnabled = false

        contentSplit.isVertical = true
        contentSplit.dividerStyle = .thin
        contentSplit.delegate = self
        contentSplit.arrangesAllSubviews = false
        contentSplit.setAccessibilityLabel(localized("relation.split"))
        contentSplit.toolTip = localized("relation.split.hint")
        contentSplit.addArrangedSubview(listPane)
        contentSplit.addSubview(inspectorView)
        inspectorView.isHidden = true
        inspectorView.onClose = { [weak self] in self?.hideInspector() }
        inspectorView.onOpenFormerCandidate = { [weak self] in self?.openInspectedFormerCandidate() }

        view.place(headerSurface, top: 0, sides: 0)
        view.place(contentSplit, below: headerSurface, top: 6, sides: 0, bottom: 0)
        headerSurface.place(directionControl, top: 8, sides: 8)
        headerSurface.place(inspectButton, below: directionControl, top: 6, trailing: 8, bottom: 8, height: 22)
        headerSurface.place(readingSetButton, below: directionControl, top: 6, height: 22)
        headerSurface.place(pathButton)
        listPane.fill(with: scrollView)
        listPane.place(placeholderLabel, centerX: 0, centerY: 0)
        NSLayoutConstraint.activate([
            pathButton.trailingAnchor.constraint(equalTo: readingSetButton.leadingAnchor, constant: -4),
            pathButton.centerYAnchor.constraint(equalTo: readingSetButton.centerYAnchor),
            readingSetButton.trailingAnchor.constraint(equalTo: inspectButton.leadingAnchor, constant: -6),
            readingSetButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 104),
            inspectButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 82),
            placeholderLabel.leadingAnchor.constraint(greaterThanOrEqualTo: listPane.leadingAnchor, constant: 16),
            placeholderLabel.trailingAnchor.constraint(lessThanOrEqualTo: listPane.trailingAnchor, constant: -16),
        ])
        applyColors()
        render()
        observe()
    }

    /// Result count of the direction on screen; other directions are not
    /// queried, so they keep their plain titles rather than a guessed number.
    private func updateDirectionCount() {
        let active = segment(for: model.direction)
        let count = model.root.map(Self.edgeCount(under:)) ?? 0
        for (index, entry) in Self.directions.enumerated() {
            let label = index == active && count > 0
                ? "\(entry.title) \(count > 99 ? "99+" : String(count))" : entry.title
            if directionControl.label(forSegment: index) != label {
                directionControl.setLabel(label, forSegment: index)
            }
        }
    }

    private static func edgeCount(under node: Node) -> Int {
        (node.children ?? []).reduce(0) { total, child in
            total + (child.kind == .edge ? 1 : 0) + (child.kind == .group ? edgeCount(under: child) : 0)
        }
    }

    // MARK: List and inspector side by side

    override func viewDidLayout() {
        super.viewDidLayout()
        layoutPassCount += 1
        fitOutlineWidthToVisibleRect()
        updateInspectorLayoutMode()
    }

    /// §3.1: the list and the inspector sit side by side only when the
    /// right area fits list ≥280pt, inspector ≥300pt, and the divider;
    /// otherwise the inspector replaces the list and Close brings the list
    /// back with its selection and scroll position. Hysteresis keeps width
    /// crossings from oscillating.
    private func updateInspectorLayoutMode() {
        inspectorReplacesList = !inspectorView.isHidden
            && contentSplit.bounds.width < (inspectorReplacesList ? 628 : 604)
        listPane.isHidden = inspectorReplacesList
        let visiblePanes: [NSView] = [listPane, inspectorView].filter { !$0.isHidden }
        guard contentSplit.arrangedSubviews != visiblePanes else { return }
        adjustingInspectorSplit = true
        contentSplit.arrangedSubviews.forEach(contentSplit.removeArrangedSubview)
        visiblePanes.forEach(contentSplit.addArrangedSubview)
        layoutInspectorPanes()
        adjustingInspectorSplit = false
    }

    private func layoutInspectorPanes() {
        let wasAdjusting = adjustingInspectorSplit
        adjustingInspectorSplit = true
        contentSplit.adjustSubviews()
        if contentSplit.arrangedSubviews.count == 2 {
            let available = contentSplit.bounds.width - contentSplit.dividerThickness
            contentSplit.setPosition(clampedDivider(available * inspectorSplitFraction), ofDividerAt: 0)
        }
        adjustingInspectorSplit = wasAdjusting
        fitOutlineWidthToVisibleRect()
    }

    private func clampedDivider(_ position: CGFloat) -> CGFloat {
        min(max(position, 280), contentSplit.bounds.width - contentSplit.dividerThickness - 300)
    }

    func splitView(_ splitView: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
        guard !adjustingInspectorSplit else { return }
        updateInspectorLayoutMode()
        layoutInspectorPanes()
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        fitOutlineWidthToVisibleRect()
    }

    func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        let available = splitView.bounds.width - splitView.dividerThickness
        let position = clampedDivider(proposedPosition)
        if !adjustingInspectorSplit, available > 0 {
            inspectorSplitFraction = position / available
        }
        return position
    }

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimum: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        max(proposedMinimum, 280)
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximum: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        min(proposedMaximum, splitView.bounds.width - splitView.dividerThickness - 300)
    }

    // MARK: Tree

    func setRoot(
        target: ReferenceTarget,
        direction: RelationTreeModel.Direction,
        document: ReaderDocument? = nil
    ) {
        loadViewIfNeeded()
        currentTarget = target
        currentDocument = document
        directionControl.selectedSegment = segment(for: direction)
        let loadTask = model.setRoot(target: target, direction: direction, document: document)
        if model.root == nil {
            currentTarget = nil
            currentDocument = nil
        }
        reloadWholeTree()
        onTreeChange?()

        guard let root = model.root else { return }
        outlineView.expandItem(root)
        let generation = model.generation
        Task { [weak self, weak root] in
            if let loadTask { await loadTask.value }
            guard let self, let root, model.generation == generation, model.root === root else { return }
            reloadNode(root)
            onTreeChange?()
        }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? Node else { return model.root == nil ? 0 : 1 }
        return node.children?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Node)?.children![index] ?? model.root!
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? Node else { return false }
        return node.isExpandable || node.children?.isEmpty == false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("RelationCell")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self)
            as? RelationCellView ?? RelationCellView()
        cell.identifier = identifier
        cell.badge.onClick = { [weak self, weak node] in
            if let node { self?.inspectBadge(for: node) }
        }
        cell.display(node, theme: theme)
        return cell
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        outlineView.themedRow(theme.chromeSelectionColor)
    }

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        switch (item as? Node)?.kind {
        case .edge, .root: 44
        default: 22
        }
    }

    /// The first press pins the selected edge; the next one goes back to it,
    /// or lets go of it when it is already selected or gone.
    @objc private func togglePath() {
        if let pinnedNode {
            let path = Array(sequence(first: pinnedNode, next: \.parent))
            if path.last === model.root, selectedNode !== pinnedNode {
                for node in path.dropFirst().reversed() { outlineView.expandItem(node) }
                if select(pinnedNode) {
                    outlineView.scrollRowToVisible(outlineView.selectedRow)
                    return
                }
            }
            clearPin()
        } else if let node = selectedEdge {
            pinnedNode = node
            let names = sequence(first: node, next: \.parent).filter { $0.kind != .group }.map(\.title)
            pathButton.configure(
                symbol: "pin.fill", label: localized("relation.returnPath"),
                help: localized("relation.returnPath") + "\n" + names.reversed().joined(separator: " → "))
        }
    }

    private func clearPin() {
        pinnedNode = nil
        pathButton.configure(symbol: "pin", help: localized("relation.pin"))
    }

    @objc private func selectSelection(_ sender: Any?) {
        outlineView.postSelectedRowsChanged()
        let edge = selectedEdge
        inspectButton.isEnabled = edge?.explanation != nil
        guard let edge else { return model.clearSelection() }
        if edge.isCorrectedCandidate { return }
        model.select(edge)
        if edge.representsLocation, edge.target != nil { onOpen?(edge) }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? Node,
              node.isExpandable, node.children == nil
        else { return }
        let generation = model.generation
        Task { [weak self, weak node] in
            guard let self, let node else { return }
            let expansion = Task { await model.expand(node) }
            await Task.yield()
            guard model.generation == generation else { return }
            reloadNode(node)
            onTreeChange?()
            await expansion.value
            guard model.generation == generation else { return }
            reloadNode(node)
            onTreeChange?()
        }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        if isCandidateGroup(notification) { validateVisiblePossibleRows() }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        if isCandidateGroup(notification) { model.cancelPossibleValidation() }
    }

    private func isCandidateGroup(_ notification: Notification) -> Bool {
        let node = notification.userInfo?["NSObject"] as? Node
        return node?.kind == .group && node?.candidateGroup != nil
    }

    @objc private func visibleBoundsChanged(_ notification: Notification) {
        validateVisiblePossibleRows()
    }

    /// Checks the possible matches on screen first, then the ones after and
    /// before them, one batch at a time.
    private func validateVisiblePossibleRows() {
        guard let group = group(.possible), outlineView.isItemExpanded(group) else { return }
        let rows = group.children ?? []
        let visibleRect = scrollView.contentView.documentVisibleRect
        let visible = rows.indices.filter { !rowFrame(of: rows[$0]).intersection(visibleRect).isEmpty }
        guard let first = visible.first, let last = visible.last else { return }
        let order = visible + rows.indices.filter { $0 > last } + rows.indices.reversed().filter { $0 < first }
        model.validatePossible(order.prefix(RelationTreeModel.possibleValidationBatchSize).map { rows[$0] })
    }

    @objc private func directionChanged(_ sender: NSSegmentedControl) {
        guard let target = model.selectedRelationSymbol.map(ReferenceTarget.engine) ?? currentTarget else { return }
        setRoot(
            target: target,
            direction: Self.directions[max(0, sender.selectedSegment)].direction,
            document: currentDocument
        )
    }

    /// Return (no sender) also opens an edge that a click has already opened.
    @objc func openSelection(_ sender: Any?) {
        guard let edge = selectedEdge, edge.target != nil else { return }
        if edge.isCorrectedCandidate { return showInspector(for: edge) }
        if !edge.representsLocation || sender == nil {
            openSelectionCount += 1
            onOpen?(edge)
        }
        guard let symbol = edge.symbol, symbol.localKind == .declarationFacet else { return }
        setRoot(target: .engine(symbol), direction: model.direction)
    }

    private func observe() {
        observing({
            _ = model.generation
            _ = model.root
            _ = model.direction
        }, changed: { [weak self] in
            self?.render()
            self?.observe()
        })
    }

    private func render() {
        if case let .frozen(_, generation, _) = inspectorMode, generation != model.generation { hideInspector() }
        directionControl.selectedSegment = segment(for: model.direction)
        updateDirectionCount()
        readingSetButton.isEnabled = !readingSetNodes().isEmpty
        if model.root == nil {
            currentTarget = nil
            currentDocument = nil
            if case .live = inspectorMode { hideInspector() }
        }
        reloadWholeTree()
    }

    private func reloadWholeTree() {
        guard isViewLoaded else { return }
        let pinnedRoot = pinnedNode.flatMap { Array(sequence(first: $0, next: \.parent)).last }
        if pinnedRoot !== model.root { clearPin() }
        wholeTreeReloadCount += 1
        outlineView.reloadData()
        fitOutlineWidthToVisibleRect()
        let root = model.root
        if let root { outlineView.expandItem(root) }
        placeholderLabel.stringValue = root == nil
            ? localized("relation.hint") : Self.directions[segment(for: model.direction)].empty
        let isEmpty = root.map { $0.kind == .root && ($0.children?.isEmpty ?? !$0.isExpandable) } ?? true
        placeholderLabel.isHidden = !isEmpty
        scrollView.isHidden = isEmpty
    }

    private func reloadNode(_ node: Node) {
        guard isViewLoaded else { return }
        let selected = selectedNode
        let visibleOrigin = scrollView.contentView.bounds.origin
        nodeReloadCount += 1
        outlineView.reloadItem(node, reloadChildren: true)
        outlineView.expandItem(node)
        for child in node.children ?? [] where child.kind == .group && child.candidateGroup == nil {
            outlineView.expandItem(child)
        }
        fitOutlineWidthToVisibleRect()
        if let selected { select(selected) }
        if case .live(let inspected) = inspectorMode, inspected === node || inspected === selected {
            refreshInspector()
        }
        readingSetButton.isEnabled = !readingSetNodes().isEmpty
        scrollView.contentView.scroll(to: visibleOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func fitOutlineWidthToVisibleRect() {
        let width = scrollView.contentView.documentVisibleRect.width
        guard width > 0, outlineView.frame.width != width else { return }
        outlineView.setFrameSize(NSSize(width: width, height: outlineView.frame.height))
    }

    // MARK: Inspector

    @objc private func inspectSelection(_ sender: Any?) {
        if let selectedEdge { showInspector(for: selectedEdge) }
    }

    var canInspectSelection: Bool { selectedEdge?.explanation != nil }

    func showSelectedInspector() {
        if canInspectSelection { inspectSelection(nil) }
    }

    private func showInspector(for node: Node) {
        guard let display = frozenInspectorDisplay(for: node, atCapture: false) else { return }
        inspectorMode = .live(node)
        openInspector()
        inspectorView.display(display, certainty: node.certainty, theme: theme)
        updateInspectorLayoutMode()
    }

    private func openInspector() {
        inspectorView.isHidden = false
        view.layoutSubtreeIfNeeded()
        updateInspectorLayoutMode()
    }

    private func inspectBadge(for node: Node) {
        if select(node) { outlineView.postSelectedRowsChanged() }
        inspectButton.isEnabled = node.explanation != nil
        showInspector(for: node)
    }

    func refreshInspector() {
        switch inspectorMode {
        case .live(let node): showInspector(for: node)
        case let .frozen(display, _, action):
            inspectorView.displayCapture(display, canOpenFormerCandidate: action != nil, theme: theme)
        case nil: break
        }
    }

    func showFrozenInspector(
        _ display: ReadingSetExcerpt.FrozenInspectorDisplay, onOpenFormerCandidate: (() -> Void)? = nil
    ) {
        loadViewIfNeeded()
        inspectorMode = .frozen(display, generation: model.generation, onOpenFormerCandidate: onOpenFormerCandidate)
        openInspector()
        refreshInspector()
    }

    func frozenInspectorDisplay(
        for node: Node, atCapture: Bool = true
    ) -> ReadingSetExcerpt.FrozenInspectorDisplay? {
        guard let explanation = node.explanation,
              let context = model.relationQueryContexts[explanation.contextID],
              let source = node.target.flatMap({ capturedSource($0.path) })
        else { return nil }
        return makeInspectorDisplay(
            node: node,
            context: context,
            correctedTitles: correctedTitles(for: node),
            readiness: verificationReadiness(),
            sourceKind: source.sourceKind,
            revision: source.revision,
            contentID: source.contentID,
            capturedAt: Date(),
            atCapture: atCapture
        )
    }

    func hideInspector() {
        inspectorMode = nil
        guard !inspectorView.isHidden else { return }
        inspectorView.isHidden = true
        updateInspectorLayoutMode()
        view.layoutSubtreeIfNeeded()
    }

    private func openInspectedFormerCandidate() {
        switch inspectorMode {
        case .live(let node) where node.isCorrectedCandidate: onOpen?(node)
        case .frozen(_, _, let action): action?()
        default: break
        }
    }

    /// The corrected candidates that lost to `node`.
    private func correctedTitles(for node: Node) -> [String] {
        let corrections = Set((node.explanation?.reconciliationRefs ?? []).filter {
            if case .correctedCandidate = $0.role { true } else { false }
        }.map(\.reconciliationID))
        return (group(.corrected)?.children ?? []).filter { candidate in
            guard case .conflict(_, let reference) = candidate.explanation?.primaryTrace else { return false }
            return corrections.contains(reference.reconciliationID)
        }.map(\.title)
    }

    // MARK: Reading set

    @objc func openAsReadingSet(_ sender: Any?) {
        let nodes = readingSetNodes()
        guard !nodes.isEmpty else { return }
        var excerpts: [ReadingSetExcerpt] = []
        var skippedReasons: [String] = []
        for node in nodes {
            // The cap counts excerpts shown, not nodes skipped on the way.
            let (excerpt, reason) = excerpts.count < 50 ? freeze(node) : (nil, "display cap (50 excerpts)")
            if let excerpt { excerpts.append(excerpt) } else { skippedReasons.append(reason) }
        }
        onOpenReadingSet?(model.root?.title ?? localized("relation.title"), excerpts, skippedReasons)
    }

    /// The excerpt of `node`, or why it has none.
    private func freeze(_ node: Node) -> (ReadingSetExcerpt?, String) {
        guard let explanation = node.explanation, model.relationQueryContexts[explanation.contextID] != nil
        else { return (nil, "relation evidence is unavailable") }
        guard let target = node.target, let source = capturedSource(target.path)
        else { return (nil, "recorded source is unreadable") }
        guard let languageMode = languageMode(target.path)
        else { return (nil, "recorded source language is unsupported") }
        return (frozenInspectorDisplay(for: node).flatMap {
            makeReadingSetExcerpt(
                role: readingSetRole(for: node),
                symbol: node.title,
                path: target.path,
                targetByte: target.byteOffset,
                languageMode: languageMode,
                bytes: source.bytes,
                contentID: source.contentID,
                revision: source.revision,
                sourceKind: source.sourceKind,
                inspector: $0
            )
        }, "recorded excerpt could not be frozen")
    }

    private func readingSetNodes() -> [Node] {
        func visit(_ node: Node) -> [Node] {
            let isShown = (node.kind == .edge || node.kind == .root) && node.target != nil && node.explanation != nil
            return (isShown ? [node] : []) + (node.children ?? []).flatMap(visit)
        }
        return model.root.map(visit) ?? []
    }

    func readingSetRole(for node: Node) -> String {
        if node.kind == .root { return "DEFINITION" }
        return switch model.direction {
        case .callers: node.certainty == .exact ? "VERIFIED CALLER" : "INFERRED CALLER"
        case .calls: "CALL"
        case .implementations: "IMPLEMENTATION"
        case .references: "REFERENCE"
        }
    }
}

@MainActor
final class RelationOutlineView: NSOutlineView {
    var openSelection: (() -> Void)?
    var inspectSelection: (() -> Void)?
    var selectionChanged: (() -> Void)?
    private(set) var lastAccessibilityNotification: NSAccessibility.Notification?
    private(set) var accessibilityNotificationCount = 0

    func postSelectedRowsChanged() {
        lastAccessibilityNotification = .selectedRowsChanged
        accessibilityNotificationCount += 1
        NSAccessibility.post(element: self, notification: .selectedRowsChanged)
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "i" {
            inspectSelection?()
        } else if event.keyCode == 36 || event.keyCode == 76 {
            openSelection?()
        } else {
            let selectedRowBeforeKey = selectedRow
            super.keyDown(with: event)
            if selectedRow != selectedRowBeforeKey { selectionChanged?() }
        }
    }
}

/// A short tag in a list row or a header, hidden while it has no text.
@MainActor
final class RelationChipView: NSStackView {
    var onClick: (() -> Void)?
    let label: NSTextField
    private let dashedBorder = CAShapeLayer()

    init(font: NSFont = .systemFont(ofSize: 9.5, weight: .medium), inset: CGFloat = 5, cornerRadius: CGFloat = 4) {
        label = NSTextField(labelWithString: "")
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        edgeInsets = NSEdgeInsets(top: 1, left: inset, bottom: 1, right: inset)
        resists(compression: .required, hugging: .required)
        paint(nil, cornerRadius: cornerRadius)
        label.font = font
        addArrangedSubview(label)
        dashedBorder.fillColor = NSColor.clear.cgColor
        dashedBorder.lineWidth = 1
        dashedBorder.lineDashPattern = [3, 2]
        layer?.addSublayer(dashedBorder)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseDown(with: event) }
    }

    override var intrinsicContentSize: NSSize {
        let size = label.intrinsicContentSize
        return NSSize(
            width: size.width + edgeInsets.left + edgeInsets.right,
            height: size.height + edgeInsets.top + edgeInsets.bottom
        )
    }

    func display(_ text: String?, as style: CairnBadgeView.Style, _ theme: ReaderTheme, dashed: Bool = false) {
        let colors = CairnBadgeView.colors(for: style, theme: theme)
        display(
            text, foreground: colors.text, background: colors.fill, border: colors.border ?? colors.fill, dashed: dashed
        )
    }

    func display(
        _ text: String?,
        foreground: NSColor,
        background: NSColor,
        border: NSColor,
        dashed: Bool = false
    ) {
        label.stringValue = text ?? ""
        label.textColor = foreground
        layer?.backgroundColor = background.cgColor
        layer?.borderColor = border.cgColor
        layer?.borderWidth = dashed ? 0 : 1
        dashedBorder.strokeColor = border.cgColor
        dashedBorder.isHidden = !dashed
        isHidden = text == nil
        invalidateIntrinsicContentSize()
    }

    override func layout() {
        super.layout()
        dashedBorder.frame = bounds
        dashedBorder.path = CGPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            cornerWidth: 4,
            cornerHeight: 4,
            transform: nil
        )
    }
}

extension ReadingSetExcerpt.FrozenInspectorDisplay.Badge {
    var style: CairnBadgeView.Style {
        switch self {
        case .verified: .verified
        case .inferred: .inferred
        case .unresolved: .unresolved
        }
    }
}

/// A titled paragraph of the inspector.
private final class InspectorSection: NSStackView {
    let title: NSTextField
    let body = NSTextField.label(size: 12.5, wraps: true)

    init(_ title: String, insets: NSEdgeInsets = NSEdgeInsets()) {
        self.title = .label(title, size: 10.5, weight: .semibold)
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        edgeInsets = insets
        addArrangedSubview(self.title)
        addArrangedSubview(body)
        stretch([body], inset: insets.left + insets.right)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Hides the section while there is nothing to say.
    func show(_ text: String) {
        body.stringValue = text
        isHidden = text.isEmpty
    }

    func apply(title titleColor: NSColor, body bodyColor: NSColor) {
        title.textColor = titleColor
        body.textColor = bodyColor
    }

    var selfTestVisibleText: [String] { isHidden ? [] : [title.stringValue, body.stringValue] }
}

@MainActor
final class ResolutionInspectorView: NSView {
    var onClose: (() -> Void)?
    var onOpenFormerCandidate: (() -> Void)?

    private let header = NSView()
    private let headerTitle = NSTextField.label(localized("relation.inspector.title"), size: 12, weight: .semibold)
    private let captureChip = RelationChipView()
    private let nodeTitle = NSTextField.label(truncating: .byTruncatingMiddle)
    /// Certainty beside the title; only a live node carries one.
    private let stones = CertaintyStonesView(certainty: .possible, theme: ReaderTheme(settings: ReaderSettings()))
    private let badge = RelationChipView()
    private let why = NSTextField(wrappingLabelWithString: "")
    private let source = InspectorSection(localized("relation.inspector.source"))
    private let verification = InspectorSection(localized("relation.inspector.verification"))
    private let correction = InspectorSection(
        localized("relation.inspector.corrected"), insets: NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12))
    private let availability = InspectorSection(localized("relation.inspector.availability"))
    private let environment = InspectorSection(localized("relation.inspector.environment"))
    private let formerCandidateButton = NSButton()
    private let auditButton = NSButton()
    let auditStack = NSStackView(.vertical, [], spacing: 0, alignment: .leading)
    private var theme = ReaderTheme(settings: ReaderSettings())

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let closeButton = NSButton()
        closeButton.configure(symbol: "xmark", help: localized("relation.inspector.close"), bezel: .accessoryBarAction,
                              bordered: false, target: self, action: #selector(closeInspector(_:)))
        header.place(headerTitle, leading: 10, centerY: 0)
        header.place(captureChip, centerY: 0)
        header.place(closeButton, trailing: 8, centerY: 0, width: 20, height: 20)

        nodeTitle.font = .monospacedSystemFont(ofSize: 13.5, weight: .semibold)
        nodeTitle.resists(compression: .defaultLow, hugging: .required)
        badge.resists(hugging: .required)
        stones.isHidden = true
        let spacer = NSView()
        spacer.resists(hugging: .defaultLow)
        let identity = NSStackView(.horizontal, [stones, nodeTitle, badge, spacer], spacing: 8, alignment: .centerY)
        why.font = cairnSerifFont(ofSize: 16)
        formerCandidateButton.configure(
            title: localized("relation.former.open"), label: localized("relation.former.open"), bezel: .inline,
            target: self, action: #selector(openFormerCandidate(_:)))
        auditButton.configure(
            title: localized("relation.audit.show"), label: localized("relation.audit.accessibility"), bezel: .inline,
            target: self, action: #selector(toggleAudit(_:)))
        auditStack.isHidden = true
        let paragraphs: [NSView] = [identity, why, source, verification, correction, availability, environment]
        let content = NSStackView(
            .vertical, paragraphs + [formerCandidateButton, auditButton, auditStack], spacing: 14, alignment: .leading)
        content.stretch(paragraphs + [auditStack])

        let document = FlippedView()
        document.fill(with: content, inset: 12)
        document.translatesAutoresizingMaskIntoConstraints = false
        let scrollView = NSScrollView()
        scrollView.show(document, autohides: true)
        scrollView.scrollerStyle = .overlay
        scrollView.borderType = .noBorder
        place(header, top: 0, sides: 0, height: 34)
        place(scrollView, below: header, sides: 0, bottom: 0)
        NSLayoutConstraint.activate([
            captureChip.leadingAnchor.constraint(equalTo: headerTitle.trailingAnchor, constant: 8),
            captureChip.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -8),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel(localized("relation.inspector.title"))
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var selfTestVisibleText: [String] {
        [captureChip.isHidden ? "" : captureChip.label.stringValue,
         nodeTitle.stringValue, badge.label.stringValue, why.stringValue]
            + [source, verification, correction, availability, environment].flatMap(\.selfTestVisibleText)
            + [formerCandidateButton.isHidden ? "" : formerCandidateButton.title, auditButton.title]
            + (auditStack.isHidden ? [] : auditLabels.flatMap { [$0.key.stringValue, $0.value.stringValue] })
    }

    private var auditLabels: [(key: NSTextField, value: NSTextField)] {
        auditStack.arrangedSubviews.compactMap { row in
            let labels = row.subviews.compactMap { $0 as? NSTextField }
            return labels.count == 2 ? (key: labels[0], value: labels[1]) : nil
        }
    }

    func apply(theme: ReaderTheme) {
        self.theme = theme
        paint(theme.chromeColor)
        header.paint(theme.chromeHeaderColor)
        for label in [headerTitle, nodeTitle, why] { label.textColor = theme.foregroundColor }
        stones.update(certainty: stones.certainty, theme: theme)
        correction.paint(theme.rustSoftColor, cornerRadius: 8)
        source.apply(title: theme.chromeSecondaryColor, body: theme.foregroundColor)
        verification.apply(title: theme.verifiedColor, body: theme.foregroundColor)
        correction.apply(title: theme.unresolvedColor, body: theme.foregroundColor)
        availability.apply(title: theme.chromeSecondaryColor, body: theme.foregroundColor)
        environment.apply(title: theme.chromeSecondaryColor, body: theme.foregroundColor)
        styleButton(auditButton, color: theme.accentColor)
        styleButton(formerCandidateButton, color: theme.warningColor)
        for (key, value) in auditLabels {
            key.textColor = theme.chromeSecondaryColor
            value.textColor = theme.foregroundColor
        }
    }

    func display(_ display: ReadingSetExcerpt.FrozenInspectorDisplay, certainty: Certainty?, theme: ReaderTheme) {
        if let certainty { stones.update(certainty: certainty, theme: theme) }
        stones.isHidden = certainty == nil
        captureChip.isHidden = true
        setAccessibilityLabel(localizedFormat("relation.inspector.node", display.nodeTitle))
        fill(display, canOpenFormerCandidate: true, theme: theme)
    }

    /// A capture stores no certainty, so the stones stay hidden.
    func displayCapture(
        _ display: ReadingSetExcerpt.FrozenInspectorDisplay, canOpenFormerCandidate: Bool, theme: ReaderTheme
    ) {
        stones.isHidden = true
        captureChip.display(
            localized("relation.capture"), foreground: theme.chromeSecondaryColor, background: .clear,
            border: theme.chromeTertiaryColor, dashed: true)
        setAccessibilityLabel(localizedFormat("relation.inspector.node.capture", display.nodeTitle))
        fill(display, canOpenFormerCandidate: canOpenFormerCandidate, theme: theme)
    }

    private func fill(
        _ display: ReadingSetExcerpt.FrozenInspectorDisplay, canOpenFormerCandidate: Bool, theme: ReaderTheme
    ) {
        nodeTitle.stringValue = display.nodeTitle
        nodeTitle.toolTip = display.nodeTitle
        badge.display(display.badge.displayText, as: display.badge.style, theme)
        why.stringValue = display.why
        source.show(display.sourceBody)
        verification.title.stringValue = display.verificationTitle
        verification.show(display.verificationBody)
        correction.show(display.correctionBody)
        availability.body.stringValue = display.availabilityBody
        environment.show(display.environmentBody)
        formerCandidateButton.isHidden = !display.formerCandidateAvailable
        formerCandidateButton.isEnabled = display.formerCandidateAvailable && canOpenFormerCandidate
        auditStack.isHidden = true
        auditButton.title = localized("relation.audit.show")
        auditStack.removeAll()
        for row in display.auditRows { addAuditRow(row.label, row.value) }
        setAccessibilityValue(display.accessibilityValue)
        apply(theme: theme)
    }

    private func addAuditRow(_ key: String, _ value: String) {
        let keyLabel = NSTextField.label(key, size: 11.5)
        keyLabel.fix(width: 130)
        let valueLabel = NSTextField(wrappingLabelWithString: value)
        valueLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        valueLabel.resists(compression: .defaultLow)
        let row = NSStackView(.horizontal, [keyLabel, valueLabel], spacing: 8, alignment: .firstBaseline,
                              insets: NSEdgeInsets(top: 5, left: 0, bottom: 5, right: 0))
        auditStack.addArrangedSubview(row)
        auditStack.stretch([row])
    }

    @objc private func closeInspector(_ sender: Any?) { onClose?() }

    @objc private func openFormerCandidate(_ sender: Any?) { onOpenFormerCandidate?() }

    @objc func toggleAudit(_ sender: Any?) {
        auditStack.isHidden.toggle()
        auditButton.title = localized(auditStack.isHidden ? "relation.audit.show" : "relation.audit.hide")
        auditButton.setAccessibilityLabel(auditButton.title)
        styleButton(auditButton, color: theme.accentColor)
    }

    private func styleButton(_ button: NSButton, color: NSColor) {
        button.attributedTitle = NSAttributedString(
            string: button.title,
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: color]
        )
    }
}

@MainActor
final class RelationCellView: NSTableCellView {
    let badge = RelationChipView(font: .systemFont(ofSize: 10, weight: .semibold))
    private let titleLabel = NSTextField.label(truncating: .byTruncatingMiddle)
    private let countChip = RelationChipView(font: .systemFont(ofSize: 10, weight: .semibold), inset: 7, cornerRadius: 20)
    private let locationLabel = NSTextField.label(truncating: .byTruncatingMiddle)
    private let dispatchChip = RelationChipView(font: .monospacedSystemFont(ofSize: 9.5, weight: .medium))
    private let scopeChip = RelationChipView()
    private let caveatChip = RelationChipView()
    private let correctedChip = RelationChipView()
    private let modifiersLabel = NSTextField.label(size: 11, truncating: .byTruncatingTail)
    private let spinner = NSProgressIndicator.spinner()
    private let stones = CertaintyStonesView(
        certainty: .possible, theme: ReaderTheme(settings: ReaderSettings()), size: 14)
    /// What only some kinds of row show.
    private var details: [NSView] {
        [locationLabel, dispatchChip, scopeChip, caveatChip, correctedChip, modifiersLabel, countChip, stones]
    }

    init() {
        super.init(frame: .zero)
        locationLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        for label in [titleLabel, locationLabel, modifiersLabel] { label.resists(compression: .defaultLow) }
        spinner.fix(width: 14, height: 14)
        let detail = NSStackView(
            .horizontal, [locationLabel, dispatchChip, scopeChip, caveatChip, correctedChip, modifiersLabel],
            spacing: 5, alignment: .centerY)
        let title = NSStackView(.horizontal, [titleLabel, countChip], spacing: 7, alignment: .centerY)
        let labels = NSStackView(.vertical, [title, detail], spacing: 1, alignment: .leading)
        let row = NSStackView(.horizontal, [spinner, stones, labels, badge], spacing: 7, alignment: .top)
        place(row, leading: 4, trailing: 10, centerY: 0)
        textField = titleLabel
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var selfTestTitleAndCount: [String] { [titleLabel.stringValue, countChip.label.stringValue] }

    func display(_ node: RelationTreeModel.Node, theme: ReaderTheme) {
        for view in details { view.isHidden = true }
        spinner.isHidden = node.kind != .loading
        spinner.turn(node.kind == .loading)
        badge.display(node.badge, as: node.certainty == .exact ? .verified
            : node.certainty == .unresolved ? .unresolved : .inferred, theme)
        badge.toolTip = switch node.certainty {
        case .exact: localized("relation.badge.verified.hint")
        case .strong, .probable, .possible: localized("relation.badge.inferred.hint")
        case .unresolved: localized("relation.badge.unresolved.hint")
        default: nil
        }

        var title = node.title
        var font = NSFont.systemFont(ofSize: 12)
        var color = theme.foregroundColor
        switch node.kind {
        case .root:
            font = cairnSerifFont(ofSize: 17, weight: .medium)
            showLocation(of: node, theme: theme)
        case .group:
            if let group = node.candidateGroup {
                title = localized(group == .corrected ? "relation.corrected.show" : "relation.possible.show")
                font = .systemFont(ofSize: 11.5, weight: .semibold)
                color = group == .corrected ? theme.warningColor : theme.accentColor
                if group == .possible { showStones(.possible, theme: theme) }
                countChip.display(
                    (node.children?.count ?? 0).formatted(), foreground: theme.chromeSecondaryColor,
                    background: theme.chromeHeaderColor, border: theme.chromeHeaderColor)
            } else {
                title = node.title.uppercased()
                font = .systemFont(ofSize: 10, weight: .semibold)
                color = theme.chromeSecondaryColor
            }
        case .edge:
            font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
            if let certainty = node.certainty { showStones(certainty, theme: theme) }
            showLocation(of: node, theme: theme)
            showModifiers(of: node, theme: theme)
        case .evidenceLine:
            title = "  \(node.title)"
            font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
            color = theme.chromeTertiaryColor
        case .loading: color = theme.chromeSecondaryColor
        case .truncated: color = theme.warningColor
        case .error: color = theme.unresolvedColor
        }
        titleLabel.stringValue = title
        titleLabel.toolTip = node.title
        titleLabel.font = font
        titleLabel.textColor = color
        setAccessibilityLabel(node.title)
        setAccessibilityValue([node.subtitle, node.badge].compactMap { $0 }.joined(separator: ", "))
    }

    private func showStones(_ certainty: Certainty, theme: ReaderTheme) {
        stones.update(certainty: certainty, theme: theme)
        stones.isHidden = false
    }

    private func showLocation(of node: RelationTreeModel.Node, theme: ReaderTheme) {
        guard let target = node.target else { return }
        let location = node.line.map { "\(target.path):\($0)" } ?? target.path
        locationLabel.stringValue = location
        locationLabel.toolTip = location
        locationLabel.textColor = theme.chromeSecondaryColor
        locationLabel.isHidden = location.isEmpty
    }

    private func showModifiers(of node: RelationTreeModel.Node, theme: ReaderTheme) {
        dispatchChip.display(node.dispatchLabel, as: .dispatch, theme)
        scopeChip.display(
            node.dependencyModifier, foreground: theme.chromeSecondaryColor, background: .clear,
            border: theme.unresolvedColor, dashed: true)
        for (chip, text) in [(caveatChip, node.nameOnlyModifier), (correctedChip, node.correctedModifier)] {
            chip.display(text, foreground: theme.warningColor, background: theme.warningBackgroundColor,
                         border: theme.warningBorderColor)
        }
        let named = [node.dependencyModifier, node.nameOnlyModifier, node.correctedModifier]
        modifiersLabel.stringValue = node.modifiers.filter { !named.contains($0) }.joined(separator: " · ")
        modifiersLabel.textColor = theme.chromeTertiaryColor
        modifiersLabel.isHidden = modifiersLabel.stringValue.isEmpty
    }
}
