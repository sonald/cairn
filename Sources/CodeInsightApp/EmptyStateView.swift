import AppKit
import CodeInsightAppModel
import CodeInsightEngine
import CodeInsightReaderCore
import CodeInsightReaderUI

@MainActor
final class EmptyStateView: NSView {
    let titleLabel = NSTextField(labelWithString: "Cairn")
    let taglineLabel = NSTextField(labelWithString: localized("welcome.tagline"))
    let reasonLabel = NSTextField(wrappingLabelWithString: "")
    let markView = NSImageView()
    let openButton = NSButton()
    private let chooseFolderButton = NSButton()
    private let recentStack = NSStackView(.vertical, [], spacing: 4, alignment: .leading)
    private let columns = NSStackView()
    private var recentPaths: [String] = []
    private var recentTrusted: Set<String> = []
    private var recentLastRead: [String: Date] = [:]
    private var isFailure = false
    private let dropHint = NSTextField.label(localized("welcome.dropHint"), size: 11.5)
    private(set) var theme = ReaderTheme(settings: ReaderSettings())

    private let onChooseProject: () -> Void
    private let onOpenRecent: (URL) -> Void
    private let onOpenDropped: (URL) -> Void
    private let onRetry: () -> Void

    init(
        onChooseProject: @escaping () -> Void,
        onOpenRecent: @escaping (URL) -> Void,
        onOpenDropped: @escaping (URL) -> Void,
        onRetry: @escaping () -> Void
    ) {
        self.onChooseProject = onChooseProject
        self.onOpenRecent = onOpenRecent
        self.onOpenDropped = onOpenDropped
        self.onRetry = onRetry
        super.init(frame: .zero)

        registerForDraggedTypes([.fileURL])
        wantsLayer = true

        markView.image = cairnMarkImage(size: CGSize(width: 48, height: 48))
        markView.imageScaling = .scaleNone
        markView.setAccessibilityIdentifier("CairnMark")
        markView.fix(width: 48, height: 48)
        titleLabel.font = cairnSerifFont(ofSize: 34)
        taglineLabel.font = cairnItalicSerifFont(ofSize: 19)
        // Short, bounded failure reason; selectable so it stays copyable.
        reasonLabel.font = .systemFont(ofSize: 13)
        reasonLabel.isSelectable = true
        reasonLabel.resists(hugging: .defaultLow)
        reasonLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 460).isActive = true
        reasonLabel.setAccessibilityLabel(localized("welcome.openFailure"))
        for label in [titleLabel, taglineLabel, reasonLabel, dropHint] { label.alignment = .left }

        openButton.configure(
            label: localized("welcome.open"), bezel: .rounded, target: self, action: #selector(openOrRetry(_:))
        )
        openButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        chooseFolderButton.configure(
            title: localized("welcome.otherFolder"), label: localized("welcome.otherFolderAX"), bezel: .rounded,
            target: self, action: #selector(chooseFolder(_:))
        )

