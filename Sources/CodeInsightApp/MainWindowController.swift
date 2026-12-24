import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import CodeInsightReaderUI
import Observation
import PDFKit
import WebKit
import UniformTypeIdentifiers

enum ProvenanceBadgeStyle: Equatable {
    case exact
    case strong
    case possible
    case fallback
}

func provenanceBadgeStyle(for certainty: Certainty?) -> ProvenanceBadgeStyle {
    switch certainty {
    case .exact: .exact
    case .strong: .strong
    case .possible: .possible
    default: .fallback
    }
}

/// The app-wide key binding table (K-R3.7). Every surface — menus, toolbar
/// menu representations, reader gestures, the key monitor — reads this one
/// table; the default scheme stands in when no delegate is installed (tests).
/// Main-actor only, like the UI that consumes it.
@MainActor
func appKeyBindingTable() -> KeyBindingTable {
    (NSApp.delegate as? AppDelegate)?.keyBindingTable ?? KeyBindingTable(scheme: .default)
}

extension KeyBindingTable {
    /// Flags of the `reader.gesture.symbolDoc` click gesture (⌥ by default);
    /// nil while it has none.
    var symbolDocClickFlags: NSEvent.ModifierFlags? {
        if case let .click(modifiers)? = bindings(for: .readerGestureSymbolDoc).first {
            return modifiers.eventFlags
        }
        return nil
    }

    /// Flags of the `reader.gesture.definition` click gesture (⌘ by default);
    /// nil while it has none.
    var definitionClickFlags: NSEvent.ModifierFlags? {
        if case let .click(modifiers)? = bindings(for: .readerGestureDefinition).first {
            return modifiers.eventFlags
        }
        return nil
    }
}

