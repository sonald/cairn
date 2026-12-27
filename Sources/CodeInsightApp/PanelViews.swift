import AppKit
import CodeInsightAppModel
import CodeInsightReaderCore
import CodeInsightReaderUI

/// Pasteboard type carried by a panel title-bar drag (`PanelID` raw value).
let panelPasteboardType = NSPasteboard.PasteboardType("dev.cairn.panel")

/// A movable panel: a title bar (title, accessories, ⋯ menu, ×) above the
/// hosted view. The title bar is the drag source; the panel's own view is
/// never rebuilt while it moves between zones.
@MainActor
final class PanelChromeView: NSView, NSDraggingSource {
    let id: PanelID
    weak var host: MainWindowController?
    private let header = NSView()
    private let titleLabel: NSTextField
    private let moreButton = NSButton()
    private let closeButton = NSButton()
    private let divider = NSView()
    private var accessories: [NSButton] = []
    private var pendingDrag: NSEvent?
    static let headerHeight: CGFloat = 26

    /// Minimum height: along the dividers of a side zone, and the least a
    /// bottom zone keeps for it (soft).
    var minimumHeight: CGFloat {
        switch id {
        case .context: 120
        case .search, .docs, .ai, .guide: 240
        default: 80
        }
    }

    /// Minimum width: the least a side zone keeps for it (soft), and along
    /// the dividers of the bottom zone.
    var minimumWidth: CGFloat { [.relations, .search, .docs, .ai, .guide].contains(id) ? 300 : 180 }

    /// Minimum size along `zone`'s stacking axis.
    func minimumLength(in zone: PanelZone) -> CGFloat { zone == .bottom ? minimumWidth : minimumHeight }

