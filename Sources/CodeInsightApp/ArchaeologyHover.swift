import AppKit
import CodeInsightReaderCore

/// A transparent sibling of the scroll view. Ordinary clicks and drags still
/// belong to the text system and the ruler, even while the preview is visible.
final class ArchaeologyHover: NSView {
    var context: (() -> (ReaderDocument, String, [(line: Int, rect: NSRect)])?)?
    var choose: ((Int, String) -> Void)?
    private let clock = NSButton()
    private let choices = NSView()
    private var pending: Task<Void, Never>?
    private var line = 0
    private var ranges: [(key: String, lines: ClosedRange<Int>)] = []
    private var highlighted = 0
    private var rows: [(line: Int, rect: NSRect)] = []
    private var waitingForMenu = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect,
            .mouseEnteredAndExited, .mouseMoved, .enabledDuringMouseDrag], owner: self))
        clock.image = NSImage(systemSymbolName: "clock.arrow.circlepath", accessibilityDescription: localized("app.menu.archaeology"))
        clock.isBordered = false
        clock.contentTintColor = .white
        clock.wantsLayer = true
        clock.layer?.backgroundColor = NSColor.systemTeal.blended(withFraction: 0.45, of: .black)?.cgColor
        clock.layer?.cornerRadius = 11
        clock.target = self
        clock.action = #selector(selectScope(_:))
        clock.setAccessibilityIdentifier("arch.hover.clock")
        choices.wantsLayer = true
        choices.layer?.cornerRadius = 11
        choices.layer?.borderWidth = 1
        choices.layer?.shadowOpacity = 0.16
        choices.layer?.shadowRadius = 8
        choices.layer?.shadowOffset = NSSize(width: 0, height: -2)
        addSubview(clock)
        addSubview(choices)
        dismiss()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        dismiss()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        dismiss()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func mouseExited(with event: NSEvent) { dismiss() }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard NSEvent.pressedMouseButtons == 0, bounds.contains(point) else { dismiss(); return }
        if !choices.isHidden, choices.frame.contains(point) {
            let local = choices.convert(point, from: self)
            if let button = choices.subviews.first(where: { $0.frame.contains(local) }) as? NSButton {
                highlight(button.tag)
            }
            return
        }
        if !clock.isHidden, clock.frame.insetBy(dx: -4, dy: -2).contains(point) {
            guard choices.isHidden, !waitingForMenu else { return }
            waitingForMenu = true
            pending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(210))
                guard !Task.isCancelled else { return }
                self?.choices.isHidden = false
            }
            return
        }
        if !clock.isHidden, choices.isHidden, !waitingForMenu,
           rows.contains(where: { $0.line == line && $0.rect.contains(point) }) { return }
        dismiss()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(380))
            guard !Task.isCancelled, NSEvent.pressedMouseButtons == 0,
                  let self, self.window != nil else { return }
            self.show(at: point)
        }
    }

    @objc func viewportChanged(_ notification: Notification) { dismiss() }

    func dismiss() {
        pending?.cancel()
        waitingForMenu = false
        clock.isHidden = true
        choices.isHidden = true
        if !rows.isEmpty { rows.removeAll(); needsDisplay = true }
    }

    private func show(at point: NSPoint) {
        guard bounds.width > 220, bounds.height > 145,
              let (doc, file, visible) = context?(),
              let hit = visible.first(where: { $0.rect.contains(point) }) else { return }
        line = hit.line
        rows = visible
        let table = doc.lineTable
        ranges = [("line", line...line)]
        var labels = [localized("arch.hover.line") + "   L\(line)"]
        let function = doc.outlineFacets.lazy.filter { $0.kind == .fn || $0.kind == .method }.last {
            guard let from = table.lineColumn(at: $0.range.lowerBound),
                  let to = table.lineColumn(at: $0.range.upperBound) else { return false }
            return Int(from.line) <= hit.line && Int(to.line) >= hit.line
        }
        if let function, let from = table.lineColumn(at: function.range.lowerBound),
           let to = table.lineColumn(at: function.range.upperBound) {
            ranges.append(("fn", Int(from.line)...Int(to.line)))
            labels.append(function.name + "   L\(from.line)–\(to.line)")
        }
        clock.tag = ranges.count - 1
        ranges.append(("file", 1...max(1, table.lineStarts.count)))
        labels.append(localized("arch.hover.file") + "   " + file)
        clock.frame = NSRect(x: 2, y: max(0, min(bounds.height - 22, hit.rect.midY - 11)), width: 22, height: 22)
        clock.isHidden = false
        let rowHeight = min(54, (bounds.height - 44) / CGFloat(labels.count))
        let height = CGFloat(labels.count) * rowHeight + 38
        let width = min(bounds.width - 34, 304)
        choices.frame = NSRect(x: 25, y: max(3, min(bounds.height - height - 3, hit.rect.midY - height + 44)),
                               width: width, height: height)
        choices.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        choices.layer?.borderColor = NSColor.separatorColor.cgColor
        choices.subviews.forEach { $0.removeFromSuperview() }
        let heading = NSTextField(labelWithString: localized("arch.hover.title"))
        heading.font = .systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        heading.frame = NSRect(x: 14, y: height - 26, width: width - 28, height: 18)
        choices.addSubview(heading)
        for (index, title) in labels.enumerated() {
            let button = NSButton(title: title, target: self, action: #selector(selectScope(_:)))
            let symbol = ["line": "text.alignleft", "fn": "function"][ranges[index].key] ?? "doc"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageLeading
            button.frame = NSRect(x: 7, y: height - 30 - CGFloat(index + 1) * rowHeight,
                                  width: width - 14, height: rowHeight)
            button.contentTintColor = .systemTeal
            if rowHeight >= 46 {
                let parts = title.components(separatedBy: "   ")
                let caption = NSMutableAttributedString(string: "   " + parts[0], attributes: [
                    .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.labelColor
                ])
                caption.append(NSAttributedString(string: "\n   " + parts.dropFirst().joined(separator: "   "),
                    attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]))
                button.attributedTitle = caption
            }
            button.tag = index
            button.isBordered = false
            button.alignment = .left
            button.lineBreakMode = .byTruncatingMiddle
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.setAccessibilityIdentifier("arch.hover." + ranges[index].key)
            choices.addSubview(button)
        }
        highlight(clock.tag)
    }

    private func highlight(_ index: Int) {
        highlighted = index
        for case let button as NSButton in choices.subviews {
            button.layer?.backgroundColor = button.tag == index ? NSColor.systemTeal.withAlphaComponent(0.15).cgColor : nil
        }
        needsDisplay = true
    }

    @objc private func selectScope(_ sender: NSButton) {
        guard !clock.isHidden, ranges.indices.contains(sender.tag) else { return }
        dismiss()
        choose?(line, ranges[sender.tag].key)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !rows.isEmpty else { return }
        var stripe = NSRect.null
        for row in rows where ranges[highlighted].lines.contains(row.line) {
            NSColor.systemTeal.withAlphaComponent(row.line == line ? 0.17 : 0.06).setFill()
            row.rect.fill()
            stripe = stripe.union(row.rect)
        }
        guard !stripe.isNull else { return }
        NSColor.systemTeal.setFill()
        NSBezierPath(roundedRect: NSRect(x: 25, y: stripe.minY, width: 2, height: stripe.height),
                     xRadius: 1, yRadius: 1).fill()
    }
}
