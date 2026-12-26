import AppKit
import Observation

// Set-up shared by the window's views and panels. A call names only what
// differs from AppKit's own default.

extension NSView {
    /// Adds `view` unless it is already inside, and constrains the sides that
    /// are given: insets count inward, `below` hangs the top edge under
    /// another view, and an omitted side stays free.
    func place(
        _ view: NSView, below upper: NSView? = nil, top: CGFloat? = nil, sides: CGFloat? = nil,
        leading: CGFloat? = nil, trailing: CGFloat? = nil, bottom: CGFloat? = nil,
        centerX: CGFloat? = nil, centerY: CGFloat? = nil, width: CGFloat? = nil, height: CGFloat? = nil
    ) {
        if view.superview !== self { addSubview(view) }
        view.fix(width: width, height: height)
        let edges: [NSLayoutConstraint?] = [
            upper.map { view.topAnchor.constraint(equalTo: $0.bottomAnchor, constant: top ?? 0) }
                ?? top.map { view.topAnchor.constraint(equalTo: topAnchor, constant: $0) },
            (leading ?? sides).map { view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: $0) },
            (trailing ?? sides).map { view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -$0) },
            bottom.map { view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -$0) },
            centerX.map { view.centerXAnchor.constraint(equalTo: centerXAnchor, constant: $0) },
            centerY.map { view.centerYAnchor.constraint(equalTo: centerYAnchor, constant: $0) },
        ]
        NSLayoutConstraint.activate(edges.compactMap { $0 })
    }

    /// Adds `view` over the whole of this one, `inset` from every side.
    func fill(with view: NSView, inset: CGFloat = 0) {
        place(view, top: inset, sides: inset, bottom: inset)
    }

    func fix(width: CGFloat? = nil, height: CGFloat? = nil) {
        translatesAutoresizingMaskIntoConstraints = false
        width.map { widthAnchor.constraint(equalToConstant: $0).isActive = true }
        height.map { heightAnchor.constraint(equalToConstant: $0).isActive = true }
    }

    var frameInWindow: NSRect { convert(bounds, to: nil) }

    func paint(_ color: NSColor?, cornerRadius: CGFloat? = nil) {
        wantsLayer = true
        layer?.backgroundColor = color?.cgColor
        if let cornerRadius { layer?.cornerRadius = cornerRadius }
    }

    /// How readily the view gives up width (`compression`) or takes more (`hugging`).
    func resists(compression: NSLayoutConstraint.Priority? = nil, hugging: NSLayoutConstraint.Priority? = nil) {
        if let compression { setContentCompressionResistancePriority(compression, for: .horizontal) }
        if let hugging { setContentHuggingPriority(hugging, for: .horizontal) }
    }
}

/// Lays its content out from the top, as a scroll view's document needs.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Says when it comes into view and when its appearance changes, including
/// Auto following the system.
final class ReportingView: NSView {
    var onShown: (() -> Void)?
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onShown?() }
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        onShown?()
    }
}

extension NSStackView {
    convenience init(
        _ orientation: NSUserInterfaceLayoutOrientation, _ views: [NSView], spacing: CGFloat? = nil,
        alignment: NSLayoutConstraint.Attribute? = nil, insets: NSEdgeInsets? = nil
    ) {
        self.init(views: views)
        self.orientation = orientation
        if let alignment { self.alignment = alignment }
        if let spacing { self.spacing = spacing }
        if let insets { edgeInsets = insets }
    }

    func removeAll() {
        for view in arrangedSubviews { view.removeFromSuperview() }
    }

    /// Makes `views` as wide as the stack, less `inset`.
    func stretch(_ views: [NSView], inset: CGFloat = 0) {
        for view in views {
            view.widthAnchor.constraint(equalTo: widthAnchor, constant: -inset).isActive = true
        }
    }
}

extension NSTextField {
    static func label(
        _ text: String = "", size: CGFloat? = nil, weight: NSFont.Weight = .regular,
        color: NSColor? = nil, truncating mode: NSLineBreakMode? = nil, wraps: Bool = false
    ) -> NSTextField {
        let label = wraps ? NSTextField(wrappingLabelWithString: text) : NSTextField(labelWithString: text)
        if let size { label.font = .systemFont(ofSize: size, weight: weight) }
        if let color { label.textColor = color }
        if let mode { label.lineBreakMode = mode }
        return label
    }
}

extension NSProgressIndicator {
    /// A small spinner that shows only while it turns.
    static func spinner() -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        return spinner
    }

    func turn(_ on: Bool) {
        if on { startAnimation(nil) } else { stopAnimation(nil) }
    }
}

extension NSScrollView {
    /// Shows `view` without a background or border of its own.
    func show(_ view: NSView, vertical: Bool = true, horizontal: Bool = false, autohides: Bool = false) {
        documentView = view
        hasVerticalScroller = vertical
        hasHorizontalScroller = horizontal
        autohidesScrollers = autohides
        drawsBackground = false
    }
}