@MainActor
final class MainWindowController: NSWindowController, NSToolbarDelegate,
    NSToolbarItemValidation, NSWindowDelegate
{
    private static let backItemIdentifier = NSToolbarItem.Identifier("Back")
    private static let forwardItemIdentifier = NSToolbarItem.Identifier("Forward")
    private static let projectItemIdentifier = NSToolbarItem.Identifier("Project")
    private static let commitItemIdentifier = NSToolbarItem.Identifier("Commit")
    private static let symbolsItemIdentifier = NSToolbarItem.Identifier("Symbols")
    private static let settingsItemIdentifier = NSToolbarItem.Identifier("Settings")
    private static let profileItemIdentifier = NSToolbarItem.Identifier("Profile")

    let model: AppModel
    private let sidebarController = SidebarViewController()
    private var archaeology: ArchaeologyController?
    private let readerController: ReaderViewController
    private let secondaryReaderController: ReaderViewController
    private let contextController: ContextWindowViewController
    private let relationController: RelationWindowController
    /// Left zone | (reader group / bottom zone) | right zone. Panels live
    /// in the zones; the reader group (primary | secondary reader) never
    /// moves.
    private let outerSplitController = NSSplitViewController()
    private let centerSplitController = NSSplitViewController()
    private let readerSplitController = NSSplitViewController()
    private let readerGroupItem: NSSplitViewItem
    private let secondaryReaderItem: NSSplitViewItem
    private let zoneViews: [PanelZone: PanelZoneView]
    private let zoneItems: [PanelZone: NSSplitViewItem]
    private var chromes: [PanelID: PanelChromeView] = [:]
    /// The app-wide arrangement; temporary overrides are applied on top in
    /// `isPanelShown` and never written back.
    private(set) var panelLayout = PanelLayout.standard
    private static let panelLayoutKey = "Cairn.panelLayout.v2"
    private var isDraggingPanel = false
    private var needsPanelGeometry = true
    /// Context opened by the user while it has nothing to show stays open
    /// until content arrives; then the automatic rule takes over again.
    private var contextOpenedExplicitly = false
    /// The split reader did not fit beside the zones; cleared when it closes.
    private var splitHidesZones = false
    /// Panels the user showed inside a Reading Set (evidence, menu).
    private var readingSetRevealed: Set<PanelID> = []
    private let projectLabel = NSTextField(labelWithString: "Cairn")
    private let commitButton = NSButton()
    private let symbolsButton = NSButton()
    private let settingsButton = NSButton()
    private let profileButton = NSButton()
    private let indexLabel = NSTextField(labelWithString: "")
    private let identifierStatusLabel = NSTextField(labelWithString: "")
    private let refreshIndexButton = NSButton()
    private let exactLabel = NSTextField(labelWithString: localized("main.exact.off.safe"))
    private let exactInfoButton = NSButton()
    private let exactStatusPopover = NSPopover()
    private let dependencySetupView = DependencySetupView()
    /// Units whose missing dependencies this window already pointed out.
    private var dependencyNudges: Set<String> = []
    private var activationObserver: NSObjectProtocol?
    private var keyWindowObserver: NSObjectProtocol?
    private let contextButton = NSButton(title: localized("main.context"), target: nil, action: nil)
    private let trailView = ReadingTrailView()
    private let statusBar = NSView()
    private let statusSeparator = NSView()
    /// The highest certainty Exact can currently deliver, as stones.
    private let exactStones = CertaintyStonesView(
        certainty: .possible, theme: ReaderTheme(settings: ReaderSettings()), size: 13
    )
    private let truncatedLabel = NSTextField(labelWithString: localized("main.results.truncated"))
    private let highlightChips = HighlightChipsView()
    // A unique identifier per controller keeps AppKit's toolbar-family
    // synchronization from mutating sibling toolbars (closed windows from
    // earlier tests/self-tests) during profile-item add/remove, which
    // crashed with an out-of-range _currentItems assertion.
    private let toolbar = NSToolbar(
        identifier: NSToolbar.Identifier("MainToolbar-\(UUID().uuidString)")
    )
    private let recentProjectsStore: RecentProjectsStore
    private let recordsRecentProjects: Bool
    /// True for offscreen windows built by self-tests; their teardown skips
    /// scheduling asynchronous cleanup into the shared test run loop.
    private let isOffscreenTestWindow: Bool
    private let onChooseProject: () -> Void
    /// Opens a dropped project directory through the app's open routing.
    private let onOpenProject: (URL, MainWindowController) -> Void
    private let onShowSettings: () -> Void
    /// Reports the controller to the application as soon as AppKit starts
    /// closing its window so routing excludes it immediately; the retained
    /// controller keeps finishing its asynchronous teardown afterwards.
    var onProjectWindowClosing: ((MainWindowController) -> Void)?
    /// Reports the controller once its asynchronous teardown finished and
    /// its project claim was released; the application drops it from the
    /// window collection here, not when the window disappears (§7.1).
    var onProjectWindowClosed: ((MainWindowController) -> Void)?
    /// Notifies the application that this window became the active project
    /// window (restore-target ordering, blank-window preference).
    var onProjectWindowBecameActive: ((MainWindowController) -> Void)?
    /// Claimed project identity (standardized, symlink-resolved). Set before
    /// any asynchronous load starts and kept through the whole closing
    /// sequence; `nil` while the window shows the welcome surface.
    private(set) var projectURL: URL?
    /// True once window closing was approved; rejects new project work.
    private(set) var isClosing = false
    /// Other windows' project identities, as last supplied by the app
    /// delegate (window-title disambiguation, §6.3).
    private var titleSiblings: [URL] = []
    /// Waiters for the completion of an approved close (a repeated open of
    /// the same project must wait for the previous session writer to end).
    private var closeWaiters: [CheckedContinuation<Void, Never>] = []
    /// The running asynchronous teardown, if one started.
    private(set) var teardownTask: Task<Void, Never>?
    /// Session anchors restored/kept even when the load later failed, used
    /// by Retry; cleared only by teardown.
    private var displayedGeneration: UInt64?
    private var displayedSnapshotID: SnapshotID?
    private var displayedNavigationGeneration: UInt64?
    nonisolated(unsafe) private var escapeMonitor: Any?
    private var palettePanel: PalettePanel?
    private var searchPanel: SearchPanel?
    private var bookmarkPanel: BookmarkPanel?
    private var commitPickerPopover: CommitPickerPopover?
    private var compareCommitPickerPopover: CommitPickerPopover?
    private var panelPreset = PanelPresetModel.reading
    private var readingSetLayoutActive = false
    private var lastOpenedProjectRoot: URL?
    private var pendingRecentProjectRoot: URL? {
        didSet {
            // A remote target that never opened and was never listed leaves
            // no placeholder behind.
            guard let oldValue, oldValue != pendingRecentProjectRoot, !model.projectState.isOpen,
                  RemoteOrigin(placeholder: oldValue) != nil,
                  !recentProjectsStore.paths.contains(oldValue.path)
            else { return }
            try? FileManager.default.removeItem(at: oldValue)
        }
    }
    private var pendingTabRestore: TabStripModel.Tab?
    private var pendingRefreshContentID: ContentID?
    private var sessionRestoreTask: Task<Void, Never>?
    private var outlineFollowArbitration = OutlineFollowArbitration()
    private var currentReaderSettings = ReaderSettings()
    /// The open file's Git change ages for the overview ruler, by what they were computed for.
    private var changeAges: (key: ChangeAgeKey, ages: [(lines: ClosedRange<Int>, age: OverviewChangeAge)])?
    private var changeAgeRequest: (key: ChangeAgeKey, task: Task<Void, Never>)?
    private var changeAgeTarget: (file: URL?, document: ReaderDocument?) = (nil, nil)
    private let symbolDocCard = SymbolDocCard()
    private let docsController = DocumentationPanelController(
        model: DocumentationPanelModel(source: DashIntegration.documentationSource)
    )
    private let symbolsPanel = ProjectSymbolsPanel(model: ProjectSymbolsPanelModel())
    private lazy var aiController: AIPanelController = {
        let conversation = AIConversationModel(hasKey: { AIKeychain.exists() })
        // A self-test leaves nothing in the user's folder.
        if !isOffscreenTestWindow { conversation.memory = { AIMemory.configured(for: $0) } }
        return AIPanelController(conversation: conversation, appModel: model)
    }()
    let guideController: GuidePanelController
    private var journeyOrigin: NavigationRecord?
    private var journeyLanding: UInt64?
    private var journeyRequest: UUID?
    /// Screen rects of recently hovered tokens, so the card anchors to the
    /// token it shows even after the pointer moved on.
    private var symbolHoverAnchors: [SymbolHoverModel.Token: NSRect] = [:]
    private let layoutDefaults: UserDefaults?
    /// Per-window frame autosave: project windows derive it from the project
    /// identity so siblings never fight over `CodeInsightMainWindow`; blank
    /// windows keep the legacy name only when nothing better applies.
    private let frameAutosaveName: NSWindow.FrameAutosaveName?

    init(
        model: AppModel,
        settings: ReaderSettings,
        offscreen: Bool,
        journeys: AIJourneyModel = AIJourneyModel(),
        derivedDataStore: ReaderDerivedDataStore = ReaderDerivedDataStore(),
        measuresIdleFootprint: Bool = false,
        recentProjectsStore: RecentProjectsStore = RecentProjectsStore(),
        recordsRecentProjects: Bool = false,
        layoutDefaults: UserDefaults? = nil,
        frameAutosaveName: NSWindow.FrameAutosaveName? = nil,
        onChooseProject: @escaping () -> Void = {},
        onOpenProject: @escaping (URL, MainWindowController) -> Void = { _, _ in },
        onShowSettings: @escaping () -> Void = {}
    ) {
        self.model = model
        guideController = GuidePanelController(
            guides: AIGuideModel(hasKey: { AIKeychain.exists() }), appModel: model, journeys: journeys)
        readerController = ReaderViewController(derivedDataStore: derivedDataStore)
        secondaryReaderController = ReaderViewController(showsCompareControls: true, derivedDataStore: derivedDataStore)
        currentReaderSettings = settings
        self.recentProjectsStore = recentProjectsStore
        self.recordsRecentProjects = recordsRecentProjects
        self.isOffscreenTestWindow = offscreen
        self.layoutDefaults = layoutDefaults ?? (offscreen ? nil : .standard)
        self.onChooseProject = onChooseProject
        self.onOpenProject = onOpenProject
        self.onShowSettings = onShowSettings
        self.frameAutosaveName = frameAutosaveName
        contextController = ContextWindowViewController(model: model.contextWindow, derivedDataStore: derivedDataStore)
        relationController = RelationWindowController(
            model: model.relationTree,
            verificationReadiness: { [weak model] in
                model?.exactCoordinator.readiness ?? .off("no project")
            },
            capturedSource: { [weak model] path in
                guard let model else { return nil }
                if exactLocationIsInDependency(path) {
                    guard let data = try? Data(
                        contentsOf: URL(fileURLWithPath: path),
                        options: .mappedIfSafe
                    ) else { return nil }
                    let bytes = Array(data)
                    return (
                        ContentID.sha256(of: bytes),
                        bytes,
                        ReadingSetExcerpt.SourceKind.dependencyCaptured,
                        nil
                    )
                }
                guard let source = model.capturedProjectSource(at: path)
                else { return nil }
                return (
                    source.contentID,
                    source.bytes,
                    model.currentRevision == nil
                        ? ReadingSetExcerpt.SourceKind.worktreeCaptured
                        : .projectCommit,
                    model.currentRevision
                )
            },
            languageMode: { [weak model] path in
                guard let model, let root = model.projectRoot else { return nil }
                let file = exactLocationIsInDependency(path)
                    ? URL(fileURLWithPath: path)
                    : root.appendingPathComponent(path)
                return model.languageMode(for: file)
            }
        )
        let primaryReaderItem = NSSplitViewItem(viewController: readerController)
        secondaryReaderItem = NSSplitViewItem(
            viewController: secondaryReaderController
        )
        readerGroupItem = NSSplitViewItem(viewController: readerSplitController)
        let zones = Dictionary(uniqueKeysWithValues: PanelZone.allCases.map { ($0, PanelZoneView(zone: $0)) })
        zoneViews = zones
        zoneItems = zones.mapValues { zoneView in
            let controller = NSViewController()
            controller.view = zoneView
            let item = NSSplitViewItem(viewController: controller)
            item.canCollapse = true
            item.isCollapsed = true
            // Zones keep their size while the reader takes window changes.
            item.holdingPriority = .init(rawValue: 260)
            return item
        }

        // Set before the controllers load their views: these report the end
        // of a divider drag so the layout records only what the user dragged.
        outerSplitController.splitView = DividerTrackingSplitView()
        centerSplitController.splitView = DividerTrackingSplitView()
        readerSplitController.splitView = DividerTrackingSplitView()
        outerSplitController.splitView.isVertical = true
        outerSplitController.splitView.dividerStyle = .thin
        centerSplitController.splitView.isVertical = false
        centerSplitController.splitView.dividerStyle = .thin
        readerSplitController.splitView.isVertical = true
        readerSplitController.splitView.dividerStyle = .thin

        // §3.1: compare columns keep at least 320pt each.
        primaryReaderItem.minimumThickness = 320
        primaryReaderItem.canCollapse = false
        secondaryReaderItem.minimumThickness = 320
        secondaryReaderItem.canCollapse = true
        secondaryReaderItem.isCollapsed = true
        readerSplitController.addSplitViewItem(primaryReaderItem)
        readerSplitController.addSplitViewItem(secondaryReaderItem)

        // The reader's 320pt width and 200pt height are the only hard
        // minimums; zone minimums are soft (PanelZoneView) so a small window
        // squeezes the zones instead of growing.
        readerGroupItem.minimumThickness = 200
        readerGroupItem.canCollapse = false
        readerGroupItem.holdingPriority = .init(rawValue: 250)
        secondaryReaderItem.holdingPriority = .init(rawValue: 250)
        centerSplitController.addSplitViewItem(readerGroupItem)
        centerSplitController.addSplitViewItem(zoneItems[.bottom]!)
        let centerItem = NSSplitViewItem(viewController: centerSplitController)
        centerItem.minimumThickness = 320
        centerItem.canCollapse = false
        centerItem.holdingPriority = .init(rawValue: 250)
        outerSplitController.addSplitViewItem(zoneItems[.left]!)
        outerSplitController.addSplitViewItem(centerItem)
        outerSplitController.addSplitViewItem(zoneItems[.right]!)

        let contentView = NSView()
        let contentViewController = NSViewController()
        contentViewController.view = contentView
        contentViewController.addChild(outerSplitController)
        outerSplitController.view.translatesAutoresizingMaskIntoConstraints = false

        statusBar.translatesAutoresizingMaskIntoConstraints = false
        statusBar.isHidden = true
        let separator = statusSeparator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.wantsLayer = true
        separator.layer?.backgroundColor = NSColor.separatorColor.cgColor

        identifierStatusLabel.font = .systemFont(ofSize: 12)
        identifierStatusLabel.textColor = .secondaryLabelColor
        identifierStatusLabel.isHidden = true
        identifierStatusLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexLabel.font = .systemFont(ofSize: 12)
        indexLabel.textColor = .secondaryLabelColor
        indexLabel.setAccessibilityLabel(localized("main.index.status"))
        indexLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshIndexButton.bezelStyle = .rounded
        refreshIndexButton.font = .systemFont(ofSize: 12)
        refreshIndexButton.controlSize = .small
        refreshIndexButton.title = localized("main.refresh.index")
        refreshIndexButton.toolTip = localized("main.recapture.the.working.tree.as.a.new.index.generation")
        refreshIndexButton.isHidden = true
        refreshIndexButton.setAccessibilityLabel(localized("main.refresh.index"))
        truncatedLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        truncatedLabel.textColor = .systemOrange
        truncatedLabel.translatesAutoresizingMaskIntoConstraints = false
        truncatedLabel.drawsBackground = true
        truncatedLabel.backgroundColor = .systemOrange.withAlphaComponent(0.12)
        truncatedLabel.alignment = .center
        truncatedLabel.wantsLayer = true
        truncatedLabel.layer?.cornerRadius = 4
        truncatedLabel.setAccessibilityLabel(localized("main.query.completeness"))
        NSLayoutConstraint.activate([
            truncatedLabel.widthAnchor.constraint(
                equalToConstant: truncatedLabel.intrinsicContentSize.width + 12
            ),
            truncatedLabel.heightAnchor.constraint(equalToConstant: 18),
        ])
        exactLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        exactLabel.lineBreakMode = .byTruncatingMiddle
        exactLabel.setContentCompressionResistancePriority(
            .defaultLow,
            for: .horizontal
        )
        exactLabel.setAccessibilityLabel(localized("main.exact.provider.status"))
        exactInfoButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: localized("main.analysis.status.details"))
        exactInfoButton.isBordered = false
        exactInfoButton.action = #selector(showExactStatusDetails(_:))
        exactInfoButton.toolTip = localized("main.analysis.status.and.available.features")
        exactInfoButton.setAccessibilityLabel(localized("main.analysis.status.details"))
        contextButton.isBordered = false
        contextButton.font = .systemFont(ofSize: 11)
        contextButton.image = NSImage(systemSymbolName: "rectangle.bottomthird.inset.filled", accessibilityDescription: nil)
        contextButton.imagePosition = .imageLeading
        contextButton.action = #selector(toggleContext(_:))
        contextButton.toolTip = localized("main.show.or.hide.the.definition.context")
        contextButton.setAccessibilityLabel(localized("main.show.definition.context"))

        let statusStack = NSStackView()
        statusStack.setViews(
            [contextButton, highlightChips, indexLabel, identifierStatusLabel, refreshIndexButton],
            in: .leading
        )
        statusStack.setViews([truncatedLabel], in: .center)
        statusStack.setViews([exactStones, exactLabel, exactInfoButton], in: .trailing)
        statusStack.translatesAutoresizingMaskIntoConstraints = false
        statusStack.orientation = .horizontal
        statusStack.alignment = .centerY
        statusStack.spacing = 12
        let contentStack = NSStackView(
            views: [trailView, outerSplitController.view, statusBar]
        )
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.orientation = .vertical
        contentStack.alignment = .width
        contentStack.distribution = .fill
        contentStack.spacing = 0
        contentView.addSubview(contentStack)
        statusBar.addSubview(separator)
        statusBar.addSubview(statusStack)
        NSLayoutConstraint.activate([
            contentStack.leadingAnchor.constraint(
                equalTo: contentView.leadingAnchor
            ),
            contentStack.trailingAnchor.constraint(
                equalTo: contentView.trailingAnchor
            ),
            contentStack.topAnchor.constraint(
                equalTo: contentView.topAnchor
            ),
            contentStack.bottomAnchor.constraint(
                equalTo: contentView.bottomAnchor
            ),
            outerSplitController.view.widthAnchor.constraint(
                equalTo: contentStack.widthAnchor
            ),
            trailView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            trailView.heightAnchor.constraint(equalToConstant: 26),
            statusBar.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),
            separator.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
            separator.topAnchor.constraint(equalTo: statusBar.topAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            statusStack.leadingAnchor.constraint(
                equalTo: statusBar.leadingAnchor,
                constant: 12
            ),
            statusStack.trailingAnchor.constraint(
                equalTo: statusBar.trailingAnchor,
                constant: -12
            ),
            statusStack.centerYAnchor.constraint(
                equalTo: statusBar.centerYAnchor,
                constant: 0.5
            ),
        ])

        let frame = NSRect(x: offscreen ? -10_000 : 0, y: 0, width: 1280, height: 820)
        let window = NSWindow(
            contentRect: frame,
            styleMask: measuresIdleFootprint
                ? [.borderless]
                : [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Cairn"
        window.minSize = NSSize(width: 900, height: 600)
        window.contentViewController = contentViewController
        window.setContentSize(frame.size)
        super.init(window: window)
        panelLayout = PanelLayout.decode(self.layoutDefaults?.data(forKey: Self.panelLayoutKey))
        configurePanels(host: contentViewController)
        exactInfoButton.target = self
        contextButton.target = self
        window.delegate = self
        refreshIndexButton.target = self
        refreshIndexButton.action = #selector(refreshProjectIndex(_:))
        model.exactCoordinator.onProfileOutdated = { [weak self] in
            guard let self, self.canRefreshIndex else { return }
            self.refreshIndex()
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return handleEscape(event)
        }
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        if !measuresIdleFootprint {
            window.toolbarStyle = .unifiedCompact
            window.titleVisibility = .hidden
            window.toolbar = toolbar
        }
        if !offscreen {
            if let frameAutosaveName {
                window.setFrameAutosaveName(frameAutosaveName)
            } else {
                window.center()
                window.setFrameAutosaveName("CodeInsightMainWindow")
            }
        }
        sidebarController.onOpenFile = { [weak self] url in
            self?.navigate(to: url, browsing: Self.isListBrowsing(NSApp.currentEvent) ? .files : nil)
        }
        sidebarController.onChooseProject = onChooseProject
        sidebarController.onOpenFileInSecondary = { [weak self] url in
            self?.openInSecondaryReader(url)
        }
        sidebarController.canCompareVersions = { [weak self] in self?.isBrowseOnly == false }
        sidebarController.onOpenFileInNewTab = { [weak self] url in
            self?.openInNewTab(url)
        }
        sidebarController.onOpenOutline = { [weak self] offset in
            guard let self else { return }
            if focusedPane == .reference, let pane = model.referencePane, isReferenceActive {
                revealInReference(pane.file, byteOffset: offset)
                return
            }
            guard let file = model.selectedFile else { return }
            navigate(to: file, byteOffset: offset, cause: .outline,
                     browsing: Self.isListBrowsing(NSApp.currentEvent) ? .outline : nil)
        }
        sidebarController.onOpenFileToSide = { [weak self] url in self?.openReference(url) }
        readerController.onOpenToSide = { [weak self] url in self?.openReference(url) }
        // Scope titles and block-end notes of the primary reader point into its own file.
        readerController.onOpenScope = { [weak self] offset in
            guard let self, let file = model.selectedFile else { return }
            navigate(to: file, byteOffset: offset, cause: .outline)
        }
        sidebarController.onEditExclusionRules = { [weak self] in self?.showExclusionRules() }
        readerController.onRevealPath = { [weak self] url in
            guard let self else { return }
            setPanelVisible(.files, true)
            sidebarController.revealPath(url)
        }
        for reader in [readerController, secondaryReaderController] {
            reader.onTokenClick = { [weak self, weak reader] offset, commandClick in
                guard let self, let reader else { return }
                handleReaderClick(offset: offset, commandClick: commandClick, from: reader)
            }
            reader.onTypeDefinitionClick = { [weak self, weak reader] offset in
                guard let self, let reader else { return }
                handleReaderTypeDefinition(offset: offset, from: reader)
            }
            reader.canTraceHistory = { [weak self, weak reader] in
                guard let self, let reader else { return false }
                return canTraceHistory(in: reader)
            }
            reader.onTraceHistory = { [weak self, weak reader] line, scope in
                guard let self, let reader else { return }
                traceHistory(in: reader, line: line, scope: scope)
            }
            reader.onShowRelation = { [weak self, weak reader] offset, direction in
                guard let self, let reader else { return }
                handleReaderRelation(offset: offset, direction: direction, from: reader)
            }
        }
        secondaryReaderController.onOutlineChange = { [weak self] facets in
            guard let self else { return }
            referenceOutline = facets
            if focusedPane == .reference { renderOutlineForFocus() }
        }
        secondaryReaderController.onSelectionChange = { [weak self] offset in
            guard let self, isReferenceActive, model.referencePane != nil else { return }
            // Programmatic reveals report selections too; focus follows only
            // user clicks and caret moves (onTokenClick, onCaretFollow).
            model.referencePane?.byteOffset = offset
            sidebarController.highlightOutline(at: offset)
            model.scheduleSessionCheckpoint(panelPreset: panelPreset)
            handleReaderCaretReport(offset: offset, from: secondaryReaderController)
        }
        for reader in [readerController, secondaryReaderController] {
            reader.onCaretFollow = { [weak self, weak reader] offset in
                guard let self, let reader else { return }
                noteFocus(reader === secondaryReaderController && isReferenceActive ? .reference : .primary)
                handleReaderCaret(offset: offset, from: reader)
            }
        }
        readerController.onSkeletonCaret = { [weak self] symbol, line, click in
            guard let self else { return }
            noteFocus(.primary)
            // The lens follows the skeleton as it follows the source: the
            // identifier in symbol mode, the row's scope in enclosing mode.
            guard let offset = model.contextWindow.tracking == .enclosing ? line : symbol else { return }
            if click {
                handleReaderClick(offset: offset, commandClick: false, from: readerController)
            } else {
                handleReaderCaret(offset: offset, from: readerController)
            }
        }
        // Only the primary reader scores Overview skeletons; split and compare panes never send.
        readerController.overviewScoring = OverviewScoring(allows: { [weak self] url in
            self?.allowsOverviewScoring(url) ?? false
        })
        for reader in [readerController, secondaryReaderController] {
            reader.onHover = { [weak self] request in self?.handleHover(request) }
            reader.onHoverRequest = { [weak self] request in
                self?.showSymbolDocumentation(for: request)
            }
            reader.onHoverDismiss = { [weak self] in self?.model.symbolHover.dismiss() }
            reader.onHoverEscape = { [weak self] in self?.escapeSymbolDocumentation() ?? false }
            reader.onOpenInDash = { [weak self] identifier, offset, document in
                guard let self else { return }
                DashIntegration.open(query: dashQuery(identifier: identifier, in: document, byteOffset: offset))
            }
            reader.onShowInDocsPanel = { [weak self] identifier, offset, document in
                self?.showInDocsPanel(identifier: identifier, in: document, byteOffset: offset)
            }
            reader.onAskAI = { [weak self, weak reader] in
                guard let self, let reader else { return }
                askAI(in: reader)
            }
            reader.onCopyPathLine = { [weak model] file, line in
                guard let model else { return }
                let value = Self.pathLineText(
                    for: file,
                    under: model.fileTree?.root,
                    line: line
                )
                let pasteboard = NSPasteboard.general
                pasteboard.clearContents()
                pasteboard.writeObjects([value as NSString])
            }
            reader.onRevealInFinder = { file in
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
        }
        symbolDocCard.onPointerEntered = { [weak self] in
            self?.model.symbolHover.pointerEnteredCard()
        }
        symbolDocCard.onPointerExited = { [weak self] in
            self?.model.symbolHover.pointerExitedCard()
        }
        symbolDocCard.onEscape = { [weak self] in self?.model.symbolHover.dismiss() }
        secondaryReaderController.onDocumentChange = { [weak self] _, _ in
            if self?.archaeology?.reader === self?.secondaryReaderController { self?.archaeology?.dismiss() }
            self?.model.symbolHover.dismiss()
        }
        symbolDocCard.onOpenLink = { [weak self] url in self?.openSymbolDocLink(url) }
        docsController.onOpenLink = { [weak self] url in self?.openSymbolDocLink(url) }
        aiController.onOpen = { [weak self] url, byteOffset in
            guard let self else { return }
            model.navigate(to: url, byteOffset: byteOffset, leaving: currentJumpRecord())
            readerController.focusText()
        }
        aiController.onOpenSource = { [weak self] source, lines in self?.openSource(source, lines: lines) }
        aiController.readerContext = { [weak self] in self?.aiReaderContext() }
        guideController.onOpenSource = { [weak self] source, lines, opening in
            self?.openSource(source, lines: lines, opening: opening)
        }
        aiController.onCollect = { [weak self] turn in
            self?.collect(.aiAnswer(question: turn.question, answer: turn.answerWithSources, capturedAt: Date()))
        }
        readerController.onCollectSource = { [weak self] file, document, first, last in
            guard let self, let path = projectPath(for: file),
                  path.utf8.count <= 4096, first > 0, first <= last,
                  last <= document.lineTable.lineStarts.count else { NSSound.beep(); return }
            let starts = document.lineTable.lineStarts
            let start = starts[first - 1]
            let end = last < starts.count ? starts[last] : UInt32(document.bytes.count)
            guard end - start <= 16_384 else { collect(nil); return }
            let date = Date()
            collect(ReadingSetExcerpt(
                role: "SOURCE", symbol: file.lastPathComponent, path: path,
                line: UInt32(first), column: 1, firstLine: UInt32(first),
                byteRange: .init(lowerBound: start, upperBound: end),
                sourceText: String(decoding: document.bytes[Int(start)..<Int(end)], as: UTF8.self),
                contentID: document.contentID, revision: model.currentRevision, capturedAt: date,
                sourceKind: model.currentRevision == nil ? .worktreeCaptured : .projectCommit,
                inspector: .manual(capturedAt: date)
            ))
        }
        readerController.onEditReadingSet = { [weak self] index, delta in
            guard let self, case .readingSet(_, var items) = model.tabStrip.activeTab?.content,
                  items.indices.contains(index) else { return }
            if let delta {
                guard items.indices.contains(index + delta) else { NSSound.beep(); return }
                items.swapAt(index, index + delta)
            } else {
                let alert = NSAlert()
                alert.messageText = localized("readingSet.confirmRemove")
                alert.informativeText = items[index].symbol
                alert.addButton(withTitle: localized("main.cancel"))
                alert.addButton(withTitle: localized("main.delete"))
                guard alert.runModal() == .alertSecondButtonReturn else { return }
                items.remove(at: index)
            }
            captureActiveTabState()
            model.tabStrip.setActiveReadingSetExcerpts(items)
            render()
            checkpointSessionSynchronously()
        }
        aiController.onShowSettings = { NSApp.sendAction(#selector(AppDelegate.showAISettings(_:)), to: nil, from: nil) }
        wireJourney()
        guideController.projectPath = { [weak self] url in self?.projectPath(for: url) }
        guideController.onShowSettings = aiController.onShowSettings
        guideController.onAsk = { [weak self] question in
            guard let self else { return }
            revealAIPanel()
            aiController.ask(question, newConversation: true)
        }
        guideController.onOpen = { [weak self] url, start, end, playing in
            guard let self else { return }
            let range = start.flatMap { start in end.flatMap { $0 > start ? ByteRange(lowerBound: start, upperBound: $0) : nil } }
            @MainActor func showing() -> Bool { readerController.displayedFile?.standardizedFileURL == url.standardizedFileURL }
            // A played step in the file already open only moves the selection.
            if !(playing && range != nil && showing()) {
                // Renders at once, so the marked lines are not replaced by the caret.
                navigate(to: url, byteOffset: start)
            }
            if let range, showing() {
                readerController.revealProjectSearchMatch(range, expectedContentID: readerController.displayedContentID)
            }
            if !playing { readerController.focusText() }
        }
        readerController.onOutlineChange = { [weak self] facets in
            guard let self else { return }
            primaryOutline = facets
            guard focusedPane == .primary else { return }
            sidebarController.setOutline(facets.map(OutlineNode.init(facet:)), file: model.selectedFile)
            if let offset = readerController.currentReadingPosition()?.byteOffset {
                sidebarController.highlightOutline(at: offset)
            }
        }
        readerController.onReadingPositionChange = { [weak self] offset in
            guard let self else { return }
            model.tabStrip.updateActiveScroll(offset)
            captureActiveTabState()
            model.scheduleSessionCheckpoint(panelPreset: panelPreset)
        }
        readerController.onOutlineFollowPositionChange = { [weak self] offset in
            guard let self, outlineFollowArbitration.suppressedBy == nil else {
                return
            }
            sidebarController.highlightOutline(at: offset)
        }
        readerController.onLiveScroll = { [weak self] in
            self?.outlineFollowArbitration.didLiveScroll()
        }
        readerController.onIdentifierPreparationChanged = { [weak self] in
            self?.renderIdentifierStatus()
            self?.renderHighlightChips()
        }
        secondaryReaderController.onIdentifierPreparationChanged = { [weak self] in
            self?.renderIdentifierStatus()
            self?.renderHighlightChips()
        }
        for reader in [readerController, secondaryReaderController] {
            reader.onToggleHighlightName = { [weak self] name in self?.toggleHighlight(name: name) }
            reader.onAssignHighlightColor = { [weak self] name, slot in
                self?.model.highlightedNames.assign(name, slot: slot)
                self?.highlightsDidChange()
            }
        }
        highlightChips.onReveal = { [weak self] name, backwards in
            guard let self, !focusedReader.revealOccurrence(ofName: name, backwards: backwards) else { return }
            showTransientStatus(localizedFormat("main.highlight.notInFile", name))
        }
        highlightChips.onRemove = { [weak self] name in
            self?.model.highlightedNames.remove(name)
            self?.highlightsDidChange()
        }
        highlightChips.onClearAll = { [weak self] in self?.clearHighlights() }
        // Timed like navigation failures: a notice raised while render()
        // navigates must outlive that pass's own status-bar refresh.
        readerController.onNotice = { [weak self] message in
            self?.showTransientStatus(message)
        }
        readerController.onSelectionChange = { [weak self] offset in
            guard let self else { return }
            sidebarController.highlightOutline(at: offset)
            model.tabStrip.updateActiveSelection(offset)
            captureActiveTabState()
            model.scheduleSessionCheckpoint(panelPreset: panelPreset)
            handleReaderCaretReport(offset: offset, from: readerController)
        }
        readerController.onDocumentChange = { [weak self] file, document in
            guard let self else { return }
            model.symbolHover.dismiss()
            if archaeology?.reader === readerController { archaeology?.dismiss() }
            model.tabStrip.setActiveDocument(document, for: file)
            captureActiveTabState()
            model.scheduleSessionCheckpoint(panelPreset: panelPreset)
            refreshProjectSearchHits()
        }
        readerController.onOpenPreviewLink = { [weak self] url, fragment in
            self?.openPreviewLink(url, fragment: fragment)
        }
        readerController.onReadingSetScrollChange = { [weak self] offset in
            guard let self else { return }
            model.tabStrip.updateActiveReadingSetScroll(offset)
            model.scheduleSessionCheckpoint(panelPreset: panelPreset)
        }
        secondaryReaderController.onChooseCompareVersion = { [weak self] in
            self?.showCompareCommitPicker()
        }
        secondaryReaderController.onCloseComparison = { [weak self] in
            guard let self else { return }
            if secondaryReaderController.isReferenceMode { closeReference() } else { closeComparison() }
        }
        secondaryReaderController.onPreviousDiffHunk = { [weak self] in
            self?.previousDiffHunk(nil)
        }
        secondaryReaderController.onNextDiffHunk = { [weak self] in
            self?.nextDiffHunk(nil)
        }
        secondaryReaderController.comparison = model.compare
        secondaryReaderController.onFunctionChange = { [weak self] change in
            self?.openFunctionChange(change)
        }
        contextController.onTrackingChange = { [weak self] in
            // Using the pane's own control is explicit use: the pane must
            // not vanish under the click when the new mode has nothing yet.
            self?.contextOpenedExplicitly = true
            self?.replayCaretForLensTracking()
        }
        contextController.onOpenEnclosing = { [weak self] path, byteOffset in
            self?.open(path: path, byteOffset: byteOffset)
        }
        contextController.onEnclosingSlice = { [weak self] scope in
            self?.enclosingSlice(for: scope)
        }
        contextController.onOpen = { [weak self] candidate in
            guard let self else { return }
            // Q5.4: with the reference pane focused, Context opens there.
            if focusedPane == .reference, isReferenceActive, let root = model.fileTree?.root,
               !exactLocationIsInDependency(candidate.path) {
                openReference(root.appendingPathComponent(candidate.path), byteOffset: candidate.targetByteOffset)
                return
            }
            open(candidate)
        }
        relationController.onOpen = { [weak self] node in
            self?.open(node)
        }
        relationController.onOpenReadingSet = { [weak self] title, excerpts, skipped in
            self?.openFrozenSet(title, excerpts, skipped)
        }
        readerController.onViewReadingSetEvidence = { [weak self, weak model] index in
            guard let self,
                  case .readingSet(_, let excerpts) = model?.tabStrip.activeTab?.content,
                  excerpts.indices.contains(index)
            else { return }
            setPanelVisible(.relations, true)
            relationController.showFrozenInspector(excerpts[index].inspector)
        }
        readerController.onOpenReadingSetExcerpt = { [weak self, weak model] index in
            guard let self, let model,
                  case .readingSet(_, let excerpts) = model.tabStrip.activeTab?.content,
                  excerpts.indices.contains(index)
            else { return }
            captureActiveTabState()
            let mayEvictTab = model.tabStrip.isFull
            if mayEvictTab { model.cancelPendingSessionCheckpoint() }
            model.openReadingSetExcerpt(excerpts[index])
            pendingTabRestore = model.tabStrip.activeTab
            render()
            if mayEvictTab {
                checkpointSessionSynchronously(allowsPendingTopology: true)
            }
        }
        readerController.onExpandReadingSetExcerpt = { [weak self, weak model] index in
            guard let self, let model,
                  case .readingSet(_, let excerpts) = model.tabStrip.activeTab?.content,
                  excerpts.indices.contains(index),
                  let bytes = model.readingSetSources(for: [excerpts[index]]).first ?? nil,
                  let expanded = expandedReadingSetExcerpt(
                      excerpts[index],
                      bytes: bytes
                  )
            else { return }
            captureActiveTabState()
            model.tabStrip.updateActiveReadingSetExcerpt(at: index, to: expanded)
            render()
        }
        relationController.onTreeChange = { [weak self] in
            self?.renderStatusBar()
            self?.renderTrail()
        }
        trailView.onRestore = { [weak model] id in
            model?.restoreTrailNode(id)
        }
        trailView.onOpenReadingSet = { [weak self, weak model] id in
            guard let self, let model else { return }
            let frozen = model.trailReadingSet(to: id)
            openFrozenSet(frozen.title, frozen.excerpts, frozen.skippedReasons)
        }
        profileButton.translatesAutoresizingMaskIntoConstraints = false
        // Bounded instead of fixed so a long analysis-profile title cannot
        // demand pane width; the title truncates and the full text lives in
        // the menu representation.
        profileButton.cell?.truncatesLastVisibleLine = true
        profileButton.cell?.wraps = false
        NSLayoutConstraint.activate([
            profileButton.widthAnchor.constraint(
                lessThanOrEqualToConstant: 180
            ),
            profileButton.heightAnchor.constraint(equalToConstant: 28),
        ])
        applyReaderSettings(settings)
        readerController.configureTabs(
            model.tabStrip,
            onActivate: { [weak self] in self?.activateTab($0) },
            onClose: { [weak self] in self?.closeTab($0) }
        )
        render()
        applyPanelLayout(forceGeometry: true)
        observe()
        observeSymbolHover()
        exactLabel.addGestureRecognizer(
            NSClickGestureRecognizer(target: self, action: #selector(showExactStatusDetails(_:)))
        )
        dependencySetupView.onFetch = { [weak self] in self?.model.fetchDependencies() }
        dependencySetupView.onCancel = { [weak self] in self?.model.cancelDependencyFetch() }
        // An install the user ran in Terminal shows up when they come back.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.model.recheckInstalledDependencies() }
        }
        // A window that was behind when dependencies went missing points
        // them out once it comes forward.
        keyWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.nudgeMissingDependencies() }
        }
    }

    deinit {
        sessionRestoreTask?.cancel()
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Project opening and session restore

    /// Unified "user opened a project" boundary covering Open, Recent,
    /// dropped directories, and Retry: a project that is already being
    /// read just focuses its window (unless `forcingReopen`); a project with
    /// a saved reading session restores it; otherwise it opens fresh. The
    /// outgoing project is always flushed first. The project identity is
    /// claimed before any asynchronous load starts so duplicate requests
    /// resolve to this window.
    func openProject(root: URL, forcingReopen: Bool = false) {
        let root = root.standardizedFileURL
        claimProject(root)
        if !forcingReopen,
           model.projectRoot?.standardizedFileURL == root,
           model.projectState.isOpen,
           model.sessionLoadNotice == nil
        {
            window?.makeKeyAndOrderFront(nil)
            render()
            return
        }
        // Every actual reopen captures the latest reader state before
        // consulting the saved snapshot.
        checkpointSessionSynchronously()
        if let snapshot = model.loadSessionSnapshot(forProject: root).snapshot {
            cancelSessionRestore()
            restoreSession(snapshot)
            return
        }
        cancelSessionRestore()
        lastOpenedProjectRoot = root
        pendingRecentProjectRoot = root
        model.openProject(root: root)
        render()
    }

    func retryLastOpenedProject() {
        if let root = lastOpenedProjectRoot {
            openProject(root: root)
        } else {
            onChooseProject()
        }
    }

    func restoreSession(_ snapshot: SessionCodec.Snapshot) {
        cancelSessionRestore()
        let root = URL(
            fileURLWithPath: snapshot.projectRoot,
            isDirectory: true
        ).standardizedFileURL
        claimProject(root)
        lastOpenedProjectRoot = root
        pendingRecentProjectRoot = root
        // The session only remembers its last preset: panel visibility stays
        // with the global layout, so hand toggles survive restarts. Compare
        // still reopens its split as it did when the session was saved.
        if let preset = PanelPresetModel(rawValue: snapshot.panelPreset) {
            panelPreset = preset
            if preset.opensReaderSplit {
                _ = ensureRoomForSplit()
                openSecondaryReader()
            } else if !isReferenceActive {
                closeSecondaryReader()
            }
        }
        // R6.3: restore the lens tracking; the pin always starts released.
        if let tracking = ContextWindowModel.Tracking(rawValue: snapshot.contextTracking ?? "") {
            model.contextWindow.setTracking(tracking)
        }
        model.highlightedNames = HighlightedNames(restoring: snapshot.highlights)
        renderHighlights()
        model.referencePane = snapshot.referencePane.map {
            ReferencePaneState(file: root.appendingPathComponent($0.path), byteOffset: $0.byteOffset)
        }
        referenceBack = []
        referenceForward = []
        sessionRestoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let restored = await model.restoreSession(snapshot)
            guard restored, !Task.isCancelled else { return }
            pendingTabRestore = model.tabStrip.activeTab
            render()
            sessionRestoreTask = nil
        }
    }

    private func cancelSessionRestore() {
        sessionRestoreTask?.cancel()
        sessionRestoreTask = nil
    }

    /// Registers the project identity this window is now responsible for.
    /// Called before any asynchronous load so a duplicate request can find
    /// this window while it is still indexing/restoring.
    func claimProject(_ root: URL) {
        let identity = root.resolvingSymlinksInPath().standardizedFileURL
        projectURL = identity
    }

    /// A blank window that claims a project adopts the project-scoped frame
    /// autosave so sibling windows stop sharing one name (§6.4). Switching
    /// away from the shared blank default is expected; a window that
    /// already carries a project-specific name keeps it.
    func adoptProjectFrameAutosave(for root: URL) {
        guard projectURL == root.resolvingSymlinksInPath().standardizedFileURL,
              let window,
              window.frameAutosaveName.isEmpty
                || window.frameAutosaveName
                    == NSWindow.FrameAutosaveName("CodeInsightMainWindow")
        else { return }
        window.setFrameAutosaveName(NSWindow.FrameAutosaveName(
            "CodeInsightMainWindow-"
                + AppModel.sessionProjectKey(for: root)
        ))
    }

    /// A window that can transparently take over an open request: it has
    /// not claimed a project and is neither opening/restoring nor closing.
    /// Showing the welcome surface alone does not make a window reusable.
    var isUnclaimedForReuse: Bool {
        projectURL == nil && !isClosing && sessionRestoreTask == nil
    }

    /// True when this controller owns `window` as its project main window
    /// or one of its tool panels/sheets; used for menu routing.
    func controls(window candidate: NSWindow?) -> Bool {
        guard let candidate else { return false }
        if candidate === window { return true }
        if let bookmarkPanel, bookmarkPanel.window === candidate { return true }
        if let palettePanel, palettePanel.window === candidate { return true }
        if candidate.sheetParent === window { return true }
        return false
    }

    /// Resolves another window's panels the same way menu routing does;
    /// exposed for tests.
    func panelKind(of candidate: NSWindow?) -> String? {
        guard let candidate, candidate !== window else { return nil }
        if let bookmarkPanel, bookmarkPanel.window === candidate {
            return "bookmarks"
        }
        if let palettePanel, palettePanel.window === candidate { return "palette" }
        if candidate.sheetParent === window { return "sheet" }
        return nil
    }

    func exportReading() {
        guard let root = model.projectRoot else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Cairn-reading.json"
        panel.message = localized("transfer.export")
        guard panel.runModal() == .OK, let url = panel.url, root == model.projectRoot else { return }
        do {
            try model.readingTransfer(for: root).encoded().write(to: url, options: .atomic)
        } catch { NSAlert(error: error).runModal() }
    }

    func importReading() {
        guard let root = model.projectRoot else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            let transfer = try ReadingTransfer.decode(handle.read(upToCount: ReadingTransfer.maxBytes + 1) ?? Data())
            let alert = NSAlert()
            alert.messageText = localized("app.menu.importReading")
            let preview = transfer.collections.prefix(10).map {
                $0.title + ($0.note.isEmpty ? "" : " · " + String($0.note.prefix(100)))
            } + transfer.bookmarks.prefix(10).map { "\($0.path):\($0.line)" }
            alert.informativeText = localizedFormat(
                "transfer.preview", transfer.project, RemoteOrigin.displayName(for: root),
                Int64(transfer.bookmarks.count), Int64(transfer.collections.count)
            ) + "\n\n" + preview.map { String($0.prefix(160)) }.joined(separator: "\n")
            alert.addButton(withTitle: localized("transfer.merge"))
            alert.addButton(withTitle: localized("main.cancel"))
            guard alert.runModal() == .alertFirstButtonReturn, root == model.projectRoot else { return }
            captureActiveTabState()
            try model.mergeReading(transfer, into: root)
            render()
            try checkpointSessionSynchronouslyReportingFailure(allowsPendingTopology: true)
        } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
            let alert = NSAlert()
            alert.messageText = localized("transfer.capacity")
            alert.runModal()
        } catch { NSAlert(error: error).runModal() }
    }

    /// Clears this project's saved reading session after an explicit
    /// confirmation: all tabs close (discarding their Reading Sets) and
    /// the navigation state is dropped; the source tree, bookmarks, and
    /// global settings are untouched.
    func confirmClearReadingSession() {
        guard model.projectRoot != nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = localized("main.clear.this.project.s.reading.session")
        alert.informativeText = localized("main.clear.session.detail")
        alert.addButton(withTitle: localized("main.clear.reading.session"))
        alert.addButton(withTitle: localized("main.cancel"))
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn,
                  let self, !self.isClosing else { return }
            self.clearReadingSession()
        }
    }

    func clearReadingSessionForSelfTest() {
        clearReadingSession()
    }

    private func clearReadingSession() {
        cancelSessionRestore()
        // A write failure here already surfaces through the model's
        // session save notice; the cleared in-memory state stands.
        try? model.clearSessionForCurrentProject(panelPreset: panelPreset)
        pendingTabRestore = nil
        renderHighlights()
        render()
    }

    func refreshRecentProjects() {
        renderEmptyState()
    }

    // MARK: - Commit selection and self-test hooks

    func selectFileInSidebar(_ file: URL) -> Bool {
        sidebarController.selectFile(file)
    }

    func renderForSelfTest() {
        render()
    }

    func openFileForSelfTest(_ file: URL) {
        navigate(to: file)
    }

    func openFileInNewTabForSelfTest(_ file: URL) {
        openInNewTab(file)
    }

    func setReadingPositionForSelfTest(
        scrollByteOffset: UInt32,
        selectionByteOffset: UInt32
    ) {
        readerController.restoreReadingPosition(
            scrollByteOffset: scrollByteOffset,
            selectionByteOffset: selectionByteOffset
        )
        model.tabStrip.updateActiveAnchors(
            scrollByteOffset: scrollByteOffset,
            selectionByteOffset: selectionByteOffset
        )
    }

    func selectCommit(_ revision: String) -> Bool {
        if commitPickerPopover == nil {
            commitPickerPopover = CommitPickerPopover(
                appModel: model,
                selectedRevision: { [weak model] in model?.currentRevision },
                onChoose: { [weak self] commit in
                    self?.cancelSessionRestore()
                    if let commit {
                        self?.model.switchToCommit(
                            commit.fullSHA,
                            leaving: self?.currentJumpRecord()
                        )
                    } else {
                        self?.model.switchToWorktree(leaving: self?.currentJumpRecord())
                    }
                }
            )
            commitPickerPopover?.apply(settings: currentReaderSettings)
        }
        return commitPickerPopover?.chooseCommit(revision) == true
    }

    func selectCompareCommit(_ revision: String) -> Bool {
        prepareCompareCommitPicker()
        return compareCommitPickerPopover?.chooseCommit(revision) == true
    }

    var displayedReaderFile: URL? { readerController.displayedFile }
    var selfTestPanelPreset: PanelPresetModel { panelPreset }
    var selfTestPanelCollapses: (Bool, Bool, Bool, Bool) {
        (
            !isPanelShown(.files),
            !isPanelShown(.context),
            !isPanelShown(.relations),
            secondaryReaderItem.isCollapsed
        )
    }
    var selfTestTabCount: Int { model.tabStrip.tabs.count }
    var selfTestActiveTabIndex: Int? { model.tabStrip.activeIndex }
    var selfTestActiveTabFile: URL? { model.tabStrip.activeTab?.fileURL }
    var selfTestActiveTabSelectionByteOffset: UInt32? {
        model.tabStrip.activeTab?.selectionByteOffset
    }
    var selfTestReaderPlaceholderText: String? {
        readerController.selfTestPlaceholderText
    }
    var selfTestReaderPreviewKind: String? {
        readerController.selfTestPreviewState.kind
    }
    var selfTestReaderPreviewText: String? {
        readerController.selfTestPreviewState.renderedText
    }
    var selfTestReaderPreviewTopParagraph: String? {
        readerController.selfTestPreviewTopParagraph
    }
    var selfTestReaderHTMLFinished: Bool {
        readerController.selfTestReaderHTMLFinished
    }
    var selfTestReaderHTMLLoadError: String? {
        readerController.selfTestReaderHTMLLoadError
    }
    var selfTestReaderPlaceholderVisible: Bool {
        readerController.selfTestPlaceholderVisible
    }
    var selfTestReaderSourceVisible: Bool {
        readerController.selfTestPreviewState.sourceVisible
    }
    var selfTestReadingByteOffset: UInt32? {
        readerController.currentReadingPosition()?.byteOffset
    }
    func selfTestScrollReader(toByteOffset offset: UInt32) {
        readerController.restoreReadingPosition(scrollByteOffset: offset, selectionByteOffset: nil)
    }
    var selfTestReaderCaretByteOffset: UInt32? {
        readerController.selfTestReaderCaretByteOffset
    }
    var selfTestReadingGeometry: (
        scrollFrame: NSRect,
        clipFrame: NSRect,
        contentFrame: NSRect,
        rulerFrame: NSRect,
        windowContentFrame: NSRect,
        hasRuler: Bool,
        rulerThickness: CGFloat,
        firstGlyphGap: CGFloat?
    ) {
        let geometry = readerController.selfTestReadingGeometry
        let contentFrame = window?.contentView.map {
            $0.convert($0.bounds, to: nil)
        } ?? .zero
        return (
            geometry.scrollFrame,
            geometry.clipFrame,
            geometry.contentFrame,
            geometry.rulerFrame,
            contentFrame,
            geometry.hasRuler,
            geometry.rulerThickness,
            geometry.firstGlyphGap
        )
    }
    var selfTestOccurrenceCount: Int { readerController.selfTestOccurrenceCount }
    var selfTestCurrentLineNumber: Int? {
        readerController.selfTestCurrentLineNumber
    }
    var selfTestVisibleLineNumbers: [Int] {
        readerController.selfTestVisibleLineNumbers
    }
    var selfTestVisibleCurrentLineNumbers: [Int] {
        readerController.selfTestVisibleCurrentLineNumbers
    }
    var selfTestStyledFragmentCount: Int {
        readerController.selfTestStyledFragmentCount
    }
    var selfTestReferenceStyledFragmentCount: Int {
        readerController.selfTestReferenceStyledFragmentCount
    }
    var selfTestReferenceAttributeRunCount: Int {
        readerController.selfTestReferenceAttributeRunCount
    }
    func selfTestWaitForIdentifierPreparation() async {
        await readerController.selfTestWaitForIdentifierPreparation()
    }
    var selfTestIdentifierPreparationState: ReaderIdentifierState {
        readerController.selfTestIdentifierPreparationState
    }
    func selfTestActivateReading(at byteOffset: UInt32) -> Int {
        readerController.selfTestActivate(at: byteOffset)
    }
    var selfTestJourneySelection: String? { readerController.selfTestJourneySelection }

    var selfTestPrimarySelectionRange: NSRange? {
        readerController.selfTestPrimarySelectionRange
    }
    var selfTestSelectedOutlineRow: Int {
        sidebarController.selfTestSelectedOutlineRow
    }
    func selfTestNavigate(to file: URL, byteOffset: UInt32) {
        navigate(to: file, byteOffset: byteOffset)
    }
    @discardableResult
    func selfTestOpenPreviewLink(_ url: URL) -> Bool {
        openPreviewLink(url)
    }
    @discardableResult
    func selfTestActivatePreviewLink(at index: Int) -> Bool {
        readerController.selfTestActivatePreviewLink(at: index)
    }
    func selfTestEmitOutlineFollow(at byteOffset: UInt32) {
        readerController.selfTestEmitOutlineFollow(at: byteOffset)
    }
    func selfTestPostLiveScroll() {
        readerController.selfTestPostLiveScroll()
    }

    var selfTestReferenceScannedCount: Int {
        readerController.selfTestReferenceScannedCount
    }
    var selfTestTabGeometry: (
        stripFrame: NSRect,
        headerFrame: NSRect,
        controlFrame: NSRect,
        scopeFrame: NSRect,
        readerFrame: NSRect,
        containerFrame: NSRect,
        contentFrame: NSRect,
        stripHidden: Bool,
        scopeHidden: Bool,
        stripHiddenOrHasHiddenAncestor: Bool
    ) {
        let geometry = readerController.selfTestTabGeometry
        let contentFrame = window?.contentView.map {
            $0.convert($0.bounds, to: nil)
        } ?? .zero
        return (
            geometry.stripFrame,
            geometry.headerFrame,
            geometry.controlFrame,
            geometry.scopeFrame,
            geometry.readerFrame,
            geometry.containerFrame,
            contentFrame,
            geometry.stripHidden,
            geometry.scopeHidden,
            geometry.stripHiddenOrHasHiddenAncestor
        )
    }
    var selectedSidebarFile: URL? { sidebarController.selectedFile }
    var readerHasReadingPosition: Bool {
        readerController.currentReadingPosition() != nil
    }
    var selfTestContextSummary: String? { contextController.selfTestSummary }
    var selfTestContextProvenance: String? {
        // S6 moved full provider/environment detail to the tooltip; checks
        // about provenance content read the complete source.
        contextController.selfTestProvenanceTooltip
            ?? contextController.selfTestProvenance
    }
    var selfTestContextCandidateCount: Int {
        contextController.selfTestCandidateCount
    }
    var selfTestContextPinned: Bool { contextController.selfTestPinned }
    var selfTestContextEnclosingTitle: String? { contextController.selfTestEnclosingTitle }
    var selfTestRenderedTypeHop: (via: String, target: String, viaWidth: CGFloat, targetWidth: CGFloat)? {
        contextController.selfTestRenderedTypeHop
    }
    var selfTestTypeHop: (via: String, target: String?, showing: String)? {
        contextController.selfTestTypeHop
    }
    var selfTestFilesPlaceholderText: String? {
        sidebarController.selfTestFilesPlaceholderText
    }
    var selfTestFilesPlaceholderVisible: Bool {
        sidebarController.selfTestFilesPlaceholderVisible
    }
    var selfTestFilesLoadingIndicatorVisible: Bool {
        sidebarController.selfTestFilesLoadingIndicatorVisible
    }
    var selfTestFilesContentVisible: Bool {
        sidebarController.selfTestFilesContentVisible
    }
    var selfTestFileContextMenuHasOpenInNewTab: Bool {
        sidebarController.selfTestFileContextMenuHasOpenInNewTab
    }
    var selfTestOutlinePlaceholderText: String? {
        sidebarController.selfTestOutlinePlaceholderText
    }
    var selfTestOutlinePlaceholderVisible: Bool {
        sidebarController.selfTestOutlinePlaceholderVisible
    }
    var selfTestOutlineContentVisible: Bool {
        sidebarController.selfTestOutlineContentVisible
    }
    var selfTestSidebarGeometry: (
        filesPaneHeight: CGFloat,
        outlinePaneHeight: CGFloat,
        filePlaceholderHeight: CGFloat,
        filePlaceholderCenterOffset: CGFloat,
        outlinePlaceholderCenterOffset: CGFloat
    ) {
        sidebarController.selfTestGeometry
    }
    var selfTestContextPlaceholderText: String? {
        contextController.selfTestPlaceholderText
    }
    var selfTestContextPlaceholderVisible: Bool {
        contextController.selfTestPlaceholderVisible
    }
    var selfTestContextReaderVisible: Bool {
        contextController.selfTestReaderVisible
    }
    var selfTestRelationsPlaceholderVisible: Bool {
        relationController.selfTestPlaceholderVisible
    }
    var selfTestRelationsTreeVisible: Bool {
        relationController.selfTestTreeVisible
    }
    var selfTestListPaneHidden: Bool {
        relationController.selfTestListPaneHidden
    }
    var selfTestResolutionInspectorVisible: Bool {
        relationController.selfTestInspectorVisible
    }
    func selfTestCloseResolutionInspector() {
        relationController.selfTestCloseInspector()
    }
    var selfTestExactStatusText: String { exactLabel.stringValue }
    var selfTestSidebarPaneCollapsed: Bool { !isPanelShown(.files) }
    var selfTestReaderGroupWidth: CGFloat {
        readerGroupItem.viewController.view.frame.width
    }
    var selfTestRelationsPaneWidth: CGFloat {
        chromes[.relations]?.frame.width ?? 0
    }
    var selfTestContextPaneCollapsed: Bool { !isPanelShown(.context) }
    var selfTestRelationsPaneCollapsed: Bool { !isPanelShown(.relations) }
    var selfTestOutlineHidden: Bool { !isPanelShown(.outline) }
    /// Zone sizes as laid out (0 while a zone is collapsed): the side
    /// zones' widths and the bottom zone's height.
    var selfTestZoneWidths: [PanelZone: CGFloat] {
        window?.contentView?.layoutSubtreeIfNeeded()
        return Dictionary(uniqueKeysWithValues: zoneItems.map { zone, item in
            let frame = item.viewController.view.frame
            return (zone, item.isCollapsed ? 0 : zone == .bottom ? frame.height : frame.width)
        })
    }
    /// Panels on screen per zone, in stacking order.
    var selfTestShownPanels: [PanelZone: [PanelID]] {
        zoneViews.mapValues { $0.panels.map(\.id) }
    }
    var selfTestPanelHeights: [PanelID: CGFloat] {
        window?.contentView?.layoutSubtreeIfNeeded()
        return chromes.filter { $0.value.superview != nil }.mapValues(\.frame.height)
    }
    var selfTestPanelWidths: [PanelID: CGFloat] {
        window?.contentView?.layoutSubtreeIfNeeded()
        return chromes.filter { $0.value.superview != nil }.mapValues(\.frame.width)
    }
    /// The zone's own split view, for simulating a divider drag.
    func selfTestZoneSplit(_ zone: PanelZone) -> NSSplitView { zoneViews[zone]!.split }
    var selfTestOuterSplit: NSSplitView { outerSplitController.splitView }
    /// Reader group over the bottom zone, for simulating its divider drag.
    var selfTestCenterSplit: NSSplitView { centerSplitController.splitView }
    var selfTestTrailBarVisible: Bool {
        selfTestViewIsVisibleInWindow(trailView)
    }
    var selfTestTrailBreadcrumbTitles: [String] {
        trailView.breadcrumbTitles
    }
    var selfTestTrailBreadcrumbText: String {
        trailView.breadcrumbText
    }
    var selfTestTrailBranchCount: Int { trailView.branchCount }
    var selfTestTrailBarAccessibility: (
        label: String,
        value: String,
        role: String,
        valueSettable: Bool
    ) {
        (
            trailView.accessibilityLabel() ?? "",
            trailView.accessibilityValue() as? String ?? "",
            trailView.accessibilityRole()?.rawValue ?? "",
            trailView.isAccessibilitySelectorAllowed(
                NSSelectorFromString("setAccessibilityValue:")
            )
        )
    }
    var selfTestTrailBarFrameInContentView: NSRect {
        guard let contentView = window?.contentView else { return .zero }
        return trailView.convert(trailView.bounds, to: contentView)
    }
    var selfTestTrailPopoverVisible: Bool { trailView.isPopoverShown }
    var selfTestTrailPopoverPaths: [String] { trailView.popoverPaths }
    var selfTestTrailDetailText: String { trailView.detailValue }
    var selfTestTrailPopoverContentView: NSView? {
        trailView.popoverContentView
    }
    var selfTestSelectedTrailNodeID: TrailNodeID? {
        trailView.selectedTrailNodeID
    }
    func selfTestShowTrailPopover() { trailView.showPopover() }
    func selfTestCloseTrailPopover() { trailView.closePopover() }
    func selfTestSelectTrailNode(path: String) -> Bool {
        trailView.selectNode(path: path)
    }
    func selfTestRestoreSelectedTrailNode() {
        trailView.restoreSelectedNode()
    }
    var selfTestTrailReadingSetButtonState: (
        title: String,
        enabled: Bool,
        label: String
    ) {
        trailView.readingSetButtonState
    }
    func selfTestOpenSelectedTrailAsReadingSet() {
        trailView.openSelectedNodeAsReadingSet()
    }
    var selfTestContentSplitFrameInContentView: NSRect {
        guard let contentView = window?.contentView else { return .zero }
        return outerSplitController.view.convert(
            outerSplitController.view.bounds,
            to: contentView
        )
    }
    var selfTestStatusBarFrameInContentView: NSRect {
        guard let contentView = window?.contentView else { return .zero }
        return statusBar.convert(statusBar.bounds, to: contentView)
    }
    var selfTestStatusBarVisible: Bool {
        guard selfTestViewIsVisibleInWindow(statusBar) else { return false }
        let statusFrame = statusBar.convert(statusBar.bounds, to: nil)
        let contentFrame = outerSplitController.view.convert(
            outerSplitController.view.bounds,
            to: nil
        )
        return abs(statusFrame.height - 24) < 0.5
            && statusFrame.maxY <= contentFrame.minY + 0.5
    }
    var selfTestIndexStatusText: String { indexLabel.stringValue }
    var selfTestIndexStatusVisible: Bool {
        selfTestStatusBarVisible
            && indexLabel.isDescendant(of: statusBar)
            && selfTestViewIsVisibleInWindow(indexLabel)
    }
    var selfTestExactStatusVisible: Bool {
        selfTestStatusBarVisible
            && exactLabel.isDescendant(of: statusBar)
            && selfTestViewIsVisibleInWindow(exactLabel)
    }
    var selfTestExactGroupTitle: String? {
        relationController.selfTestExactGroupTitle
    }
    var selfTestExactGroupRowCount: Int {
        relationController.selfTestExactGroupRowCount
    }
    var selfTestExactGroupFrame: NSRect {
        relationController.selfTestExactGroupFrame
    }
    var selfTestHeuristicGroupFrame: NSRect {
        relationController.selfTestHeuristicGroupFrame
    }
    var selfTestReferenceGroupTitle: String? {
        relationController.selfTestReferenceGroupTitle
    }
    var selfTestReferenceGroupFrame: NSRect {
        relationController.selfTestReferenceGroupFrame
    }
    var selfTestDirectionSegmentFrames: [NSRect] {
        relationController.selfTestDirectionSegmentFrames
    }
    var selfTestReferenceGroupVisibleWithGeometry: Bool {
        relationController.selfTestReferenceGroupVisibleWithGeometry
    }
    var selfTestReferenceSegmentVisibleWithGeometry: Bool {
        relationController.selfTestReferenceSegmentVisibleWithGeometry
    }
    var selfTestReferenceSegmentDoesNotOverlapOtherDirections: Bool {
        relationController.selfTestReferenceSegmentDoesNotOverlapOtherDirections
    }
    var selfTestRelationsVisibleRect: NSRect {
        relationController.selfTestRelationsVisibleRect
    }
    var selfTestExactGroupVisibleWithGeometry: Bool {
        relationController.selfTestExactGroupVisibleWithGeometry
    }
    var selfTestExactAndHeuristicGroupsDoNotOverlap: Bool {
        relationController.selfTestExactAndHeuristicGroupsDoNotOverlap
    }
    var selfTestExternalGroupTitle: String? {
        relationController.selfTestExternalGroupTitle
    }
    func selfTestVisibleRelationEdgeTitles(inGroup titlePrefix: String) -> [String] {
        relationController.selfTestVisibleEdgeTitles(inGroup: titlePrefix)
    }
    func selfTestVisibleRelationEdgeSubtitle(
        titled title: String,
        inGroup titlePrefix: String
    ) -> String? {
        relationController.selfTestVisibleEdgeSubtitle(
            titled: title,
            inGroup: titlePrefix
        )
    }
    func selfTestRelationAccessibility(
        titled title: String,
        inGroup titlePrefix: String
    ) -> (
        label: String,
        value: String,
        role: String,
        valueSettable: Bool
    )? {
        relationController.selfTestAccessibility(
            titled: title,
            inGroup: titlePrefix
        )
    }
    func selfTestVisibleRelationEdgeFrames(
        inGroup titlePrefix: String
    ) -> [NSRect] {
        relationController.selfTestVisibleEdgeFrames(inGroup: titlePrefix)
    }
    var selfTestPossibleRelationDisclosureTitle: String? {
        relationController.selfTestPossibleDisclosureTitle
    }
    func selfTestExpandPossibleRelations() -> Bool {
        relationController.selfTestExpandPossibleMatches()
    }
    var selfTestVisibleRelationText: [String] {
        relationController.selfTestVisibleText()
    }
    var selfTestExactAndReferenceGroupsDoNotOverlap: Bool {
        relationController.selfTestExactAndReferenceGroupsDoNotOverlap
    }
    var selfTestRelationResultsAndDirectionControlDoNotOverlap: Bool {
        relationController.selfTestResultsAndDirectionControlDoNotOverlap
    }
    var selfTestRelationLayoutPasses: Int {
        relationController.selfTestLayoutPasses
    }
    var selfTestSelectedRelationEdgeTitle: String? {
        relationController.selfTestSelectedEdgeTitle
    }
    var selfTestLastRelationAccessibilityNotification: String? {
        relationController.selfTestLastAccessibilityNotification
    }
    var selfTestRelationAccessibilityNotificationCount: Int {
        relationController.selfTestAccessibilityNotificationCount
    }
    var selfTestRelationOpenCount: Int {
        relationController.selfTestOpenCount
    }
    var selfTestRelationNodeReloads: Int {
        relationController.selfTestNodeReloads
    }
    func selfTestPressRelationKey(_ keyCode: UInt16) -> Bool {
        relationController.selfTestPressKey(keyCode)
    }
    func selfTestExpandRelationEdge(titled title: String) -> Bool {
        relationController.selfTestExpandEdge(titled: title)
    }
    var selfTestLeftReaderBytes: [UInt8]? { readerController.displayedBytes }
    var selfTestBookmarkMarkerLines: [Int] { readerController.bookmarkMarkerLines }
    var selfTestBookmarkMarkerAccessibilityLabel: String? {
        readerController.bookmarkMarkerAccessibilityLabel
    }
    func selfTestLeftReaderFontName(at byteOffset: UInt32) -> String? {
        readerController.selfTestFontName(at: byteOffset)
    }
    func selfTestLeftReaderFontSize(at byteOffset: UInt32) -> CGFloat? {
        readerController.selfTestFontSize(at: byteOffset)
    }
    var selfTestRightReaderBytes: [UInt8]? { secondaryReaderController.displayedBytes }
    var selfTestGutterCounts: [DiffCore.MarkerKind: Int] {
        let left = readerController.diffMarkerCounts
        let right = secondaryReaderController.diffMarkerCounts
        var counts = left
        for (kind, count) in right { counts[kind, default: 0] += count }
        return counts
    }
    var selfTestGutterCoexistsWithLineNumbers: Bool {
        let leftHasDiff = !readerController.diffMarkerCounts.isEmpty
        let rightHasDiff = !secondaryReaderController.diffMarkerCounts.isEmpty
        return (leftHasDiff || rightHasDiff)
            && (!leftHasDiff || readerController.gutterShowsLineNumbersAndDiff)
            && (!rightHasDiff
                || secondaryReaderController.gutterShowsLineNumbersAndDiff)
    }
    var selfTestSecondaryReaderCollapsed: Bool { secondaryReaderItem.isCollapsed }
    func selfTestFocusSecondaryReaderText() { secondaryReaderController.focusText() }
    var selfTestEmptyStateExists: Bool { readerController.selfTestEmptyStateExists }
    var selfTestEmptyStateTexts: [String] { readerController.selfTestEmptyStateTexts }
    var selfTestEmptyStateButtonTitles: [String] {
        readerController.selfTestEmptyStateButtonTitles
    }
    var selfTestEmptyStateAttachedToWindow: Bool {
        readerController.selfTestEmptyStateAttachedToWindow
    }
    var selfTestEmptyStateUnhidden: Bool {
        readerController.selfTestEmptyStateUnhidden
    }
    var selfTestEmptyStateFrameVisibleInWindow: Bool {
        readerController.selfTestEmptyStateFrameVisibleInWindow
    }
    var selfTestEmptyStateMarkVisibleInWindow: Bool {
        readerController.selfTestEmptyStateMarkVisibleInWindow
    }
    var selfTestEmptyStateMarkIs48Square: Bool {
        readerController.selfTestEmptyStateMarkIs48Square
    }
    var selfTestEmptyStateMarkUsesCairnDrawing: Bool {
        readerController.selfTestEmptyStateMarkUsesCairnDrawing
    }
    var selfTestEmptyStateNotCoveredByReader: Bool {
        readerController.selfTestEmptyStateNotCoveredByReader
    }
    var selfTestEmptyStateTitleVisibleInWindow: Bool {
        readerController.selfTestEmptyStateTitleVisibleInWindow
    }
    var selfTestEmptyStateButtonVisibleInWindow: Bool {
        readerController.selfTestEmptyStateButtonVisibleInWindow
    }
    var selfTestEmptyStateOpenButtonIsVisibleDefaultAction: Bool {
        readerController.selfTestEmptyStateOpenButtonIsVisibleDefaultAction
    }
    var selfTestCommitButtonTitle: String { commitButton.title }
    var selfTestCommitToolbarItemExistsAndVisible: Bool {
        selfTestToolbarItemExistsAndVisible(identifier: Self.commitItemIdentifier)
    }
    func selfTestShowCommitPicker(compare: Bool) {
        if compare {
            showCompareCommitPicker()
        } else {
            showCommitPicker(commitButton)
        }
    }
    func selfTestCloseCommitPicker(compare: Bool) {
        (compare ? compareCommitPickerPopover : commitPickerPopover)?.selfTestClose()
    }
    func selfTestCommitPickerGeometry(compare: Bool) -> (
        contentHeight: CGFloat,
        viewportHeight: CGFloat,
        commitRowFrames: [NSRect],
        visibleCommitRows: Int,
        shown: Bool
    )? {
        (compare ? compareCommitPickerPopover : commitPickerPopover)?
            .selfTestGeometry
    }
    var selfTestSymbolsToolbarItemExistsAndVisible: Bool {
        selfTestToolbarItemExistsAndVisible(identifier: Self.symbolsItemIdentifier)
    }
    var selfTestSettingsToolbarItemExistsAndVisible: Bool {
        selfTestToolbarItemExistsAndVisible(identifier: Self.settingsItemIdentifier)
    }
    var selfTestProfileToolbarItemExistsAndVisible: Bool {
        selfTestToolbarItemExistsAndVisible(identifier: Self.profileItemIdentifier)
    }
    var selfTestProfileToolbarItemRegisteredAndHidden: Bool {
        guard let toolbar = window?.toolbar else { return false }
        return toolbarAllowedItemIdentifiers(toolbar)
            .contains(Self.profileItemIdentifier)
            && !selfTestProfileToolbarItemExistsAndVisible
    }
    var selfTestProfileTitle: String { profileButton.title }
    var selfTestProfileButtonVisibleWithGeometry: Bool {
        guard window != nil,
              selfTestProfileToolbarItemExistsAndVisible,
              !profileButton.isHiddenOrHasHiddenAncestor,
              profileButton.frame.width > 0,
              profileButton.frame.height > 0,
              let container = profileButton.superview
        else { return false }
        return !container.visibleRect.intersection(profileButton.frame).isEmpty
    }
    var selfTestProfileButtonFrame: NSRect { profileButton.frame }
    var selfTestProfileContainerBounds: NSRect {
        profileButton.superview?.bounds ?? .zero
    }
    var selfTestProfileMenuTitles: [String] {
        makeProfileMenu().items.compactMap(\.title)
    }
    func selfTestSwitchFeatureSelection(
        _ featureSelection: FeatureSelection
    ) -> Bool {
        guard let item = makeProfileMenu().items.first(where: {
            $0.representedObject as? String == featureSelection.rawValue
        }), let action = item.action
        else { return false }
        return NSApplication.shared.sendAction(
            action,
            to: item.target,
            from: item
        )
    }
    func prepareTitledWindowForSelfTest() {
        guard let window else { return }
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.toolbar = toolbar
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        toolbar.validateVisibleItems()
    }
    var selfTestReaderDocumentVisibleInWindow: Bool {
        readerController.selfTestReaderDocumentVisibleInWindow
    }
    func selfTestNavigateNextDiffHunk() -> (before: Int?, after: Int?) {
        guard let hunk = model.compare.diff?.hunks.first else { return (nil, nil) }
        if let target = hunk.lines.first(where: {
            $0.kind != .context && $0.rightLine != nil
        })?.rightLine {
            let lineCount = model.compare.diff?.rightLineCount ?? 0
            let prime = target == 1 ? lineCount : 1
            if prime > 0, prime != target {
                _ = secondaryReaderController.revealDiffLine(prime)
            }
            let before = secondaryReaderController.selectedDiffLine
            nextDiffHunk(nil)
            return (before, secondaryReaderController.selectedDiffLine)
        }
        if let target = hunk.lines.first(where: {
            $0.kind != .context && $0.leftLine != nil
        })?.leftLine {
            let lineCount = model.compare.diff?.leftLineCount ?? 0
            let prime = target == 1 ? lineCount : 1
            if prime > 0, prime != target {
                _ = readerController.revealDiffLine(prime)
            }
            let before = readerController.selectedDiffLine
            nextDiffHunk(nil)
            return (before, readerController.selectedDiffLine)
        }
        return (nil, nil)
    }

    func selfTestSetContextPinned(_ pinned: Bool) {
        contextController.selfTestSetPinned(pinned)
    }

    /// Feeds a user caret move from the primary reader, as `onCaretFollow` does.
    func selfTestFollowCaret(offset: UInt32) {
        handleReaderCaret(offset: offset, from: readerController)
    }

    /// Switches the lens tracking through its segmented control.
    func selfTestChooseLensTracking(_ tracking: ContextWindowModel.Tracking) {
        contextController.selfTestChooseTracking(tracking)
    }

    func selfTestReaderClick(offset: UInt32, commandClick: Bool) {
        handleReaderClick(offset: offset, commandClick: commandClick, from: readerController)
    }

    func selfTestReaderRelation(
        offset: UInt32,
        direction: RelationTreeModel.Direction
    ) {
        handleReaderRelation(offset: offset, direction: direction)
    }

    func selfTestSelectRelationEdge(titled title: String) -> Bool {
        relationController.selfTestSelectEdge(titled: title)
    }

    func selfTestDeselectRelation() {
        relationController.selfTestDeselect()
    }

    func selfTestChangeRelationDirection(_ direction: RelationTreeModel.Direction) {
        relationController.selfTestChangeDirection(direction)
    }

    func selfTestOpenRelationSelection() {
        relationController.selfTestOpenSelection()
    }

    private func selfTestToolbarItemExistsAndVisible(
        identifier: NSToolbarItem.Identifier
    ) -> Bool {
        return window?.toolbar?.visibleItems?.contains {
            $0.itemIdentifier == identifier
        } == true
    }

    private func selfTestViewIsVisibleInWindow(_ view: NSView) -> Bool {
        guard let window = view.window,
              let contentView = window.contentView,
              !view.isHiddenOrHasHiddenAncestor,
              view.bounds.width > 0,
              view.bounds.height > 0
        else { return false }
        let frameInWindow = view.convert(view.bounds, to: nil)
        let contentFrameInWindow = contentView.convert(contentView.bounds, to: nil)
        let visibleFrame = frameInWindow.intersection(contentFrameInWindow)
        return visibleFrame.width > 0 && visibleFrame.height > 0
    }

    // MARK: - Seek palette and project search

    /// D1: ⌘T and ⌘P share one Seek palette; ⌘T only starts in project symbols.
    func showSymbolSearch() {
        showPalette(prefill: "#")
    }

    func showPalette(prefill: String = "") {
        if palettePanel == nil {
            palettePanel = PalettePanel(
                appModel: model,
                settings: currentReaderSettings
            ) { [weak self] file, offset, expectedContentID in
                self?.navigate(
                    to: file,
                    byteOffset: offset,
                    cause: .search,
                    expectedContentID: expectedContentID
                )
            }
        }
        palettePanel?.show(
            prefill: prefill,
            relativeTo: window
        )
    }

    /// Builds the search panel and wraps every panel's view in its chrome.
    /// The controllers become children of the window's root controller so
    /// they keep one parent wherever their panel is placed.
    private func configurePanels(host: NSViewController) {
        let panel = SearchPanel(appModel: model, onOpen: { [weak self] file, range, contentID, focusReader in
            guard let self else { return }
            let browses = !focusReader && Self.isListBrowsing(NSApp.currentEvent)
            if self.model.selectedFile?.standardizedFileURL != file.standardizedFileURL || self.model.selectedByteOffset != range.lowerBound {
                self.navigate(to: file, byteOffset: range.lowerBound, cause: .search, expectedContentID: contentID,
                              browsing: browses ? .searchResults : nil)
            } else if !browses {
                // Clicking the row already previewed picks it.
                self.model.endBrowsing()
            }
            self.readerController.revealProjectSearchMatch(range, expectedContentID: contentID)
            self.refreshProjectSearchHits()
            if focusReader { self.returnFocusToReader() }
        }, onReturnToReader: { [weak self] in self?.returnFocusToReader() })
        panel.onResultsChanged = { [weak self] in self?.refreshProjectSearchHits() }
        searchPanel = panel
        model.projectSearch.onStateChanged = { [weak self] in
            guard let self else { return }
            self.model.scheduleSessionCheckpoint(panelPreset: self.panelPreset)
        }
        symbolsPanel.host = self
        for controller in [sidebarController, relationController, contextController, panel, docsController, symbolsPanel, aiController, guideController]
            as [NSViewController] {
            host.addChild(controller)
        }
        sidebarController.loadViewIfNeeded()
        let contents: [(PanelID, NSView, [NSButton])] = [
            (.files, sidebarController.filesController.view, sidebarController.filesAccessories),
            (.outline, sidebarController.outlineController.view, sidebarController.outlineAccessories),
            (.relations, relationController.view, []),
            (.context, contextController.view, []),
            (.search, panel.view, []),
            (.docs, docsController.view, []),
            (.symbols, symbolsPanel.view, []),
            (.ai, aiController.view, []),
            (.guide, guideController.view, []),
        ]
        for (id, content, accessories) in contents {
            let chrome = PanelChromeView(id: id, title: panelTitle(id), content: content, accessories: accessories)
            chrome.host = self
            chromes[id] = chrome
        }
        for zoneView in zoneViews.values { zoneView.host = self }
        for split in [outerSplitController.splitView, centerSplitController.splitView, readerSplitController.splitView] {
            (split as? DividerTrackingSplitView)?.onDividerDragEnded = { [weak self] in
                self?.dividerDragEnded()
            }
        }
    }

    /// Underlines the visible search results in the main reader while the
    /// search panel is on screen; hiding it clears the underlines.
    private func refreshProjectSearchHits() {
        let showing = isPanelShown(.search)
        let contentID = readerController.displayedContentID
        readerController.setQueryHits(
            showing ? searchPanel?.queryHits(forContent: contentID) ?? [] : [],
            contentID: contentID
        )
    }
    func showProjectSearch() {
        let selection = focusedReader.hasFocusedText ? focusedReader.selectedSourceText : nil
        setPanelVisible(.search, true)
        searchPanel?.focusInput(selection: selection)
    }
    func nextProjectSearchResult() { searchPanel?.moveResult(by: 1) }
    func previousProjectSearchResult() { searchPanel?.moveResult(by: -1) }
    func toggleProjectSearchResults() {
        if isPanelShown(.search) { setPanelVisible(.search, false) } else { showProjectSearch() }
    }

    /// ⌃⌘S: show the project symbols and focus their filter; pressed again
    /// while the filter has focus, hide the panel (B6.3).
    func toggleProjectSymbols() {
        if isPanelShown(.symbols), symbolsPanel.filterHasFocus {
            setPanelVisible(.symbols, false)
        } else {
            setPanelVisible(.symbols, true)
            symbolsPanel.focusFilter()
        }
    }

    func locateCurrentProjectSymbol() {
        setPanelVisible(.symbols, true)
        symbolsPanel.locate()
    }

    /// The panel follows the window's sessions and the focused source file.
    private func refreshProjectSymbols() {
        symbolsPanel.model.update(from: model)
        if let file = paneFile(for: focusedReader), let path = projectPath(for: file),
           LanguageMode.classify(path: path, languages: model.projectLanguages) != nil {
            symbolsPanel.model.setCurrentFile(path)
        }
    }

    func selfTestSetProjectSearchQuery(_ query: String) {
        searchPanel?.selfTestSetQuery(query)
    }

    func selfTestRevealProjectSearchTruncationRow() {
        searchPanel?.selfTestRevealTruncationRow()
    }

    var selfTestProjectSearchOutlineState: (
        totalRows: Int,
        groupRows: Int,
        matchRows: Int,
        truncationRows: Int,
        truncationVisible: Bool,
        truncationDiagnostic: [String: String]?,
        status: String,
        searching: Bool
    )? {
        searchPanel?.selfTestOutlineState
    }

    // MARK: - Tab commands

    func openSelectedFileInNewTab() {
        guard let file = sidebarController.selectedFile else { return }
        openInNewTab(file)
    }

    func closeActiveTab() {
        guard let index = model.tabStrip.activeIndex else { return }
        closeTab(index)
    }

    func selectPreviousTab() {
        selectRelativeTab(-1)
    }

    func selectNextTab() {
        selectRelativeTab(1)
    }

    // MARK: - Panels

    var canCloseComparison: Bool {
        model.compare.rightRevision != nil || (!secondaryReaderItem.isCollapsed && !isReferenceActive)
    }

    /// Closes only the split: panel visibility stays as it is.
    func closeComparison() {
        guard canCloseComparison else { return }
        model.clearCompare()
        if panelPreset == .compare { panelPreset = .reading }
        if !isReferenceActive { closeSecondaryReader() }
        applyPanelLayout()
        if model.referencePane != nil { renderSecondaryReader() }
        model.scheduleSessionCheckpoint(panelPreset: panelPreset)
        render()
    }

    func toggleRelations() { setPanelVisible(.relations, !isPanelShown(.relations)) }

    /// Status-bar Context button: the same switch as the panel menu.
    @objc func toggleContext(_ sender: Any?) {
        guard contentSurfaceMode == .source, !readingSetLayoutActive else { return }
        setPanelVisible(.context, !isPanelShown(.context))
    }

    /// Anything the lens can show counts: a candidate, a type hop still
    /// waiting for Exact (no targets yet), the enclosing scope — and the
    /// enclosing mode itself, which the user chose from the pane.
    private var contextHasContent: Bool {
        let lens = model.contextWindow
        return lens.candidateCount > 0
            || lens.displayedCandidate != nil
            || lens.activeTypeHop != nil
            || lens.activeEnclosingScope != nil
            || lens.tracking == .enclosing
            || lens.isPinned
    }

    private func renderContextButton(theme: ReaderTheme? = nil) {
        let visible = isPanelShown(.context)
        contextButton.setAccessibilityLabel(visible ? localized("main.hide.definition.context") : localized("main.show.definition.context"))
        let theme = theme ?? ReaderTheme(settings: currentReaderSettings)
        contextButton.contentTintColor = visible ? theme.accentColor : theme.chromeSecondaryColor
    }

    @objc private func showExactStatusDetails(_ sender: Any?) {
        model.exactCoordinator.refreshReadiness()
        renderExactStatus()
        let anchor: NSView = sender as? NSButton ?? exactLabel
        let popover = exactStatusPopover
        let controller = NSViewController()
        let detail = NSTextView(frame: NSRect(x: 0, y: 0, width: 328, height: 300))
        detail.string = exactLabel.stringValue + "\n\n"
            + (exactLabel.toolTip ?? localized("main.provider.information.is.not.available.yet"))
            + "\n\n" + localized("main.limited.analysis.detail")
        detail.isEditable = false
        detail.isSelectable = true
        detail.font = .systemFont(ofSize: 12)
        detail.drawsBackground = false
        detail.textContainer?.widthTracksTextView = true
        detail.autoresizingMask = [.width]
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = detail
        controller.view = NSView()
        let restart = NSButton(title: localized("main.restart.analysis"), target: self, action: #selector(restartExactAnalysis(_:)))
        restart.bezelStyle = .rounded
        restart.isEnabled = model.snapshotPhase == .fullReady
            && (model.exactCoordinator.readiness != .preparing
                || model.exactCoordinator.acceptsRequests)
        let missingDependencies = missingDependencySetup
        var views: [NSView] = [scroll, restart]
        if let missingDependencies {
            dependencySetupView.update(setup: missingDependencies, fetch: model.dependencyFetch)
            let divider = NSBox()
            divider.boxType = .separator
            views.insert(contentsOf: [dependencySetupView, divider], at: 0)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor, constant: -16),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(equalToConstant: missingDependencies == nil ? 300 : 120),
            controller.view.widthAnchor.constraint(equalToConstant: 360),
        ])
        for view in views.prefix(2) where missingDependencies != nil {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
        // A shown popover is not key, and its selectable detail text would
        // swallow Return; make it key with no first responder so Return
        // reaches the highlighted "download" default button.
        if missingDependencies != nil, let popoverWindow = controller.view.window {
            popoverWindow.makeKey()
            popoverWindow.makeFirstResponder(nil)
        }
    }

    /// The install for the active unit while analysis reports its
    /// dependencies missing.
    private var missingDependencySetup: DependencySetup? {
        guard model.exactCoordinator.readiness == .ready,
              model.exactCoordinator.analysisEnvironment?.limitations
                .contains(.dependenciesUnavailableOffline) == true
        else { return nil }
        return model.exactCoordinator.dependencySetup
    }

    /// Opens the status popover once per unit and window when analysis
    /// first reports missing dependencies, if the window is in front and
    /// nothing else is showing there.
    private func nudgeMissingDependencies() {
        guard let setup = missingDependencySetup,
              !dependencyNudges.contains(setup.directory.path),
              window?.isKeyWindow == true,
              window?.attachedSheet == nil,
              !exactStatusPopover.isShown
        else { return }
        dependencyNudges.insert(setup.directory.path)
        showExactStatusDetails(nil)
    }

    @objc private func restartExactAnalysis(_ sender: NSButton) {
        exactStatusPopover.close()
        model.restartExactAnalysis()
    }

    var canShowResolutionInspector: Bool {
        relationController.canInspectSelection
    }

    func showResolutionInspector() {
        setPanelVisible(.relations, true)
        _ = relationController.showSelectedInspector()
    }

    var canShowReadingTrail: Bool {
        !model.readingTrail.nodes.isEmpty
    }

    func showReadingTrail() {
        trailView.showPopover()
    }

    /// Sees every key before the focused view does; nil takes the event.
    func handleEscape(_ event: NSEvent) -> NSEvent? {
        guard event.keyCode == 53, archaeology == nil else { return event }
        // The card closes first, whichever view holds focus, including
        // the card itself after a click inside it.
        if event.window === window || symbolDocCard.contains(event.window),
           escapeSymbolDocumentation()
        {
            return nil
        }
        guard event.window === window else { return event }
        // Escape in these panels is their own: clear the filter, close hints.
        if searchPanel?.hasSearchFocus == true || symbolsPanel.hasFocus { return event }
        if isFindBarVisible {
            _ = closeFindBar()
            return nil
        }
        if isFocusMode {
            _ = toggleFocusCurrentScope()
            return nil
        }
        return event
    }

    /// No language to analyze: another version can't be indexed to compare
    /// with, and the reading session isn't saved.
    var isBrowseOnly: Bool {
        if case .browsing = model.projectState { true } else { false }
    }

    /// A preset is a display combination; Compare also opens the split.
    func applyPanelPreset(_ preset: PanelPresetModel) {
        guard !preset.opensReaderSplit || !isBrowseOnly else { return }
        panelPreset = preset
        panelLayout.apply(preset)
        contextOpenedExplicitly = false
        if preset.opensReaderSplit {
            _ = ensureRoomForSplit()
            openSecondaryReader()
        } else if !isReferenceActive {
            closeSecondaryReader()
        }
        applyPanelLayout()
        savePanelLayout()
        if model.referencePane != nil { renderSecondaryReader() }
        model.scheduleSessionCheckpoint(panelPreset: panelPreset)
    }

    /// Which surface the window currently presents. Derived from project
    /// state and the selected file's kind; drives the temporary panel
    /// overrides without writing back into the stored layout.
    private enum ContentSurfaceMode: Equatable {
        case noProject
        case nonSource
        case source
    }

    private var contentSurfaceMode: ContentSurfaceMode?

    private func currentContentSurfaceMode() -> ContentSurfaceMode {
        switch model.projectState {
        case .empty, .failed:
            return .noProject
        case .indexing, .ready, .browsing:
            if model.tabStrip.activeTab?.fileURL == nil {
                return .source
            }
            guard let file = model.selectedFile else { return .source }
            return model.languageMode(for: file) == nil ? .nonSource : .source
        }
    }

    // MARK: - Window lifecycle and close

    func windowDidResize(_ notification: Notification) {
        window?.contentView?.layoutSubtreeIfNeeded()
        if needsPanelGeometry { applyPanelLayout() }
    }

    func windowDidBecomeMain(_ notification: Notification) {
        onProjectWindowBecameActive?(self)
    }

    /// Approval stage: capture the reading state and run the final
    /// checkpoint before anything is torn down. A failed save offers
    /// retry / cancel close / continue here — `windowWillClose` is too
    /// late to ask. Nothing irreversible happens yet.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isClosing { return true }
        model.projectSearch.commitQuery()
        while true {
            do {
                try checkpointSessionSynchronouslyReportingFailure()
                return true
            } catch {
                guard let window else { return true }
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = localized("main.reading.session.not.saved")
                alert.informativeText =
                    localizedFormat("main.session.save.failure", projectURL.map(RemoteOrigin.displayName(for:)) ?? localized("main.this.project"), Self.sessionSaveFailureSummary(error))
                alert.addButton(withTitle: localized("main.retry.save"))
                alert.addButton(withTitle: localized("main.close.without.saving"))
                alert.addButton(withTitle: localized("main.cancel"))
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    continue
                case .alertSecondButtonReturn:
                    return true
                default:
                    return false
                }
            }
        }
    }

    nonisolated private static func sessionSaveFailureSummary(
        _ error: any Error
    ) -> String {
        let text = String(describing: error)
        return String(text.prefix(200))
    }

    /// Approved-close stage: mark closing (routing stops here), flush what
    /// can still be flushed synchronously, then finish the asynchronous
    /// teardown (task cancellation, Exact provider exit) while the
    /// application keeps this controller alive. Idempotent.
    func windowWillClose(_ notification: Notification) {
        // Final synchronous capture happens before anything tears down;
        // failures already surfaced (and were approved) in windowShouldClose.
        beginTeardown(runFinalCheckpoint: true)
    }

    /// Shared teardown entry for window close and application termination
    /// (§7.1). The controller keeps claiming its project (and stays in the
    /// application's collection) until the asynchronous finish released it,
    /// so a repeat open of the same project waits instead of racing a
    /// second session writer. Idempotent.
    func beginTeardown(runFinalCheckpoint: Bool) {
        guard !isClosing else { return }
        isClosing = true
        archaeology?.dismiss()
        journeyRequest = nil
        guideController.journeys.cancel()
        activationObserver.map(NotificationCenter.default.removeObserver)
        keyWindowObserver.map(NotificationCenter.default.removeObserver)
        model.cancelDependencyFetch()
        model.symbolHover.dismiss()
        symbolDocCard.hide()
        readerController.cancelDerivedDataSubscription()
        secondaryReaderController.cancelDerivedDataSubscription()
        contextController.cancelDerivedDataSubscription()
        if runFinalCheckpoint {
            checkpointSessionSynchronously()
        }
        pendingRecentProjectRoot = nil
        onProjectWindowClosing?(self)
        closeAuxiliaryPanels()
        cancelSessionRestore()
        escapeMonitor.map(NSEvent.removeMonitor)
        escapeMonitor = nil
        teardownTask = Task { [weak self] in
            guard let self else { return }
            await self.model.closeProject()
            self.projectURL = nil
            self.onProjectWindowClosed?(self)
            self.resumeCloseWaiters()
        }
    }

    /// Closes every tool surface this window owns so no orphan panel
    /// outlives its project window. Panels are dismissed with orderOut:
    /// their controllers own the windows, so window.close()'s
    /// released-when-closed semantics would over-release them once the
    /// controller reference drops.
    private func closeAuxiliaryPanels() {
        palettePanel?.window?.orderOut(nil)
        palettePanel = nil
        searchPanel?.dismissHints()
        searchPanel = nil
        bookmarkPanel?.closePanel()
        bookmarkPanel = nil
        commitPickerPopover?.dismiss()
        commitPickerPopover = nil
        compareCommitPickerPopover?.dismiss()
        compareCommitPickerPopover = nil
    }

    /// Suspends until an approved close finished its asynchronous teardown.
    func waitForCloseCompletion() async {
        guard isClosing else { return }
        await withCheckedContinuation { continuation in
            closeWaiters.append(continuation)
        }
    }

    /// Teardown entry for application termination: identical to a window
    /// close except that the terminator already ran (or explicitly skipped)
    /// the final saves, so no second checkpoint runs here. The terminator
    /// then awaits `teardownCompletion()` for every window, including ones
    /// whose close is still finishing (§7.2).
    func beginTerminateTeardown() {
        beginTeardown(runFinalCheckpoint: false)
    }

    /// Waits for this window's asynchronous teardown to finish (provider
    /// exit, cache reference release, claim release). Returns immediately
    /// when teardown never started.
    func teardownCompletion() async {
        await teardownTask?.value
    }

    private func resumeCloseWaiters() {
        let waiters = closeWaiters
        closeWaiters = []
        waiters.forEach { $0.resume() }
    }

    // MARK: - Panel layout

    /// Re-evaluates the surface (no project / non-source / source) when it
    /// actually changes; its temporary override is computed in
    /// `isPanelShown`, so nothing is saved or restored here.
    private func updateContentSurfaceIfNeeded() {
        let mode = currentContentSurfaceMode()
        guard mode != contentSurfaceMode else { return }
        contentSurfaceMode = mode
        switch mode {
        case .noProject: trailView.isHidden = true
        case .source: trailView.isHidden = false
        case .nonSource: break
        }
        applyPanelLayout()
    }

    /// True while a temporary override hides panels; sizes measured then are
    /// not recorded.
    private var panelOverrideActive: Bool {
        contentSurfaceMode != .source || readingSetLayoutActive || splitHidesZones
    }

    /// Effective visibility: the stored layout minus the temporary
    /// overrides, with Context following its automatic rule.
    func isPanelShown(_ id: PanelID) -> Bool {
        guard chromes[id] != nil else { return false }
        switch contentSurfaceMode {
        case .noProject: return false
        // Project symbols stay through a non-source preview (B5.4); so do AI
        // and the guide, whose answers and steps open Markdown and other
        // non-source files.
        case .nonSource: if ![.files, .symbols, .ai, .guide].contains(id) { return false }
        case .source, nil: break
        }
        // The split needs width; the bottom zone shares the reader's.
        if splitHidesZones, panelLayout.zone(of: id).zone != .bottom { return false }
        if readingSetLayoutActive { return readingSetRevealed.contains(id) }
        guard !panelLayout.hidden.contains(id) else { return false }
        return id != .context || contextHasContent || contextOpenedExplicitly
    }

    /// The one switch behind ×, the panel menu, the status-bar button and
    /// the commands. Inside a Reading Set it only affects that Reading Set.
    func setPanelVisible(_ id: PanelID, _ visible: Bool) {
        guard let chrome = chromes[id] else { return }
        if visible {
            splitHidesZones = false
            if id == .context { contextOpenedExplicitly = true }
        } else {
            if id == .context { contextOpenedExplicitly = false }
            if id == .search {
                model.projectSearch.commitQuery()
                searchPanel?.dismissHints()
            }
            if let responder = window?.firstResponder as? NSView, responder.isDescendant(of: chrome) {
                readerController.focusText()
            }
        }
        if readingSetLayoutActive {
            if visible { readingSetRevealed.insert(id) } else { readingSetRevealed.remove(id) }
            applyPanelLayout()
        } else {
            panelLayout.setVisible(id, visible)
            applyPanelLayout()
            savePanelLayout()
        }
    }

    /// Appends the panel to another zone (title-bar menu).
    func movePanel(_ id: PanelID, to zone: PanelZone) {
        panelLayout.move(id, to: zone, at: panelLayout.panels(in: zone).count)
        applyPanelLayout()
        savePanelLayout()
    }

    private func shownPanels(in zone: PanelZone) -> [PanelID] {
        zoneViews[zone]!.panels.map(\.id)
    }

    func canShiftPanel(_ id: PanelID, by delta: Int) -> Bool {
        panelLayout.canShift(id, by: delta, among: shownPanels(in: panelLayout.zone(of: id).zone))
    }

    func shiftPanel(_ id: PanelID, by delta: Int) {
        panelLayout.shift(id, by: delta, among: shownPanels(in: panelLayout.zone(of: id).zone))
        applyPanelLayout()
        savePanelLayout()
    }

    /// A drop before the `index`-th panel on screen (or at the end).
    func dropPanel(_ id: PanelID, in zone: PanelZone, beforeShownIndex index: Int) {
        let shown = shownPanels(in: zone)
        let anchor = index < shown.count ? shown[index] : nil
        guard anchor != id else { return }
        let all = panelLayout.panels(in: zone)
        panelLayout.move(id, to: zone, at: anchor.flatMap { all.firstIndex(of: $0) } ?? all.count)
        applyPanelLayout()
        savePanelLayout()
    }

    /// Opens empty zones as 72pt drop targets; panels are not rebuilt.
    func panelDragBegan() {
        isDraggingPanel = true
        for zone in PanelZone.allCases where zoneViews[zone]!.panels.isEmpty {
            zoneItems[zone]!.isCollapsed = false
        }
        applyZoneWidths()
    }

    func panelDragEnded() {
        isDraggingPanel = false
        applyPanelLayout()
    }

    /// Records zone sizes, panel sizes and the reader split ratio when the
    /// user finishes dragging any divider (also the tests' stand-in for
    /// that drag).
    func dividerDragEnded() {
        guard !panelOverrideActive, !isDraggingPanel else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        let readerSplit = readerSplitController.splitView
        if !secondaryReaderItem.isCollapsed, readerSplit.bounds.width > readerSplit.dividerThickness,
           let primary = readerSplit.arrangedSubviews.first
        {
            let fraction = primary.frame.width / (readerSplit.bounds.width - readerSplit.dividerThickness)
            if fraction > 0, fraction < 1 { panelLayout.readerSplitFraction = fraction }
        }
        for zone in PanelZone.allCases {
            let zoneView = zoneViews[zone]!
            guard !zoneItems[zone]!.isCollapsed, !zoneView.panels.isEmpty else { continue }
            panelLayout.zoneWidths[zone] = zone == .bottom ? zoneView.frame.height : zoneView.frame.width
            panelLayout.recordHeights(zoneView.measuredHeights, for: zoneView.panels.map(\.id))
        }
        savePanelLayout()
    }

    /// Puts the effective panels on screen. Zones are rebuilt only when
    /// their panel list changed, so heights do not reflow mid-drag; widths
    /// and heights are placed only for zones that appeared or changed.
    private func applyPanelLayout(forceGeometry: Bool = false) {
        // The note under the reader leaves and returns with the panel. The
        // journey itself keeps its place and its way back to the origin.
        if !isPanelShown(.guide) { guideController.hideReaderNote() }
        defer { restoreJourneyNote() }
        if contextHasContent { contextOpenedExplicitly = false }
        let searchWasShown = chromes[.search]?.superview != nil
        var desired: [PanelZone: [PanelChromeView]] = [:]
        var changed: [PanelZone] = []
        for zone in PanelZone.allCases {
            let views = panelLayout.panels(in: zone).filter(isPanelShown).compactMap { chromes[$0] }
            desired[zone] = views
            if views.map(ObjectIdentifier.init) != zoneViews[zone]!.panels.map(ObjectIdentifier.init) {
                changed.append(zone)
            }
        }
        // Detach first: a panel may be moving from one zone to the other.
        for zone in changed { zoneViews[zone]!.setPanels([]) }
        for zone in changed { zoneViews[zone]!.setPanels(desired[zone]!) }
        var collapseChanged = false
        for zone in PanelZone.allCases {
            let collapsed = desired[zone]!.isEmpty && !isDraggingPanel
            if zoneItems[zone]!.isCollapsed != collapsed {
                zoneItems[zone]!.isCollapsed = collapsed
                collapseChanged = true
            }
        }
        let geometry = forceGeometry || needsPanelGeometry
        if geometry || collapseChanged || !changed.isEmpty { applyZoneWidths() }
        for zone in PanelZone.allCases where geometry || changed.contains(zone) {
            let zoneView = zoneViews[zone]!
            zoneView.applyHeights(panelLayout.heightFractions(for: zoneView.panels.map(\.id)))
        }
        renderContextButton()
        let searchShown = chromes[.search]?.superview != nil
        if searchShown != searchWasShown {
            if !searchShown { searchPanel?.dismissHints() }
            refreshProjectSearchHits()
        }
    }

    /// Places the zone dividers from the stored sizes (72pt for an empty
    /// zone during a drag). The right and bottom dividers subtract their
    /// own thickness; a window that grew anyway is put back.
    private func applyZoneWidths() {
        window?.contentView?.layoutSubtreeIfNeeded()
        let split = outerSplitController.splitView
        let center = centerSplitController.splitView
        guard split.bounds.width > 0, center.bounds.height > 0 else {
            needsPanelGeometry = true
            return
        }
        needsPanelGeometry = false
        let frameBefore = window?.frame
        // An empty zone is the 72pt drop target shown while dragging.
        func minimum(_ zone: PanelZone) -> CGFloat {
            let panels = zoneViews[zone]!.panels
            guard !panels.isEmpty else { return 72 }
            return panels.map { zone == .bottom ? $0.minimumHeight : $0.minimumWidth }.max() ?? 0
        }
        func size(_ zone: PanelZone) -> CGFloat {
            guard !zoneViews[zone]!.panels.isEmpty else { return 72 }
            return max(panelLayout.width(of: zone), minimum(zone))
        }
        var left = zoneItems[.left]!.isCollapsed ? 0 : size(.left)
        var right = zoneItems[.right]!.isCollapsed ? 0 : size(.right)
        // A window narrower than the stored layout: shrink both zones in
        // proportion, as a live resize does, so a rebuild lands where the
        // user last saw them instead of squeezing the left zone first.
        let shown = CGFloat([left, right].filter { $0 > 0 }.count)
        let room = split.bounds.width - Self.minimumPaneWidth - split.dividerThickness * shown
        if left + right > room, room > 0 {
            let scale = room / (left + right)
            if left > 0 { left = max(minimum(.left), left * scale) }
            if right > 0 { right = max(minimum(.right), right * scale) }
        }
        if !zoneItems[.left]!.isCollapsed {
            split.setPosition(left, ofDividerAt: 0)
        }
        if !zoneItems[.right]!.isCollapsed {
            split.setPosition(split.bounds.width - right - split.dividerThickness, ofDividerAt: 1)
        }
        if !zoneItems[.bottom]!.isCollapsed {
            center.setPosition(center.bounds.height - size(.bottom) - center.dividerThickness, ofDividerAt: 0)
        }
        split.layoutSubtreeIfNeeded()
        if let frameBefore, let window,
           window.frame.width > frameBefore.width + 0.5 || window.frame.height > frameBefore.height + 0.5
        {
            window.setFrame(frameBefore, display: false)
            split.layoutSubtreeIfNeeded()
        }
    }

    private func openSecondaryReader() {
        guard secondaryReaderItem.isCollapsed else { return }
        secondaryReaderItem.isCollapsed = false
        window?.contentView?.layoutSubtreeIfNeeded()
        let split = readerSplitController.splitView
        guard split.bounds.width > 0 else { return }
        split.setPosition(
            (split.bounds.width - split.dividerThickness) * panelLayout.readerSplitFraction,
            ofDividerAt: 0
        )
    }

    private func closeSecondaryReader() {
        secondaryReaderItem.isCollapsed = true
        if splitHidesZones {
            splitHidesZones = false
            applyPanelLayout()
        }
    }

    /// "View → Restore Default Layout": placement, sizes and visibility.
    func restoreDefaultPanelLayout() {
        panelLayout = .standard
        contextOpenedExplicitly = false
        readingSetRevealed = []
        applyPanelLayout(forceGeometry: true)
        savePanelLayout()
    }

    /// The layout is app-wide but each window holds its own copy, so only an
    /// actual layout change writes it; session saves and closing never do,
    /// or a window with an older copy would undo another window's change.
    /// Overrides never edit `panelLayout`, so a change made under one (a
    /// panel toggled beside a preview) is written at once.
    private func savePanelLayout() {
        guard let layoutDefaults else { return }
        layoutDefaults.set(panelLayout.encoded(), forKey: Self.panelLayoutKey)
    }

    // MARK: - Reader commands

    func applyReaderSettings(_ settings: ReaderSettings) {
        currentReaderSettings = settings
        updateChangeAges(file: changeAgeTarget.file, document: changeAgeTarget.document)
        model.symbolHover.isHoverEnabled = settings.hoverDocs
        if symbolDocCard.isShown { renderSymbolHover() }
        let theme = ReaderTheme(settings: settings)
        window?.appearance = cairnAppearance(for: theme.variant)
        window?.backgroundColor = theme.chromeColor
        window?.titlebarAppearsTransparent = true
        statusBar.wantsLayer = true
        statusBar.layer?.backgroundColor = theme.chromeColor.cgColor
        applyStatusTheme(theme)
        renderHighlightChips(theme: theme)
        renderCommitButton()
        renderTrustSeal()
        readerController.apply(settings: settings)
        secondaryReaderController.apply(settings: settings)
        sidebarController.apply(settings: settings)
        relationController.apply(settings: settings)
        contextController.apply(settings: settings)
        trailView.apply(settings: settings)
        palettePanel?.apply(settings: settings)
        searchPanel?.apply(settings: settings)
        docsController.apply(settings: settings)
        symbolsPanel.apply(settings: settings)
        aiController.apply(settings: settings)
        guideController.apply(settings: settings)
        for chrome in chromes.values { chrome.apply(theme: theme) }
        for zoneView in zoneViews.values { zoneView.apply(theme: theme) }
        bookmarkPanel?.apply(settings: settings)
        commitPickerPopover?.apply(settings: settings)
        compareCommitPickerPopover?.apply(settings: settings)
    }

    var readingHeightLevel: ReadingHeightLevel {
        readerController.readingHeightLevel
    }

    @discardableResult
    func setReadingHeightLevel(_ level: ReadingHeightLevel) -> Bool {
        readerController.setReadingHeightLevel(level)
    }

    var isFocusMode: Bool { readerController.isFocusMode }
    var isFindBarVisible: Bool { readerController.isFindBarVisible }

    @discardableResult
    func showFindBar() -> Bool { readerController.showFindBar() }

    @discardableResult
    func closeFindBar() -> Bool { readerController.closeFindBar() }

    func findNextMatch() { readerController.findNextMatch() }
    func findPreviousMatch() { readerController.findPreviousMatch() }

    var canFindInFile: Bool { readerController.canFindInFile }
    var isShowingSkeleton: Bool { readerController.isShowingSkeleton }

    private func canTraceHistory(in reader: ReaderViewController) -> Bool {
        guard archaeology == nil, contentSurfaceMode == .source, !readingSetLayoutActive,
              model.remoteOrigin == nil, !model.commitPicker.commits.isEmpty, window?.attachedSheet == nil,
              reader === readerController || isReferenceActive,
              reader.historyLine != nil, let file = reader.displayedFile,
              let path = projectPath(for: file), !path.isEmpty else { return false }
        return true
    }

    var canTraceHistory: Bool { canTraceHistory(in: focusedPaneReader) }

    func traceHistory() {
        guard let line = focusedPaneReader.historyLine else { return }
        traceHistory(in: focusedPaneReader, line: line)
    }

    private func traceHistory(in reader: ReaderViewController, line: Int, scope: String = "fn") {
        guard canTraceHistory(in: reader), let window, let root = model.projectRoot,
              let file = reader.displayedFile, let path = projectPath(for: file),
              let document = reader.caretDocument else { return }
        model.symbolHover.dismiss()
        let active = ArchaeologyController(reader: reader, workspace: outerSplitController.view)
        archaeology = active
        active.present(in: window, root: root, revision: model.currentRevision ?? "HEAD",
                       path: path, bytes: document.bytes, line: line, mode: document.languageMode, scope: scope) {
            [weak self] in self?.archaeology = nil
        }
    }

    var canToggleBookmark: Bool {
        // The model keeps the last source caret; over the Overview skeleton
        // that is not where the reader is.
        !readerController.isShowingSkeleton && model.bookmarkEligibility() == .eligible
    }

    var bookmarkCommandAccessibilityHelp: String? {
        model.bookmarkEligibility().accessibilityHelp
    }

    var bookmarksPanelIsVisible: Bool { bookmarkPanel?.window?.isVisible == true }
    var selfTestBookmarkPanel: BookmarkPanel? { bookmarkPanel }

    func showBookmarks() {
        if bookmarkPanel == nil {
            bookmarkPanel = BookmarkPanel(
                appModel: model,
                onOpen: { [weak self] record in self?.openBookmark(record) },
                onLineOpen: { [weak self] record, line in
                    self?.openDriftedBookmarkLine(record, line: line)
                }
            )
            bookmarkPanel?.apply(settings: currentReaderSettings)
        }
        bookmarkPanel?.show(relativeTo: window)
    }

    func closeBookmarks() { bookmarkPanel?.closePanel() }

    func toggleBookmark() {
        guard !readerController.isShowingSkeleton, let record = model.captureCurrentBookmark() else { return }
        switch model.bookmarkModel.toggle(record) {
        case .added, .deleted:
            render()
        case .rejected:
            render()
            if let message = model.bookmarkModel.storageMessage { showTransientStatus(message) }
        case let .confirmationRequired(id):
            confirmBookmarkDeletion(id: id)
        }
    }

    @discardableResult
    func toggleFocusCurrentScope() -> Bool {
        readerController.toggleFocusCurrentScope()
    }

    var canFocusCurrentScope: Bool {
        readerController.canFocusCurrentScope
    }

    @discardableResult
    func toggleFoldAtSelection() -> Bool {
        focusedPaneReader.toggleFoldAtSelection()
    }

    var canToggleFoldAtSelection: Bool {
        focusedPaneReader.canToggleFoldAtSelection
    }

    var selfTestReadingHeightHeader:
        (
            fileName: String,
            level: ReadingHeightLevel,
            labels: [String],
            frame: NSRect,
            controlFrame: NSRect,
            accessibilityLabel: String,
            hidden: Bool,
            enabled: Bool
        )
    {
        readerController.selfTestReadingHeightHeader
    }

    var selfTestUpperPaneWidths: (sidebar: CGFloat, reader: CGFloat) {
        (selfTestZoneWidths[.left] ?? 0, readerGroupItem.viewController.view.frame.width)
    }

    var selfTestContentView: NSView? { window?.contentView }

    private func openInSecondaryReader(_ file: URL) {
        navigate(to: file)
        applyPanelPreset(.compare)
    }

    /// Cheap validity check for the global relation commands: the focused
    /// Reader shows a project source file with a selection or caret. No
    /// I/O, no Exact, safe during menu tracking.
    var canShowRelationsFromReaderSurface: Bool {
        let reader = focusedPaneReader
        guard let file = paneFile(for: reader),
              projectPath(for: file) != nil,
              reader.currentSelectionByteOffset != nil
        else { return false }
        return true
    }

    func showRelations(direction: RelationTreeModel.Direction) {
        // D3: the Reader's current selection or caret drives the global
        // relation commands through the same file + offset → resolve →
        // relation root path as the context menu. The pinned Context
        // preview is not a silent fallback target.
        let reader = focusedPaneReader
        guard let offset = reader.currentSelectionByteOffset else {
            return
        }
        handleReaderRelation(offset: offset, direction: direction, from: reader)
    }

    // MARK: - Toolbar

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            Self.backItemIdentifier,
            Self.forwardItemIdentifier,
            Self.projectItemIdentifier,
            Self.commitItemIdentifier,
            .flexibleSpace,
            Self.symbolsItemIdentifier,
            .flexibleSpace,
            Self.settingsItemIdentifier,
        ]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            Self.backItemIdentifier,
            Self.forwardItemIdentifier,
            Self.projectItemIdentifier,
            Self.commitItemIdentifier,
            Self.symbolsItemIdentifier,
            Self.settingsItemIdentifier,
            Self.profileItemIdentifier,
            .flexibleSpace,
        ]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.backItemIdentifier:
            item.label = localized("main.back")
            item.image = NSImage(
                systemSymbolName: "chevron.backward",
                accessibilityDescription: localized("main.back")
            )
            item.target = self
            item.action = #selector(goBack(_:))
            item.isNavigational = true
            item.visibilityPriority = .high
        case Self.forwardItemIdentifier:
            item.label = localized("main.forward")
            item.image = NSImage(
                systemSymbolName: "chevron.forward",
                accessibilityDescription: localized("main.forward")
            )
            item.target = self
            item.action = #selector(goForward(_:))
            item.isNavigational = true
            item.visibilityPriority = .high
        case Self.projectItemIdentifier:
            item.label = localized("main.project")
            item.view = projectLabel
            item.visibilityPriority = .low
            projectLabel.font = .systemFont(ofSize: 13, weight: .semibold)
            projectLabel.cell?.lineBreakMode = .byTruncatingTail
            projectLabel.frame.size = NSSize(width: 120, height: 22)
            item.menuFormRepresentation = NSMenuItem(
                title: projectLabel.stringValue,
                action: nil,
                keyEquivalent: ""
            )
        case Self.commitItemIdentifier:
            item.label = localized("main.version")
            item.view = commitButton
            item.visibilityPriority = .low
            commitButton.target = self
            commitButton.action = #selector(showCommitPicker(_:))
            commitButton.bezelStyle = .rounded
            commitButton.font = .systemFont(ofSize: 12, weight: .semibold)
            commitButton.cell?.lineBreakMode = .byTruncatingTail
            commitButton.frame.size = NSSize(width: 260, height: 28)
            commitButton.setAccessibilityLabel(localized("main.current.version"))
            let menuItem = NSMenuItem(
                title: commitButton.title,
                action: #selector(showCommitPickerFromMenu(_:)),
                keyEquivalent: ""
            )
            menuItem.target = self
            item.menuFormRepresentation = menuItem
        case Self.symbolsItemIdentifier:
            item.label = localized("main.seek")
            item.view = symbolsButton
            // §3.2: Seek stays visible at 900pt with long project names;
            // project/version/profile chrome overflows first.
            item.visibilityPriority = .high
            symbolsButton.title = localized("main.seek.p")
            symbolsButton.image = NSImage(
                systemSymbolName: "magnifyingglass",
                accessibilityDescription: localized("main.seek")
            )
            symbolsButton.imagePosition = .imageLeading
            symbolsButton.bezelStyle = .rounded
            symbolsButton.font = .systemFont(ofSize: 12)
            symbolsButton.target = self
            symbolsButton.action = #selector(showSeekFromToolbar(_:))
            symbolsButton.frame.size = NSSize(width: 120, height: 28)
            symbolsButton.setAccessibilityLabel(localized("main.open.seek"))
            let menuItem = NSMenuItem(
                title: localized("main.seek"),
                action: #selector(showSeekFromToolbar(_:)),
                keyEquivalent: ""
            )
            // ⌘P comes from the shared key binding table (K0a); it is the
            // same command as Quick Open, not a second definition.
            if case let .keyboard(chord)? = keyBindings.bindings(for: .fileQuickOpen).first {
                menuItem.applyKeyChord(chord)
            }
            menuItem.target = self
            seekMenuFormItem = menuItem
            item.menuFormRepresentation = menuItem
        case Self.settingsItemIdentifier:
            item.label = localized("main.settings")
            item.view = settingsButton
            item.visibilityPriority = .low
            settingsButton.title = ""
            settingsButton.image = NSImage(
                systemSymbolName: "gearshape",
                accessibilityDescription: localized("main.settings")
            )
            settingsButton.bezelStyle = .texturedRounded
            settingsButton.target = self
            settingsButton.action = #selector(showSettingsFromToolbar(_:))
            settingsButton.frame.size = NSSize(width: 32, height: 28)
            settingsButton.setAccessibilityLabel(localized("main.settings"))
            let menuItem = NSMenuItem(
                title: localized("main.settings.menu"),
                action: #selector(showSettingsFromToolbar(_:)),
                keyEquivalent: ""
            )
            // ⌘, comes from the shared key binding table (K0a); same command
            // as the Settings menu item.
            if case let .keyboard(chord)? = keyBindings.bindings(for: .appSettings).first {
                menuItem.applyKeyChord(chord)
            }
            menuItem.target = self
            settingsMenuFormItem = menuItem
            item.menuFormRepresentation = menuItem
        case Self.profileItemIdentifier:
            item.label = localized("main.profile")
            item.view = profileButton
            item.visibilityPriority = .standard
            profileButton.bezelStyle = .rounded
            profileButton.font = .systemFont(ofSize: 12, weight: .semibold)
            profileButton.cell?.lineBreakMode = .byTruncatingTail
            // Bounded so a long analysis-profile title cannot demand pane
            // width; the full title lives in the menu representation.
            profileButton.cell?.truncatesLastVisibleLine = true
            profileButton.cell?.wraps = false
            profileButton.target = self
            profileButton.action = #selector(showProfileMenu(_:))
            profileButton.setAccessibilityLabel(localized("main.analysis.profile"))
            item.menuFormRepresentation = profileMenuItem()
        default:
            return nil
        }
        return item
    }

    // MARK: - Toolbar item validation

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.action {
        case #selector(goBack(_:)):
            canGoBack
        case #selector(goForward(_:)):
            canGoForward
        default:
            true
        }
    }

    // MARK: - Observation and rendering

    private func observe() {
        guard !isClosing else { return }
        withObservationTracking {
            _ = model.projectState
            _ = model.generation
            _ = model.snapshotPhase
            _ = model.coverage
            _ = model.currentRevision
            _ = model.currentSnapshotID
            _ = model.fileTree
            _ = model.selectedFile
            _ = model.navigationGeneration
            _ = model.replayNotice
            _ = model.staleIndexNotice
            _ = model.sessionSaveNotice
            _ = model.sessionLoadNotice
            _ = model.isRestoringSession
            _ = model.isRefreshingIndex
            _ = model.indexRefreshNotice
            _ = model.remoteDisconnectedNotice
            _ = model.projectFailureReason
            _ = model.commitPicker.currentCommit
            _ = model.commitPicker.currentBranchName
            _ = model.commitPicker.isLoading
            _ = model.compare.rightRevision
            _ = model.compare.rightSnapshotID
            _ = model.compare.diff
            _ = model.compare.functionChanges
            _ = model.compare.selectedHunkIndex
            _ = model.compare.isLoading
            _ = model.compare.errorMessage
            _ = model.exactCoordinator.readiness
            _ = model.exactCoordinator.analysisEnvironment
            _ = model.exactCoordinator.trustMode
            _ = model.dependencyFetch
            _ = model.contextWindow.stage
            _ = model.contextWindow.mode
            _ = model.contextWindow.tracking
            _ = model.contextWindow.isPinned
            _ = model.readingTrail
            _ = model.bookmarkModel.records
            _ = model.bookmarkModel.storageError
            _ = model.bookmarkModel.lastAttemptMessage
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosing else { return }
                self.render()
                self.observe()
            }
        }
    }

    // MARK: Change ages

    private struct ChangeAgeKey: Equatable {
        let file: URL
        let revision: String?
        let contentID: ContentID
        /// Refresh Index bumps it, so a commit made outside Cairn re-blames.
        let generation: UInt64
    }

    /// Shows cached ages for the open file, or blames it off the main thread.
    private func updateChangeAges(file: URL?, document: ReaderDocument?) {
        changeAgeTarget = (file, document)
        guard currentReaderSettings.overviewRuler, currentReaderSettings.overviewChangeAge,
              let file, let document, let root = model.projectRoot,
              file.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/")
        else {
            changeAgeRequest?.task.cancel()
            changeAgeRequest = nil
            readerController.setChangeAges([])
            return
        }
        let key = ChangeAgeKey(
            file: file, revision: model.currentRevision, contentID: document.contentID, generation: model.generation
        )
        if let changeAges, changeAges.key == key {
            readerController.setChangeAges(changeAges.ages)
            return
        }
        readerController.setChangeAges([])
        guard changeAgeRequest?.key != key else { return }
        changeAgeRequest?.task.cancel()
        let path = ProjectTreeWalk.relativePath(of: file, under: root)
        let revision = key.revision
        let bytes = revision == nil ? document.bytes : nil
        let task = Task { [weak self] in
            let hunks = await Task.detached(priority: .utility) {
                try? GitBlame.blame(repositoryURL: root, path: path, revision: revision, workingTreeBytes: bytes)
            }.value
            guard let self, !Task.isCancelled, self.changeAgeRequest?.key == key else { return }
            self.changeAgeRequest = nil
            let ages = Self.changeAges(from: hunks ?? [], now: Date())
            self.changeAges = (key, ages)
            if self.changeAgeTarget.file == key.file,
               self.changeAgeTarget.document?.contentID == key.contentID {
                self.readerController.setChangeAges(ages)
            }
        }
        changeAgeRequest = (key, task)
    }

    /// Buckets blame hunks by age; lines older than a year are left out.
    private static func changeAges(from hunks: [BlameHunk], now: Date) -> [(lines: ClosedRange<Int>, age: OverviewChangeAge)] {
        hunks.compactMap { hunk in
            guard let commit = hunk.commit else { return (hunk.lines, .uncommitted) }
            let days = now.timeIntervalSince(commit.date) / 86_400
            let age: OverviewChangeAge? = switch days {
            case ..<7: .week
            case ..<31: .month
            case ..<183: .halfYear
            case ..<366: .year
            default: nil
            }
            return age.map { (hunk.lines, $0) }
        }
    }

    private func render() {
        guard !isClosing else { return }
        updateContentSurfaceIfNeeded()
        if displayedGeneration != model.generation
            || displayedSnapshotID != model.currentSnapshotID
        {
            archaeology?.dismiss()
            if journeyLanding != nil || journeyRequest != nil { dismissJourney() }
            sidebarController.display(model.fileTree)
            displayedGeneration = model.generation
            displayedSnapshotID = model.currentSnapshotID
        }
        sidebarController.setProjectState(model.projectState)
        sidebarController.setSelectedFile(model.selectedFile)
        if !sidebarController.synchronizeFileSelection(to: model.selectedFile) {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                _ = sidebarController.synchronizeFileSelection(to: model.selectedFile)
            }
        }
        var readerContent = model.tabStrip.activeTab?.content
            ?? model.selectedFile.map(TabContent.file)
        if case .readingSet(let title, let excerpts) = readerContent,
           let note = model.tabStrip.activeTab?.collectionNote {
            readerContent = .readingSet(title: title + " · " + note, excerpts: excerpts)
        }
        let nextReadingSetLayout = if case .some(.readingSet) = readerContent {
            true
        } else {
            false
        }
        if nextReadingSetLayout != readingSetLayoutActive {
            // A Reading Set hides every panel on top of the stored layout.
            readingSetLayoutActive = nextReadingSetLayout
            readingSetRevealed = []
        }
        applyPanelLayout()
        let readingSetAvailability: [(open: Bool, expand: Bool)]? = if case .readingSet(
            _, let excerpts
        ) = readerContent {
            zip(excerpts, model.readingSetSources(for: excerpts)).map { excerpt, source in
                let expanded = source.flatMap {
                    expandedReadingSetExcerpt(excerpt, bytes: $0)
                }
                return (
                    source != nil && excerpt.sourceKind != .dependencyCaptured,
                    expanded.map {
                        $0.byteRange != excerpt.byteRange
                            || $0.sourceText != excerpt.sourceText
                    } ?? false
                )
            }
        } else {
            nil
        }
        let readerFile = readerContent?.fileURL
        readerController.projectRoot = model.projectRoot
        let remoteGeneration = model.remoteOrigin == nil ? nil : model.generation
        readerController.remoteGeneration = remoteGeneration
        secondaryReaderController.remoteGeneration = remoteGeneration
        let selectedSource = readerSource(for: readerFile)
        let selectedLanguageMode = readerFile.flatMap(model.languageMode(for:))
        readerController.display(
            readerContent,
            snapshotID: model.currentSnapshotID,
            source: selectedSource,
            languageMode: selectedLanguageMode,
            readingSetAvailability: readingSetAvailability,
            readingSetSkippedReasons:
                model.tabStrip.activeTab?.readingSetSkippedReasons ?? []
        )
        if let readerFile,
           let document = model.tabStrip.activeDocument
        {
            readerController.setBookmarkMarkers(
                model.bookmarkMarkers(for: readerFile, document: document)
            )
        } else {
            readerController.setBookmarkMarkers([:])
        }
        if readerFile == nil, model.tabStrip.activeTab != nil {
            readerController.restoreReadingSetScrollOffset(
                model.tabStrip.activeTab?.readingSetScrollOffset
            )
        }
        readerController.refreshTabs()
        renderSecondaryReader()
        readerController.setDiffMarkers(model.compare.diff?.leftMarkers ?? [:])
        updateChangeAges(file: readerFile, document: model.tabStrip.activeDocument)
        secondaryReaderController.setDiffMarkers(
            model.compare.diff?.rightMarkers ?? [:]
        )
        secondaryReaderController.configureCompareControls(
            versionTitle: compareVersionTitle,
            functionChanges: model.compare.functionChanges,
            selectedHunkIndex: model.compare.selectedHunkIndex,
            hunkCount: model.compare.diff?.hunks.count ?? 0,
            truncated: model.compare.diff?.truncated ?? false,
            errorMessage: model.compare.errorMessage
        )
        renderTrail()
        if pendingRefreshContentID != nil, model.indexRefreshNotice != nil {
            pendingTabRestore = nil
            pendingRefreshContentID = nil
        }
        if displayedNavigationGeneration != model.navigationGeneration {
            // Closing puts the old scroll position back, so it comes before the jump.
            archaeology?.dismiss()
            if journeyLanding != nil, journeyLanding != model.navigationGeneration {
                journeyRequest = nil
                updateJourneyNavigation()
            }
            // Trail and file headers can resize the viewport on first navigation.
            // Settle them before the reader computes its centered destination.
            window?.contentView?.layoutSubtreeIfNeeded()
            defer { pendingRefreshContentID = nil }
            let canRestoreRefresh = pendingRefreshContentID == nil
                || (model.activeNavigationRequest?.cause == .historyReplay
                    && pendingRefreshContentID == model.tabStrip.activeDocument?.contentID)
            if canRestoreRefresh, let restore = pendingTabRestore,
               let restoreFile = restore.fileURL,
               restoreFile.standardizedFileURL
                    == readerFile?.standardizedFileURL
            {
                readerController.restoreReadingPosition(
                    scrollByteOffset: restore.scrollByteOffset,
                    selectionByteOffset: restore.selectionByteOffset
                )
                pendingTabRestore = nil
            } else {
                pendingTabRestore = nil
                if let file = model.selectedFile,
                   let offset = model.selectedByteOffset
                {
                    if let request = model.activeNavigationRequest {
                        outlineFollowArbitration.apply(request)
                    }
                    // The journey checks the loaded document before moving the caret.
                    if journeyLanding != model.navigationGeneration || journeyRequest == nil {
                        readerController.navigate(
                            to: file,
                            byteOffset: offset,
                            snapshotID: model.currentSnapshotID,
                            source: selectedSource,
                            languageMode: selectedLanguageMode
                        )
                    }
                }
            }
            displayedNavigationGeneration = model.navigationGeneration
        }
        if let root = model.fileTree?.root {
            projectLabel.stringValue = RemoteOrigin.displayName(for: root)
            projectLabel.textColor = .labelColor
        } else {
            projectLabel.stringValue = "Cairn"
            projectLabel.textColor = .secondaryLabelColor
        }
        updateWindowTitle()
        window?.toolbar?.items.first {
            $0.itemIdentifier == Self.projectItemIdentifier
        }?.menuFormRepresentation?.title = projectLabel.stringValue
        renderEmptyState()
        renderCommitButton()
        renderExactStatus()
        renderStatusBar()
        relationController.refreshInspector()
        captureActiveTabState()
        model.scheduleSessionCheckpoint(panelPreset: panelPreset)

        guard let toolbar = window?.toolbar else { return }
        renderProfileItem(in: toolbar)
        toolbar.validateVisibleItems()
        palettePanel?.refreshProjectState()
        searchPanel?.refreshProjectState()
        refreshProjectSymbols()
        bookmarkPanel?.refresh()
    }

    private var profileTitle: String? {
        guard let profile = model.activeAnalysisProfileDisplay,
              let trustMode = model.exactCoordinator.trustMode
        else { return nil }
        let trust = switch trustMode {
        case .safe: localized("main.safe")
        case .trusted: localized("main.trusted")
        }
        let base = "\(Self.displayName(for: profile.language))"
            + " · \(profile.projectUnitName)"
        guard profile.language == .rust else {
            return base + " · \(trust)"
        }
        return base
            + " · \(Self.displayName(for: profile.featureSelection))"
            + " · \(trust)"
    }

    private static func displayName(for language: LanguageID) -> String {
        switch language {
        case .rust: "Rust"
        case .python: "Python"
        case .typescript: "TypeScript"
        case .javascript: "JavaScript"
        case .go: "Go"
        case .swift: "Swift"
        }
    }

    private static func displayName(
        for featureSelection: FeatureSelection
    ) -> String {
        switch featureSelection {
        case .defaultFeatures: localized("main.features.default.short")
        case .allFeatures: localized("main.features.all.short")
        case .noDefaultFeatures: localized("main.features.no.default.short")
        }
    }

    private func renderProfileItem(in toolbar: NSToolbar) {
        guard let profileTitle else {
            if let index = toolbar.items.firstIndex(where: {
                $0.itemIdentifier == Self.profileItemIdentifier
            }) {
                toolbar.removeItem(at: index)
            }
            return
        }
        profileButton.title = profileTitle
        renderTrustSeal()
        if toolbar.items.allSatisfy({
            $0.itemIdentifier != Self.profileItemIdentifier
        }) {
            let settingsIndex = toolbar.items.firstIndex {
                $0.itemIdentifier == Self.settingsItemIdentifier
            } ?? toolbar.items.count
            toolbar.insertItem(
                withItemIdentifier: Self.profileItemIdentifier,
                at: settingsIndex
            )
        }
        guard let item = toolbar.items.first(where: {
            $0.itemIdentifier == Self.profileItemIdentifier
        }) else { return }
        item.menuFormRepresentation = profileMenuItem()
    }

    /// The trust seal: a shield before the profile title, moss when Safe and
    /// amber when Trusted, so trust stays visible when the title truncates.
    private func renderTrustSeal() {
        guard let trustMode = model.exactCoordinator.trustMode else {
            profileButton.image = nil
            return
        }
        let theme = ReaderTheme(settings: currentReaderSettings)
        let trusted = trustMode == .trusted
        let description = trusted ? localized("main.trusted") : localized("main.safe")
        let symbol = NSImage(
            systemSymbolName: trusted ? "exclamationmark.shield.fill" : "checkmark.shield.fill",
            accessibilityDescription: description
        )
        profileButton.image = symbol?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(paletteColors: [trusted ? theme.warningColor : theme.verifiedColor])
        )
        profileButton.imagePosition = .imageLeading
    }

    private func profileMenuItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: profileButton.title,
            action: nil,
            keyEquivalent: ""
        )
        item.submenu = makeProfileMenu()
        return item
    }

    private func makeProfileMenu() -> NSMenu {
        let menu = NSMenu(title: localized("main.profile"))
        guard let profile = model.activeAnalysisProfileDisplay,
              let trustMode = model.exactCoordinator.trustMode
        else { return menu }
        let trust = switch trustMode {
        case .safe: localized("main.safe")
        case .trusted: localized("main.trusted")
        }
        let edition = profile.edition.map { localizedFormat("main.edition", String(describing: $0)) }
            ?? localized("main.edition.unknown")
        let currentTitle: String
        if profile.language == .rust {
            currentTitle = localizedFormat("main.current.rust.unit", profile.projectUnitName, Self.displayName(for: profile.featureSelection), edition, trust)
        } else {
            currentTitle = localizedFormat("main.current.unit", profile.projectUnitName, trust)
        }
        let current = NSMenuItem(
            title: currentTitle,
            action: nil,
            keyEquivalent: ""
        )
        current.isEnabled = false
        menu.addItem(current)
        // The only place that shows what the open detected.
        menu.addItem(.separator())
        for unit in model.detectedLanguageUnits {
            let row = NSMenuItem(
                title: localizedFormat(
                    "main.profile.detected",
                    Self.displayName(for: unit.language),
                    unit.sourceFiles,
                    unit.unitRoot
                ),
                action: nil,
                keyEquivalent: ""
            )
            row.isEnabled = false
            menu.addItem(row)
        }
        if profile.language == .rust {
            menu.addItem(.separator())
            for featureSelection in model.availableFeatureSelections {
                let title = switch featureSelection {
                case .defaultFeatures: localized("main.default.features")
                case .allFeatures: localized("main.all.features")
                case .noDefaultFeatures: localized("main.no.default.features")
                }
                let feature = NSMenuItem(
                    title: title,
                    action: #selector(switchFeatureSelectionFromMenu(_:)),
                    keyEquivalent: ""
                )
                feature.target = self
                feature.representedObject = featureSelection.rawValue
                feature.state = featureSelection == profile.featureSelection
                    ? .on
                    : .off
                feature.isEnabled = model.snapshotPhase == .fullReady
                menu.addItem(feature)
            }
        }
        menu.addItem(.separator())
        let trustItem = NSMenuItem(
            title: localized("main.trust.this.repository"),
            action: NSSelectorFromString("trustThisRepository:"),
            keyEquivalent: ""
        )
        trustItem.target = NSApplication.shared.delegate
        menu.addItem(trustItem)
        if profile.language == .rust {
            menu.addItem(.separator())
            let explanation = NSMenuItem(
                title: localized("main.switch.features.here.the.current.unit.is.detected"),
                action: nil,
                keyEquivalent: ""
            )
            explanation.isEnabled = false
            menu.addItem(explanation)
        }
        return menu
    }

    /// "project-name — Cairn"; sibling projects sharing a name are told
    /// apart by their parent directory (§6.3). The title bar itself stays
    /// hidden (toolbar style) — the title serves the Window menu, Mission
    /// Control, and AppKit switcher surfaces.
    /// `nil` reuses the sibling list the app delegate last supplied, so
    /// render passes keep the disambiguated title.
    func updateWindowTitle(among siblings: [URL]? = nil) {
        if let siblings { titleSiblings = siblings }
        guard let window else { return }
        guard let identity = projectURL ?? model.fileTree?.root else {
            window.title = "Cairn"
            return
        }
        if let remote = RemoteOrigin(placeholder: identity) {
            window.title = "\(remote.displayName) — Cairn"
            return
        }
        let name = identity.lastPathComponent
        let sharesName = titleSiblings.contains { other in
            other != identity && other.lastPathComponent == name
        }
        if sharesName {
            let parent = identity.deletingLastPathComponent()
                .lastPathComponent
            window.title = "\(name) (\(parent)) — Cairn"
        } else {
            window.title = "\(name) — Cairn"
        }
    }

    private func renderEmptyState() {
        if model.projectState.isOpen, let root = pendingRecentProjectRoot {
            if recordsRecentProjects {
                recentProjectsStore.record(root)
            }
            pendingRecentProjectRoot = nil
        }

        let retry = { [weak self] in
            _ = self?.retryLastOpenedProject()
        }
        let openThroughApp = { [weak self] (root: URL) in
            guard let self else { return }
            self.onOpenProject(root, self)
        }
        switch model.projectState {
        case .empty:
            readerController.showEmptyState(
                recentPaths: recentProjectsStore.paths,
                recentStatus: recentProjectStatus(),
                failed: false,
                onChooseProject: onChooseProject,
                onOpenRecent: openThroughApp,
                onOpenDropped: openThroughApp,
                onRetry: retry
            )
        case .failed:
            readerController.showEmptyState(
                recentPaths: recentProjectsStore.paths,
                recentStatus: recentProjectStatus(),
                failed: true,
                failureReason: model.projectFailureReason,
                onChooseProject: onChooseProject,
                onOpenRecent: openThroughApp,
                onOpenDropped: openThroughApp,
                onRetry: retry
            )
        case .indexing:
            readerController.removeEmptyState(placeholder: localized("main.indexing.project"))
        case .ready, .browsing:
            readerController.removeEmptyState(placeholder: localized("main.select.a.file.to.read.p.to.open"))
        }
    }

    private func compareCommit(_ revision: String) -> (sha: String, commit: CommitInfo?) {
        let commit = model.commitPicker.commits.first {
            $0.fullSHA == revision || $0.shortSHA == revision
        }
        return (commit?.shortSHA ?? String(revision.prefix(7)), commit)
    }

    private var compareVersionTitle: String {
        guard let revision = model.compare.rightRevision else {
            return localized("main.choose.comparison.version")
        }
        let (sha, commit) = compareCommit(revision)
        return commit.map { "⎇ \(sha) \(Self.truncated($0.summary, limit: 28))" }
            ?? "⎇ \(sha)"
    }

    private func renderExactStatus() {
        let coordinator = model.exactCoordinator
        let environment = coordinator.analysisEnvironment
        let activeTrust = environment?.trustMode ?? coordinator.trustMode
        let trust: String? = switch activeTrust {
        case .safe: localized("main.safe")
        case .trusted: localized("main.trusted")
        case nil: nil
        }
        let trustSuffix = trust.map { " · \($0)" } ?? ""
        let theme = ReaderTheme(settings: currentReaderSettings)
        let status: String
        let color: NSColor
        // Exact ready (even limited) reaches Exact; otherwise fuzzy still reaches Strong.
        let reach: Certainty
        let statusDetail: String?
        switch coordinator.readiness {
        case .ready:
            if model.dependencyFetch == .running {
                status = localized("main.exact.deps.fetching")
                color = theme.chromeSecondaryColor
                reach = .exact
            } else if environment?.limitations.contains(.dependenciesUnavailableOffline) == true {
                status = localizedFormat("main.exact.deps.unavailable.offline", trustSuffix)
                color = theme.warningColor
                reach = .exact
            } else if environment?.limitations.isEmpty == false {
                status = localizedFormat("main.exact.ready.limited", trustSuffix)
                color = theme.inferredColor
                reach = .exact
            } else if environment != nil {
                status = localizedFormat("main.exact.ready", trustSuffix)
                color = theme.verifiedColor
                reach = .exact
            } else {
                status = localizedFormat("main.exact.ready.environment.unknown", trustSuffix)
                color = theme.inferredColor
                reach = .exact
            }
            statusDetail = nil
        case .preparing:
            status = localizedFormat("main.exact.preparing", trustSuffix)
            color = theme.chromeSecondaryColor
            reach = .strong
            statusDetail = nil
        case .unavailable(let reason):
            status = reason.localizedCaseInsensitiveContains("sandbox")
                ? localized("main.exact.unavailable.sandbox")
                : localized("main.exact.unavailable")
            color = theme.unresolvedColor
            reach = .strong
            statusDetail = reason
        case .off(let reason):
            status = reason.localizedCaseInsensitiveContains("sandbox")
                ? localized("main.exact.unavailable.sandbox")
                : localized("main.exact.off.safe")
            color = theme.warningColor
            reach = .strong
            statusDetail = reason
        }
        let limitations = environment?.limitations
            .sorted { $0.rawValue < $1.rawValue }
            .map(localizedLimitation)
            .joined(separator: "; ")
        let limitationMeaning = limitations.map {
            $0.isEmpty ? localized("main.none.known") : $0
        } ?? localized("main.not.available.yet")
        let detail: String?
        if let attribution = coordinator.attribution {
            var lines = [
                localizedFormat("main.provider", attribution.provider),
                localizedFormat("main.tool.version", attribution.toolVersion),
                localizedFormat("main.trust", trust ?? localized("main.unknown")),
                localizedFormat("main.limitations", limitationMeaning),
            ]
            // Only Rust and TypeScript sessions carry a feature selection.
            if ![.python, .go].contains(model.activeAnalysisProfileDisplay?.language) {
                lines.append(
                    localizedFormat("main.features", Self.displayName(for: attribution.featureSelection))
                )
            }
            if let statusDetail { lines.append(statusDetail) }
            detail = lines.joined(separator: "\n")
        } else {
            detail = statusDetail
        }
        exactLabel.stringValue = status
        exactLabel.textColor = color
        exactLabel.toolTip = detail
        if let setup = missingDependencySetup {
            if exactStatusPopover.isShown, dependencySetupView.window != nil {
                dependencySetupView.update(setup: setup, fetch: model.dependencyFetch)
            }
            // Let the status settle before pointing at it.
            if !dependencyNudges.contains(setup.directory.path) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self, !self.isClosing else { return }
                    self.nudgeMissingDependencies()
                }
            }
        } else if exactStatusPopover.isShown, dependencySetupView.window != nil {
            // Analysis restarted after the download; the advice is stale.
            exactStatusPopover.close()
        }
        exactStones.update(certainty: reach, theme: theme)
        exactStones.toolTip = detail
    }

    private func applyStatusTheme(_ theme: ReaderTheme) {
        statusSeparator.layer?.backgroundColor = theme.chromeDividerColor.cgColor
        indexLabel.textColor = theme.chromeSecondaryColor
        identifierStatusLabel.textColor = theme.chromeSecondaryColor
        truncatedLabel.textColor = theme.warningColor
        truncatedLabel.backgroundColor = theme.amberSoftColor
        renderContextButton(theme: theme)
        renderExactStatus()
    }

    private var initialIndexStatus: String? {
        guard model.snapshotPhase == nil,
              case .indexing = model.projectState
        else { return nil }
        return localizedFormat("main.indexing.files", Int64(model.fileTree?.fileCount ?? 0))
    }

    private func renderIdentifierStatus() {
        let primary = readerController.identifierPreparationNotice
        let secondary = secondaryReaderController.identifierPreparationNotice
        let messages = primary == secondary ? [primary] : [primary, secondary]
        identifierStatusLabel.stringValue = messages.compactMap { $0 }.joined(separator: " · ")
        identifierStatusLabel.isHidden = identifierStatusLabel.stringValue.isEmpty
        identifierStatusLabel.setAccessibilityLabel(identifierStatusLabel.stringValue)
    }

    private func renderStatusBar() {
        let hasProject = switch model.projectState {
        case .indexing, .ready, .browsing: true
        case .empty, .failed: false
        }
        statusBar.isHidden = !hasProject
        let coverageStatus = model.coverage.statusText(
            for: model.snapshotPhase ?? .firstPaint
        )
        let indexStatus = [
            transientStatusNotice,
            model.isRestoringSession ? localized("main.restoring.reading.session") : nil,
            initialIndexStatus,
            model.isRefreshingIndex ? localized("main.refreshing.index") : nil,
            model.remoteDisconnectedNotice,
            model.indexRefreshNotice,
            coverageStatus,
            model.replayNotice,
            model.staleIndexNotice,
            model.sessionSaveNotice,
            model.sessionLoadNotice,
        ]
            .compactMap { $0 }
            .joined(separator: " · ")
        indexLabel.stringValue = indexStatus
        indexLabel.isHidden = indexStatus.isEmpty
        refreshIndexButton.isHidden = model.isRefreshingIndex
            || (model.staleIndexNotice == nil && model.indexRefreshNotice == nil
                && model.remoteDisconnectedNotice == nil)
        refreshIndexButton.isEnabled = !model.isRefreshingIndex
        // For a remote project Refresh Index is the reconnect: it connects
        // again and recaptures.
        let reconnects = model.remoteDisconnectedNotice != nil
        refreshIndexButton.title = localized(reconnects ? "main.reconnect" : "main.refresh.index")
        refreshIndexButton.setAccessibilityLabel(refreshIndexButton.title)
        refreshIndexButton.toolTip = localized(
            reconnects ? "main.reconnect.help" : "main.recapture.the.working.tree.as.a.new.index.generation"
        )
        truncatedLabel.isHidden = !model.relationTree.hasTruncatedResults
    }

    var canRefreshIndex: Bool {
        guard model.projectState.isOpen, model.projectRoot != nil else {
            return false
        }
        return !model.isRefreshingIndex
    }

    @objc func refreshProjectIndex(_ sender: Any?) {
        guard canRefreshIndex else { return }
        refreshIndex()
    }

    func refreshIndex() {
        captureActiveTabState()
        pendingTabRestore = model.tabStrip.activeTab
        pendingRefreshContentID = pendingTabRestore?.anchorContentID
        if pendingRefreshContentID == nil { pendingTabRestore = nil }
        model.refreshIndex(leaving: currentJumpRecord(preferSelection: true))
        render()
    }

    private var exclusionRulesSheet: ExclusionRulesSheet?

    func showExclusionRules() {
        guard canRefreshIndex, let window, exclusionRulesSheet == nil else { return }
        let sheet = ExclusionRulesSheet(rules: model.pathRules) { [weak self] lines in
            self?.applyExclusionRules(lines)
        }
        exclusionRulesSheet = sheet
        guard let sheetWindow = sheet.window else { return }
        window.beginSheet(sheetWindow) { [weak self] _ in
            self?.exclusionRulesSheet = nil
        }
    }

    private func applyExclusionRules(_ lines: [String]) {
        captureActiveTabState()
        do {
            pendingTabRestore = model.tabStrip.activeTab
            pendingRefreshContentID = pendingTabRestore?.anchorContentID
            if pendingRefreshContentID == nil { pendingTabRestore = nil }
            try model.updatePathRules(lines: lines, leaving: currentJumpRecord(preferSelection: true))
        } catch {
            pendingTabRestore = nil
            pendingRefreshContentID = nil
            showTransientStatus(localizedFormat("rules.saveFailed", error.localizedDescription))
        }
        render()
    }

    private func renderTrail() {
        trailView.display(
            trail: model.readingTrail,
            store: model.resolutionExplanations
        )
        trailView.isHidden = model.readingTrail.nodes.isEmpty || contentSurfaceMode != .source
    }

    /// Canonical paths of trusted repositories, fetched from the registry actor.
    private var trustedRepositoryPaths: Set<String> = []
    private var trustedRepositoryTask: Task<Void, Never>?

    /// Trusted repositories and last reading times for the welcome screen.
    private func recentProjectStatus() -> (trusted: Set<String>, lastRead: [String: Date]) {
        refreshTrustedRepositoryPaths()
        let paths = recentProjectsStore.paths
        let trusted = paths.filter {
            trustedRepositoryPaths.contains(
                URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path
            )
        }
        let lastRead = paths.compactMap { path in
            model.lastSessionDate(forProjectRoot: path).map { (path, $0) }
        }
        return (Set(trusted), Dictionary(lastRead, uniquingKeysWith: { first, _ in first }))
    }

    /// The registry is an actor: read it asynchronously and re-render the
    /// welcome screen only when the trusted set actually changed.
    private func refreshTrustedRepositoryPaths() {
        guard trustedRepositoryTask == nil else { return }
        let registry = model.exactCoordinator.trustRegistry
        trustedRepositoryTask = Task { [weak self] in
            let paths = Set(await registry.trustedRepositories().map(\.path))
            guard let self else { return }
            trustedRepositoryTask = nil
            guard paths != trustedRepositoryPaths else { return }
            trustedRepositoryPaths = paths
            switch model.projectState {
            case .empty, .failed: renderEmptyState()
            case .indexing, .ready, .browsing: break
            }
        }
    }

    private func renderCommitButton() {
        let theme = ReaderTheme(settings: currentReaderSettings)
        readerController.setHistoricalSnapshot(model.currentRevision != nil)
        let excludedByRules = model.selectedFile.flatMap { projectPath(for: $0) }.map { path in
            if case .excludedByRule = model.pathRules.verdict(
                for: path, isDirectory: false, appliesDefaults: model.currentRevision == nil
            ) { true } else { false }
        } ?? false
        readerController.setExcludedByRules(excludedByRules)
        guard let revision = model.currentRevision else {
            commitButton.title = switch model.commitPicker.currentBranchName {
            case "HEAD": localized("main.detached")
            case let branch?: localizedFormat("main.branch.working.tree", branch)
            case nil: localized("main.working.tree")
            }
            commitButton.bezelColor = nil
            commitButton.contentTintColor = .controlTextColor
            commitButton.toolTip = commitButton.title
            commitButton.isEnabled = model.fileTree != nil
            updateCommitMenuTitle()
            return
        }

        let commit = model.commitPicker.currentCommit
        let sha = commit?.shortSHA ?? String(revision.prefix(7))
        let summary = commit.map { Self.truncated($0.summary, limit: 34) } ?? ""
        commitButton.title = summary.isEmpty
            ? "⎇ \(sha)"
            : "⎇ \(sha) \(summary)"
        commitButton.bezelColor = theme.histColor
        commitButton.contentTintColor = theme.backgroundColor
        commitButton.toolTip = commit.map { "\($0.fullSHA) — \($0.summary)" }
            ?? revision
        commitButton.isEnabled = model.fileTree != nil
        updateCommitMenuTitle()
    }

    private func updateCommitMenuTitle() {
        let menuItem = window?.toolbar?.items.first {
            $0.itemIdentifier == Self.commitItemIdentifier
        }?.menuFormRepresentation
        menuItem?.title = commitButton.title
        menuItem?.isEnabled = commitButton.isEnabled
    }

    private static func truncated(_ value: String, limit: Int) -> String {
        guard value.count > limit else { return value }
        return String(value.prefix(limit - 1)) + "…"
    }

    // MARK: - Toolbar, menu and navigation actions

    @objc private func showCommitPicker(_ sender: Any?) {
        // Symbols remains visible when Version moves into the overflow menu.
        let anchor = (sender as? NSView) ?? symbolsButton
        guard anchor.window != nil else { return }
        if commitPickerPopover == nil {
            commitPickerPopover = CommitPickerPopover(
                appModel: model,
                selectedRevision: { [weak model] in model?.currentRevision },
                onChoose: { [weak self] commit in
                    self?.cancelSessionRestore()
                    if let commit {
                        self?.model.switchToCommit(
                            commit.fullSHA,
                            leaving: self?.currentJumpRecord()
                        )
                    } else {
                        self?.model.switchToWorktree(leaving: self?.currentJumpRecord())
                    }
                }
            )
            commitPickerPopover?.apply(settings: currentReaderSettings)
        }
        commitPickerPopover?.show(relativeTo: anchor)
    }

    @objc private func showCommitPickerFromMenu(_ sender: Any?) {
        // Let the overflow menu finish tracking before showing a transient popover.
        DispatchQueue.main.async { [weak self] in self?.showCommitPicker(nil) }
    }

    @objc private func showSeekFromToolbar(_ sender: Any?) {
        showPalette()
    }

    @objc private func showSymbolSearchFromToolbar(_ sender: Any?) {
        showSymbolSearch()
    }

    @objc private func showSettingsFromToolbar(_ sender: Any?) {
        onShowSettings()
    }

    @objc private func showProfileMenu(_ sender: Any?) {
        guard profileTitle != nil else { return }
        makeProfileMenu().popUp(
            positioning: nil,
            at: .zero,
            in: profileButton
        )
    }

    @objc private func switchFeatureSelectionFromMenu(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let featureSelection = FeatureSelection(rawValue: rawValue)
        else { return }
        model.switchFeatureSelection(featureSelection)
        render()
    }

    private func showCompareCommitPicker() {
        prepareCompareCommitPicker()
        compareCommitPickerPopover?.show(
            relativeTo: secondaryReaderController.compareVersionAnchor
        )
    }

    private func prepareCompareCommitPicker() {
        guard compareCommitPickerPopover == nil else { return }
        compareCommitPickerPopover = CommitPickerPopover(
            appModel: model,
            allowsWorktree: false,
            selectedRevision: { [weak model] in model?.compare.rightRevision },
            onChoose: { [weak model] commit in
                guard let commit else { return }
                model?.selectCompareCommit(commit.fullSHA)
            }
        )
        compareCommitPickerPopover?.apply(settings: currentReaderSettings)
    }

    @objc func selectPreviousContextCandidate(_ sender: Any?) {
        model.contextWindow.selectPrevious()
    }

    @objc func selectNextContextCandidate(_ sender: Any?) {
        model.contextWindow.selectNext()
    }

    @objc func goBack(_ sender: Any?) {
        if historyTargetsReference {
            stepReferenceHistory(backwards: true)
            return
        }
        // A reading set has no source position to come forward to, but still goes back.
        model.goBack(from: currentJumpRecord())
    }

    @objc func goForward(_ sender: Any?) {
        if historyTargetsReference {
            stepReferenceHistory(backwards: false)
            return
        }
        model.goForward()
    }

    /// Q5.5: Back and Forward act on the focused side.
    private var historyTargetsReference: Bool { focusedPane == .reference && isReferenceActive }

    var canGoBack: Bool {
        historyTargetsReference ? !referenceBack.isEmpty : model.navigationHistory.canGoBack
    }

    var canGoForward: Bool {
        historyTargetsReference ? !referenceForward.isEmpty : model.navigationHistory.canGoForward
    }

    private func openBookmark(_ record: BookmarkRecord) {
        model.openStrictBookmark(record, leaving: currentJumpRecord())
    }

    private func openDriftedBookmarkLine(_ record: BookmarkRecord, line: UInt32) {
        guard let target = model.explicitBookmarkLineOpen(record, line: line) else { return }
        navigate(to: target.file, byteOffset: target.byteOffset)
    }

    private func confirmBookmarkDeletion(id: UUID) {
        let alert = NSAlert()
        alert.messageText = localized("main.delete.bookmark")
        alert.informativeText = localized("main.its.note.will.be.removed")
        alert.addButton(withTitle: localized("main.delete"))
        alert.addButton(withTitle: localized("main.cancel"))
        guard let window else { return }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn,
                  let self, !self.isClosing else { return }
            _ = self.model.bookmarkModel.delete(id: id)
            self.render()
        }
    }

    @objc func previousDiffHunk(_ sender: Any?) {
        guard let hunk = model.compare.selectPreviousHunk() else { return }
        reveal(hunk)
    }

    @objc func nextDiffHunk(_ sender: Any?) {
        guard let hunk = model.compare.selectNextHunk() else { return }
        reveal(hunk)
    }

    private func reveal(_ hunk: DiffCore.Hunk) {
        archaeology?.dismiss()
        if let line = hunk.lines.first(where: {
            $0.kind != .context && $0.rightLine != nil
        })?.rightLine {
            _ = secondaryReaderController.revealDiffLine(line)
        } else if let line = hunk.lines.first(where: {
            $0.kind != .context && $0.leftLine != nil
        })?.leftLine {
            _ = readerController.revealDiffLine(line)
        }
    }

    private func openFunctionChange(_ change: DiffCore.FunctionChange) {
        guard let file = model.selectedFile,
              let languageMode = model.languageMode(for: file)
        else { return }
        archaeology?.dismiss()
        if let range = change.rightRange {
            secondaryReaderController.navigate(
                to: file,
                byteOffset: range.lowerBound,
                snapshotID: model.compare.rightSnapshotID,
                source: model.compare.rightSource,
                languageMode: languageMode
            )
        } else if let range = change.leftRange {
            readerController.navigate(
                to: file,
                byteOffset: range.lowerBound,
                snapshotID: model.currentSnapshotID,
                source: model.documentSource,
                languageMode: languageMode
            )
        }
    }

    // MARK: - Symbol documentation card

    private func observeSymbolHover() {
        guard !isClosing else { return }
        withObservationTracking {
            _ = model.symbolHover.phase
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isClosing else { return }
                self.renderSymbolHover()
                self.observeSymbolHover()
            }
        }
    }

    private func renderSymbolHover() {
        guard case let .showing(token, doc) = model.symbolHover.phase,
              let window, window.isVisible,
              let anchor = symbolHoverAnchors[token]
        else {
            symbolDocCard.hide()
            if model.symbolHover.phase == .idle { symbolHoverAnchors.removeAll() }
            return
        }
        symbolDocCard.show(
            doc,
            notes: doc.notes.map(symbolDocNoteText),
            anchor: anchor,
            in: window,
            theme: ReaderTheme(settings: currentReaderSettings),
            externalLinks: dashLinks(for: token, doc: doc)
        )
    }

    /// The card's "Open in Dash" and "Show in Documentation Panel" links;
    /// none without Dash or an identifier.
    private func dashLinks(for token: SymbolHoverModel.Token, doc: SymbolDoc) -> [(title: String, url: URL)] {
        guard DashIntegration.isInstalled, let document = token.document,
              let identifier = identifierText(in: document, token.range),
              let url = DashIntegration.url(query: DashIntegration.query(
                  identifier: identifier, doc: doc, language: document.languageMode.language,
                  receiver: DashIntegration.receiver(in: document.bytes, identifierAt: token.lowerBound)))
        else { return [] }
        return [("↗ " + localized("main.open.in.dash"), url), (localized("main.show.in.docs.panel"), Self.docsPanelLink)]
    }

    /// The card's link to the docs panel; the card's token says what to show.
    private static let docsPanelLink = URL(string: "\(docsPanelLinkScheme):show")!

    private func identifierText(in document: ReaderDocument, _ range: ByteRange) -> String? {
        guard range.upperBound <= document.bytes.count, range.lowerBound < range.upperBound else { return nil }
        return String(bytes: document.bytes[Int(range.lowerBound)..<Int(range.upperBound)], encoding: .utf8)
    }

    /// The one action behind the context menu, the card link and ⌃⇧D: shows
    /// the panel (sized once, the first time) and searches the source.
    func showInDocsPanel(identifier: String, in document: ReaderDocument, byteOffset: UInt32) {
        let query = dashQuery(identifier: identifier, in: document, byteOffset: byteOffset)
        revealDocsPanel()
        docsController.model.show(
            query: query,
            language: document.languageMode.language,
            symbolDoc: shownSymbolDoc(in: document, byteOffset: byteOffset)
        )
    }

    /// Shows the docs panel. The first time it also records the 40% a
    /// never-sized panel gets, so the panel keeps that share when other
    /// panels come and go; widths are not touched.
    func revealDocsPanel() {
        let neverSized = (panelLayout.heights[.docs] ?? 0) <= 0
        setPanelVisible(.docs, true)
        let zoneView = zoneViews[panelLayout.zone(of: .docs).zone]!
        guard neverSized, !panelOverrideActive, !isDraggingPanel,
              zoneView.panels.contains(where: { $0.id == .docs })
        else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        panelLayout.recordHeights(zoneView.measuredHeights, for: zoneView.panels.map(\.id))
        savePanelLayout()
    }

    /// Shows the AI panel like the docs panel (a never-sized panel keeps the
    /// share it first gets) and puts the caret in its question field.
    func revealAIPanel() {
        let neverSized = (panelLayout.heights[.ai] ?? 0) <= 0
        setPanelVisible(.ai, true)
        aiController.focusInput()
        let zoneView = zoneViews[panelLayout.zone(of: .ai).zone]!
        guard neverSized, !panelOverrideActive, !isDraggingPanel,
              zoneView.panels.contains(where: { $0.id == .ai })
        else { return }
        window?.contentView?.layoutSubtreeIfNeeded()
        panelLayout.recordHeights(zoneView.measuredHeights, for: zoneView.panels.map(\.id))
        savePanelLayout()
    }

    /// ⌃⇧D: the identifier at the caret, in any language.
    var canShowInDocsPanel: Bool { focusedReader.hoverRequestAtSelection() != nil }

    func openFrozenSet(_ title: String, _ excerpts: [ReadingSetExcerpt], _ skippedReasons: [String]) {
        captureActiveTabState()
        let evictsTab = model.tabStrip.isFull
        if evictsTab { model.cancelPendingSessionCheckpoint() }
        let opened = model.openReadingSet(
            title: title,
            excerpts: excerpts,
            skippedReasons: skippedReasons
        )
        if opened {
            pendingTabRestore = model.tabStrip.activeTab
            render()
            if isBrowseOnly { showTransientStatus(localized("readingSet.browseOnly")) }
        }
        if evictsTab {
            checkpointSessionSynchronously(allowsPendingTopology: true)
        }
        if !opened { showReadingSetLimit() }
    }

    private func showReadingSetLimit() {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = localizedFormat("readingSet.limit", Int64(model.tabStrip.maximumReadingSetCount))
        alert.informativeText = localized("readingSet.limitHint")
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    private func collect(_ excerpt: ReadingSetExcerpt?) {
        guard let excerpt else {
            let alert = NSAlert()
            alert.messageText = localized("readingSet.tooLarge")
            alert.runModal()
            return
        }
        let alert = NSAlert()
        alert.messageText = localized("readingSet.add")
        alert.informativeText = localized("readingSet.choose")
            + (isBrowseOnly ? "\n\n" + localized("readingSet.browseOnly") : "")
        let picker = NSComboBox(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        var destinations: [Int] = []
        for (index, tab) in model.tabStrip.tabs.enumerated() {
            guard case .readingSet(let title, let items) = tab.content, items.count < 50 else { continue }
            destinations.append(index)
            picker.addItem(withObjectValue: title)
        }
        if !destinations.isEmpty { picker.selectItem(at: 0) }
        picker.placeholderString = localized("readingSet.new")
        alert.accessoryView = picker
        alert.window.initialFirstResponder = picker
        alert.addButton(withTitle: localized("readingSet.add"))
        alert.addButton(withTitle: localized("main.cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let title = picker.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 4096 else { NSSound.beep(); return }
        captureActiveTabState()
        model.cancelPendingSessionCheckpoint()
        var opened = true
        if let index = destinations.first(where: { model.tabStrip.tabs[$0].content.title == title }),
           case .readingSet(_, var items) = model.tabStrip.tabs[index].content {
            items.append(excerpt)
            model.activateTab(index)
            model.tabStrip.setActiveReadingSetExcerpts(items)
        } else {
            opened = model.openReadingSet(title: title, excerpts: [excerpt])
        }
        if opened {
            pendingTabRestore = model.tabStrip.activeTab
            render()
        }
        checkpointSessionSynchronously(allowsPendingTopology: true)
        if !opened { showReadingSetLimit() }
    }

    /// Ask AI about the selection, or the declaration at the caret: the
    /// inline box, then the answer in the AI panel.
    func askAIAboutSelection() { askAI(in: focusedReader) }

    private func askAI(in reader: ReaderViewController) {
        guard let target = reader.aiAskTarget(), let path = projectPath(for: target.file) else {
            NSSound.beep()
            return
        }
        // Compare's right side shows another commit than the one the AI tools read.
        let revision = reader === secondaryReaderController && !isReferenceActive
            ? model.compare.rightRevision.map { compareCommit($0).sha } : nil
        let selection = AIConversationModel.Selection(
            path: path, startLine: target.span.startLine, endLine: target.span.endLine, text: target.span.text,
            revision: revision)
        model.symbolHover.dismiss()
        AIAskPopover.show(relativeTo: target.anchor, of: target.view) { [weak self] question in
            guard let self else { return }
            revealAIPanel()
            aiController.ask(question, about: selection)
        }
    }

    /// The file a question typed in the AI panel is asked beside; nil for one
    /// outside the project.
    private func aiReaderContext() -> AIConversationModel.ReaderContext? {
        let reader = focusedPane == .reference && isReferenceActive ? secondaryReaderController : readerController
        guard let position = reader.readingPosition, let path = projectPath(for: position.file) else { return nil }
        return AIConversationModel.ReaderContext(
            path: path, visible: position.visible, caret: position.caret, revision: model.currentRevision,
            snapshot: model.currentSnapshotID, compared: model.compare.rightRevision)
    }

    func showInDocsPanelAtSelection() {
        guard let request = focusedReader.hoverRequestAtSelection(),
              let identifier = identifierText(in: request.document, request.target.byteRange)
        else { return }
        showInDocsPanel(identifier: identifier, in: request.document, byteOffset: request.target.byteRange.lowerBound)
    }

    /// The query for "Open in Dash" and the docs panel: the hover card's
    /// exact result is reused when it is showing the identifier; the receiver
    /// before a `.` is read from the document.
    private func dashQuery(identifier: String, in document: ReaderDocument, byteOffset: UInt32) -> String {
        DashIntegration.query(
            identifier: identifier,
            doc: shownSymbolDoc(in: document, byteOffset: byteOffset),
            language: document.languageMode.language,
            receiver: DashIntegration.receiver(in: document.bytes, identifierAt: byteOffset)
        )
    }

    /// The hover card's documentation while it shows the identifier at
    /// `byteOffset`.
    private func shownSymbolDoc(in document: ReaderDocument, byteOffset: UInt32) -> SymbolDoc? {
        guard case let .showing(token, shown) = model.symbolHover.phase,
              token.contentID == document.contentID,
              token.lowerBound <= byteOffset, byteOffset < token.upperBound
        else { return nil }
        return shown
    }

    /// Languages with a hover docs layer (hover docs plans Q16, P1);
    /// JavaScript and others open no card.
    private func hoverToken(for request: ReaderHoverRequest) -> SymbolHoverModel.Token? {
        switch request.document.languageMode.language {
        case .rust, .python, .typescript, .go:
            break
        case .javascript, .swift:
            return nil
        }
        guard let path = projectPath(for: request.file)
        else { return nil }
        let token = SymbolHoverModel.Token(
            file: path,
            contentID: request.document.contentID,
            range: request.target.byteRange,
            document: request.document
        )
        if symbolHoverAnchors.count > 16, model.symbolHover.phase == .idle {
            symbolHoverAnchors.removeAll()
        }
        symbolHoverAnchors[token] = request.target.screenRect
        return token
    }

    private func handleHover(_ request: ReaderHoverRequest?) {
        model.symbolHover.pointerMoved(over: request.flatMap(hoverToken(for:)))
    }

    private func showSymbolDocumentation(for request: ReaderHoverRequest) {
        guard let token = hoverToken(for: request) else { return }
        model.symbolHover.showNow(token)
    }

    var canShowSymbolDocumentation: Bool {
        focusedReader.hoverRequestAtSelection().flatMap(hoverToken(for:)) != nil
    }

    func showSymbolDocumentationAtSelection() {
        guard let request = focusedReader.hoverRequestAtSelection() else { return }
        showSymbolDocumentation(for: request)
    }

    private var focusedReader: ReaderViewController {
        secondaryReaderController.hasFocusedText ? secondaryReaderController : readerController
    }

    /// The reader that file + offset commands act on: the reference pane
    /// while it has the focus. A Compare right side shows another revision
    /// of the primary file, so those commands stay on the primary there.
    private var focusedPaneReader: ReaderViewController {
        isReferenceActive ? focusedReader : readerController
    }

    private func escapeSymbolDocumentation() -> Bool {
        guard model.symbolHover.phase != .idle else { return false }
        model.symbolHover.dismiss()
        return true
    }

    /// Intra-doc and rustdoc links jump to a project definition when one
    /// matches; anything else opens in the default browser, because the user
    /// clicked it.
    private func openSymbolDocLink(_ url: URL) {
        if url == Self.docsPanelLink {
            if case let .showing(token, _) = model.symbolHover.phase, let document = token.document,
               let identifier = identifierText(in: document, token.range) {
                showInDocsPanel(identifier: identifier, in: document, byteOffset: token.lowerBound)
            }
            model.symbolHover.dismiss()
            return
        }
        let name = symbolName(fromDocLink: url)
        if let name, let target = model.contextWindow.definition(named: name) {
            model.symbolHover.dismiss()
            open(path: target.path, byteOffset: target.byteOffset)
            return
        }
        if url.scheme == symbolLinkScheme {
            showTransientStatus(localizedFormat("main.hover.symbolNotFound", name ?? url.absoluteString))
            return
        }
        guard url.scheme == "http" || url.scheme == "https" || url.scheme == "dash-plugin" else { return }
        model.symbolHover.dismiss()
        NSWorkspace.shared.open(url)
    }

    private func symbolName(fromDocLink url: URL) -> String? {
        if url.scheme == symbolLinkScheme {
            let path = String(url.absoluteString.dropFirst(symbolLinkScheme.count + 1))
            // Rust paths use `::`, JSDoc links also `.` and `#`.
            return path.components(separatedBy: "::").last?
                .components(separatedBy: ".").last?
                .components(separatedBy: "#").last
        }
        // rustdoc pages: …/struct.Oid.html, …/fn.open.html#method.walk
        if let fragment = url.fragment, let dot = fragment.lastIndex(of: ".") {
            return String(fragment[fragment.index(after: dot)...])
        }
        let page = url.lastPathComponent
        let parts = page.split(separator: ".")
        guard parts.count == 3, parts[2] == "html" else { return nil }
        return String(parts[1])
    }

    /// Shared key binding table (K-R3.7): every window reads the app-wide
    /// table; the default scheme stands in when no delegate is installed.
    var keyBindings: KeyBindingTable { appKeyBindingTable() }

    /// Toolbar menu-form items whose keycaps mirror the shared table.
    private var seekMenuFormItem: NSMenuItem?
    private var settingsMenuFormItem: NSMenuItem?

    /// K-R3.6: after an override commit, re-apply the toolbar menu-form
    /// keycaps. (The main menu is rebuilt by the application delegate.)
    func applyKeyBindings() {
        if let item = seekMenuFormItem,
           case let .keyboard(chord)? = keyBindings.bindings(for: .fileQuickOpen).first
        {
            item.applyKeyChord(chord)
        }
        if let item = settingsMenuFormItem,
           case let .keyboard(chord)? = keyBindings.bindings(for: .appSettings).first
        {
            item.applyKeyChord(chord)
        }
    }

    /// Self-test access to a toolbar item's menu-form representation: returns
    /// the stored live item when available so override tests can observe the
    /// in-place update instead of a freshly built one.
    func selfTestToolbarMenuFormItem(identifier: String) -> NSMenuItem? {
        if identifier == "Symbols", let item = seekMenuFormItem { return item }
        if identifier == "Settings", let item = settingsMenuFormItem { return item }
        let toolbar = NSToolbar(identifier: "self-test")
        toolbar.delegate = self
        return self.toolbar(
            toolbar,
            itemForItemIdentifier: NSToolbarItem.Identifier(identifier),
            willBeInsertedIntoToolbar: false
        )?.menuFormRepresentation
    }

    /// R5.2: slices the reader's displayed document to the scope's display
    /// lines (doc comment start through the first body line).
    private func enclosingSlice(
        for scope: ContextWindowModel.EnclosingScope
    ) -> ReaderDocument? {
        // The lens follows either pane; slice the one that shows the scope's file.
        guard let document = [readerController, secondaryReaderController].first(where: {
            paneFile(for: $0).flatMap(projectPath(for:)) == scope.path
        })?.caretDocument else { return nil }
        let table = document.lineTable
        guard let firstLine = table.lineColumn(
            at: scope.displayRange.lowerBound
        )?.line,
            let lastLine = table.lineColumn(
                at: min(scope.displayRange.upperBound, UInt32(document.bytes.count))
            )?.line,
            let lower = table.byteOffset(line: firstLine, column: 1),
            let upper = table.byteOffset(
                line: min(lastLine + 1, UInt32(table.lineStarts.count)),
                column: 1
            )
        else { return nil }
        let slice = Array(document.bytes[Int(lower)..<Int(upper)])
        let plain = ReaderDocument(bytes: slice)
        return (try? DocumentLoader().loadSyntax(for: plain)) ?? plain
    }

    /// R6.4: the tracking-mode commands.
    func setLensTracking(_ tracking: ContextWindowModel.Tracking) {
        model.contextWindow.setTracking(tracking)
        replayCaretForLensTracking()
    }

    /// The caret the lens last followed; switching to the enclosing mode
    /// shows its scope at once instead of waiting for the next caret move.
    private var lastLensCaret: (offset: UInt32, reader: ReaderViewController)?

    private func replayCaretForLensTracking() {
        guard model.contextWindow.tracking == .enclosing,
              let caret = lastLensCaret,
              let file = paneFile(for: caret.reader),
              let path = projectPath(for: file),
              let document = caret.reader.caretDocument
        else { return }
        caretFollowTask?.cancel()
        model.contextWindow.caretMoved(file: path, offset: caret.offset, document: document)
    }

    func toggleLensPin() {
        model.contextWindow.setPinned(!model.contextWindow.isPinned)
    }

    /// P3.2: caret follow. Symbol mode debounces 150 ms (R4.1); the
    /// enclosing mode needs only a light 32 ms debounce so held arrow keys
    /// stay smooth. Only the focused reader drives the lens (R4.5).
    private var caretFollowTask: Task<Void, Never>?
    private func handleReaderCaret(offset: UInt32, from reader: ReaderViewController) {
        // The focused reader wins; the split peer only observes.
        if reader !== readerController, !reader.hasFocusedText, readerController.hasFocusedText {
            return
        }
        lastLensCaret = (offset, reader)
        guard let file = paneFile(for: reader),
              let path = projectPath(for: file),
              let document = reader.caretDocument
        else { return }
        caretFollowTask?.cancel()
        let tracking = model.contextWindow.tracking
        let delay: Duration = tracking == .enclosing
            ? .milliseconds(32) : .milliseconds(150)
        caretFollowTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            guard self.model.contextWindow.tracking == tracking else { return }
            if tracking == .enclosing {
                self.model.contextWindow.caretMoved(
                    file: path, offset: offset, document: document
                )
            } else {
                self.model.contextWindow.tokenClicked(
                    file: path, offset: offset, trigger: .caret
                )
            }
        }
    }

    /// Every caret report of the focused pane, jumps and restores included
    /// (definition jumps, outline, history, tab switches). The enclosing
    /// mode follows them all, as the breadcrumb does; the symbol mode keeps
    /// to the user's own clicks and moves (R4) and only remembers the
    /// position for a later switch.
    private func handleReaderCaretReport(offset: UInt32, from reader: ReaderViewController) {
        // The reference pane can go inactive (compare, focus preset) while
        // still marked focused; the primary reader is the focused one then.
        let onReference = focusedPane == .reference && isReferenceActive
        guard reader === (onReference ? secondaryReaderController : readerController),
              let file = paneFile(for: reader),
              // A file still loading reports nothing usable for the new path.
              reader.displayedFile?.standardizedFileURL == file.standardizedFileURL
        else { return }
        if model.contextWindow.tracking == .enclosing {
            handleReaderCaret(offset: offset, from: reader)
        } else {
            lastLensCaret = (offset, reader)
        }
    }

    /// P1.6: ⌘⇧+click / ⌃⌘J / context menu — jump to the type definition of
    /// the binding under the position; failures surface as a brief status.
    private func handleReaderTypeDefinition(offset: UInt32, from reader: ReaderViewController) {
        let inReference = reader === secondaryReaderController && isReferenceActive
        guard let file = paneFile(for: reader),
              let path = projectPath(for: file)
        else { return }
        Task { [weak self] in
            guard let self else { return }
            let result = await self.model.contextWindow.typeDefinitionTarget(
                file: path,
                offset: offset
            )
            await MainActor.run {
                switch result {
                case let .target(candidate):
                    if inReference, let root = self.model.fileTree?.root,
                       !exactLocationIsInDependency(candidate.path) {
                        self.openReference(
                            root.appendingPathComponent(candidate.path),
                            byteOffset: candidate.targetByteOffset
                        )
                    } else {
                        self.open(
                            path: candidate.path,
                            byteOffset: candidate.targetByteOffset,
                            cause: .typeDefinition
                        )
                    }
                case let .failed(reason):
                    self.showTransientStatus(reason)
                }
            }
        }
    }

    // MARK: Highlighted names and brackets

    func toggleHighlightAtCaret() {
        guard let name = focusedReader.identifierAtCaret else {
            showTransientStatus(localized("main.highlight.noIdentifier"))
            return
        }
        toggleHighlight(name: name)
    }

    private func toggleHighlight(name: String) {
        if model.highlightedNames.toggle(name) == .full {
            showTransientStatus(localizedFormat("main.highlight.full", Int64(ReaderTheme.highlightSlotCount)))
            return
        }
        highlightsDidChange()
    }

    func clearHighlights() {
        guard !model.highlightedNames.isEmpty else { return }
        model.highlightedNames.removeAll()
        highlightsDidChange()
    }

    var hasHighlights: Bool { !model.highlightedNames.isEmpty }

    func jumpToMatchingBracket() {
        guard !focusedReader.jumpToMatchingBracket() else { return }
        showTransientStatus(localized("main.bracket.none"))
    }

    func selectInsideBrackets() {
        guard !focusedReader.selectInsideBrackets() else { return }
        showTransientStatus(localized("main.bracket.notInside"))
    }

    private func highlightsDidChange() {
        renderHighlights()
        model.scheduleSessionCheckpoint(panelPreset: panelPreset)
    }

    /// Every reader of the window paints the same names in the same colors.
    private func renderHighlights() {
        let names = model.highlightedNames.slotsByName
        readerController.setHighlightedNames(names)
        secondaryReaderController.setHighlightedNames(names)
        contextController.setHighlightedNames(names)
        renderHighlightChips()
    }

    private func renderHighlightChips(theme: ReaderTheme? = nil) {
        let reader = focusedReader
        highlightChips.display(
            model.highlightedNames.entries.map {
                .init(name: $0.name, slot: $0.slot, count: reader.occurrenceCount(ofName: $0.name))
            },
            theme: theme ?? ReaderTheme(settings: currentReaderSettings)
        )
    }

    // MARK: Split reference pane (Q5)

    private enum Pane { case primary, reference }
    private var focusedPane = Pane.primary
    private var primaryOutline: [OutlineFacet] = []
    private var referenceOutline: [OutlineFacet] = []
    private var referenceBack: [ReferencePaneState] = []
    private var referenceForward: [ReferencePaneState] = []
    private static let minimumPaneWidth: CGFloat = 320

    /// The reference pane shows while one is set, unless Compare or Focus owns the right side.
    var isReferenceActive: Bool {
        model.referencePane != nil && model.compare.rightRevision == nil
            && panelPreset != .compare && panelPreset != .focus
            && contentSurfaceMode == .source
    }

    var hasReferencePane: Bool { model.referencePane != nil }

    /// The file a reader shows: the reference pane's own file on the right.
    private func paneFile(for reader: ReaderViewController) -> URL? {
        reader === secondaryReaderController && isReferenceActive ? model.referencePane?.file : model.selectedFile
    }

    /// Opens `file` in the reference pane, replacing what it shows (Q5.2).
    func openReference(_ file: URL, byteOffset: UInt32? = nil) {
        guard projectPath(for: file) != nil else {
            showTransientStatus(localized("main.split.projectOnly"))
            return
        }
        guard ensureRoomForSplit() else {
            showTransientStatus(localized("main.split.tooNarrow"))
            return
        }
        if model.compare.rightRevision != nil || panelPreset == .compare || panelPreset == .focus {
            // The reference takes the split; panel visibility stays.
            if model.compare.rightRevision != nil || panelPreset == .compare { model.clearCompare() }
            panelPreset = .reading
            closeSecondaryReader()
        }
        let target = ReferencePaneState(file: file, byteOffset: byteOffset ?? 0)
        if let current = model.referencePane, current != target {
            referenceBack.append(current)
            referenceForward.removeAll()
        }
        showReference(target)
    }

    /// `⌘\`: the current file at the current position, beside itself.
    func openCurrentFileToSide() {
        guard let file = model.selectedFile else { return }
        // Over the Overview skeleton there is no source caret: the reading position stands in.
        let skeletonPosition = readerController.isShowingSkeleton
            ? readerController.currentReadingPosition()?.byteOffset : nil
        openReference(file, byteOffset: readerController.currentSelectionByteOffset ?? skeletonPosition ?? 0)
    }

    var canOpenCurrentFileToSide: Bool {
        model.selectedFile.flatMap { projectPath(for: $0) } != nil
    }

    func closeReference() {
        guard model.referencePane != nil else { return }
        model.referencePane = nil
        referenceBack.removeAll()
        referenceForward.removeAll()
        noteFocus(.primary)
        secondaryReaderController.setReferenceMode(false)
        secondaryReaderController.display(nil)
        if panelPreset != .compare { closeSecondaryReader() }
        model.scheduleSessionCheckpoint(panelPreset: panelPreset)
        render()
    }

    private func showReference(_ state: ReferencePaneState) {
        model.referencePane = state
        noteFocus(.reference)
        render()
        revealInReference(state.file, byteOffset: state.byteOffset)
        model.scheduleSessionCheckpoint(panelPreset: panelPreset)
    }

    private func stepReferenceHistory(backwards: Bool) {
        guard let current = model.referencePane,
              let target = backwards ? referenceBack.popLast() : referenceForward.popLast()
        else { return }
        if backwards { referenceForward.append(current) } else { referenceBack.append(current) }
        showReference(target)
    }

    private func revealInReference(_ file: URL, byteOffset: UInt32) {
        archaeology?.dismiss()
        secondaryReaderController.navigate(
            to: file,
            byteOffset: byteOffset,
            snapshotID: model.currentSnapshotID,
            source: readerSource(for: file),
            languageMode: model.languageMode(for: file)
        )
    }

    /// The right-hand reader is either Compare's other version or the split
    /// reference pane; presets and compare changes re-run this.
    private func renderSecondaryReader() {
        if isReferenceActive, let pane = model.referencePane {
            renderReference(pane)
        } else {
            let compareFile = model.selectedFile.flatMap {
                projectPath(for: $0) == nil ? nil : $0
            }
            secondaryReaderController.setReferenceMode(false)
            secondaryReaderController.display(
                model.compare.rightSnapshotID == nil ? nil : compareFile,
                snapshotID: model.compare.rightSnapshotID,
                source: model.compare.rightSource,
                languageMode: compareFile.flatMap(model.languageMode(for:))
            )
            if focusedPane == .reference { noteFocus(.primary) }
        }
        renderFocusIndicators()
    }

    private func renderReference(_ pane: ReferencePaneState) {
        openSecondaryReader()
        // In Compare the same reader may have shown this file at the other commit.
        let continues = secondaryReaderController.isReferenceMode
            && secondaryReaderController.displayedFile?.standardizedFileURL == pane.file.standardizedFileURL
        secondaryReaderController.setReferenceMode(
            true,
            title: projectPath(for: pane.file) ?? pane.file.lastPathComponent
        )
        secondaryReaderController.setDiffMarkers([:])
        if !continues {
            window?.contentView?.layoutSubtreeIfNeeded()
            revealInReference(pane.file, byteOffset: pane.byteOffset)
        } else {
            reloadReference(pane)
        }
        if let document = secondaryReaderController.caretDocument {
            secondaryReaderController.setBookmarkMarkers(model.bookmarkMarkers(for: pane.file, document: document))
        }
    }

    /// A switched commit or a refresh reloads the pane too; changed text keeps
    /// the place as the primary reader does, by symbol and then by line.
    private func reloadReference(_ pane: ReferencePaneState) {
        let languageMode = model.languageMode(for: pane.file)
        guard !secondaryReaderController.isDisplaying(
            pane.file, snapshotID: model.currentSnapshotID, languageMode: languageMode
        ) else { return }
        let position = secondaryReaderController.readingPosition(at: pane.byteOffset)
        let place = JumpRecord(
            path: pane.file.path,
            contentID: position?.contentID,
            byteOffset: pane.byteOffset,
            line: position?.line ?? 0,
            column: position?.column ?? 0,
            symbolAnchor: position?.symbolAnchor,
            snapshotID: nil
        )
        secondaryReaderController.reload(
            pane.file,
            snapshotID: model.currentSnapshotID,
            source: readerSource(for: pane.file),
            languageMode: languageMode
        ) { document in
            // `.regular`: a large file has no outline yet; its line stands in
            // rather than parsing it here on the main thread.
            AppModel.replayOffset(place, document: document, tier: .regular).offset
        }
    }

    /// Q5.8: both readers need their minimum width. When they do not fit
    /// beside the zones, both side zones hide until the split closes (a
    /// temporary override, never saved).
    private func ensureRoomForSplit() -> Bool {
        if isReferenceActive || !secondaryReaderItem.isCollapsed { return true }
        let needed = Self.minimumPaneWidth * 2 + readerSplitController.splitView.dividerThickness
        window?.contentView?.layoutSubtreeIfNeeded()
        if readerSplitController.view.bounds.width >= needed { return true }
        splitHidesZones = true
        applyPanelLayout()
        window?.contentView?.layoutSubtreeIfNeeded()
        return outerSplitController.splitView.bounds.width >= needed
    }

    /// Q5.3: the side the user last clicked, typed or moved the caret in.
    private func noteFocus(_ pane: Pane) {
        model.endBrowsing()
        let pane = isReferenceActive ? pane : .primary
        guard pane != focusedPane else { return }
        focusedPane = pane
        renderFocusIndicators()
        renderOutlineForFocus()
        renderHighlightChips()
    }

    private func renderFocusIndicators() {
        let split = isReferenceActive
        readerController.setFocusIndicator(split && focusedPane == .primary)
        secondaryReaderController.setFocusIndicator(split && focusedPane == .reference)
    }

    private func renderOutlineForFocus() {
        if focusedPane == .reference, let pane = model.referencePane {
            sidebarController.setOutline(referenceOutline.map(OutlineNode.init(facet:)), file: pane.file)
            sidebarController.highlightOutline(at: pane.byteOffset)
        } else {
            sidebarController.setOutline(primaryOutline.map(OutlineNode.init(facet:)), file: model.selectedFile)
            if let offset = readerController.currentReadingPosition()?.byteOffset {
                sidebarController.highlightOutline(at: offset)
            }
        }
    }

    func jumpToTypeDefinitionAtCaret() {
        let reader = focusedPaneReader
        let offset = reader === readerController
            ? (readerController.isShowingSkeleton ? nil : model.tabStrip.activeTab?.selectionByteOffset)
            : reader.currentSelectionByteOffset
        guard let offset else {
            showTransientStatus(modelText("model.typehop.noType"))
            return
        }
        handleReaderTypeDefinition(offset: offset, from: reader)
    }

    /// Brief status-line notice for navigation failures (R3.4).
    private var transientStatusNotice: String?
    private var transientStatusTask: Task<Void, Never>?
    func showTransientStatus(_ message: String) {
        transientStatusNotice = message
        renderStatusBar()
        transientStatusTask?.cancel()
        transientStatusTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.transientStatusNotice = nil
                self?.renderStatusBar()
            }
        }
    }

    private func handleReaderClick(offset: UInt32, commandClick: Bool, from reader: ReaderViewController) {
        let inReference = reader === secondaryReaderController && isReferenceActive
        guard reader === readerController || inReference else { return }
        noteFocus(inReference ? .reference : .primary)
        guard let file = paneFile(for: reader),
              let path = projectPath(for: file)
        else { return }
        if commandClick {
            Task { [weak self] in
                guard let self,
                      let candidate = await self.model.contextWindow.explicitJump(
                        file: path,
                        offset: offset
                      )
                else { return }
                if inReference, let root = model.fileTree?.root,
                   !exactLocationIsInDependency(candidate.path) {
                    openReference(root.appendingPathComponent(candidate.path), byteOffset: candidate.targetByteOffset)
                } else {
                    self.open(candidate)
                }
            }
        } else {
            // A plain click reports no caret-follow event, so it is the
            // lens caret here: the enclosing mode follows it at once, and a
            // later switch to that mode replays it. It also supersedes a
            // keyboard move still waiting out its debounce.
            caretFollowTask?.cancel()
            lastLensCaret = (offset, reader)
            model.contextWindow.tokenClicked(file: path, offset: offset)
            replayCaretForLensTracking()
        }
    }

    private func handleReaderRelation(
        offset: UInt32,
        direction: RelationTreeModel.Direction,
        from reader: ReaderViewController? = nil
    ) {
        let reader = reader ?? readerController
        guard reader === readerController || isReferenceActive,
              let file = paneFile(for: reader),
              let path = projectPath(for: file)
        else { return }
        setPanelVisible(.relations, true)
        if direction == .references,
           case let .ready(session, _) = model.projectState,
           let document = reader === readerController ? model.tabStrip.activeDocument : reader.caretDocument,
           let binding = document.localBinding(at: offset),
           let file = session.manifest.files.first(where: {
               session.paths.resolve($0.pathID) == path
                   && $0.contentID == document.contentID
           }),
           let bindingIndex = UInt32(exactly: binding.bindingIndex)
        {
            showRelations(
                target: .localBinding(
                    pathID: file.pathID,
                    bindingIndex: bindingIndex
                ),
                direction: direction,
                document: document
            )
            return
        }
        Task { [weak self] in
            guard let self,
                  let candidate = await model.contextWindow.resolvedCandidate(
                      file: path,
                      offset: offset
                  ),
                  let symbol = candidate.symbol
            else { return }
            showRelations(target: .engine(symbol), direction: direction)
        }
    }

    private func open(_ candidate: ContextWindowModel.Candidate) {
        open(path: candidate.path, byteOffset: candidate.targetByteOffset)
    }

    private func open(_ node: RelationTreeModel.Node) {
        guard let target = node.target else { return }
        let frozenInspectorDisplay = relationController
            .frozenInspectorDisplay(for: node)
        open(
            path: target.path,
            byteOffset: target.byteOffset,
            explanation: model.navigationExplanation(
                for: node,
                frozenInspectorDisplay: frozenInspectorDisplay,
                readingSetRole: relationController.readingSetRole(for: node)
            ),
            symbolAnchor: node.title
        )
    }

    private func open(
        path: String,
        byteOffset: UInt32,
        explanation: NavigationExplanation? = nil,
        symbolAnchor: String? = nil,
        cause: NavigationCause = .relation
    ) {
        guard let root = model.fileTree?.root else { return }
        let file = exactLocationIsInDependency(path)
            ? URL(fileURLWithPath: path)
            : root.appendingPathComponent(path)
        navigate(
            to: file,
            byteOffset: byteOffset,
            cause: cause,
            explanation: explanation,
            symbolAnchor: symbolAnchor,
            expectedContentID: exactLocationIsInDependency(path)
                ? nil
                : model.indexedContentID(forPath: path)
        )
    }

    /// Opens the third-party file an answer or a guide cites and marks its
    /// lines, unless the file is no longer the one the model was shown. Read
    /// off the main thread: a remote project's is on its host.
    /// A documentation entry shows in the documentation panel instead.
    private func openSource(_ source: AISource, lines: ClosedRange<Int>, opening: @escaping @MainActor () -> Void = {}) {
        if let docset = source.docset {
            guard let page = URL(string: source.path) else { return }
            revealDocsPanel()
            docsController.model.show(query: source.query ?? source.label, cited: (page, docset))
            return
        }
        let file = URL(fileURLWithPath: source.path)
        let read = model.dependencySource ?? { Array(try Data(contentsOf: $0)) }
        let root = model.projectRoot
        Task { [weak self] in
            let found = await Task.detached { () -> (range: ByteRange, contentID: ContentID)? in
                guard let bytes = try? read(file), source.matches(bytes) else { return nil }
                let starts = LineTable(bytes: bytes).lineStarts
                guard starts.indices.contains(lines.lowerBound - 1) else { return nil }
                let end = starts.indices.contains(lines.upperBound) ? starts[lines.upperBound] : UInt32(bytes.count)
                return (ByteRange(lowerBound: starts[lines.lowerBound - 1], upperBound: end), ContentID.sha256(of: bytes))
            }.value
            guard let self, model.projectRoot == root else { return }
            guard let found else { NSSound.beep(); return }
            opening()
            navigate(to: file, byteOffset: found.range.lowerBound)
            if readerController.displayedFile?.standardizedFileURL == file.standardizedFileURL {
                readerController.revealProjectSearchMatch(found.range, expectedContentID: found.contentID)
            }
            readerController.focusText()
        }
    }

    private func showRelations(
        target: ReferenceTarget,
        direction: RelationTreeModel.Direction,
        document: ReaderDocument? = nil
    ) {
        setPanelVisible(.relations, true)
        relationController.setRoot(
            target: target,
            direction: direction,
            document: document
        )
        render()
    }

    // MARK: - Code Journey

    private func wireJourney() {
        guideController.journeyContext = { [weak self] in
            guard let self, let target = readerController.journeyContext,
                  let path = projectPath(for: target.file) else { return nil }
            return "\(path):\(target.span.startLine)-\(target.span.endLine)"
        }
        guideController.onJourneyStep = { [weak self] in self?.openJourneyStep($0) }
        guideController.onJourneyDismiss = { [weak self] in self?.dismissJourney() }
        guideController.onJourneyExit = { [weak self] in
            guard let self else { return }
            let origin = journeyOrigin
            archaeology?.dismiss()
            dismissJourney()
            if let origin, origin.jump.snapshotID == model.currentSnapshotID {
                captureActiveTabState()
                model.replay(origin)
            }
        }
        guideController.onFreeze = { [weak self] in
            guard let self else { return }
            freezeJourney(guideController.journeys, in: model)
        }
    }

    private func dismissJourney() {
        journeyOrigin = nil
        journeyLanding = nil
        journeyRequest = nil
        updateJourneyNavigation()
    }

    private func updateJourneyNavigation() {
        if journeyLanding != model.navigationGeneration || journeyRequest != nil || guideController.journeys.isStale {
            guideController.hideReaderNote()
        }
        guideController.updateJourneyNavigation(
            active: journeyLanding != nil,
            exploring: journeyLanding != nil && journeyLanding != model.navigationGeneration,
            pending: journeyRequest != nil
        )
    }

    /// The panel is back while the reader still stands on the current step.
    private func restoreJourneyNote() {
        let journeys = guideController.journeys
        guard isPanelShown(.guide), guideController.readerNote == nil,
              journeyLanding == model.navigationGeneration, journeyRequest == nil,
              !journeys.isStale, let route = journeys.journey, route.steps.indices.contains(route.index)
        else { return }
        guideController.showReaderNote(route.steps[route.index], in: readerController.view)
    }

    private func openJourneyStep(_ index: Int) {
        let journeys = guideController.journeys
        guard let route = journeys.journey, let snapshot = journeys.snapshot,
              !journeys.isStale, !journeys.isVerifying, route.steps.indices.contains(index)
        else { return }
        // A step in the same file changes no document, so nothing else closes it.
        archaeology?.dismiss()
        let step = route.steps[index]
        guard let expected = route.contentIDs[step.path] else { return journeys.invalidate() }
        let file = snapshot.url(of: step.path)
        let token = UUID()
        let before = model.navigationGeneration
        journeyRequest = token
        updateJourneyNavigation()

        let current: @MainActor () -> Bool = { [weak self] in
            guard let self, !isClosing, journeyRequest == token,
                  journeys.journey?.id == route.id, !journeys.isStale, !journeys.isVerifying,
                  snapshot.root == model.fileTree?.root.standardizedFileURL,
                  snapshot.id == model.currentSnapshotID, snapshot.revision == model.currentRevision
            else { return false }
            return true
        }
        let finish: @MainActor (Bool) -> Void = { [weak self] stale in
            guard let self, journeyRequest == token else { return }
            if stale && current() { journeys.invalidate() }
            journeyRequest = nil
            updateJourneyNavigation()
        }

        Task { [weak self] in
            let target = await Task.detached(priority: .userInitiated) { () -> ([UInt8], ByteRange)? in
                guard let bytes = try? snapshot.verifiedBytes(of: step.path, expected: expected) else { return nil }
                let starts = LineTable(bytes: bytes).lineStarts
                guard step.startLine > 0, step.startLine <= step.endLine, step.endLine <= starts.count else { return nil }
                let start = starts[step.startLine - 1]
                let end = step.endLine < starts.count ? starts[step.endLine] : UInt32(bytes.count)
                guard start < end else { return nil }
                return (bytes, ByteRange(lowerBound: start, upperBound: end))
            }.value
            guard let self, current(), model.navigationGeneration == before else { return finish(false) }
            guard let (bytes, range) = target else { return finish(true) }
            let origin = currentJumpRecord(preferSelection: true).map {
                NavigationRecord(jump: $0, trailNodeID: model.readingTrail.activeNodeID)
            }
            captureActiveTabState()
            pendingTabRestore = nil
            let request = NavigationRequest(
                destination: SourceDestination(file: file, byteOffset: range.lowerBound, expectedContentID: expected),
                cause: .historyReplay, policy: .replay
            )
            model.navigate(request, stillWanted: current) { [weak self] committed in
                guard let self, committed == true, current() else { return finish(committed == false) }
                if journeyLanding == nil { journeyOrigin = origin }
                let landed = model.navigationGeneration
                journeyLanding = landed
                render()
                readerController.whenDisplayed { [weak self] success in
                    guard let self, current(), model.navigationGeneration == landed else { return finish(false) }
                    guard success else { return finish(true) }
                    if isPanelShown(.guide) { guideController.showReaderNote(step, in: readerController.view) }
                    guard readerController.revealJourney(range, in: file, bytes: bytes, expected: expected)
                    else { return finish(true) }
                    journeys.advance(to: index)
                    finish(false)
                }
            }
        }
    }

    /// Whether a list that opens the row it selects moved there by an arrow
    /// key. A click picks a row, and next/previous result is a command:
    /// commands always carry ⌘, ⌃ or ⌥.
    static func isListBrowsing(_ event: NSEvent?) -> Bool {
        guard let event, event.type == .keyDown,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let key = event.specialKey
        else { return false }
        return [.upArrow, .downArrow, .leftArrow, .rightArrow].contains(key)
    }

    private func navigate(
        to file: URL,
        byteOffset: UInt32? = nil,
        cause: NavigationCause = .fileSelection,
        explanation: NavigationExplanation? = nil,
        symbolAnchor: String? = nil,
        expectedContentID: ContentID? = nil,
        browsing: BrowsedList? = nil
    ) {
        let current = currentJumpRecord()
        captureActiveTabState()
        let existingTab = model.tabStrip.tabs.firstIndex(where: {
            $0.fileURL?.standardizedFileURL == file.standardizedFileURL
        })
        let focusesExistingTab = byteOffset == nil
            && existingTab != nil
            && existingTab != model.tabStrip.activeIndex
        let request = NavigationRequest(
            destination: SourceDestination(
                file: file,
                byteOffset: byteOffset,
                symbolAnchor: symbolAnchor,
                expectedContentID: expectedContentID
            ),
            cause: cause,
            policy: byteOffset == nil ? .passive : .explicitSemantic,
            explanation: explanation,
            browsing: browsing
        )
        model.navigate(
            request,
            leaving: current
        )
        if focusesExistingTab { pendingTabRestore = model.tabStrip.activeTab }
        render()
    }

    // MARK: - Tab strip state

    private func openInNewTab(_ file: URL) {
        captureActiveTabState()
        let opensNewTab = !model.tabStrip.tabs.contains {
            $0.fileURL?.standardizedFileURL == file.standardizedFileURL
        }
        let evictsTab = opensNewTab
            && model.tabStrip.isFull
        if evictsTab { model.cancelPendingSessionCheckpoint() }
        model.openInNewTab(file)
        pendingTabRestore = model.tabStrip.activeTab
        render()
        if evictsTab {
            checkpointSessionSynchronously(allowsPendingTopology: true)
        }
    }

    private func activateTab(_ index: Int) {
        guard model.tabStrip.activeIndex != index,
              model.tabStrip.tabs.indices.contains(index)
        else { return }
        captureActiveTabState()
        model.activateTab(index)
        pendingTabRestore = model.tabStrip.activeTab
        render()
    }

    private func closeTab(_ index: Int) {
        let closesActive = model.tabStrip.activeIndex == index
        if closesActive { captureActiveTabState() }
        model.cancelPendingSessionCheckpoint()
        model.closeTab(index)
        pendingTabRestore = closesActive ? model.tabStrip.activeTab : nil
        render()
        checkpointSessionSynchronously(allowsPendingTopology: true)
    }

    private func selectRelativeTab(_ delta: Int) {
        guard model.tabStrip.tabs.count > 1 else { return }
        captureActiveTabState()
        model.selectRelativeTab(delta)
        pendingTabRestore = model.tabStrip.activeTab
        render()
    }

    private func captureActiveTabState() {
        if model.tabStrip.activeTab?.fileURL == nil {
            model.tabStrip.updateActiveReadingSetScroll(
                readerController.currentReadingSetScrollOffset
            )
            return
        }
        let scrollPosition = readerController.currentReadingPosition(
            fallbackByteOffset: model.selectedByteOffset
        )
        let selectionPosition = readerController.readingPosition(
            at: model.tabStrip.activeTab?.selectionByteOffset
                ?? model.selectedByteOffset
        )
        guard scrollPosition != nil || selectionPosition != nil else { return }
        let scrollAnchor = scrollPosition.map {
            SessionCodec.Anchor(
                byteOffset: $0.byteOffset,
                line: $0.line,
                column: $0.column,
                symbolAnchor: $0.symbolAnchor
            )
        }
        let selectionAnchor = selectionPosition.map {
            SessionCodec.Anchor(
                byteOffset: $0.byteOffset,
                line: $0.line,
                column: $0.column,
                symbolAnchor: $0.symbolAnchor
            )
        }
        model.tabStrip.updateActiveSessionAnchors(
            contentID: scrollPosition?.contentID ?? selectionPosition?.contentID,
            scrollAnchor: scrollAnchor,
            selectionAnchor: selectionAnchor
        )
    }

    // MARK: - Session checkpoints

    func checkpointSessionSynchronously(
        allowsPendingTopology: Bool = false
    ) {
        captureActiveTabState()
        try? model.writeSessionCheckpoint(
            panelPreset: panelPreset,
            allowsPendingTopology: allowsPendingTopology
        )
    }

    /// Same checkpoint, but reports the save failure so the close approval
    /// stage can offer retry/cancel/continue (§7.1).
    func checkpointSessionSynchronouslyReportingFailure(
        allowsPendingTopology: Bool = false
    ) throws {
        captureActiveTabState()
        try model.writeSessionCheckpoint(
            panelPreset: panelPreset,
            allowsPendingTopology: allowsPendingTopology
        )
    }

    func scheduleSessionCheckpointForApplicationLifecycle() {
        captureActiveTabState()
        model.scheduleSessionCheckpoint(panelPreset: panelPreset)
    }

    // MARK: - Jump records and path helpers

    private func currentJumpRecord(preferSelection: Bool = false) -> JumpRecord? {
        switch model.projectState {
        case .empty, .failed:
            return nil
        case .indexing, .ready, .browsing:
            break
        }
        guard let selectedFile = model.selectedFile else { return nil }
        let path = projectPath(for: selectedFile)
            ?? (exactLocationIsInDependency(selectedFile.path)
                ? selectedFile.path
                : nil)
        guard let path else { return nil }
        let position = preferSelection
            ? readerController.readingPosition(at: readerController.currentSelectionByteOffset ?? model.selectedByteOffset)
            : readerController.currentReadingPosition(fallbackByteOffset: model.selectedByteOffset)
        guard let position, position.file.standardizedFileURL == selectedFile.standardizedFileURL
        else {
            return JumpRecord(
                path: path,
                contentID: nil,
                byteOffset: model.selectedByteOffset ?? 0,
                line: 0,
                column: 0,
                symbolAnchor: nil,
                snapshotID: model.currentSnapshotID,
                revision: model.currentRevision
            )
        }
        return JumpRecord(
            path: path,
            contentID: position.contentID,
            byteOffset: position.byteOffset,
            line: position.line,
            column: position.column,
            symbolAnchor: position.symbolAnchor,
            snapshotID: model.currentSnapshotID,
            revision: model.currentRevision
        )
    }

    nonisolated static func pathLineText(
        for file: URL,
        under projectRoot: URL?,
        line: UInt32
    ) -> String {
        let path = projectRoot.flatMap {
            projectRelativePath(for: file, under: $0)
        } ?? file.path
        return "\(path):\(line)"
    }

    nonisolated private static func projectRelativePath(
        for file: URL,
        under root: URL
    ) -> String? {
        guard file.pathComponents.starts(with: root.pathComponents)
        else { return nil }
        return file.pathComponents.dropFirst(root.pathComponents.count)
            .joined(separator: "/")
    }

    private func allowsOverviewScoring(_ file: URL) -> Bool {
        guard let root = model.fileTree?.root else { return false }
        return Self.allowsOverviewScoring(
            file, root: root, rules: model.pathRules, appliesDefaults: model.currentRevision == nil
        )
    }

    /// A file Overview may send to Jev: inside the project directory, symlinks
    /// resolved, and not excluded by the project's rules or default skips.
    static func allowsOverviewScoring(
        _ file: URL, root: URL, rules: ProjectPathRules, appliesDefaults: Bool
    ) -> Bool {
        guard let path = projectRelativePath(
            for: file.resolvingSymlinksInPath().standardizedFileURL,
            under: root.resolvingSymlinksInPath().standardizedFileURL
        ), !path.isEmpty
        else { return false }
        return !rules.verdict(for: path, isDirectory: false, appliesDefaults: appliesDefaults).isExcluded
    }

    private func projectPath(for file: URL) -> String? {
        guard let root = model.fileTree?.root else { return nil }
        return Self.projectRelativePath(for: file, under: root)
    }

    @discardableResult
    private func openPreviewLink(_ url: URL, fragment: String? = nil) -> Bool {
        let file = url.standardizedFileURL
        guard let path = model.fileTree?.selectionPath(for: file),
              let node = path.last,
              !node.isDirectory
        else { return false }
        readerController.pendingPreviewAnchor = fragment.map { (file, $0) }
        navigate(to: file)
        return true
    }

    private func readerSource(
        for file: URL?
    ) -> DocumentLoader.ContentSource? {
        // A borrowed dependency (workspace `node_modules`, venv) lies under
        // the project root but is no snapshot file: read it from disk, or
        // for a remote project on its host.
        guard let file else { return nil }
        guard projectPath(for: file) != nil, !model.isDependencyFile(file) else { return model.dependencySource }
        return model.documentSource
    }
}