        let actions: [(view: NSView, spacing: CGFloat)] = [
            (markView, 14), (titleLabel, 2), (taglineLabel, 18), (reasonLabel, 16), (openButton, 8),
            (chooseFolderButton, 24), (dropHint, 0),
        ]
        let stack = NSStackView(.vertical, actions.map(\.view), spacing: 0, alignment: .leading)
        for (view, spacing) in actions.dropLast() { stack.setCustomSpacing(spacing, after: view) }
        // Welcome reads as two columns: the wordmark and actions on the left,
        // recent projects on the right; narrow views stack them.
        columns.setViews([stack, recentStack], in: .leading)
        columns.orientation = .horizontal
        columns.alignment = .centerY
        columns.spacing = 72
        recentStack.fix(width: 380)
        place(columns, centerX: 0, centerY: 0)
        NSLayoutConstraint.activate([
            columns.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            columns.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -24),
            columns.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 24),
            columns.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -24),
        ])
        update(recentPaths: [], failed: false, reason: nil)
        apply(theme: theme)
    }

    func apply(theme: ReaderTheme) {
        self.theme = theme
        paint(theme.backgroundColor)
        titleLabel.textColor = theme.foregroundColor
        taglineLabel.textColor = theme.accentColor
        reasonLabel.textColor = theme.chromeSecondaryColor
        dropHint.textColor = theme.chromeSecondaryColor
        rebuildRecents()
    }

    /// Trusted repositories and each project's last reading time, when known.
    func updateRecentStatus(trusted: Set<String>, lastRead: [String: Date]) {
        guard trusted != recentTrusted || lastRead != recentLastRead else { return }
        recentTrusted = trusted
        recentLastRead = lastRead
        rebuildRecents()
    }

    func selfTestRecentTitle(path: String) -> NSAttributedString? {
        recentStack.arrangedSubviews.compactMap { $0 as? NSButton }
            .first { $0.toolTip == path }?.attributedTitle
    }

    override func layout() {
        // Two columns need about 780pt; below that the recents move under the actions.
        let horizontal = bounds.width >= 820
        if (columns.orientation == .horizontal) != horizontal {
            columns.orientation = horizontal ? .horizontal : .vertical
            columns.alignment = horizontal ? .centerY : .leading
            columns.spacing = horizontal ? 72 : 32
        }
        super.layout()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(recentPaths: [String], failed: Bool, reason: String?) {
        isFailure = failed
        titleLabel.stringValue = failed ? localized("welcome.failed") : "Cairn"
        openButton.title = failed ? localized("welcome.retry") : localized("welcome.openShortcut")
        // Fixed ⏎ keycap, registered as panel.openSelection in the key
        // binding table (K0a); the chord application goes through the
        // KeyBindings+AppKit adapter.
        openButton.applyKeyChord(KeyChord(modifiers: [], key: .special(.return)))
        let shownReason = failed ? reason?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        reasonLabel.stringValue = shownReason ?? ""
        reasonLabel.isHidden = shownReason == nil
        chooseFolderButton.isHidden = !failed

        let visiblePaths = Array(recentPaths.prefix(5))
        guard visiblePaths != self.recentPaths else { return }
        self.recentPaths = visiblePaths
        rebuildRecents()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateDropHighlight(for: sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        updateDropHighlight(for: sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        setDropHighlighted(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = draggedURLs(from: sender)
        setDropHighlighted(false)
        guard isAcceptedDrop(urls), let root = urls.first else { return false }
        onOpenDropped(root)
        return true
    }

    @objc private func openOrRetry(_ sender: Any?) { isFailure ? onRetry() : onChooseProject() }
    @objc private func chooseFolder(_ sender: Any?) { onChooseProject() }

    @objc private func openRecent(_ sender: NSButton) {
        guard recentPaths.indices.contains(sender.tag) else { return }
        onOpenRecent(URL(fileURLWithPath: recentPaths[sender.tag], isDirectory: true))
    }

    private func rebuildRecents() {
        recentStack.removeAll()
        recentStack.isHidden = recentPaths.isEmpty
        guard !recentPaths.isEmpty else { return }

        recentStack.addArrangedSubview(NSTextField.label(
            localized("welcome.recent"), size: 10.5, weight: .semibold, color: theme.chromeSecondaryColor
        ))
        for (index, path) in recentPaths.enumerated() {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            let remote = RemoteOrigin(placeholder: url)
            let button = HoverButton(title: "", target: self, action: #selector(openRecent(_:)))
            button.configure(
                label: localizedFormat("welcome.openRecent", RemoteOrigin.displayName(for: url)),
                help: remote?.displayName ?? path, bordered: false
            )
            button.tag = index
            button.imagePosition = .imageLeading
            button.imageScaling = .scaleProportionallyDown
            button.alignment = .left
            button.attributedTitle = recentTitle(path: path, remote: remote)
            button.hoverColor = theme.mossSoftColor
            recentStack.addArrangedSubview(button)
            recentStack.stretch([button])
            button.fix(height: 42)

            Task { @MainActor [weak button] in
                let image = NSWorkspace.shared.icon(forFile: path)
                image.size = NSSize(width: 28, height: 28)
                button?.image = image
            }
        }
    }

    private func updateDropHighlight(
        for sender: any NSDraggingInfo
    ) -> NSDragOperation {
        let accepted = isAcceptedDrop(draggedURLs(from: sender))
        setDropHighlighted(accepted)
        return accepted ? .copy : []
    }

    private func isAcceptedDrop(_ urls: [URL]) -> Bool {
        isAcceptedProjectDrop(urls) || (urls.count == 1 && SharedJourney.isPage(urls[0]))
    }

    private func draggedURLs(from sender: any NSDraggingInfo) -> [URL] {
        let objects = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [NSURL] ?? []
        return objects.map { $0 as URL }
    }

    private func setDropHighlighted(_ highlighted: Bool) {
        layer?.borderWidth = highlighted ? 2 : 0
        layer?.borderColor = highlighted ? theme.accentColor.cgColor : nil
        layer?.cornerRadius = 14
    }

    private func recentTitle(path: String, remote: RemoteOrigin?) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineSpacing = 1
        let title = NSMutableAttributedString()
        func add(_ text: String, _ font: NSFont, _ color: NSColor) { title.append(text, font, color, paragraph) }
        add(remote?.displayName ?? URL(fileURLWithPath: path).lastPathComponent,
            .systemFont(ofSize: 13, weight: .semibold), theme.foregroundColor)
        // Safe is the default; only a trusted repository is worth a mark.
        if recentTrusted.contains(path) {
            add("  \(localized("main.trusted"))", .systemFont(ofSize: 10.5, weight: .semibold), theme.warningColor)
        }
        let detail = remote == nil ? (path as NSString).abbreviatingWithTildeInPath : localized("welcome.remote")
        add("\n" + detail, .monospacedSystemFont(ofSize: 11, weight: .regular), theme.chromeSecondaryColor)
        if let lastRead = recentLastRead[path] {
            add(" · " + RelativeDateTimeFormatter().localizedString(for: lastRead, relativeTo: Date()),
                .systemFont(ofSize: 11), theme.chromeSecondaryColor)
        }
        return title
    }
}

@MainActor
private final class HoverButton: NSButton {
    private var hoverTrackingArea: NSTrackingArea?
    var hoverColor: NSColor = .clear

    override func updateTrackingAreas() {
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        hoverTrackingArea = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        paint(hoverColor, cornerRadius: 6)
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = nil
    }
}
