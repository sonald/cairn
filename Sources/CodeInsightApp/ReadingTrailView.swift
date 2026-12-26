import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import CodeInsightReaderUI

@MainActor
final class ReadingTrailView: NSView, NSTableViewDataSource,
    NSTableViewDelegate
{
    var onRestore: ((TrailNodeID) -> Void)?
    var onOpenReadingSet: ((TrailNodeID) -> Void)?

    private struct Row {
        let id: TrailNodeID
        let depth: Int
        let crossesSnapshot: Bool
        /// First node of a side branch: drawn with a connector from its parent's lane.
        var isBranchStart = false
        var parentIndex: Int?
        /// Lanes whose line continues below this row (own lane included when it does).
        var lanesBelow: Set<Int> = []
        /// Lanes whose line enters this row from above.
        var lanesAbove: Set<Int> = []
    }

    private let titleLabel = NSTextField.label(localized("trail.title"), size: 10, weight: .bold)
    private let breadcrumb = NSStackView()
    private let branchButton = NSButton(title: "⑂", target: nil, action: nil)
    private let divider = NSView()
    let popover = NSPopover()
    private let tableView = NSTableView()
    private let detailDocument = ReadingTrailDocumentView()
    let detailText = NSTextField(wrappingLabelWithString: "")
    private let restoreButton = NSButton()
    let readingSetButton = NSButton()
    private var trail = ReadingTrail()
    private var store = ResolutionExplanationStore()
    private var rows: [Row] = []
    private var activePath: [TrailNodeID] = []
    private(set) var selectedID: TrailNodeID?
    private var theme = ReaderTheme(settings: ReaderSettings())

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(localized("trail.title"))

        titleLabel.resists(compression: .required, hugging: .required)
        breadcrumb.alignment = .centerY
        breadcrumb.spacing = 5
        breadcrumb.resists(compression: .defaultLow)
        // Above the bar's own edge preferences (just under 250) and the crumb
        // labels' hugging (251), so the breadcrumb's size never ties either.
        breadcrumb.setHuggingPriority(.defaultLow + 10, for: .horizontal)
        breadcrumb.setHuggingPriority(.defaultLow + 10, for: .vertical)
        branchButton.configure(
            label: localized("trail.branchesAX"), help: localized("trail.branchesHelp"),
            size: 11, weight: .semibold, bezel: .accessoryBarAction, target: self, action: #selector(showPopover)
        )
        branchButton.resists(hugging: .required)

        // The badge gets its own trailing gravity area. In one shared area the
        // breadcrumb's hugging ties with the button's trailing-edge preference,
        // leaving the slack to the solver.
        let bar = NSStackView()
        bar.setViews([titleLabel, breadcrumb], in: .leading)
        bar.setViews([branchButton], in: .trailing)
        bar.alignment = .centerY
        bar.spacing = 10
        place(bar, leading: 12, trailing: 10, centerY: 0)
        place(divider, sides: 0, bottom: 0, height: 1)
        configurePopover()
        apply(settings: ReaderSettings())
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        paint(theme.chromeHeaderColor)
        divider.paint(theme.chromeDividerColor)
        titleLabel.textColor = theme.accentColor
        tableView.backgroundColor = theme.chromeColor
        popover.contentViewController?.view.paint(theme.chromeColor)
        detailDocument.paint(theme.chromeColor)
        detailText.textColor = theme.foregroundColor
        for button in [branchButton, restoreButton, readingSetButton] { button.contentTintColor = theme.accentColor }
        // The breadcrumb labels carry their colours; rebuild them.
        render()
        tableView.reloadData()
        renderDetail()
    }

    func display(
        trail: ReadingTrail,
        store: ResolutionExplanationStore
    ) {
        self.trail = trail
        self.store = store
        rows = flattenedRows()
        activePath = path(to: trail.activeNodeID)
        if selectedID.flatMap({ trail.nodes[$0] }) == nil {
            selectedID = trail.activeNodeID
        }
        render()
        tableView.reloadData()
        selectCurrentRow()
        renderDetail()
    }

    var branchCount: Int {
        Dictionary(grouping: trail.edges, by: \.from).count { trail.nodes[$0.key] != nil && $0.value.count > 1 }
    }

    var breadcrumbTitles: [String] {
        activePath.compactMap { trail.nodes[$0] }.map(displayName)
    }

    var breadcrumbText: String {
        activePath.compactMap { id -> String? in
            guard let node = trail.nodes[id] else { return nil }
            if id == activePath.first { return displayName(node) }
            let cause = incomingEdge(to: id).map { causeText($0.cause) } ?? localized("trail.navigate")
            return "\(cause) → \(displayName(node))"
        }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var popoverPaths: [String] { rows.compactMap { trail.nodes[$0.id]?.jump.path } }

    @objc func showPopover() {
        guard branchButton.isEnabled else { return }
        popover.show(
            relativeTo: branchButton.bounds,
            of: branchButton,
            preferredEdge: .maxY
        )
        selectCurrentRow()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            tableView.window?.makeFirstResponder(tableView)
        }
    }

    func selectNode(path: String) -> Bool {
        guard let row = rows.first(where: { trail.nodes[$0.id]?.jump.path == path }) else { return false }
        selectedID = row.id
        selectCurrentRow()
        renderDetail()
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard rows.indices.contains(row), let node = trail.nodes[rows[row].id] else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("ReadingTrailNode")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self)
            as? ReadingTrailCellView ?? ReadingTrailCellView()
        cell.identifier = identifier
        let incoming = incomingEdge(to: node.id)
        cell.display(
            title: displayName(node),
            lanes: TrailGutterView.Lanes(
                depth: rows[row].depth,
                count: laneCount,
                above: rows[row].lanesAbove,
                below: rows[row].lanesBelow,
                isBranchStart: rows[row].isBranchStart
            ),
            cause: incoming.map { causeText($0.cause) } ?? localized("trail.root"),
            snapshot: snapshotText(node.jump),
            historical: node.jump.revision != nil,
            badge: incoming.flatMap(badge),
            isCurrent: node.id == trail.activeNodeID,
            crossesSnapshot: rows[row].crossesSnapshot,
            theme: theme
        )
        return cell
    }

    func tableView(
        _ tableView: NSTableView,
        rowViewForRow row: Int
    ) -> NSTableRowView? {
        tableView.themedRow(theme.chromeSelectionColor)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard rows.indices.contains(tableView.selectedRow) else { return }
        selectedID = rows[tableView.selectedRow].id
        renderDetail()
    }

    @objc func restore(_ sender: Any?) {
        guard let selectedID else { return }
        popover.close()
        onRestore?(selectedID)
    }

    @objc func openReadingSet(_ sender: Any?) {
        guard let selectedID, readingSetButton.isEnabled else { return }
        popover.close()
        onOpenReadingSet?(selectedID)
    }

    private func configurePopover() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 520))
        let controller = NSViewController()
        controller.view = content
        controller.preferredContentSize = content.frame.size
        popover.contentViewController = controller
        popover.contentSize = content.frame.size
        popover.behavior = .transient

        tableView.makeList("Trail", label: localized("trail.graph"), owner: self, plain: false)
        tableView.rowHeight = 56
        tableView.intercellSpacing = .zero
        detailText.font = .systemFont(ofSize: 12)
        detailText.maximumNumberOfLines = 0
        detailText.isSelectable = true
        detailText.setAccessibilityLabel(localized("trail.detailAX"))
        restoreButton.configure(
            title: localized("trail.restore"), label: localized("trail.restoreAX"),
            bezel: .rounded, target: self, action: #selector(restore(_:))
        )
        readingSetButton.configure(
            title: localized("trail.freeze"), label: localized("trail.freeze"),
            bezel: .rounded, target: self, action: #selector(openReadingSet(_:))
        )
        let detailStack = NSStackView(
            .vertical, [detailText, readingSetButton, restoreButton], spacing: 14, alignment: .leading
        )
        detailStack.stretch([detailText])
        detailDocument.place(detailStack, top: 16, sides: 16)

        let left = pane(tableView, title: localized("trail.heading"), detail: localized("trail.historyHeading"))
        let right = pane(detailDocument, title: localized("trail.nodeHeading"), detail: localized("trail.auditHeading"))
        let split = NSSplitView()
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(left)
        split.addArrangedSubview(right)
        content.fill(with: split)
        detailDocument.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            left.widthAnchor.constraint(equalToConstant: 455),
            right.widthAnchor.constraint(greaterThanOrEqualToConstant: 340),
            detailStack.bottomAnchor.constraint(lessThanOrEqualTo: detailDocument.bottomAnchor, constant: -16),
            detailDocument.widthAnchor.constraint(equalTo: detailDocument.enclosingScrollView!.contentView.widthAnchor),
            detailDocument.heightAnchor.constraint(greaterThanOrEqualToConstant: 486),
        ])
    }

    /// `document` in a scroll view under a two-part heading.
    private func pane(_ document: NSView, title: String, detail: String) -> NSView {
        let header = NSStackView(.horizontal, [
            .label(title, size: 10, weight: .bold, color: .secondaryLabelColor),
            .label(detail, size: 9, weight: .semibold, color: .tertiaryLabelColor),
        ], alignment: .centerY, insets: .init(top: 0, left: 12, bottom: 0, right: 12))
        header.distribution = .equalSpacing
        let scroll = NSScrollView()
        scroll.show(document, autohides: true)
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.place(header, top: 0, sides: 0, height: 34)
        pane.place(scroll, below: header, sides: 0, bottom: 0)
        return pane
    }

    private func render() {
        breadcrumb.removeAll()
        let titles = breadcrumbTitles
        if titles.isEmpty {
            let empty = NSTextField.label(
                localized("trail.hint"), size: 11, color: theme.chromeTertiaryColor, truncating: .byTruncatingTail
            )
            empty.resists(compression: .defaultLow)
            breadcrumb.addArrangedSubview(empty)
        } else {
            // When space runs out, older crumbs truncate first (down to a
            // stub), then the cause arrows, then the active crumb. Every label
            // gets its own priority so the solver never picks which to squeeze:
            // "…" 240, crumbs 241-243, arrows 246-248, active crumb 249.
            if titles.count > 4 {
                breadcrumb.addArrangedSubview(crumbLabel(
                    "…", active: false, compressionResistance: .defaultLow - 10
                ))
            }
            for (index, id) in activePath.suffix(4).enumerated() {
                if index > 0, let edge = incomingEdge(to: id) {
                    let arrow = NSTextField.label("─\(causeText(edge.cause))→", color: theme.chromeSecondaryColor)
                    arrow.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
                    arrow.resists(compression: .defaultLow - 5 + Float(index))
                    breadcrumb.addArrangedSubview(arrow)
                }
                guard let node = trail.nodes[id] else { continue }
                let active = id == trail.activeNodeID
                breadcrumb.addArrangedSubview(crumbLabel(
                    displayName(node),
                    active: active,
                    compressionResistance: active
                        ? .defaultLow - 1
                        : .defaultLow - 9 + Float(index)
                ))
            }
        }
        branchButton.title = branchCount > 0
            ? localizedFormat("trail.branches", Int64(branchCount))
            : localized("trail.details")
        branchButton.isEnabled = !trail.nodes.isEmpty
        setAccessibilityValue(breadcrumbText.isEmpty ? localized("trail.hint") : breadcrumbText)
    }

    private func crumbLabel(
        _ text: String,
        active: Bool,
        compressionResistance: NSLayoutConstraint.Priority
    ) -> NSTextField {
        let label = NSTextField.label(
            text, color: active ? theme.accentColor : theme.foregroundColor, truncating: .byTruncatingMiddle
        )
        label.font = .monospacedSystemFont(ofSize: 10.5, weight: active ? .semibold : .medium)
        label.resists(compression: compressionResistance)
        // A squeezed crumb keeps a short "a_…2" stub instead of vanishing
        // between its arrows; it outranks the active crumb's resistance.
        let stub = label.widthAnchor.constraint(
            greaterThanOrEqualToConstant: min(label.intrinsicContentSize.width, 32)
        )
        stub.priority = .defaultLow - 0.5
        stub.isActive = true
        return label
    }

    private func renderDetail() {
        guard let selectedID, let node = trail.nodes[selectedID] else {
            detailText.stringValue = localized("trail.select")
            restoreButton.isEnabled = false
            readingSetButton.isEnabled = false
            return
        }
        let incoming = incomingEdge(to: selectedID)
        let observed = incoming?.observedAtNavigation?.explanation
        let current = incoming?.currentExplanationID.flatMap { store.value(for: $0) }
        // A frozen display with no live explanation reference is an edge
        // restored from an earlier session: only the display snapshot
        // survived, so it is labeled as historical rather than current.
        let isRestoredEvidence = incoming?.frozenInspectorDisplay != nil
            && incoming?.currentExplanationID == nil
        typealias Section = (font: NSFont, color: NSColor, text: String)
        let headingFont = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        func heading(_ text: String) -> Section { (headingFont, theme.chromeSecondaryColor, text) }
        func body(_ text: String) -> Section { (.systemFont(ofSize: 12.5), theme.foregroundColor, text) }
        func warning(_ text: String) -> Section { (.systemFont(ofSize: 12, weight: .medium), theme.warningColor, text) }
        let gap: Section = (.systemFont(ofSize: 6), theme.foregroundColor, "")
        var sections: [Section] = [
            (cairnSerifFont(ofSize: 20, weight: .medium), theme.foregroundColor, displayName(node)),
            (.monospacedSystemFont(ofSize: 11.5, weight: .regular), theme.chromeSecondaryColor, locationText(node.jump)),
            gap,
            heading(localized("trail.snapshot")),
            node.jump.revision == nil
                ? body(snapshotText(node.jump))
                : (.systemFont(ofSize: 12.5, weight: .medium), theme.histColor, snapshotText(node.jump)),
            gap,
            heading(localized("trail.via")),
            body(incoming.map { causeText($0.cause) } ?? localized("trail.sessionRoot")),
            gap,
            heading(localized("trail.explanation")),
            (.systemFont(ofSize: 11), theme.chromeSecondaryColor, isRestoredEvidence
                ? localized("trail.previousEvidence")
                : localized("trail.frozenEvidence")),
            body(observed.map(explanationText) ?? localized("trail.noExplanation")),
            gap,
            heading(localized("trail.currentEvidence")),
            body(current.map(explanationText) ?? localized("trail.noNewEvidence")),
        ]
        if isRestoredEvidence { sections += [gap, warning(localized("trail.snapshotOnly"))] }
        if let observed, let current, explanationText(observed) != explanationText(current) {
            sections += [gap, warning(localized("trail.changed"))]
        }
        let spaced = NSMutableParagraphStyle()
        spaced.paragraphSpacingBefore = 2
        let text = NSMutableAttributedString()
        for (index, section) in sections.enumerated() {
            let start = text.length
            let end = index == sections.count - 1 ? "" : "\n"
            text.append(section.text + end, section.font, section.color)
            if section.font == headingFont {
                text.addAttributes(
                    [.kern: 0.8, .paragraphStyle: spaced], range: NSRange(location: start, length: text.length - start)
                )
            }
        }
        detailText.attributedStringValue = text
        restoreButton.isEnabled = true
        readingSetButton.isEnabled = path(to: selectedID).dropFirst().contains {
            incomingEdge(to: $0)?.frozenInspectorDisplay != nil
        }
    }

    /// Bar frames in this view's coordinates, plus whether any bar item's
    /// horizontal position is left to the solver.
    var selfTestBarLayout: (breadcrumb: NSRect, badge: NSRect, ambiguous: Bool) {
        (
            convert(breadcrumb.bounds, from: breadcrumb),
            convert(branchButton.bounds, from: branchButton),
            [titleLabel, breadcrumb, branchButton].contains(where: \.hasAmbiguousLayout)
        )
    }

    /// Each breadcrumb label's text, laid-out width, natural width and
    /// whether its position is left to the solver.
    var selfTestCrumbs: [(text: String, width: CGFloat, natural: CGFloat, ambiguous: Bool)] {
        breadcrumb.arrangedSubviews.compactMap { $0 as? NSTextField }.map {
            ($0.stringValue, $0.frame.width, $0.intrinsicContentSize.width, $0.hasAmbiguousLayout)
        }
    }

    /// Row order with each row's lane and branch flag, as drawn.
    var selfTestRowLanes: [(path: String, depth: Int, branchStart: Bool, above: Set<Int>, below: Set<Int>)] {
        rows.compactMap { row in
            trail.nodes[row.id].map {
                ($0.jump.path, row.depth, row.isBranchStart, row.lanesAbove, row.lanesBelow)
            }
        }
    }

    private func flattenedRows() -> [Row] {
        let destinationIDs = Set(trail.edges.map(\.to))
        let first = trail.edges.first?.from
        func order(_ id: TrailNodeID) -> (Int, String) { (id == first ? 0 : 1, trail.nodes[id]?.jump.path ?? "") }
        let roots = trail.nodes.keys.filter { !destinationIDs.contains($0) }.sorted { order($0) < order($1) }
        var result: [Row] = []
        var visited: Set<TrailNodeID> = []
        func append(_ id: TrailNodeID, depth: Int, parentIndex: Int? = nil) {
            guard visited.insert(id).inserted, let node = trail.nodes[id] else { return }
            let parent = incomingEdge(to: id).flatMap { trail.nodes[$0.from] }
            result.append(Row(
                id: id,
                depth: depth,
                crossesSnapshot: parent?.jump.snapshotID != nil
                    && parent?.jump.snapshotID != node.jump.snapshotID,
                parentIndex: parentIndex
            ))
            let index = result.count - 1
            let children = trail.edges.filter { $0.from == id }.map(\.to)
            guard let first = children.first else { return }
            // Reading on is not branching: the first route taken from a node keeps
            // its lane, so later detours never reshuffle what was already drawn.
            // Rows stay in visiting order; later routes indent one lane.
            append(first, depth: depth, parentIndex: index)
            for child in children.dropFirst() {
                let start = result.count
                append(child, depth: depth + 1, parentIndex: index)
                if result.indices.contains(start), result[start].id == child {
                    result[start].isBranchStart = true
                }
            }
        }
        for root in roots { append(root, depth: 0) }
        // A lane continues below row i when the next row at or left of that
        // lane sits on it and is not the start of a new branch.
        for i in result.indices {
            for lane in 0...result[i].depth {
                guard let next = result[(i + 1)...].first(where: { $0.depth <= lane })
                else { continue }
                if next.depth == lane && !next.isBranchStart {
                    result[i].lanesBelow.insert(lane)
                }
            }
        }
        // A branch hangs off its parent's lane: keep that lane open from the
        // parent down to the branch's first row.
        for (j, row) in result.enumerated() where row.isBranchStart {
            guard let parent = row.parentIndex else { continue }
            for i in parent..<j { result[i].lanesBelow.insert(row.depth - 1) }
        }
        for i in result.indices.dropFirst() {
            result[i].lanesAbove = result[i - 1].lanesBelow
        }
        return result
    }

    private var laneCount: Int { (rows.map(\.depth).max() ?? 0) + 1 }

    private func path(to active: TrailNodeID?) -> [TrailNodeID] {
        guard let active else { return [] }
        var result = [active]
        while let from = incomingEdge(to: result[0])?.from, !result.contains(from) { result.insert(from, at: 0) }
        return result
    }

    private func incomingEdge(to id: TrailNodeID) -> TrailEdge? { trail.edges.last { $0.to == id } }

    private func selectCurrentRow() {
        guard let selectedID,
              let row = rows.firstIndex(where: { $0.id == selectedID })
        else { return }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        tableView.scrollRowToVisible(row)
    }

    private func displayName(_ node: TrailNode) -> String {
        if let anchor = node.jump.symbolAnchor, !anchor.isEmpty { return anchor }
        let file = URL(fileURLWithPath: node.jump.path).lastPathComponent
        return node.jump.line > 1 ? "\(file):\(node.jump.line)" : file
    }

    private func locationText(_ jump: JumpRecord) -> String {
        jump.line > 0 ? "\(jump.path):\(jump.line):\(jump.column)" : jump.path
    }

    private func snapshotText(_ jump: JumpRecord) -> String {
        if let revision = jump.revision { return localizedFormat("trail.commit", String(revision.prefix(7))) }
        if let snapshot = jump.snapshotID {
            return localizedFormat("trail.worktreeID", snapshot.rawValue.uuidString.prefix(7).lowercased())
        }
        return localized("trail.worktree")
    }

    private func causeText(_ cause: NavigationCause) -> String {
        switch cause {
        case .fileSelection: localized("trail.open")
        case .outline: localized("trail.outline")
        case .relation: localized("trail.relation")
        case .search: localized("trail.search")
        case .historyReplay: localized("trail.history")
        case .tabActivation: localized("trail.tab")
        case .typeDefinition: localized("trail.typeDefinition")
        }
    }

    private func badge(_ edge: TrailEdge) -> CairnBadgeView.Style? {
        let explanation = edge.currentExplanationID.flatMap { store.value(for: $0) }
            ?? edge.observedAtNavigation?.explanation
        return switch explanation?.trace {
        case nil: nil
        case .verificationOnly, .corroborated: .verified
        case .candidateOnly(let candidate): candidate.certainty == .unresolved ? .unresolved : .inferred
        case .conflict: .inferred
        }
    }

    private func explanationText(
        _ explanation: MaterializedResolutionExplanation
    ) -> String {
        switch explanation.trace {
        case .verificationOnly(let verification):
            return localizedFormat("trail.verifiedExplanation", verification.attribution.provider)
        case .corroborated(let candidate, let verification):
            return localizedFormat("trail.corroboratedExplanation", evidenceText(candidate), verification.attribution.provider)
        case .candidateOnly(let candidate):
            return localizedFormat("trail.inferredExplanation", evidenceText(candidate), completenessText(candidate.completeness))
        case .conflict(let candidate, _):
            return localizedFormat("trail.conflictExplanation", evidenceText(candidate))
        }
    }

    private func evidenceText(_ candidate: CandidateObservation) -> String {
        let values = candidate.evidence.map {
            switch $0 {
            case .lexicalBinding: localized("trail.lexical")
            case .uniqueImport: localized("trail.uniqueImport")
            case .sameFile: localized("trail.sameFile")
            case .nameOnly: localized("trail.nameOnly")
            case .methodNameOnly: localized("trail.methodNameOnly")
            case .receiverType: localized("trail.receiver")
            case .memberBinding: localized("trail.member")
            }
        }
        return values.isEmpty ? localized("trail.candidate") : values.joined(separator: ", ")
    }

    private func completenessText(_ completeness: Completeness) -> String {
        switch completeness {
        case .complete: localized("trail.complete")
        case .partial: localized("trail.partial")
        case .truncated: localized("trail.truncated")
        case .unknown: localized("trail.unknown")
        }
    }

}

