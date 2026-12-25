import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import CodeInsightReaderUI
import Observation
import SwiftUI
import WebKit

/// The guide panel: the saved guide of the file in front, or a button that
/// writes one. While it is written, one line shows what the model reads.
@MainActor
final class GuidePanelController: NSViewController, WKNavigationDelegate, WKScriptMessageHandler {
    let guides: AIGuideModel
    let journeys: AIJourneyModel
    var journeyContext: (() -> String?)?
    var onJourneyStep: ((Int) -> Void)?
    var onJourneyExit: (() -> Void)?
    var onJourneyDismiss: (() -> Void)?
    var onFreeze: (() -> Void)?
    private let mode = NSSegmentedControl(
        labels: [localized("journey.file"), localized("journey.readingSet")],
        trackingMode: .selectOne, target: nil, action: nil)
    private var fileColumn: NSStackView!
    private lazy var journeyHost = NSHostingView(rootView: JourneyView(panel: self, model: journeys))
    private let appModel: AppModel
    /// Project-relative path of a file URL, nil outside the project.
    var projectPath: ((URL) -> String?)?
    /// Opens a project file at byte `start` and marks up to `end`; `playing`
    /// is a step of ▶, which should not pile up history or take focus.
    var onOpen: ((URL, _ start: UInt32?, _ end: UInt32?, _ playing: Bool) -> Void)?
    /// Opens lines of a third-party file a guide cites; `opening` is called
    /// just before the reader switches to it.
    var onOpenSource: ((AISource, ClosedRange<Int>, _ opening: @escaping @MainActor () -> Void) -> Void)?
    var onAsk: ((String) -> Void)?
    var onShowSettings: (() -> Void)?

    private var theme = ReaderTheme(settings: ReaderSettings())
    private let header = NSStackView()
    private let fileLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let actionButton = NSButton()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let settingsButton = NSButton()
    private let draftButton = NSButton()
    /// The page shows the failed run's last draft instead of the saved guide.
    private var showsDraft = false
    private var webView: WKWebView!
    private var shownFile: (url: URL?, snapshot: SnapshotID?)?
    private var renderedKey: String?
    private var updateScheduled = false

    init(guides: AIGuideModel, appModel: AppModel, journeys: AIJourneyModel = AIJourneyModel()) {
        self.journeys = journeys
        self.guides = guides
        self.appModel = appModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = VisibilityView()
        root.wantsLayer = true
        root.onShown = { [weak self] in self?.refresh() }
        // Auto themes change with the system; the page's colors are fixed when built.
        root.onAppearanceChange = { [weak self] in
            self?.renderedKey = nil
            self?.update()
        }

        fileLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        fileLabel.lineBreakMode = .byTruncatingMiddle
        fileLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        actionButton.bezelStyle = .recessed
        actionButton.controlSize = .small
        actionButton.font = .systemFont(ofSize: 11)
        actionButton.target = self
        actionButton.action = #selector(act(_:))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        header.setViews([fileLabel, spacer, spinner, actionButton], in: .leading)
        header.orientation = .horizontal
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 8)
        header.wantsLayer = true

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.lineBreakMode = .byWordWrapping
        statusLabel.maximumNumberOfLines = 6
        statusLabel.cell?.truncatesLastVisibleLine = true
        settingsButton.title = localized("ai.openSettings")
        settingsButton.bezelStyle = .rounded
        settingsButton.controlSize = .small
        settingsButton.target = self
        settingsButton.action = #selector(showSettings(_:))
        draftButton.bezelStyle = .rounded
        draftButton.controlSize = .small
        draftButton.target = self
        draftButton.action = #selector(toggleDraft(_:))
        let statusRow = NSStackView(views: [statusLabel, settingsButton, draftButton])
        statusRow.orientation = .vertical
        statusRow.alignment = .leading
        statusRow.spacing = 6
        statusRow.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        // A wrapping label in a stack view stays one line unless its width is bound.
        statusLabel.widthAnchor.constraint(equalTo: statusRow.widthAnchor, constant: -24).isActive = true

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(WeakHandler(self), name: "cairn")
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityLabel(localized("panel.guide"))