@MainActor
final class ThemeSelectionRowView: NSTableRowView {
    var selectionColor: NSColor = .selectedContentBackgroundColor {
        didSet { needsDisplay = true }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        selectionColor.setFill()
        bounds.fill()
    }
}

extension MainWindowController: ProjectSymbolsPanelHost {
    /// The search results' path: preview in a tab and flash the name; the
    /// Context follows as it does for a search hit.
    func openProjectSymbol(path: String, nameRange: ByteRange, contentID: ContentID, focusReader: Bool) {
        guard let root = model.fileTree?.root else { return }
        let file = root.appendingPathComponent(path)
        if model.selectedFile?.standardizedFileURL != file.standardizedFileURL
            || model.selectedByteOffset != nameRange.lowerBound {
            navigate(to: file, byteOffset: nameRange.lowerBound, cause: .search, expectedContentID: contentID,
                     browsing: !focusReader && Self.isListBrowsing(NSApp.currentEvent) ? .symbols : nil)
        }
        readerController.revealProjectSearchMatch(nameRange, expectedContentID: contentID)
        // B4.1: programmatic opens report no caret move, and a file not yet
        // shown loads asynchronously, so hand the declaration name to the
        // Context directly, as a reader click does, and remember it for "locate".
        lastLensCaret = (nameRange.lowerBound, readerController)
        if model.contextWindow.tracking == .symbol {
            caretFollowTask?.cancel()
            model.contextWindow.tokenClicked(file: path, offset: nameRange.lowerBound)
        } else if readerController.displayedContentID == contentID {
            // The enclosing mode needs the shown document. A file still
            // loading is followed when its reveal reports the caret
            // (handleReaderCaretReport).
            handleReaderCaret(offset: nameRange.lowerBound, from: readerController)
        }
        if focusReader { returnFocusToReader() }
    }