@MainActor
private final class ReadingTrailDocumentView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class ReadingTrailCellView: NSTableCellView {
    private let snapshotBoundary = NSTextField.label(size: 9)
    private let gutter = TrailGutterView()
    private let titleLabel = NSTextField.label(truncating: .byTruncatingMiddle)
    private let currentLabel = NSTextField(labelWithString: "")
    private let causeChip = RelationChipView()
    private let snapshotChip = RelationChipView()
    private let badge = RelationChipView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .semibold)
        currentLabel.font = .monospacedSystemFont(ofSize: 9, weight: .semibold)
        currentLabel.resists(hugging: .required)
        let metadata = NSStackView(.horizontal, [causeChip, snapshotChip], spacing: 5, alignment: .centerY)
        let labels = NSStackView(.vertical, [titleLabel, metadata], spacing: 3, alignment: .leading)
        labels.resists(hugging: .defaultLow)
        let row = NSStackView(.horizontal, [labels, badge, currentLabel], spacing: 7, alignment: .centerY)
        place(gutter, top: 0, leading: 4, bottom: 0)
        place(snapshotBoundary, top: 1, trailing: 8)
        place(row, trailing: 10, centerY: 3)
        row.leadingAnchor.constraint(equalTo: gutter.trailingAnchor, constant: 6).isActive = true
        snapshotBoundary.leadingAnchor.constraint(equalTo: row.leadingAnchor).isActive = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func display(
        title: String,
        lanes: TrailGutterView.Lanes,
        cause: String,
        snapshot: String,
        historical: Bool,
        badge style: CairnBadgeView.Style?,
        isCurrent: Bool,
        crossesSnapshot: Bool,
        theme: ReaderTheme
    ) {
        snapshotBoundary.stringValue = crossesSnapshot ? localized("trail.boundary") : ""
        snapshotBoundary.isHidden = !crossesSnapshot
        snapshotBoundary.textColor = theme.histColor
        gutter.nodeColor = isCurrent ? theme.amberMarkColor : historical ? theme.histColor : theme.accentColor
        gutter.haloColor = isCurrent ? theme.amberSoftColor : nil
        gutter.lineColor = theme.accentColor.withAlphaComponent(0.45)
        gutter.boundaryColor = crossesSnapshot ? theme.histColor : nil
        gutter.fillColor = theme.chromeColor
        gutter.lanes = lanes
        titleLabel.stringValue = title
        titleLabel.textColor = theme.foregroundColor
        currentLabel.stringValue = isCurrent ? localized("trail.current") : ""
        currentLabel.textColor = theme.warningColor
        causeChip.display(cause, as: .captured, theme)
        snapshotChip.display(snapshot, as: historical ? .commit : .dispatch, theme)
        let displayBadge = style.map {
            switch $0 {
            case .verified: localized("trail.verified")
            case .unresolved: localized("trail.unresolved")
            default: localized("trail.inferred")
            }
        }
        badge.display(displayBadge, as: style ?? .inferred, theme, dashed: style == .unresolved)
        setAccessibilityLabel(title)
        setAccessibilityValue(
            [cause, snapshot, displayBadge, isCurrent ? localized("trail.currentAX") : nil]
                .compactMap { $0 }.joined(separator: ", ")
        )
    }
}

