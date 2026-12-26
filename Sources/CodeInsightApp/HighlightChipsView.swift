import AppKit
import CodeInsightAppModel
import CodeInsightReaderCore
import CodeInsightReaderUI

/// Status-bar strip listing highlighted names: color number, name, count in
/// the focused file, and a remove button. Hidden while nothing is highlighted.
@MainActor
final class HighlightChipsView: NSStackView {
    struct Item: Equatable {
        let name: String
        let slot: UInt8
        /// nil while the focused reader is still preparing identifiers.
        let count: Int?
    }

    var onReveal: ((String, Bool) -> Void)?
    var onRemove: ((String) -> Void)?
    var onClearAll: (() -> Void)?

    private var items: [Item] = []
    private var theme = ReaderTheme(settings: ReaderSettings())

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 6
        isHidden = true
        setHuggingPriority(.defaultHigh, for: .horizontal)
        setAccessibilityLabel(localized("main.highlight.strip"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(_ items: [Item], theme: ReaderTheme) {
        guard items != self.items || theme != self.theme else { return }
        self.items = items
        self.theme = theme
        rebuild()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        rebuild()
    }

    private func rebuild() {
        isHidden = items.isEmpty
        // Layer colors are CGColors: resolve the dynamic theme colors now.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            setViews(items.map(chip(for:)) + (items.isEmpty ? [] : [clearButton()]), in: .leading)
        }
    }

    private func chip(for item: Item) -> NSView {
        let swatch = NSTextField.label(String(item.slot), color: theme.foregroundColor)
        swatch.font = .monospacedDigitSystemFont(ofSize: 9, weight: .medium)
        swatch.alignment = .center
        swatch.paint(theme.highlightColor(slot: item.slot), cornerRadius: 3)
        swatch.fix(width: 14, height: 12)

        let name = NSButton()
        name.configure(title: item.name, label: localizedFormat("main.highlight.chip.ax", item.name, Int64(item.slot)),
                       help: localized("main.highlight.next.help"), bordered: false,
                       target: self, action: #selector(reveal(_:)))
        name.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        name.contentTintColor = theme.foregroundColor
        name.identifier = NSUserInterfaceItemIdentifier(item.name)

        let count = NSTextField.label(item.count.map(String.init) ?? "–", color: theme.chromeTertiaryColor)
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        let remove = NSButton()
        remove.configure(title: "×", label: localizedFormat("main.highlight.remove.ax", item.name),
                         help: localized("main.highlight.remove"), size: 12, bordered: false,
                         target: self, action: #selector(remove(_:)))
        remove.contentTintColor = theme.chromeTertiaryColor
        remove.identifier = NSUserInterfaceItemIdentifier(item.name)

        let stack = NSStackView(.horizontal, [swatch, name, count, remove], spacing: 4, alignment: .centerY,
                                insets: NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 2))
        stack.paint(theme.backgroundColor, cornerRadius: 9)
        stack.layer?.borderWidth = 1
        stack.layer?.borderColor = theme.chromeDividerColor.cgColor
        stack.toolTip = localized("main.highlight.lexical.help")
        stack.fix(height: 18)
        return stack
    }

    private func clearButton() -> NSView {
        let button = NSButton()
        button.configure(title: localized("main.highlight.clear"), size: 11, bordered: false,
                         target: self, action: #selector(clearAll(_:)))
        button.contentTintColor = theme.accentColor
        return button
    }

    @objc private func reveal(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) == true
        onReveal?(name, backwards)
    }

    @objc private func remove(_ sender: NSButton) {
        guard let name = sender.identifier?.rawValue else { return }
        onRemove?(name)
    }

    @objc private func clearAll(_ sender: Any?) {
        onClearAll?()
    }
}