    func openProjectSymbolToSide(path: String, offset: UInt32) {
        guard let root = model.fileTree?.root else { return }
        openReference(root.appendingPathComponent(path), byteOffset: offset)
    }

    func showProjectSymbolRelations(path: String, offset: UInt32, direction: RelationTreeModel.Direction) {
        setPanelVisible(.relations, true)
        Task { [weak self] in
            guard let self,
                  let candidate = await model.contextWindow.resolvedCandidate(file: path, offset: offset),
                  let symbol = candidate.symbol
            else { return }
            showRelations(target: .engine(symbol), direction: direction)
        }
    }

    func toggleProjectSymbolHighlight(name: String) { toggleHighlight(name: name) }

    func revealProjectSymbolFile(path: String) {
        guard let root = model.fileTree?.root else { return }
        setPanelVisible(.files, true)
        _ = selectFileInSidebar(root.appendingPathComponent(path))
    }

    func currentSymbolLocation() -> (path: String, offset: UInt32)? {
        if let candidate = model.contextWindow.displayedCandidate {
            return (candidate.path, candidate.targetByteOffset)
        }
        guard let caret = lastLensCaret, let file = paneFile(for: caret.reader),
              let path = projectPath(for: file) else { return nil }
        return (path, caret.offset)
    }

    func returnFocusToReader() {
        model.endBrowsing()
        readerController.focusText()
    }
}
