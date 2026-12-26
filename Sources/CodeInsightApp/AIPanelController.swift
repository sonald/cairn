import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightReaderCore
import CodeInsightReaderUI
import Observation

/// The AI panel: a conversation about the snapshot, one question after
/// another. A question asked from the code starts another conversation below
/// a divider; the earlier ones stay to be read. Under each question is one
/// line for the reading (the current step, then a summary; it unfolds into
/// the steps, whose code opens) and the answer, whose citations open the code.
@MainActor
final class AIPanelController: NSViewController, NSTextViewDelegate {
    let conversation: AIConversationModel
    private let appModel: AppModel
    /// Opens `path` (project-relative) at a byte offset in the reader.
    var onOpen: ((URL, UInt32?) -> Void)?
    /// Opens lines of a third-party file an answer cites.
    var onOpenSource: ((AISource, ClosedRange<Int>) -> Void)?
    var onCollect: ((AIConversationModel.Turn) -> Void)?
    /// What the reader shows, sent with a question that brings no code.
    var readerContext: (() -> AIConversationModel.ReaderContext?)?
    var onShowSettings: (() -> Void)?

    private var theme = ReaderTheme(settings: ReaderSettings())
    private let header = NSStackView()
    private let snapshotLabel = NSTextField(labelWithString: "")
    private let newButton = NSButton()
    /// Shown while questions use a ChatGPT plan, as OpenAI's guidelines ask.
    private let usageButton = NSButton()
    private let scrollView = NSScrollView()
    private let turnsStack = NSStackView()
    private let placeholder = NSTextField(wrappingLabelWithString: "")
    private let placeholderButton = NSButton()
    private let inputScroll = NSScrollView()
    /// A scroll view's own layer border does not draw; this plain view carries it.
    private let inputBox = NSView()
    private let input = AIInputTextView()
    private let sendButton = NSButton()
    private var turnViews: [AITurnView] = []
    private var updateScheduled = false

    init(conversation: AIConversationModel, appModel: AppModel) {
        self.conversation = conversation
        self.appModel = appModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true

        snapshotLabel.font = .systemFont(ofSize: 11)
        snapshotLabel.lineBreakMode = .byTruncatingTail
        snapshotLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        newButton.title = localized("ai.new")
        newButton.bezelStyle = .recessed
        newButton.controlSize = .small
        newButton.font = .systemFont(ofSize: 11)
        newButton.target = self
        newButton.action = #selector(newConversation(_:))
        newButton.setAccessibilityLabel(localized("ai.new"))
        usageButton.title = localized("settings.chatgpt.usage")
        usageButton.isBordered = false
        usageButton.font = .systemFont(ofSize: 11)
        usageButton.contentTintColor = .linkColor
        usageButton.target = self
        usageButton.action = #selector(manageUsage(_:))
        usageButton.toolTip = ChatGPTAccount.usageURL.absoluteString
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        header.setViews([snapshotLabel, spacer, usageButton, newButton], in: .leading)
        header.orientation = .horizontal
        header.spacing = 6
        header.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 8)
        header.wantsLayer = true