        let column = NSStackView(views: [header, statusRow, webView])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        mode.target = self
        mode.action = #selector(switchGuideMode)
        mode.selectedSegment = 0
        mode.segmentDistribution = .fillEqually
        mode.setAccessibilityIdentifier("guide.mode")
        mode.translatesAutoresizingMaskIntoConstraints = false
        fileColumn = column
        journeyHost.translatesAutoresizingMaskIntoConstraints = false
        journeyHost.sizingOptions = []
        journeyHost.isHidden = true
        root.addSubview(mode)
        root.addSubview(column)
        root.addSubview(journeyHost)
        for view in [header, statusRow, webView] as [NSView] {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        webView.setContentHuggingPriority(.init(1), for: .vertical)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            mode.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            mode.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            mode.topAnchor.constraint(equalTo: root.topAnchor, constant: 8),
            column.topAnchor.constraint(equalTo: mode.bottomAnchor, constant: 8),
            journeyHost.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            journeyHost.trailingAnchor.constraint(equalTo: column.trailingAnchor),
            journeyHost.topAnchor.constraint(equalTo: column.topAnchor),
            journeyHost.bottomAnchor.constraint(equalTo: column.bottomAnchor),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
        applyTheme()
        observe()
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        update()
    }

    @objc private func windowBecameKey(_ note: Notification) {
        guard (note.object as? NSWindow) === view.window else { return }
        refresh()
    }

    func showJourneys() {
        loadViewIfNeeded()
        mode.selectedSegment = 1
        switchGuideMode()
    }

    /// Not while the reader looks at the file guide or the panel is away.
    func openGeneratedJourney() {
        if isShowing, mode.selectedSegment == 1 { onJourneyStep?(0) }
    }

    @objc private func switchGuideMode() {
        fileColumn.isHidden = mode.selectedSegment == 1
        journeyHost.isHidden = !fileColumn.isHidden
        if journeyHost.isHidden {
            onJourneyDismiss?()
        } else if renderedKey != nil {
            // Stop any file-guide playback before it can move the journey reader.
            webView.loadHTMLString("", baseURL: nil)
            renderedKey = nil
        }
        refresh()
    }

    private(set) var readerNote: NSHostingView<JourneyNote>?

    func hideReaderNote() {
        readerNote?.removeFromSuperview()
        readerNote = nil
    }

    func showReaderNote(_ step: Journey.Step, in reader: NSView) {
        hideReaderNote()
        guard let stack = reader as? NSStackView else { return }
        let note = NSHostingView(rootView: JourneyNote(
            panel: self, item: step, canAsk: journeyHost.rootView.blocker == nil))
        note.sizingOptions = []
        note.appearance = view.appearance
        stack.addArrangedSubview(note)
        let height = note.heightAnchor.constraint(equalToConstant: 124)
        height.priority = .defaultHigh
        NSLayoutConstraint.activate([
            height, note.heightAnchor.constraint(lessThanOrEqualTo: stack.heightAnchor, multiplier: 0.36),
        ])
        readerNote = note
        stack.layoutSubtreeIfNeeded()
    }

    func updateJourneyNavigation(active: Bool, exploring: Bool, pending: Bool) {
        var content = journeyHost.rootView
        guard content.active != active || content.exploring != exploring || content.pending != pending else { return }
        content.active = active
        content.exploring = exploring
        content.pending = pending
        journeyHost.rootView = content
    }

    private func refresh() {
        if isShowing, mode.selectedSegment == 1 {
            journeys.show(AISnapshot(model: appModel))
            journeyHost.rootView.blocker = journeys.blocker(project: journeys.snapshot?.root)
        }
        update()
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        guard isViewLoaded else { return }
        applyTheme()
        renderedKey = nil
        update()
    }

    private func applyTheme() {
        view.appearance = cairnAppearance(for: theme.variant)
        readerNote?.appearance = view.appearance
        view.layer?.backgroundColor = theme.backgroundColor.cgColor
        header.layer?.backgroundColor = theme.chromeColor.cgColor
        fileLabel.textColor = theme.chromeSecondaryColor
        statusLabel.textColor = theme.chromeSecondaryColor
    }

    // MARK: Model