    init(id: PanelID, title: String, content: NSView, accessories: [NSButton] = []) {
        self.id = id
        titleLabel = .label(title, size: 11.5, weight: .semibold, truncating: .byTruncatingTail)
        self.accessories = accessories
        super.init(frame: .zero)
        titleLabel.resists(compression: .defaultLow, hugging: .defaultLow)
        for (button, symbol, help, action) in [
            (moreButton, "ellipsis", localized("panel.options"), #selector(showOptions(_:))),
            (closeButton, "xmark", localized("panel.close"), #selector(closePanel(_:))),
        ] {
            button.configure(symbol: symbol, help: help, bordered: false, small: true, target: self, action: action)
            button.fix(width: 20)
        }
        let stack = NSStackView(
            .horizontal, [titleLabel] + accessories + [moreButton, closeButton], spacing: 4,
            insets: NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
        )
        stack.setCustomSpacing(8, after: titleLabel)
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        header.fill(with: stack)
        place(header, top: 0, sides: 0, height: Self.headerHeight)
        place(divider, below: header, sides: 0, height: 1)
        place(content, below: divider, sides: 0, bottom: 0)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(theme: ReaderTheme) {
        paint(theme.chromeColor)
        header.paint(theme.chromeHeaderColor)
        divider.paint(theme.chromeDividerColor)
        titleLabel.textColor = theme.foregroundColor
        for button in [moreButton, closeButton] + accessories {
            button.contentTintColor = theme.chromeSecondaryColor
        }
    }

    // MARK: Title-bar menu

    @objc private func showOptions(_ sender: NSButton) {
        guard let host else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let zone = host.panelLayout.zone(of: id).zone
        let bottom = zone == .bottom
        func item(_ title: String, _ action: Selector, _ enabled: Bool = true) -> NSMenuItem {
            NSMenuItem(title, action, target: self, enabled: enabled)
        }
        menu.items = [
            item(localized("panel.move.left"), #selector(panelMoveLeft(_:)), zone != .left),
            item(localized("panel.move.right"), #selector(panelMoveRight(_:)), zone != .right),
            item(localized("panel.move.bottom"), #selector(panelMoveBottom(_:)), !bottom),
            item(localized(bottom ? "panel.move.leftward" : "panel.move.up"), #selector(panelMoveUp(_:)),
                 host.canShiftPanel(id, by: -1)),
            item(localized(bottom ? "panel.move.rightward" : "panel.move.down"), #selector(panelMoveDown(_:)),
                 host.canShiftPanel(id, by: 1)),
            .separator(),
            item(localized("panel.close"), #selector(closePanel(_:))),
        ]
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 4), in: sender)
    }

    @objc private func panelMoveLeft(_ sender: Any?) { host?.movePanel(id, to: .left) }
    @objc private func panelMoveRight(_ sender: Any?) { host?.movePanel(id, to: .right) }
    @objc private func panelMoveBottom(_ sender: Any?) { host?.movePanel(id, to: .bottom) }
    @objc private func panelMoveUp(_ sender: Any?) { host?.shiftPanel(id, by: -1) }
    @objc private func panelMoveDown(_ sender: Any?) { host?.shiftPanel(id, by: 1) }
    @objc private func closePanel(_ sender: Any?) { host?.setPanelVisible(id, false) }

    // MARK: Dragging source

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard header.frame.contains(point) else { return super.mouseDown(with: event) }
        pendingDrag = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pendingDrag else { return super.mouseDragged(with: event) }
        let a = start.locationInWindow, b = event.locationInWindow
        guard hypot(b.x - a.x, b.y - a.y) >= 3 else { return }
        pendingDrag = nil
        let item = NSPasteboardItem()
        item.setString(id.rawValue, forType: panelPasteboardType)
        let dragItem = NSDraggingItem(pasteboardWriter: item)
        // Only the title bar travels with the pointer, at its own frame.
        let image = NSImage(size: header.bounds.size)
        if let rep = header.bitmapImageRepForCachingDisplay(in: header.bounds) {
            header.cacheDisplay(in: header.bounds, to: rep)
            image.addRepresentation(rep)
        }
        dragItem.setDraggingFrame(header.frame, contents: image)
        beginDraggingSession(with: [dragItem], event: start, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        if pendingDrag == nil { super.mouseUp(with: event) }
        pendingDrag = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        host?.panelDragBegan()
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        host?.panelDragEnded()
    }
}

/// One zone: panels stacked in a split view (top to bottom in a side zone,
/// left to right in the bottom zone), and the drop target for panel drags.
/// Drop positions are computed in the split view's own (flipped)
/// coordinates: the upper (or left) half of a panel drops before it.
@MainActor
final class PanelZoneView: NSView, NSSplitViewDelegate {
    let zone: PanelZone
    weak var host: MainWindowController?
    let split = DividerTrackingSplitView()
    private let indicator = NSView()
    private let dropLabel = NSTextField.label(localized("panel.drop.here"), size: 11)
    private var dropIndex = 0
    private var minimumSizeConstraint: NSLayoutConstraint?
    private(set) var panels: [PanelChromeView] = []
    /// Panels sit side by side in the bottom zone.
    private var sideBySide: Bool { zone == .bottom }

    init(zone: PanelZone) {
        self.zone = zone
        super.init(frame: .zero)
        split.isVertical = zone == .bottom
        split.dividerStyle = .thin
        split.delegate = self
        split.onDividerDragEnded = { [weak self] in self?.host?.dividerDragEnded() }
        fill(with: split)
        indicator.isHidden = true
        addSubview(indicator)
        dropLabel.alignment = .center
        dropLabel.isHidden = true
        place(dropLabel, centerX: 0, centerY: 0)
        // Soft: a small window squeezes the zone rather than growing.
        let minimum = (sideBySide ? heightAnchor : widthAnchor).constraint(greaterThanOrEqualToConstant: 0)
        minimum.priority = .init(rawValue: 495)
        minimumSizeConstraint = minimum
        NSLayoutConstraint.activate([
            dropLabel.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -8), minimum,
        ])
        registerForDraggedTypes([panelPasteboardType])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func apply(theme: ReaderTheme) {
        paint(theme.chromeColor)
        indicator.paint(theme.accentColor)
        dropLabel.textColor = theme.chromeSecondaryColor
    }

    /// Replaces the stacked panels; callers skip zones whose list is unchanged.
    func setPanels(_ next: [PanelChromeView]) {
        for view in panels where view.superview === split {
            view.removeFromSuperview()
        }
        panels = next
        next.forEach(split.addArrangedSubview)
        for index in next.indices { split.setHoldingPriority(.init(rawValue: 250), forSubviewAt: index) }
        dropLabel.isHidden = !next.isEmpty
        minimumSizeConstraint?.constant = next.map { sideBySide ? $0.minimumHeight : $0.minimumWidth }.max() ?? 0
        split.adjustSubviews()
    }

    /// Panel sizes along the stacking axis.
    var measuredHeights: [Double] { panels.map { Double(sideBySide ? $0.frame.width : $0.frame.height) } }

    /// Sets panel sizes along the stacking axis from shares summing to 1,
    /// raising panels below their minimum when the zone has room for all
    /// minimums.
    func applyHeights(_ fractions: [Double]) {
        guard panels.count > 1, fractions.count == panels.count else { return }
        layoutSubtreeIfNeeded()
        let length = sideBySide ? split.bounds.width : split.bounds.height
        let available = length - split.dividerThickness * CGFloat(panels.count - 1)
        guard available > 0 else { return }
        var heights = fractions.map { CGFloat($0) * available }
        let minimums = panels.map { $0.minimumLength(in: zone) }
        if minimums.reduce(0, +) <= available {
            let deficit = zip(heights, minimums).map { max(0, $1 - $0) }.reduce(0, +)
            heights = zip(heights, minimums).map { max($0, $1) }
            let slack = zip(heights, minimums).map { $0 - $1 }
            let total = slack.reduce(0, +)
            if deficit > 0, total > 0 {
                heights = zip(heights, slack).map { $0 - deficit * $1 / total }
            }
        }
        var position: CGFloat = 0
        for index in 0..<(panels.count - 1) {
            position += heights[index]
            split.setPosition(position, ofDividerAt: index)
            position += split.dividerThickness
        }
    }

    // MARK: NSSplitViewDelegate

    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard panels.indices.contains(dividerIndex) else { return proposedMinimumPosition }
        let panel = panels[dividerIndex]
        let start = sideBySide ? panel.frame.minX : panel.frame.minY
        return max(proposedMinimumPosition, start + panel.minimumLength(in: zone))
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard panels.indices.contains(dividerIndex + 1) else { return proposedMaximumPosition }
        let panel = panels[dividerIndex + 1]
        let end = sideBySide ? panel.frame.maxX : panel.frame.maxY
        return min(proposedMaximumPosition, end - panel.minimumLength(in: zone) - splitView.dividerThickness)
    }

    func splitView(_ splitView: NSSplitView, canCollapseSubview subview: NSView) -> Bool { false }

    // MARK: Drop target

    private func dragIsOurs(_ sender: NSDraggingInfo) -> Bool {
        (sender.draggingSource as? PanelChromeView)?.window === window
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard dragIsOurs(sender) else { return [] }
        let point = split.convert(sender.draggingLocation, from: nil)
        let views = split.arrangedSubviews
        let line: NSRect
        if sideBySide {
            dropIndex = views.firstIndex { point.x < $0.frame.midX } ?? views.count
            let x = dropIndex < views.count ? views[dropIndex].frame.minX : (views.last?.frame.maxX ?? split.bounds.midX)
            line = NSRect(x: x - 1, y: 4, width: 2, height: max(split.bounds.height - 8, 0))
        } else {
            dropIndex = views.firstIndex { point.y < $0.frame.midY } ?? views.count
            let y = dropIndex < views.count ? views[dropIndex].frame.minY : (views.last?.frame.maxY ?? split.bounds.midY)
            line = NSRect(x: 4, y: y - 1, width: max(split.bounds.width - 8, 0), height: 2)
        }
        indicator.frame = split.convert(line, to: self)
        indicator.isHidden = false
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { indicator.isHidden = true }

    override func draggingEnded(_ sender: NSDraggingInfo) { indicator.isHidden = true }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        indicator.isHidden = true
        guard dragIsOurs(sender),
              let raw = sender.draggingPasteboard.string(forType: panelPasteboardType),
              let id = PanelID(rawValue: raw)
        else { return false }
        host?.dropPanel(id, in: zone, beforeShownIndex: dropIndex)
        return true
    }
}

/// A split view that reports when the user finishes dragging a divider.
/// NSSplitView tracks a divider drag synchronously inside `mouseDown`, and
/// only divider clicks reach it (its panes take their own), so returning from
/// `super` ends the drag. Layout passes, window resizes and `setPosition`
/// never come through here; their resize notifications look the same as a
/// drag's, which is why they cannot identify one.
@MainActor
final class DividerTrackingSplitView: NSSplitView {
    var onDividerDragEnded: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onDividerDragEnded?()
    }
}

/// The panel's name in its title bar and in View → Panels.
func panelTitle(_ id: PanelID) -> String {
    switch id {
    case .files: localized("main.files")
    case .outline: localized("main.outline")
    case .relations: localized("app.menu.relations")
    case .context: localized("main.context")
    case .search: localized("panel.query.results")
    case .docs: localized("panel.docs")
    case .symbols: localized("panel.symbols")
    case .ai: localized("panel.ai")
    case .guide: localized("panel.guide")
    }
}