        turnsStack.orientation = .vertical
        turnsStack.alignment = .leading
        turnsStack.spacing = 18
        turnsStack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 16, right: 12)
        placeholder.font = .systemFont(ofSize: 12)
        placeholder.alignment = .left
        placeholderButton.bezelStyle = .rounded
        placeholderButton.controlSize = .small
        placeholderButton.title = localized("ai.openSettings")
        placeholderButton.target = self
        placeholderButton.action = #selector(showSettings(_:))
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        turnsStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(turnsStack)
        scrollView.documentView = document
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.automaticallyAdjustsContentInsets = false
        NSLayoutConstraint.activate([
            turnsStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            turnsStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            turnsStack.topAnchor.constraint(equalTo: document.topAnchor),
            turnsStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
        ])

        input.delegate = self
        input.isRichText = false
        input.allowsUndo = true
        input.font = .systemFont(ofSize: 13)
        input.textContainerInset = NSSize(width: 4, height: 6)
        input.isVerticallyResizable = true
        input.autoresizingMask = [.width]
        input.textContainer?.widthTracksTextView = true
        input.onSubmit = { [weak self] in self?.send(nil) }
        input.setAccessibilityLabel(localized("ai.input"))
        input.placeholder = localized("ai.input.placeholder")
        inputScroll.documentView = input
        inputScroll.hasVerticalScroller = true
        inputScroll.autohidesScrollers = true
        inputScroll.borderType = .noBorder
        inputScroll.drawsBackground = false
        inputScroll.translatesAutoresizingMaskIntoConstraints = false
        inputBox.wantsLayer = true
        inputBox.layer?.cornerRadius = 7
        inputBox.layer?.borderWidth = 1
        inputBox.addSubview(inputScroll)
        NSLayoutConstraint.activate([
            inputScroll.leadingAnchor.constraint(equalTo: inputBox.leadingAnchor, constant: 1),
            inputScroll.trailingAnchor.constraint(equalTo: inputBox.trailingAnchor, constant: -1),
            inputScroll.topAnchor.constraint(equalTo: inputBox.topAnchor, constant: 1),
            inputScroll.bottomAnchor.constraint(equalTo: inputBox.bottomAnchor, constant: -1),
        ])
        sendButton.bezelStyle = .regularSquare
        sendButton.isBordered = false
        sendButton.imageScaling = .scaleProportionallyUpOrDown
        sendButton.target = self
        sendButton.action = #selector(send(_:))
        let inputRow = NSStackView(views: [inputBox, sendButton])
        inputRow.orientation = .horizontal
        inputRow.alignment = .bottom
        inputRow.spacing = 6
        inputRow.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 10, right: 10)

        let column = NSStackView(views: [header, scrollView, inputRow])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(column)
        for view in [header, scrollView, inputRow] {
            view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            column.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            column.topAnchor.constraint(equalTo: root.topAnchor),
            column.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            inputScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 34),
            inputScroll.heightAnchor.constraint(lessThanOrEqualToConstant: 110),
            sendButton.widthAnchor.constraint(equalToConstant: 26),
            sendButton.heightAnchor.constraint(equalToConstant: 26),
        ])
        scrollView.setContentHuggingPriority(.init(1), for: .vertical)
        let preferredInput = inputScroll.heightAnchor.constraint(equalToConstant: 34)
        preferredInput.priority = .defaultLow
        preferredInput.isActive = true
        input.onHeightChange = { [weak self] height in
            preferredInput.constant = min(max(height, 34), 110)
            self?.view.layoutSubtreeIfNeeded()
        }
        view = root
        applyTheme()
        observe()
        // Settings and the key live outside the model; coming back from the
        // Settings window is when they change.
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowBecameKey(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        update()
    }

    @objc private func manageUsage(_ sender: Any?) {
        NSWorkspace.shared.open(ChatGPTAccount.usageURL)
    }

    @objc private func windowBecameKey(_ note: Notification) {
        guard (note.object as? NSWindow) === view.window else { return }
        update()
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        guard isViewLoaded else { return }
        applyTheme()
        update()
    }

    private func applyTheme() {
        view.appearance = cairnAppearance(for: theme.variant)
        view.layer?.backgroundColor = theme.backgroundColor.cgColor
        header.layer?.backgroundColor = theme.chromeColor.cgColor
        snapshotLabel.textColor = theme.chromeSecondaryColor
        placeholder.textColor = theme.chromeSecondaryColor
        input.textColor = theme.foregroundColor
        input.insertionPointColor = theme.foregroundColor
        input.backgroundColor = .clear
        input.drawsBackground = false
        inputBox.layer?.borderColor = theme.chromeTertiaryColor.cgColor
        for view in turnViews { view.theme = theme }
    }

    func focusInput() {
        view.window?.makeFirstResponder(input)
    }

    // MARK: Model

    private func observe() {
        withObservationTracking {
            _ = conversation.turns
            _ = conversation.pendingSearch
            _ = appModel.projectRoot
            _ = appModel.fileTree
            _ = appModel.snapshotPhase
            _ = appModel.currentSnapshotID
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.scheduleUpdate()
                self?.observe()
            }
        }
    }

    /// Streaming changes the answer many times a second; render at most ~12×/s.
    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            self?.updateScheduled = false
            self?.update()
        }
    }

    private func update() {
        guard isViewLoaded else { return }
        // A conversation belongs to the project it was asked in.
        if let root = conversation.snapshot?.root,
           root.standardizedFileURL.path != appModel.projectRoot?.standardizedFileURL.path {
            conversation.reset()
        }
        let turns = conversation.turns
        // Without its index a version cannot say where code went.
        let shown = appModel.snapshotPhase == .fullReady ? appModel.currentSnapshotID : nil
        if let shown { conversation.compareAnswers(with: shown, AISnapshot(model: appModel)) }
        let pinnedToBottom = isScrolledToBottom
        while turnViews.count > turns.count { turnViews.removeLast().removeFromSuperview() }
        for (index, turn) in turns.enumerated() {
            if index == turnViews.count {
                let view = AITurnView(theme: theme)
                view.onOpen = { [weak self] path, line in self?.open(path: path, line: line, turn: index) }
                view.onOpenEvidence = { [weak self] evidence in self?.open(evidence, turn: index) }
                view.onCollect = { [weak self] turn in
                    guard let self, conversation.snapshot?.root.standardizedFileURL == appModel.projectRoot?.standardizedFileURL,
                          conversation.turns.contains(where: { $0.id == turn.id && $0.startedAt == turn.startedAt })
                    else { return }
                    onCollect?(turn)
                }
                view.onLink = { [weak self] url in self?.openLink(url, turn: index) }
                view.onAskAgain = { [weak self] in self?.askAgain(turn: index) }
                turnsStack.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: turnsStack.widthAnchor, constant: -24).isActive = true
                turnViews.append(view)
            }
            turnViews[index].show(turn, divided: index > 0 && turn.startsConversation,
                                  pendingSearch: index == turns.count - 1 ? conversation.pendingSearch : nil)
            turnViews[index].show(turn.difference?.snapshot == shown ? turn.difference : nil,
                                  in: AITurnView.name(of: appModel.currentRevision), canAskAgain: turn.startsConversation)
        }
        // Only an empty panel explains what is missing; checking is not free.
        if turns.isEmpty || placeholder.superview != nil { updatePlaceholder(isEmpty: turns.isEmpty) }
        updateHeader()
        updateSendButton()
        // Follows the answer only while the reader stays at the end; asking scrolls there.
        if pinnedToBottom { scrollToBottom() }
    }

    private func updateHeader() {
        let settings = AIProviderSettings.load()
        var parts: [String] = []
        if let snapshot = conversation.snapshot {
            parts.append(AITurnView.name(of: snapshot.revision))
        }
        if !settings.model.isEmpty { parts.append(settings.model) }
        // Requests count against the plan; say so where the model is named.
        if settings.wireProtocol == .chatGPT { parts.append(localized("ai.chatgpt.plan")) }
        usageButton.isHidden = settings.wireProtocol != .chatGPT
        snapshotLabel.stringValue = parts.joined(separator: " · ")
        newButton.isEnabled = !conversation.turns.isEmpty
    }

    private func updatePlaceholder(isEmpty: Bool) {
        let blocker = conversation.blocker(project: appModel.projectRoot)
        // A ready, empty panel says nothing: the question field is enough.
        let text: String?
        var showsSettings = false
        switch blocker {
        case .noProject: text = localized("ai.empty.noProject")
        case .needsSettings, .needsKey:
            text = localized("ai.empty.needsSettings")
            showsSettings = true
        case .helperMissing: text = localized("ai.helper.missing")
        case nil: text = nil
        }
        if isEmpty, let text {
            placeholder.stringValue = text
            if placeholder.superview == nil { turnsStack.insertArrangedSubview(placeholder, at: 0) }
            if showsSettings, placeholderButton.superview == nil {
                turnsStack.insertArrangedSubview(placeholderButton, at: 1)
            } else if !showsSettings {
                placeholderButton.removeFromSuperview()
            }
        } else {
            placeholder.removeFromSuperview()
            placeholderButton.removeFromSuperview()
        }
    }

    private func updateSendButton() {
        let running = conversation.isRunning
        let name = running ? "stop.circle.fill" : "arrow.up.circle.fill"
        let label = localized(running ? "ai.stop" : "ai.send")
        sendButton.image = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 20, weight: .regular))
        sendButton.contentTintColor = theme.accentColor
        sendButton.toolTip = label
        sendButton.setAccessibilityLabel(label)
    }

    private var isScrolledToBottom: Bool {
        guard let document = scrollView.documentView else { return true }
        return scrollView.contentView.bounds.maxY >= document.frame.height - 24
    }

    private func scrollToBottom() {
        view.layoutSubtreeIfNeeded()
        guard let document = scrollView.documentView else { return }
        let y = max(0, document.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    // MARK: Asking

    /// Asks `question` (or what is typed). One about a selection always
    /// starts a new conversation: it brings its own code, on the snapshot
    /// showing now.
    func ask(_ question: String? = nil, about selection: AIConversationModel.Selection? = nil,
             newConversation: Bool = false) {
        let text = (question ?? input.string).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard conversation.blocker(project: appModel.projectRoot) == nil else {
            update()
            return
        }
        if question == nil { input.string = "" }
        input.didChangeText()
        conversation.ask(text, about: selection, newConversation: newConversation || selection != nil,
                         reader: selection == nil ? readerContext?() : nil,
                         snapshot: AISnapshot(model: appModel, documentation: DashIntegration.installedSource))
        update()
        scrollToBottom()
    }

    /// Asks a question again about the version showing now.
    private func askAgain(turn index: Int) {
        guard conversation.turns.indices.contains(index) else { return }
        if conversation.blocker(project: appModel.projectRoot) == nil {
            conversation.askAgain(conversation.turns[index],
                                  snapshot: AISnapshot(model: appModel, documentation: DashIntegration.installedSource))
        }
        update()
        scrollToBottom()
    }

    @objc private func send(_ sender: Any?) {
        if conversation.isRunning { conversation.cancel() } else { ask() }
    }

    @objc private func newConversation(_ sender: Any?) {
        conversation.reset()
        focusInput()
    }

    @objc private func showSettings(_ sender: Any?) { onShowSettings?() }

    // MARK: Opening code

    private func snapshot(ofTurn index: Int) -> AISnapshot? {
        conversation.turns.indices.contains(index) ? conversation.turns[index].snapshot : nil
    }

    /// Offsets are from the snapshot the turn read; while another one is
    /// showing the file opens without them.
    private func offsetsApply(to snapshot: AISnapshot) -> Bool { snapshot.id == appModel.currentSnapshotID }

    private func open(_ evidence: AIEvidence, turn: Int) {
        guard let snapshot = snapshot(ofTurn: turn) else { return }
        if let number = evidence.source {
            if let source = snapshot.sources?[number] { open(source, lines: evidence.startLine...evidence.endLine) }
            return
        }
        onOpen?(snapshot.url(of: evidence.path), offsetsApply(to: snapshot) ? evidence.byteOffset : nil)
    }

    private func open(_ source: AISource, lines: ClosedRange<Int>) {
        if source.retrieved == nil { onOpenSource?(source, lines) } else if let page = URL(string: source.path) { confirmOpening(page) }
    }

    /// Links in the answer are the model's text: only snapshot files open.
    private func open(path: String, line: Int?, turn: Int) {
        guard let snapshot = snapshot(ofTurn: turn), let path = snapshot.resolve(cited: path) else { return }
        let offset = line.flatMap { offsetsApply(to: snapshot) ? snapshot.byteOffset(of: path, line: $0) : nil }
        onOpen?(snapshot.url(of: path), offset)
    }

    private func openLink(_ url: URL, turn: Int) {
        if url.scheme == "cairn-ai", url.host() == "source" {
            guard let cited = AISourceCitation.exactly(url.lastPathComponent),
                  let source = snapshot(ofTurn: turn)?.sources?[cited.number],
                  let lines = cited.lines(in: source) else { return }
            open(source, lines: lines)
            return
        }
        if let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme) {
            confirmOpening(url)
        } else if let cited = Self.citation(in: url) {
            open(path: cited.path, line: cited.line, turn: turn)
        }
    }

    /// The link's text and address both come from the model, and an address
    /// can carry code it read: show it whole, and open it only on a click.
    private func confirmOpening(_ url: URL) {
        guard let window = view.window else { return }
        let alert = Self.linkAlert(url)
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
        }
    }

    static func linkAlert(_ url: URL) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = localizedFormat("ai.link.confirm", url.host() ?? "")
        alert.informativeText = url.absoluteString
        alert.addButton(withTitle: localized("ai.link.open"))
        alert.addButton(withTitle: localized("ai.link.cancel"))
        return alert
    }

    /// Models also cite as Markdown links: `[a.py:12](a.py:12)`,
    /// `(a.py#L12)` or `(a.py)`. A path that no snapshot file has is
    /// dropped when opened.
    static func citation(in url: URL) -> (path: String, line: Int?)? {
        guard let text = url.relativeString.removingPercentEncoding else { return nil }
        let parts = text.split(separator: "#", maxSplits: 1).map(String.init)
        guard let match = parts[0].wholeMatch(of: /(.+?)(?::(\d+)(?:\s*[-–]\s*\d+)?)?/) else { return nil }
        let fragmentLine = parts.count > 1 ? parts[1].wholeMatch(of: /L(\d+)(?:-L?\d+)?/).flatMap { Int($0.1) } : nil
        return (String(match.1), match.2.flatMap { Int($0) } ?? fragmentLine)
    }
}