extension NSTableView {
    /// Makes this a one-column list without a header, served by `owner`. The
    /// rows of a `plain` list span its width and size themselves.
    func makeList(_ column: String, label: String, owner: NSObject, plain: Bool = true) {
        let column = NSTableColumn(identifier: .init(column))
        column.resizingMask = .autoresizingMask
        addTableColumn(column)
        headerView = nil
        if let outline = self as? NSOutlineView {
            outline.outlineTableColumn = column
            outline.dataSource = owner as? NSOutlineViewDataSource
            outline.delegate = owner as? NSOutlineViewDelegate
        } else {
            dataSource = owner as? NSTableViewDataSource
            delegate = owner as? NSTableViewDelegate
        }
        if plain {
            style = .plain
            rowSizeStyle = .custom
            intercellSpacing = .zero
        }
        setAccessibilityLabel(label)
    }
}

/// A row whose selection shows a theme color instead of the system accent.
final class ThemedRowView: NSTableRowView {
    var selectionColor: NSColor = .selectedContentBackgroundColor {
        didSet { needsDisplay = true }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        selectionColor.setFill()
        bounds.fill()
    }
}

extension NSTableView {
    func themedRow(_ selectionColor: NSColor) -> ThemedRowView {
        let identifier = NSUserInterfaceItemIdentifier("ThemedRow")
        let row = makeView(withIdentifier: identifier, owner: nil) as? ThemedRowView ?? ThemedRowView()
        row.identifier = identifier
        row.selectionColor = selectionColor
        return row
    }
}

/// Return opens the selection and Escape leaves the list.
final class KeyboardOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onReturn?()
        case 53: onEscape?()
        default: super.keyDown(with: event)
        }
    }
}

extension NSMutableAttributedString {
    func append(_ text: String, _ font: NSFont, _ color: NSColor, _ paragraph: NSParagraphStyle? = nil) {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        attributes[.paragraphStyle] = paragraph
        append(NSAttributedString(string: text, attributes: attributes))
    }
}

extension NSImage {
    convenience init?(symbol: String, _ description: String? = nil) {
        self.init(systemSymbolName: symbol, accessibilityDescription: description)
    }
}

extension NSControl {
    func act(on target: AnyObject?, _ action: Selector?) {
        self.target = target
        self.action = action
    }
}

extension NSButton {
    /// Sets what is given and leaves the rest. `help` is the tooltip and,
    /// unless `label` says otherwise, the spoken label. A title and a symbol
    /// stand side by side.
    func configure(
        title: String? = nil, symbol: String? = nil, label: String? = nil, help: String? = nil,
        size: CGFloat? = nil, weight: NSFont.Weight = .regular, bezel: NSButton.BezelStyle? = nil,
        bordered: Bool = true, small: Bool = false, target: AnyObject? = nil, action: Selector? = nil
    ) {
        let spoken = label ?? help
        if let title { self.title = title }
        if let symbol {
            image = NSImage(symbol: symbol, spoken)
            if title?.isEmpty == false { imagePosition = .imageLeading }
        }
        if let spoken { setAccessibilityLabel(spoken) }
        if let help { toolTip = help }
        if let size { font = .systemFont(ofSize: size, weight: weight) }
        if let bezel { bezelStyle = bezel }
        if !bordered { isBordered = false }
        if small { controlSize = .small }
        if let target { self.target = target }
        if let action { self.action = action }
    }
}

extension NSMenuItem {
    convenience init(
        _ title: String, _ action: Selector? = nil, target: AnyObject? = nil,
        value: Any? = nil, on: Bool = false, enabled: Bool = true
    ) {
        self.init(title: title, action: action, keyEquivalent: "")
        self.target = target
        representedObject = value
        state = on ? .on : .off
        isEnabled = enabled
    }
}

extension NSPopover {
    /// Holds `view` until a click outside it.
    convenience init(_ view: NSView) {
        self.init()
        behavior = .transient
        contentViewController = NSViewController()
        contentViewController?.view = view
    }
}

extension NSAlert {
    convenience init(_ message: String, detail: String = "", buttons: String...) {
        self.init()
        messageText = message
        informativeText = detail
        for button in buttons { addButton(withTitle: button) }
    }

    /// Runs the alert on `window`; `confirmed` follows its first button.
    func ask(in window: NSWindow?, confirmed: @escaping @MainActor () -> Void) {
        guard let window else { return }
        beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { confirmed() }
        }
    }
}

extension NSPasteboard {
    static func copy(_ text: String) {
        general.clearContents()
        general.setString(text, forType: .string)
    }
}

/// Calls `changed` once, after the next change to any observed state that
/// `reading` touches. To keep watching, `changed` observes again.
@MainActor
func observing(_ reading: () -> Void, changed: @escaping @MainActor () -> Void) {
    withObservationTracking(reading) { Task { @MainActor in changed() } }
}