/// Draws the trail as a path: one lane per branch level, a node on the row's
/// lane, straight lines where a lane continues and a curve where a branch starts.
@MainActor
private final class TrailGutterView: NSView {
    struct Lanes: Equatable {
        var depth = 0
        var count = 1
        var above: Set<Int> = []
        var below: Set<Int> = []
        var isBranchStart = false
    }

    static let laneWidth: CGFloat = 14
    static let inset: CGFloat = 10

    var nodeColor: NSColor = .clear
    var haloColor: NSColor?
    var lineColor: NSColor = .clear
    var boundaryColor: NSColor?
    var fillColor: NSColor = .clear
    /// Set last: redraws with the colours above.
    var lanes = Lanes() {
        didSet {
            widthConstraint.constant = Self.x(forLane: lanes.count - 1) + Self.inset
            widthConstraint.isActive = true
            needsDisplay = true
        }
    }
    private lazy var widthConstraint = widthAnchor.constraint(equalToConstant: 0)

    override var isFlipped: Bool { true }

    static func x(forLane lane: Int) -> CGFloat {
        inset + CGFloat(lane) * laneWidth
    }

    override func draw(_ dirtyRect: NSRect) {
        let midY = bounds.midY
        let x = Self.x(forLane: lanes.depth)
        func line(at x: CGFloat, _ top: CGFloat, _ bottom: CGFloat, color: NSColor? = nil) {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: x, y: top))
            path.line(to: NSPoint(x: x, y: bottom))
            stroke(path, color: color)
        }
        for lane in lanes.above.union(lanes.below) where lane != lanes.depth {
            line(
                at: Self.x(forLane: lane), lanes.above.contains(lane) ? 0 : midY,
                lanes.below.contains(lane) ? bounds.maxY : midY
            )
        }
        if lanes.above.contains(lanes.depth) && !lanes.isBranchStart { line(at: x, 0, midY, color: boundaryColor) }
        if lanes.isBranchStart, lanes.depth > 0 {
            let from = Self.x(forLane: lanes.depth - 1)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: from, y: 0))
            path.curve(
                to: NSPoint(x: x, y: midY),
                controlPoint1: NSPoint(x: from, y: midY * 0.8),
                controlPoint2: NSPoint(x: x, y: midY * 0.4)
            )
            stroke(path, color: boundaryColor)
        }
        if lanes.below.contains(lanes.depth) { line(at: x, midY, bounds.maxY) }
        if let haloColor {
            haloColor.setFill()
            NSBezierPath(ovalIn: NSRect(x: x - 8, y: midY - 8, width: 16, height: 16)).fill()
        }
        let radius: CGFloat = haloColor == nil ? 4 : 5
        let node = NSBezierPath(ovalIn: NSRect(x: x - radius, y: midY - radius, width: radius * 2, height: radius * 2))
        if haloColor == nil {
            fillColor.setFill()
            node.fill()
            nodeColor.setStroke()
            node.lineWidth = 2
            node.stroke()
        } else {
            nodeColor.setFill()
            node.fill()
        }
    }

    /// A line in a colour of its own is dashed.
    private func stroke(_ path: NSBezierPath, color: NSColor?) {
        (color ?? lineColor).setStroke()
        path.lineWidth = 1.5
        if color != nil { path.setLineDash([3, 3], count: 2, phase: 0) }
        path.stroke()
    }
}