// MARK: - One question

@MainActor
final class AITurnView: NSStackView, NSTextViewDelegate {
    var theme: ReaderTheme { didSet { lastAnswer = nil } }
    var onOpen: ((String, Int) -> Void)?
    var onOpenEvidence: ((AIEvidence) -> Void)?
    var onLink: ((URL) -> Void)?
    var onCollect: ((AIConversationModel.Turn) -> Void)?
    var onAskAgain: (() -> Void)?
    private var completedTurn: AIConversationModel.Turn?
    private let collect = NSButton()

    @objc private func collectAnswer() {
        if let completedTurn { onCollect?(completedTurn) }
    }

    private let question = NSTextField(wrappingLabelWithString: "")
    /// Above the first question of a conversation that follows another.
    private let divider = NSStackView()
    private let dividerLabel = NSTextField(labelWithString: "")
    /// The selection a question was asked about; opens it.
    private let selection = NSButton()
    private var shownSelection: AIConversationModel.Selection?
    /// One line for the reading: the current step while it runs, then a
    /// summary; clicking it lists the steps, and the code read opens from there.
    private let activity = NSButton()
    private let spinner = NSProgressIndicator()
    private let activityRow = NSStackView()
    private let steps = NSStackView()
    /// A web search that waits for a yes: its exact words, and the answers.
    private let searchBox = NSStackView()
    private let searchTitle = NSTextField(wrappingLabelWithString: "")
    private let searchWords = NSTextField(wrappingLabelWithString: "")
    private var pendingSearch: AIWebRequest?
    private var expanded = false
    private let answer = AIAnswerTextView(usingTextLayoutManager: false)
    /// What of the code the answer cites is different in the version showing now.
    private let differenceBox = NSStackView()
    private let differenceText = NSTextField(wrappingLabelWithString: "")
    private let askAgain = NSButton()
    private let status = NSTextField(wrappingLabelWithString: "")
    private var lastAnswer: String?
    private var shownSteps: [AIToolStep] = []
    private var shownEvidence: [AIEvidence] = []
    /// The script steps opened to their code, by position.
    private var openScripts: Set<Int> = []

