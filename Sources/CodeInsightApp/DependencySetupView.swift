import AppKit
import CodeInsightAppModel
import CodeInsightExact

/// The top of the Exact status popover when dependencies are missing:
/// what is missing, the command that installs them, and the one action
/// Cairn offers for it.
final class DependencySetupView: NSView {
    var onFetch: () -> Void = {}
    var onCancel: () -> Void = {}

    private let note = NSTextField.label(size: 11, color: .secondaryLabelColor, wraps: true)
    private let directoryLabel = NSTextField.label(size: 10, color: .tertiaryLabelColor, truncating: .byTruncatingHead)
    private let commandLabel = NSTextField.label(truncating: .byTruncatingTail)
    private let actionButton = NSButton()
    private let cancelButton = NSButton()
    private let spinner = NSProgressIndicator.spinner()
    private let failure = NSTextField.label(size: 11, color: .systemRed, wraps: true)
    private var setup: DependencySetup?
    private var fetch: AppModel.DependencyFetch?

    init() {
        super.init(frame: .zero)
        let icon = NSImageView(image: NSImage(symbol: "shippingbox") ?? NSImage())
        icon.contentTintColor = .systemOrange
        let header = NSStackView(
            .horizontal, [icon, NSTextField.label(localized("main.deps.title"), size: 13, weight: .semibold)], spacing: 6)
        let summary = NSTextField.label(localized("main.deps.summary"), size: 11, color: .secondaryLabelColor, wraps: true)

        commandLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        commandLabel.isSelectable = true
        commandLabel.resists(compression: .defaultLow)
        let copy = NSButton()
        copy.configure(symbol: "doc.on.doc", help: localized("main.deps.copy"), bordered: false,
                       target: self, action: #selector(copyCommand(_:)))
        let commandRow = NSStackView(.horizontal, [commandLabel, copy], spacing: 6)
        let card = NSStackView(.vertical, [directoryLabel, commandRow], spacing: 2, alignment: .leading,
                               insets: NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 6))
        card.paint(.quaternaryLabelColor.withAlphaComponent(0.12), cornerRadius: 6)

        actionButton.configure(bezel: .rounded, small: true, target: self, action: #selector(performAction(_:)))
        // Fixed ⏎ default action, applied through the adapter (CI gate K0a).
        actionButton.applyKeyChord(KeyChord(modifiers: [], key: .special(.return)))
        cancelButton.configure(title: localized("main.deps.cancel"), bezel: .rounded, small: true,
                               target: self, action: #selector(cancel(_:)))
        let actions = NSStackView(.horizontal, [actionButton, spinner, cancelButton], spacing: 8)
        let stack = NSStackView(.vertical, [header, summary, card, note, failure, actions], spacing: 8, alignment: .leading)
        fill(with: stack)
        stack.stretch([card, summary, note, failure])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(setup: DependencySetup, fetch: AppModel.DependencyFetch?) {
        self.setup = setup
        self.fetch = fetch
        directoryLabel.stringValue = (setup.directory.path as NSString).abbreviatingWithTildeInPath
        commandLabel.stringValue = "$ " + setup.command
        commandLabel.toolTip = setup.command
        let running = fetch == .running
        let fetchedHere = fetch == .finished(setup.directory)
        failure.stringValue = if case let .failed(reason) = fetch { reason } else { "" }
        failure.isHidden = failure.stringValue.isEmpty
        let go = setup.command.hasPrefix("go ")
        if !setup.runsInApp {
            note.stringValue = localized(setup.command.hasPrefix("cargo") ? "main.deps.note.unlocked"
                : go ? "main.deps.note.unlocked.go" : "main.deps.note.terminal")
            actionButton.title = localized("main.deps.open.terminal")
        } else if fetchedHere {
            note.stringValue = localized(go ? "main.deps.note.remaining.go" : "main.deps.note.remaining")
        } else {
            note.stringValue = localized(go ? "main.deps.note.fetch.go" : "main.deps.note.fetch")
            actionButton.title = localized(running ? "main.deps.fetching"
                : fetch == nil ? "main.deps.fetch" : "main.deps.retry")
        }
        actionButton.isHidden = setup.runsInApp && fetchedHere
        actionButton.isEnabled = !running
        cancelButton.isHidden = !running
        spinner.turn(running)
    }

    @objc private func copyCommand(_ sender: Any?) {
        if let setup { NSPasteboard.copy(setup.command) }
    }

    @objc private func performAction(_ sender: Any?) {
        guard let setup else { return }
        if setup.runsInApp {
            onFetch()
            return
        }
        // The command is on the clipboard; Terminal opens in its directory
        // (a remote project's command carries its own `cd` over ssh).
        copyCommand(nil)
        guard let terminal = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: "com.apple.Terminal"
        ) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        if setup.isRemote {
            NSWorkspace.shared.openApplication(at: terminal, configuration: configuration)
        } else {
            NSWorkspace.shared.open([setup.directory], withApplicationAt: terminal, configuration: configuration)
        }
    }

    @objc private func cancel(_ sender: Any?) {
        onCancel()
    }
}
