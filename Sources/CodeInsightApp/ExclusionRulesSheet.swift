import AppKit
import CodeInsightAppModel
import CodeInsightCore

/// Sheet for the open project's exclusion rules: built-in skips shown
/// read-only, the user's rules edited one per line.
@MainActor
final class ExclusionRulesSheet: NSWindowController {
    private let editor = NSTextView()
    private let onSave: ([String]) -> Void

    init(rules: ProjectPathRules, onSave: @escaping ([String]) -> Void) {
        self.onSave = onSave
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = localized("rules.title")
        window.minSize = NSSize(width: 420, height: 320)
        super.init(window: window)
        configure(lines: rules.lines)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func list(_ directories: [String]) -> String {
        directories.map { $0 + "/" }.joined(separator: "  ")
    }

    private func configure(lines: [String]) {
        let title = NSTextField.label(localized("rules.title"), size: 15, weight: .semibold)
        let explanation = NSTextField.label(localized("rules.explain"), size: 12, color: .secondaryLabelColor, wraps: true)
        let defaults = NSTextField.label(localizedFormat(
            "rules.defaults",
            Self.list(ProjectPathRules.alwaysSkippedDirectories + ProjectPathRules.defaultSkippedDirectories),
            Self.list(ProjectPathRules.outputDirectories)
        ), color: .secondaryLabelColor, wraps: true)
        defaults.font = .monospacedSystemFont(ofSize: 11, weight: .regular)

        editor.string = lines.joined(separator: "\n")
        editor.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.allowsUndo = true
        editor.setAccessibilityLabel(localized("rules.title"))
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        let scroll = NSScrollView()
        scroll.documentView = editor
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true

        let cancel = NSButton(title: localized("rules.cancel"), target: self, action: #selector(cancel(_:)))
        cancel.applyKeyChord(KeyChord(modifiers: [], key: .special(.escape)))
        let save = NSButton(title: localized("rules.save"), target: self, action: #selector(save(_:)))
        save.applyKeyChord(KeyChord(modifiers: [], key: .special(.return)))
        let buttons = NSStackView(.horizontal, [NSView(), cancel, save], spacing: 8)
        let stack = NSStackView(.vertical, [title, explanation, defaults, scroll, buttons], spacing: 10, alignment: .leading,
                                insets: NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16))
        stack.stretch([explanation, defaults, scroll, buttons], inset: 32)
        let content = NSView()
        content.fill(with: stack)
        window?.contentView = content
        window?.initialFirstResponder = editor
    }

    @objc private func cancel(_ sender: Any?) {
        close(returning: .cancel)
    }

    @objc private func save(_ sender: Any?) {
        let lines = editor.string.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let trimmed = Array(lines.reversed().drop { $0.isEmpty }.reversed())
        close(returning: .OK)
        onSave(trimmed)
    }

    private func close(returning response: NSApplication.ModalResponse) {
        guard let window else { return }
        if let parent = window.sheetParent {
            parent.endSheet(window, returnCode: response)
        } else {
            window.orderOut(nil)
        }
    }
}