    init(theme: ReaderTheme) {
        self.theme = theme
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        question.font = .systemFont(ofSize: 13, weight: .semibold)
        question.isSelectable = true
        activity.isBordered = false
        activity.imagePosition = .imageLeading
        activity.imageHugsTitle = true
        activity.target = self
        activity.action = #selector(toggleSteps)
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        activityRow.orientation = .horizontal
        activityRow.spacing = 4
        activityRow.addArrangedSubview(activity)
        activityRow.addArrangedSubview(spinner)
        activity.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        steps.orientation = .vertical
        steps.alignment = .leading
        steps.spacing = 2
        steps.edgeInsets = NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 0)
        steps.isHidden = true
        searchTitle.font = .systemFont(ofSize: 11)
        searchTitle.stringValue = localizedFormat("ai.web.confirm", AIWeb.serviceName)
        searchWords.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        searchWords.isSelectable = true
        // No default button: ↩ belongs to the question field.
        let answers = NSStackView(views: [
            ("ai.web.search", #selector(searchOnce)), ("ai.web.searchAll", #selector(searchAll)), ("ai.web.decline", #selector(declineSearch)),
        ].map { key, action in
            let button = NSButton(title: localized(key), target: self, action: action)
            button.bezelStyle = .rounded
            button.controlSize = .small
            return button
        })
        answers.spacing = 6
        searchBox.orientation = .vertical
        searchBox.alignment = .leading
        searchBox.spacing = 6
        searchBox.setViews([searchTitle, searchWords, answers], in: .top)
        for label in [searchTitle, searchWords] {
            label.widthAnchor.constraint(equalTo: searchBox.widthAnchor).isActive = true
        }
        differenceText.font = .systemFont(ofSize: 11)
        differenceText.isSelectable = true
        askAgain.bezelStyle = .rounded
        askAgain.controlSize = .small
        askAgain.target = self
        askAgain.action = #selector(askAgainNow)
        differenceBox.orientation = .vertical
        differenceBox.alignment = .leading
        differenceBox.spacing = 6
        differenceBox.setViews([differenceText, askAgain], in: .top)
        differenceText.widthAnchor.constraint(equalTo: differenceBox.widthAnchor).isActive = true
        differenceBox.isHidden = true
        status.font = .systemFont(ofSize: 11)
        answer.isEditable = false
        answer.isSelectable = true
        answer.drawsBackground = false
        answer.textContainerInset = .zero
        answer.textContainer?.lineFragmentPadding = 0
        answer.textContainer?.widthTracksTextView = true
        answer.isVerticallyResizable = false
        answer.delegate = self
        answer.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        answer.setAccessibilityLabel(localized("ai.answer"))
        selection.isBordered = false
        selection.alignment = .left
        selection.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        selection.target = self
        selection.action = #selector(openSelection)
        selection.toolTip = localized("ai.card.open")
        collect.title = localized("readingSet.add")
        collect.target = self
        collect.action = #selector(collectAnswer)
        collect.controlSize = .small
        dividerLabel.font = .systemFont(ofSize: 11)
        dividerLabel.setContentHuggingPriority(.required, for: .horizontal)
        let line = NSBox()
        line.boxType = .separator
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        divider.orientation = .horizontal
        // The separator has no width of its own; only .fill stretches it.
        divider.distribution = .fill
        divider.addArrangedSubview(dividerLabel)
        divider.addArrangedSubview(line)
        for view in [divider, selection, question, activityRow, steps, searchBox, answer, differenceBox, status, collect] as [NSView] {
            addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
        }
        setCustomSpacing(4, after: activityRow)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func searchOnce() { pendingSearch?.decide(.search) }
    @objc private func searchAll() { pendingSearch?.decide(.searchAll) }
    @objc private func declineSearch() { pendingSearch?.decide(.decline) }

    @objc private func askAgainNow() { onAskAgain?() }

    @objc private func toggleSteps() {
        expanded.toggle()
        steps.isHidden = !expanded
        updateActivityImage()
    }

    private func updateActivityImage() {
        let name = expanded ? "chevron.down" : "chevron.right"
        activity.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
        activity.contentTintColor = theme.chromeSecondaryColor
        activity.setAccessibilityValue(localized(expanded ? "ai.steps.expanded" : "ai.steps.collapsed"))
    }

    @objc private func openSelection() {
        guard let shownSelection else { return }
        onOpen?(shownSelection.path, shownSelection.startLine)
    }

    static func name(of revision: String?) -> String {
        revision.map { String($0.prefix(7)) } ?? localized("ai.snapshot.worktree")
    }

    /// Says what of the code the answer cites is not the same in `version`; nothing while all of
    /// it is. A question that follows another means little without it, so only the first of a
    /// conversation is offered again.
    func show(_ difference: AICitedCode.Difference?, in version: String, canAskAgain: Bool) {
        let text = difference.flatMap { Self.describe($0, in: version) }
        differenceBox.isHidden = text == nil
        differenceText.stringValue = text ?? ""
        differenceText.textColor = theme.chromeSecondaryColor
        askAgain.title = localizedFormat("ai.difference.askAgain", version)
        askAgain.isHidden = !canAskAgain
    }

    static func describe(_ difference: AICitedCode.Difference, in version: String) -> String? {
        let parts = [("ai.difference.changed", difference.changed), ("ai.difference.missing", difference.missing)].compactMap { (key, names) -> String? in
            guard !names.isEmpty else { return nil }
            let first = names.prefix(4).joined(separator: localized("panel.symbols.listSeparator"))
            return localizedFormat(key, names.count > 4 ? localizedFormat("ai.difference.more", first, names.count - 4) : first)
        }
        return parts.isEmpty ? nil : localizedFormat("ai.difference", version, parts.joined(separator: localized("ai.difference.separator")))
    }

    func show(_ turn: AIConversationModel.Turn, divided: Bool, pendingSearch: AIWebRequest? = nil) {
        self.pendingSearch = pendingSearch
        searchBox.isHidden = pendingSearch == nil
        searchWords.stringValue = pendingSearch?.query ?? ""
        searchTitle.textColor = theme.chromeSecondaryColor
        searchWords.textColor = theme.foregroundColor
        divider.isHidden = !divided
        dividerLabel.stringValue = localized("ai.new") + " · " + Self.name(of: turn.snapshot.revision)
        dividerLabel.textColor = theme.chromeSecondaryColor
        completedTurn = turn.state == .done && !turn.answer.isEmpty ? turn : nil
        collect.isHidden = completedTurn == nil
        shownSelection = turn.selection
        if let picked = turn.selection {
            let lines = picked.startLine == picked.endLine ? "\(picked.startLine)" : "\(picked.startLine)–\(picked.endLine)"
            // Another commit's lines are not the reader's: name it, and do not link.
            let isElsewhere = picked.revision != nil || picked.isFromEarlierTree
            let version = isElsewhere ? " @ " + (picked.revision ?? Self.name(of: nil)) : ""
            selection.attributedTitle = NSAttributedString(string: "\(picked.path):\(lines)\(version)", attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: isElsewhere ? theme.chromeSecondaryColor : theme.accentColor,
            ])
            selection.isEnabled = !isElsewhere
            selection.toolTip = isElsewhere ? nil : localized("ai.card.open")
        }
        selection.isHidden = turn.selection == nil
        question.stringValue = turn.question
        question.textColor = theme.foregroundColor
        showActivity(turn)
        if turn.answer != lastAnswer {
            lastAnswer = turn.answer
            let rendered = MarkdownPreviewRenderer(
                theme: theme, baseURL: nil, bodyPointSize: 13, compactHeadings: true, loadsImages: false
            ).render(turn.answer) ?? NSAttributedString(string: turn.answer)
            let linked = NSMutableAttributedString(attributedString: rendered)
            Self.linkCitations(in: linked, snapshot: turn.snapshot, color: theme.accentColor)
            answer.textStorage?.setAttributedString(linked)
            answer.invalidateIntrinsicContentSize()
        }
        answer.isHidden = turn.answer.isEmpty
        status.stringValue = Self.statusText(turn)
        // With steps, the reading line carries the progress and the summary.
        status.isHidden = !turn.steps.isEmpty && {
            switch turn.state {
            case .working, .done: return true
            default: return false
            }
        }()
        if case .failed = turn.state {
            status.textColor = .systemOrange
        } else {
            status.textColor = theme.chromeTertiaryColor
        }
    }