    private func observe() {
        withObservationTracking {
            _ = guides.path
            _ = guides.guide
            _ = guides.isStale
            _ = guides.state
            _ = guides.rejectedDraft
            _ = guides.steps
            _ = guides.runningStep
            _ = guides.runningPath
            _ = appModel.selectedFile
            _ = appModel.currentSnapshotID
            _ = appModel.currentRevision
            _ = appModel.fileTree
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.scheduleUpdate()
                self?.observe()
            }
        }
    }

    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.updateScheduled = false
            self?.update()
        }
    }

    /// A hidden panel does no work; showing it catches up with the file in front.
    private var isShowing: Bool { view.window != nil && !view.isHiddenOrHasHiddenAncestor }

    private func update() {
        guard isViewLoaded else { return }
        // Retire a run on project/snapshot changes even when another panel is visible.
        if (journeys.snapshot != nil || (isShowing && mode.selectedSegment == 1)),
           journeys.snapshot?.root != appModel.fileTree?.root.standardizedFileURL
            || journeys.snapshot?.revision != appModel.currentRevision
            || journeys.snapshot?.id != appModel.currentSnapshotID {
            onJourneyDismiss?()
            journeys.show(AISnapshot(model: appModel))
            journeyHost.rootView.blocker = journeys.blocker(project: journeys.snapshot?.root)
        }
        guard isShowing, mode.selectedSegment == 0 else { return }
        followSelectedFile()
        let path = guides.path
        fileLabel.stringValue = path.map { ($0 as NSString).lastPathComponent } ?? ""
        fileLabel.toolTip = path

        let blocker = guides.blocker(project: appModel.projectRoot)
        let runningHere = guides.isRunningHere
        let runningElsewhere = guides.runningPath != nil && !runningHere
        var status: String?
        var showsSettings = false
        switch blocker {
        case .noProject: status = localized("ai.empty.noProject")
        case .needsSettings, .needsKey:
            status = localized("ai.empty.needsSettings")
            showsSettings = true
        case .helperMissing: status = localized("ai.helper.missing")
        case nil: break
        }
        if path == nil { status = localized("guide.noFile") }
        if blocker == nil || runningHere {
            if runningHere {
                status = guides.runningStep.map { AITurnView.describe($0, running: true) }
                    ?? guides.steps.last.map { AITurnView.describe($0) }
                    ?? localized("ai.status.thinking")
            } else if runningElsewhere, let other = guides.runningPath {
                status = localizedFormat("guide.otherFile", (other as NSString).lastPathComponent)
            } else if guides.statePath == path, case .failed(let message) = guides.state {
                let reason = switch message {
                case "roundLimit": localizedFormat("ai.error.roundLimit", AIConversationModel.maxRounds)
                case "contextLimit": localized("ai.error.contextLimit")
                case "noDraft": localized("guide.error.noDraft")
                case "withheldFile": localized("guide.error.withheldFile")
                case "helperMissing": localized("ai.helper.missing")
                case "chatgptSignIn", "chatgptPlanNotShared": AISettingsView.describe(message)
                case let usage where usage.contains("subscription_sharing_usage_limit_exceeded"): localized("ai.error.chatgptUsageLimit")
                case AIHelper.exitedMessage: localized("ai.error.helperExited")
                case AIHelper.streamEndedMessage: localized("ai.error.streamEnded")
                default: message
                }
                status = localized("ai.status.failed") + " " + reason
            } else if guides.statePath == path, guides.state == .cancelled {
                status = localized("ai.status.stopped")
            } else if let guide = guides.guide {
                status = guides.isStale ? localized("guide.stale") : localizedFormat(
                    "guide.written", guide.model,
                    guide.createdAt.formatted(date: .abbreviated, time: .shortened))
            } else if path != nil {
                status = localized("guide.empty")
            }
        }
        statusLabel.stringValue = status ?? ""
        statusLabel.superview?.isHidden = status == nil
        settingsButton.isHidden = !showsSettings
        let rejected = blocker == nil ? guides.rejectedDraft : nil
        if rejected == nil { showsDraft = false }
        draftButton.isHidden = rejected == nil
        draftButton.title = showsDraft
            ? localized("guide.draft.hide") : localizedFormat("guide.draft.show", rejected?.problems.count ?? 0)

        if runningHere { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        let title: String
        if runningHere { title = localized("guide.stop") }
        else { title = localized(guides.guide == nil ? "guide.generate" : "guide.regenerate") }
        actionButton.title = title
        actionButton.setAccessibilityLabel(title)
        actionButton.isEnabled = path != nil && !runningElsewhere
            && (runningHere || blocker == nil)
        render()
    }

    /// Shows the guide of the file in front, from the snapshot it is read in.
    private func followSelectedFile() {
        let url = appModel.selectedFile?.standardizedFileURL
        let snapshotID = appModel.currentSnapshotID
        guard shownFile?.url != url || shownFile?.snapshot != snapshotID else { return }
        guard let url, let path = projectPath?(url),
              let snapshot = AISnapshot(model: appModel, documentation: DashIntegration.installedSource) else {
            shownFile = nil
            if guides.path != nil { guides.showNothing() }
            return
        }
        shownFile = (url, snapshotID)
        guides.show(path: path, in: snapshot)
    }

    /// Rebuilds the page only when the guide or the theme changed.
    private func render() {
        let guide = guides.guide
        let rejected = showsDraft ? guides.rejectedDraft : nil
        let key = rejected.map { "draft|\(guides.path ?? "")|\($0.draft.hashValue)" }
            ?? guide.map { "\($0.path)|\($0.createdAt.timeIntervalSince1970)" } ?? ""
        guard key != renderedKey else { return }
        renderedKey = key
        guard let path = rejected == nil ? guide?.path : guides.path, let text = rejected?.draft ?? guide?.draft,
              let snapshot = guides.snapshot else {
            webView.loadHTMLString("", baseURL: nil)
            return
        }
        let cited = rejected == nil ? guide : nil
        let file = try? GuideFile(path: path, in: snapshot)
        let draft = file.map { GuideDraft.check(text, in: $0).draft }
        var html = ""
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            html = draft.map {
                GuideHTML.page($0, resolve: { text in
                    if case .target(let target) = file?.resolve(text) { target } else { cited?.sourceTarget(text) }
                }, theme: theme, problems: rejected?.problems ?? [], sources: cited?.sources ?? [])
            } ?? ""
        }
        webView.loadHTMLString(html, baseURL: nil)
    }

    // MARK: Actions

    @objc private func act(_ sender: Any?) {
        if guides.isRunningHere { return guides.cancel() }
        guard guides.blocker(project: appModel.projectRoot) == nil else { return update() }
        let zh = Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
        guides.generate(language: zh ? "Simplified Chinese" : "English")
        update()
    }

    @objc private func showSettings(_ sender: Any?) { onShowSettings?() }

    @objc private func toggleDraft(_ sender: Any?) {
        showsDraft.toggle()
        update()
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body as? [String: Any]
        let question = body?["ask"] as? String
        let path = body?["path"] as? String
        let start = (body?["start"] as? NSNumber)?.intValue
        let end = (body?["end"] as? NSNumber)?.intValue
        let playing = body?["play"] as? Bool ?? false
        let source = (body?["source"] as? NSNumber)?.intValue ?? 0
        MainActor.assumeIsolated {
            guard mode.selectedSegment == 0 else { return }
            if let question {
                // The question alone does not say which file it is about. A
                // click in the page of an earlier file can arrive late.
                let shown = (showsDraft ? guides.rejectedDraft?.draft : nil) ?? guides.guide?.draft
                guard let path = guides.path, shown?.contains(question) == true else { return }
                onAsk?(path + "\n" + question)
                return
            }
            if source > 0 {
                // A click in the page of an earlier guide can arrive late.
                guard let cited = guides.guide?.source(source), cited.label == path,
                      let start, let end, start <= end else { return }
                onOpenSource?(cited, start...end) { [weak self] in
                    guard let self else { return }
                    shownFile = (URL(fileURLWithPath: cited.path).standardizedFileURL, appModel.currentSnapshotID)
                }
                return
            }
            // The page is the model's text: only snapshot files open.
            guard let path, let start, let end, let snapshot = guides.snapshot,
                  let path = snapshot.resolve(cited: path)
            else { return }
            let current = snapshot.id == appModel.currentSnapshotID
            // Following the guide's own links keeps the guide in front.
            shownFile = (snapshot.url(of: path).standardizedFileURL, appModel.currentSnapshotID)
            onOpen?(snapshot.url(of: path),
                    current ? snapshot.byteOffset(of: path, line: start) : nil,
                    current ? snapshot.byteOffset(of: path, line: end + 1) : nil, playing)
        }
    }

    /// The page is a string we wrote; nothing navigates away from it.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigationAction.request.url?.absoluteString == "about:blank" ? .allow : .cancel
    }
}

/// WebKit keeps its message handler strongly.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: (any WKScriptMessageHandler)?
    init(_ target: any WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

private final class VisibilityView: NSView {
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