    private func showActivity(_ turn: AIConversationModel.Turn) {
        activityRow.isHidden = turn.steps.isEmpty && turn.runningStep == nil
        guard !activityRow.isHidden else { return }
        let working = { if case .working = turn.state { return true } else { return false } }()
        let title: String
        if working, let running = turn.runningStep {
            title = localizedFormat("ai.steps.current", turn.steps.count + 1, Self.describe(running, running: true))
        } else if working, let last = turn.steps.last {
            title = localizedFormat("ai.steps.current", turn.steps.count, Self.describe(last))
        } else {
            title = Self.summary(turn)
        }
        activity.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: theme.chromeSecondaryColor,
        ])
        activity.setAccessibilityLabel(title)
        activity.toolTip = localized(expanded ? "ai.steps.hide" : "ai.steps.show")
        updateActivityImage()
        if working { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        guard turn.steps != shownSteps || turn.evidence != shownEvidence else { return }
        shownSteps = turn.steps
        shownEvidence = turn.evidence
        steps.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (index, step) in turn.steps.enumerated() {
            let row = AIStepRow(step: step, number: index + 1,
                                evidence: turn.evidence.first { $0.step == index + 1 }, theme: theme)
            row.onOpen = { [weak self] evidence in self?.onOpenEvidence?(evidence) }
            steps.addArrangedSubview(row)
            guard let script = step.script else { continue }
            let text = NSTextField(wrappingLabelWithString: Self.describe(script))
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            text.textColor = theme.chromeSecondaryColor
            text.isSelectable = true
            steps.addArrangedSubview(text)
            text.widthAnchor.constraint(equalTo: steps.widthAnchor, constant: -steps.edgeInsets.left).isActive = true
            row.details = text
            row.isOpen = openScripts.contains(index)
            row.onToggle = { [weak self] in self?.openScripts.formSymmetricDifference([index]) }
        }
    }

    /// The code, then the functions it called.
    static func describe(_ script: AIToolStep.Script) -> String {
        let shown = 100
        var lines = [script.code.trimmingCharacters(in: .whitespacesAndNewlines)]
        if !script.calls.isEmpty { lines += ["", localized("ai.script.called")] + script.calls.prefix(shown) }
        if script.calls.count > shown { lines.append(localizedFormat("ai.script.more", script.calls.count - shown)) }
        return lines.joined(separator: "\n")
    }

    static func describe(_ step: AIToolStep, running: Bool = false) -> String {
        let subject = step.kind == .list && step.subject.isEmpty ? "/" : step.subject
        let text = localizedFormat("ai.step." + step.kind.rawValue, subject)
        if running { return text }
        guard let count = step.count else { return text + " ⚠︎" }
        return step.kind == .read ? text : text + " · \(count)"
    }

    static func statusText(_ turn: AIConversationModel.Turn) -> String {
        switch turn.state {
        case .working:
            return turn.steps.isEmpty ? localized("ai.status.thinking") : localized("ai.status.reading")
        case .answering:
            return localized("ai.status.answering")
        case .cancelled:
            return localized("ai.status.stopped")
        case .failed(let message):
            let reason = switch message {
            case "roundLimit": localizedFormat("ai.error.roundLimit", AIConversationModel.maxRounds)
            case "contextLimit": localized("ai.error.contextLimit")
            case "helperMissing": localized("ai.helper.missing")
            case "chatgptSignIn", "chatgptPlanNotShared": AISettingsView.describe(message)
            case let usage where usage.contains("subscription_sharing_usage_limit_exceeded"): localized("ai.error.chatgptUsageLimit")
            case AIHelper.exitedMessage: localized("ai.error.helperExited")
            case AIHelper.streamEndedMessage: localized("ai.error.streamEnded")
            default: message
            }
            return localized("ai.status.failed") + " " + reason
        case .done:
            return summary(turn)
        }
    }

    static func summary(_ turn: AIConversationModel.Turn) -> String {
        let reads = turn.steps.filter { $0.kind == .read }.count
        let searches = turn.steps.count - reads
        var parts: [String] = []
        if searches > 0 { parts.append(localizedFormat("ai.summary.searches", searches)) }
        if reads > 0 { parts.append(localizedFormat("ai.summary.reads", reads)) }
        if let elapsed = turn.elapsed { parts.append(String(format: "%.1f s", elapsed)) }
        return parts.joined(separator: " · ")
    }

    /// `path:line` and `path:start-end` naming a snapshot file become links
    /// that open the reader there.
    static func linkCitations(in text: NSMutableAttributedString, snapshot: AISnapshot, color: NSColor) {
        let string = text.string as NSString
        for match in AIAnswerCheck.citation.matches(in: text.string, range: NSRange(location: 0, length: string.length)).reversed() {
            let cited = string.substring(with: match.range(at: 1))
            guard text.attribute(.link, at: match.range.location, effectiveRange: nil) == nil,
                  let path = snapshot.resolve(cited: cited),
                  let line = Int(string.substring(with: match.range(at: 2)))
            else { continue }
            var components = URLComponents()
            components.scheme = "cairn-ai"
            components.host = "open"
            components.queryItems = [URLQueryItem(name: "path", value: path), URLQueryItem(name: "line", value: String(line))]
            guard let url = components.url else { continue }
            text.addAttributes([.link: url, .foregroundColor: color], range: match.range)
        }
        // `@1`: only a number a tool gave, and only lines the file has.
        guard let sources = snapshot.sources else { return }
        for cited in AISourceCitation.all(in: text.string) {
            guard text.attribute(.link, at: cited.range.location, effectiveRange: nil) == nil,
                  let source = sources[cited.number], let lines = cited.lines(in: source),
                  let url = URL(string: "cairn-ai://source/@\(cited.number):\(lines.lowerBound)-\(lines.upperBound)")
            else { continue }
            text.addAttributes([.link: url, .foregroundColor: color, .toolTip: Self.citationToolTip(source, line: lines.lowerBound)],
                               range: cited.range)
        }
    }

    private static func citationToolTip(_ source: AISource, line: Int) -> String {
        if source.retrieved != nil { return source.reference }
        return source.docset == nil ? "\(source.label):\(line)" : source.title
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)) else { return true }
        if url.scheme == "cairn-ai",
           let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let path = items.first(where: { $0.name == "path" })?.value,
           let line = items.first(where: { $0.name == "line" })?.value.flatMap(Int.init) {
            onOpen?(path, line)
        } else {
            onLink?(url)
        }
        return true
    }
}

/// One step of the reading. A step that read code names the lines and opens
/// them; its first lines show on hover. A script opens to its code.
@MainActor
private final class AIStepRow: NSButton {
    var onOpen: ((AIEvidence) -> Void)?
    /// Shown under the row while it is open.
    var details: NSView?
    var onToggle: (() -> Void)?
    var isOpen = false {
        didSet {
            details?.isHidden = !isOpen
            setAccessibilityValue(localized(isOpen ? "ai.steps.expanded" : "ai.steps.collapsed"))
        }
    }
    private let evidence: AIEvidence?

    init(step: AIToolStep, number: Int, evidence: AIEvidence?, theme: ReaderTheme) {
        self.evidence = evidence
        super.init(frame: .zero)
        isBordered = false
        alignment = .left
        lineBreakMode = .byTruncatingMiddle
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let text: String
        if let evidence {
            let range = evidence.startLine == evidence.endLine
                ? "\(evidence.startLine)" : "\(evidence.startLine)–\(evidence.endLine)"
            // A read names its lines; a lookup or history says what it was. A
            // documentation entry's or a page's lines mean nothing where it opens.
            text = switch step.kind {
            case .read: "\(number)  \(evidence.path):\(range)"
            case .docs, .webOpen: "\(number)  \(AITurnView.describe(step))"
            default: "\(number)  \(AITurnView.describe(step)) → \(evidence.path):\(range)"
            }
            // Of what went out, all is shown.
            toolTip = step.kind == .webOpen ? step.subject : evidence.excerpt
            target = self
            action = #selector(clicked(_:))
        } else {
            text = "\(number)  " + AITurnView.describe(step)
            if [.webSearch, .webOpen].contains(step.kind) { toolTip = step.subject }
            if step.script != nil {
                toolTip = localized("ai.script.show")
                target = self
                action = #selector(clicked(_:))
            } else {
                isEnabled = false
            }
        }
        attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: isEnabled ? theme.accentColor : theme.chromeTertiaryColor,
        ])
        setAccessibilityLabel(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func resetCursorRects() {
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }

    @objc private func clicked(_ sender: Any?) {
        if let evidence {
            onOpen?(evidence)
        } else {
            isOpen.toggle()
            onToggle?()
        }
    }
}

/// The answer's height follows its text.
private final class AIAnswerTextView: NSTextView {
    override var intrinsicContentSize: NSSize {
        guard let container = textContainer, let layout = layoutManager else { return super.intrinsicContentSize }
        layout.ensureLayout(for: container)
        return NSSize(width: NSView.noIntrinsicMetric, height: ceil(layout.usedRect(for: container).height) + 2)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = newSize.width != frame.width
        super.setFrameSize(newSize)
        if widthChanged { invalidateIntrinsicContentSize() }
    }
}

/// ↩ sends, ⇧↩ or ⌥↩ breaks the line; the height follows the text.
final class AIInputTextView: NSTextView {
    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onHeightChange: ((CGFloat) -> Void)?
    var placeholder = "" { didSet { needsDisplay = true } }

    override func doCommand(by selector: Selector) {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? []
        if selector == #selector(insertNewline(_:)), !modifiers.contains(.shift), !modifiers.contains(.option) {
            onSubmit?()
        } else if selector == #selector(insertNewline(_:)) {
            insertNewlineIgnoringFieldEditor(nil)
        } else if selector == #selector(cancelOperation(_:)), let onCancel {
            onCancel()
        } else {
            super.doCommand(by: selector)
        }
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        guard let container = textContainer, let layout = layoutManager else { return }
        layout.ensureLayout(for: container)
        onHeightChange?(ceil(layout.usedRect(for: container).height) + textContainerInset.height * 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0),
                             y: textContainerInset.height)
        (placeholder as NSString).draw(at: origin, withAttributes: [
            .font: font ?? .systemFont(ofSize: 13),
            .foregroundColor: NSColor.placeholderTextColor,
        ])
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The inline box for asking about a selection: quick questions, a field
/// (an empty question asks for an explanation), sent with ↩.
final class AIAskPopover: NSViewController {
    private static var shown: NSPopover?
    private let onAsk: (String) -> Void
    private let input = AIInputTextView(usingTextLayoutManager: false)

    /// Shows the box under `rect` of `view`; `onAsk` gets the question.
    static func show(relativeTo rect: NSRect, of view: NSView, onAsk: @escaping (String) -> Void) {
        shown?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        let controller = AIAskPopover(onAsk: { question in
            shown?.close()
            onAsk(question)
        })
        popover.contentViewController = controller
        shown = popover
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
        // Typing goes to the box even when a click in the window opened it.
        controller.view.window?.makeKey()
        controller.view.window?.makeFirstResponder(controller.input)
    }

    private init(onAsk: @escaping (String) -> Void) {
        self.onAsk = onAsk
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let chips = NSStackView(views: ["ai.chip.explain", "ai.chip.callers", "ai.chip.why"].map { key in
            let chip = NSButton(title: localized(key), target: self, action: #selector(askChip(_:)))
            chip.bezelStyle = .push
            chip.controlSize = .small
            return chip
        })
        chips.spacing = 6
        input.font = .systemFont(ofSize: 13)
        input.placeholder = localized("ai.selection.placeholder")
        input.drawsBackground = false
        input.isRichText = false
        input.textContainerInset = NSSize(width: 2, height: 4)
        input.setAccessibilityLabel(localized("ai.input"))
        input.onSubmit = { [weak self] in self?.submit() }
        input.onCancel = { [weak self] in self?.view.window?.performClose(nil) }
        let scroll = NSScrollView()
        scroll.documentView = input
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        input.autoresizingMask = [.width]
        input.isVerticallyResizable = true
        input.textContainer?.widthTracksTextView = true
        let hint = NSTextField(labelWithString: localized("ai.selection.hint"))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        let column = NSStackView(views: [chips, scroll, hint])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        NSLayoutConstraint.activate([
            column.widthAnchor.constraint(equalToConstant: 380),
            scroll.widthAnchor.constraint(equalTo: column.widthAnchor, constant: -24),
            scroll.heightAnchor.constraint(equalToConstant: 54),
        ])
        view = column
    }

    @objc private func askChip(_ sender: NSButton) { onAsk(sender.title) }

    private func submit() {
        let text = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        onAsk(text.isEmpty ? localized("ai.chip.explain") : text)
    }
}
