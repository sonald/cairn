import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightEngine
import CodeInsightReaderCore
import CodeInsightReaderUI
import Observation
import PDFKit
import WebKit


/// Reader click gesture dispatch through the key binding table (K0a) instead
/// of hardcoded modifier checks. Empty modifiers are the plain click;
/// combinations no gesture is bound to do nothing (pre-table behavior for
/// e.g. ⌃+click).
enum ReaderClickGesture {
    enum Action: Equatable {
        case plain
        case definition
        case typeDefinition
        case symbolDoc
    }

    static func action(
        for modifiers: NSEvent.ModifierFlags,
        table: KeyBindingTable
    ) -> Action? {
        if modifiers.isEmpty { return .plain }
        let chordModifiers = Set<KeyChord.Modifier>(modifiers)
        let bound = table.commands(boundTo: .click(chordModifiers))
        switch bound.first {
        case .readerGestureDefinition: return .definition
        case .readerGestureTypeDefinition: return .typeDefinition
        case .readerGestureSymbolDoc: return .symbolDoc
        default: return nil
        }
    }
}

@MainActor
private final class TabStripView: NSView {
    private weak var model: TabStripModel?
    private var onActivate: ((Int) -> Void)?
    private var onClose: ((Int) -> Void)?
    var onOpenToSide: ((URL) -> Void)?
    private let scrollView = NSScrollView()
    private let tabs = NSStackView()
    private var displayedKeys: [String] = []
    private var displayedActiveIndex: Int?
    private var previousClipSize = NSSize.zero
    private var theme = ReaderTheme(settings: ReaderSettings())

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.tabGroup)
        setAccessibilityLabel(localized("main.open.files"))
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        tabs.orientation = .horizontal
        tabs.alignment = .centerY
        tabs.spacing = 1
        tabs.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tabs
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            tabs.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            tabs.heightAnchor.constraint(equalTo: heightAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ model: TabStripModel, onActivate: @escaping (Int) -> Void,
                   onClose: @escaping (Int) -> Void) {
        self.model = model
        self.onActivate = onActivate
        self.onClose = onClose
        refresh()
    }

    func apply(settings: ReaderSettings) {
        theme = ReaderTheme(settings: settings)
        displayedKeys = []
        refresh()
    }

    var activeTitle: String { model?.activeTab?.title ?? "" }

    override func layout() {
        super.layout()
        let size = scrollView.contentView.bounds.size
        guard size != previousClipSize else { return }
        previousClipSize = size
        revealActiveTab()
    }

    func refresh() {
        guard let model else { return }
        isHidden = model.tabs.isEmpty
        setAccessibilityValue(activeTitle)
        let keys = model.tabs.map {
            ($0.fileURL?.path ?? "") + "\n" + $0.title + "\n" + String($0.isPreview)
        }
        guard keys != displayedKeys || model.activeIndex != displayedActiveIndex else { return }
        displayedKeys = keys
        displayedActiveIndex = model.activeIndex
        for tab in tabs.arrangedSubviews {
            tabs.removeArrangedSubview(tab)
            tab.removeFromSuperview()
        }
        for (index, tab) in model.tabs.enumerated() {
            let active = index == model.activeIndex
            var title = tab.title
            if model.tabs.filter({ $0.title == title }).count > 1, let file = tab.fileURL {
                let peers = model.tabs.compactMap { $0.title == tab.title ? $0.fileURL : nil }
                let components = file.pathComponents
                for length in 2...components.count {
                    let suffix = components.suffix(length).joined(separator: "/")
                    if peers.filter({ $0.pathComponents.suffix(length).joined(separator: "/") == suffix }).count == 1 {
                        title = suffix
                        break
                    }
                }
            }
            let button = NSButton(title: title, target: self, action: #selector(activate(_:)))
            button.tag = index
            button.isBordered = false
            button.font = .systemFont(ofSize: 12, weight: active ? .semibold : .regular)
            if tab.isPreview, let font = button.font {
                button.font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
            }
            button.alignment = .left
            button.lineBreakMode = .byTruncatingMiddle
            button.contentTintColor = active ? theme.foregroundColor : theme.chromeSecondaryColor
            button.toolTip = tab.fileURL?.path ?? tab.title
            button.setAccessibilityRole(.radioButton)
            button.setAccessibilityValue(active ? 1 : 0)
            button.setAccessibilityLabel(localizedFormat("main.tab.title", title, tab.isPreview ? localized("main.preview.suffix") : ""))
            let help = (tab.fileURL?.path ?? tab.title)
                + (tab.isPreview ? localized("main.preview.tip") : "")
            button.setAccessibilityHelp(help)
            let menu = NSMenu(title: title)
            menu.autoenablesItems = false
            let keepOpen = NSMenuItem(title: localized("main.keep.open"), action: #selector(keepTabOpen(_:)), keyEquivalent: "")
            keepOpen.target = self
            keepOpen.tag = index
            keepOpen.isEnabled = tab.isPreview
            menu.addItem(keepOpen)
            let toSide = NSMenuItem(title: localized("main.open.to.side"), action: #selector(openTabToSide(_:)), keyEquivalent: "")
            toSide.target = self
            toSide.tag = index
            toSide.isEnabled = tab.fileURL != nil && onOpenToSide != nil
            menu.addItem(toSide)
            button.menu = menu
            let close = NSButton(title: "", target: self, action: #selector(closeTab(_:)))
            close.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
            close.tag = index
            close.isBordered = false
            close.controlSize = .small
            close.contentTintColor = theme.chromeSecondaryColor
            close.setAccessibilityLabel(localizedFormat("main.close.tab", title))
            close.toolTip = localizedFormat("main.close.tab", tab.title)
            let row = NSStackView(views: [button, close])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 4)
            row.wantsLayer = true
            row.layer?.backgroundColor = (active ? theme.backgroundColor : theme.chromeHeaderColor).cgColor
            row.menu = menu
            let width = min(220, max(110, button.intrinsicContentSize.width + 42))
            tabs.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalToConstant: width),
                row.heightAnchor.constraint(equalTo: heightAnchor),
                close.widthAnchor.constraint(equalToConstant: 22),
                close.heightAnchor.constraint(equalToConstant: 22),
            ])
        }
        layoutSubtreeIfNeeded()
        revealActiveTab()
    }

    private func revealActiveTab() {
        if let active = model?.activeIndex, tabs.arrangedSubviews.indices.contains(active) {
            tabs.scrollToVisible(tabs.arrangedSubviews[active].frame)
        }
    }

    @objc private func activate(_ sender: NSButton) { onActivate?(sender.tag) }
    @objc private func closeTab(_ sender: NSButton) { onClose?(sender.tag) }
    @objc private func keepTabOpen(_ sender: NSMenuItem) {
        model?.keepOpen(sender.tag)
        refresh()
    }

    @objc private func openTabToSide(_ sender: NSMenuItem) {
        guard let tabs = model?.tabs, tabs.indices.contains(sender.tag),
              let file = tabs[sender.tag].fileURL else { return }
        onOpenToSide?(file)
    }
}

@MainActor
private final class ReadingHeightControl: NSSegmentedControl {
    private let segmentWidths: [CGFloat] = [48, 76, 72]

    init() {
        super.init(frame: .zero)
        segmentCount = ReadingHeightLevel.allCases.count
        trackingMode = .selectOne
        segmentStyle = .texturedRounded
        controlSize = .small
        font = .systemFont(ofSize: 11)
        for level in ReadingHeightLevel.allCases {
            setLabel(level.title, forSegment: level.rawValue)
        }
        selectedSegment = ReadingHeightLevel.full.rawValue
        for (index, width) in segmentWidths.enumerated() {
            setWidth(width, forSegment: index)
        }
        setAccessibilityLabel(localized("main.reading.height"))
        toolTip = localized("main.reading.height.0.1.2")
        setToolTip(
            localized("main.height.full.help"),
            forSegment: ReadingHeightLevel.full.rawValue
        )
        setToolTip(
            localized("main.structure.folds.function.bodies.and.keeps.signatures.visible"),
            forSegment: ReadingHeightLevel.structure.rawValue
        )
        setToolTip(
            localized("main.height.overview.help"),
            forSegment: ReadingHeightLevel.overview.rawValue
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var level: ReadingHeightLevel {
        ReadingHeightLevel(rawValue: selectedSegment) ?? .full
    }

    func set(level: ReadingHeightLevel) {
        selectedSegment = level.rawValue
        needsDisplay = true
    }

    func apply(settings: ReaderSettings) {
        needsDisplay = true
    }

}

/// Intercepts the native autoresize before TextKit discards the old line geometry.
@MainActor
private final class PlainTextPreviewView: NSTextView {
    private(set) var backgroundDrawCount = 0
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        backgroundDrawCount += 1
    }

    var onWidthChange: ((CGFloat) -> Void)?
    var isReflowing = false

    override func setFrameSize(_ newSize: NSSize) {
        if !isReflowing, newSize.width != frame.width, let onWidthChange {
            onWidthChange(newSize.width)
        } else {
            super.setFrameSize(newSize)
        }
    }
}

/// An identifier under the pointer in one reader, with the document it was
/// read from.
struct ReaderHoverRequest {
    let file: URL
    let document: ReaderDocument
    let target: ReaderHoverTarget
}

@MainActor
final class ReaderViewController: NSViewController, NSSearchFieldDelegate,
    NSTextViewDelegate, WKNavigationDelegate, NSPopoverDelegate
{
    var onTokenClick: ((UInt32, Bool) -> Void)?
    /// ⌘⇧+click: jump to the type definition of the binding under the click.
    var onTypeDefinitionClick: ((UInt32) -> Void)?
    /// R4: USER caret movement (mouse selection, arrow keys) drives the lens;
    /// programmatic navigation/restores do not (the owner debounces).
    var onCaretFollow: ((UInt32) -> Void)?
    /// The user clicked or moved the caret in the Overview skeleton. Skeleton
    /// offsets are not source offsets, so it carries the source offsets the
    /// caret stands for: the identifier under it, and the start of its row's code.
    var onSkeletonCaret: ((_ symbol: UInt32?, _ line: UInt32?, _ click: Bool) -> Void)?
    /// The identifier under the pointer, or `nil` over anything else.
    var onHover: ((ReaderHoverRequest?) -> Void)?
    /// ⌥-click: show documentation now.
    var onHoverRequest: ((ReaderHoverRequest) -> Void)?
    var onHoverDismiss: (() -> Void)?
    var onHoverEscape: (() -> Bool)?
    var onShowRelation: ((UInt32, RelationTreeModel.Direction) -> Void)?
    var onOutlineChange: (([OutlineFacet]) -> Void)?
    var onReadingPositionChange: ((UInt32) -> Void)?
    var onOutlineFollowPositionChange: ((UInt32) -> Void)?
    var onLiveScroll: (() -> Void)?
    /// A short notice for the window's transient status line.
    var onNotice: ((String) -> Void)?
    var onSelectionChange: ((UInt32) -> Void)?
    var onOpenScope: ((UInt32) -> Void)?
    var onRevealPath: ((URL) -> Void)?
    /// Context menu "Open in Dash": the identifier under the click, its byte offset and document.
    var onOpenInDash: ((String, UInt32, ReaderDocument) -> Void)?
    /// Context menu "Show in Documentation Panel", with the same arguments.
    var onShowInDocsPanel: ((String, UInt32, ReaderDocument) -> Void)?
    /// "Ask AI" from the gutter marker or the context menu.
    var onAskAI: (() -> Void)?
    var projectRoot: URL?
    var onDocumentChange: ((URL, ReaderDocument?) -> Void)?
    /// A project file to open from a preview link, with the heading
    /// fragment to scroll to once it shows.
    var onOpenPreviewLink: ((URL, String?) -> Void)?
    /// Heading to scroll to once `file`'s Markdown preview shows; opening
    /// a file is asynchronous.
    var pendingPreviewAnchor: (file: URL, fragment: String)?
    var onReadingSetScrollChange: ((Double) -> Void)?
    var onCopyPathLine: ((URL, UInt32) -> Void)?
    var onRevealInFinder: ((URL) -> Void)?
    var onEditReadingSet: ((Int, Int?) -> Void)?
    var onTraceHistory: ((Int, String) -> Void)?
    private var historyHover: ArchaeologyHover?
    private var showsHistoryClock = true
    var archaeologySurface: NSView { readerArea }
    var archaeologyScroll: NSScrollView? { scrollView }
    private var archaeologyBottom: NSLayoutConstraint?
    private var archaeologyRight: NSLayoutConstraint?
    func archaeologyInsets(right: CGFloat, bottom: CGFloat) {
        archaeologyRight?.constant = -right
        archaeologyBottom?.constant = -bottom
    }

    func archaeologyLine(atWindowPoint point: NSPoint) -> Int? {
        let local = readerArea.convert(point, from: nil)
        guard readerArea.visibleRect.contains(local), historyLine != nil else { return nil }
        return textView.visibleSourceRows(in: readerArea).first { $0.rect.contains(local) }?.line
    }

    func archaeologyReveal(_ line: Int) {
        if archaeologyLineRect(line) == nil { textView.scrollSourceLineToVisible(line) }
    }

    func archaeologyLineRect(_ line: Int) -> NSRect? {
        textView.visibleSourceRows(in: readerArea).first { $0.line == line }?.rect
    }
    var canTraceHistory: (() -> Bool)?
    var historyLine: Int? {
        guard !isShowingSkeleton, previewView == nil, displayedDocument != nil else { return nil }
        return textView.selectedLineNumber
    }

    /// What is on screen, for a question that names no code. A preview or an
    /// Overview has no source lines to give.
    var readingPosition: (file: URL, visible: ClosedRange<Int>?, caret: Int?)? {
        guard let file = displayedFile else { return nil }
        guard let caret = historyLine else { return (file, nil, nil) }
        let lines = textView.visibleSourceRows(in: readerArea).map(\.line)
        guard let first = lines.min(), let last = lines.max() else { return (file, nil, caret) }
        return (file, first...last, caret)
    }

    var onCollectSource: ((URL, ReaderDocument, Int, Int) -> Void)?
    var onOpenReadingSetExcerpt: ((Int) -> Void)?
    var onExpandReadingSetExcerpt: ((Int) -> Void)?
    var onViewReadingSetEvidence: ((Int) -> Void)?
    var onChooseCompareVersion: (() -> Void)?
    var onCloseComparison: (() -> Void)?
    /// Tab menu “Open to the Side”.
    var onOpenToSide: ((URL) -> Void)? {
        get { tabStripView.onOpenToSide }
        set { tabStripView.onOpenToSide = newValue }
    }
    /// Split reference mode: the compare controls give way to the file path.
    private(set) var isReferenceMode = false
    private let referenceTitleLabel = NSTextField(labelWithString: "")
    private let compareCloseButton = NSButton()
    private var summaryHeightConstraint: NSLayoutConstraint?
    private let focusBar = NSView()
    var onPreviousDiffHunk: (() -> Void)?
    var onNextDiffHunk: (() -> Void)?
    weak var comparison: CompareModel?
    private var candidatePopover: NSPopover?
    private var candidateSearch: Task<Void, Never>?
    var onFunctionChange: ((DiffCore.FunctionChange) -> Void)?
    private let label = NSTextField(labelWithString: "")
    private let textView: ReaderTextView
    private let readingSetView = ReadingSetView()
    private let previewArea = NSView()
    private let loader = DocumentLoader()
    private let showsCompareControls: Bool
    private let compareVersionButton = NSButton()
    private let previousHunkButton = NSButton()
    private let nextHunkButton = NSButton()
    private let functionSummaryStack = NSStackView()
    private var displayedFunctionChanges: [DiffCore.FunctionChange] = []
    private var functionSummaryStatus: String?
    private let readerArea = NSView()
    private let tabStripView = TabStripView()
    private let readerHeader = NSView()
    private let readerHeaderDivider = NSView()
    private let pathControl = NSPathControl()
    /// A historical snapshot says so beside the path: the past is read-only.
    private lazy var snapshotBadge = CairnBadgeView(
        style: .commit,
        text: localized("main.snapshot.readonly"),
        theme: readerTheme
    )
    /// The open file is outside the index because of the project's own rules.
    private lazy var exclusionBadge = CairnBadgeView(
        style: .limited,
        text: localized("main.rules.fileExcluded"),
        theme: readerTheme
    )
    private lazy var pathRow: NSStackView = {
        let row = NSStackView(views: [pathControl, snapshotBadge, exclusionBadge])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 10)
        // Paint the chrome itself instead of letting the window background
        // show through: offscreen captures have no window background.
        row.wantsLayer = true
        snapshotBadge.isHidden = true
        snapshotBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        snapshotBadge.setContentHuggingPriority(.required, for: .horizontal)
        exclusionBadge.isHidden = true
        exclusionBadge.toolTip = localized("main.rules.fileExcluded.help")
        exclusionBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        exclusionBadge.setContentHuggingPriority(.required, for: .horizontal)
        return row
    }()
    private let scopeHeader = NSView()
    private let scopeHeaderContent = NSStackView()
    private let scopeHeaderDivider = NSView()
    private let fileNameLabel = NSTextField(labelWithString: "")
    private let readingHeightControl = ReadingHeightControl()
    private let findBar = NSView()
    private let findBarDivider = NSView()
    private let findField = NSSearchField()
    private let findCaseButton = NSButton()
    private let findWordButton = NSButton()
    private let findPreviousButton = NSButton()
    private let findNextButton = NSButton()
    private let findStatusLabel = NSTextField(labelWithString: "")
    private let findCloseButton = NSButton()
    private weak var scrollView: NSScrollView?
    private var overviewRulerWidth: NSLayoutConstraint?
    private var showsOverviewRuler = true
    private(set) var displayedFile: URL?
    var remoteGeneration: UInt64? {
        didSet {
            if oldValue != remoteGeneration { cancelRemoteRead() }
        }
    }
    private var remoteRead: (file: URL, snapshot: SnapshotID?, mode: LanguageMode?, task: Task<Void, Never>)?
    private var afterRemoteRead: ((Bool) -> Void)?
    private var loadedRemoteGeneration: UInt64?

    private func cancelRemoteRead() {
        remoteRead?.task.cancel()
        remoteRead = nil
        afterRemoteRead = nil
    }

    private var displayedSnapshotID: SnapshotID?
    private var displayedLanguageMode: LanguageMode?
    private var displayedDocument: ReaderDocument? { didSet { historyHover?.dismiss() } }

    /// P3.2: caret-follow reads the currently displayed document.
    var caretDocument: ReaderDocument? { displayedDocument }

    var hasFocusedText: Bool {
        view.window?.firstResponder === textView.view
    }

    /// The identifier at the caret or the start of the selection.
    func hoverRequestAtSelection() -> ReaderHoverRequest? {
        guard !isShowingSkeleton else { return nil }
        return hoverRequest(textView.hoverTargetAtSelection())
    }

    private func hoverRequest(_ target: ReaderHoverTarget?) -> ReaderHoverRequest? {
        guard let target, let file = displayedFile, let document = displayedDocument,
              previewView == nil
        else { return nil }
        return ReaderHoverRequest(file: file, document: document, target: target)
    }

    private var displayedReadingSetKey: String?
    private var previewView: NSView?
    private var previewKind: String?
    private enum TextPreviewKind { case plainText, markdown }
    private var textPreviewKind: TextPreviewKind?
    /// Rebuilds the text preview's attributes for a new theme; the string
    /// itself never changes, so selection and scroll survive a restyle.
    private var previewRestyle: ((ReaderTheme) -> NSAttributedString?)?
    private var previewWrapLines = ReaderSettings().wrapLines
    /// Code-like previews: a reader of their own that folds like source.
    private var previewReader: ReaderTextView?
    private var previewSettings = ReaderSettings()
    /// Overview of a Rust, Python or TypeScript file: the skeleton in a reader of its
    /// own, laid over the source reader, which stays the current document.
    private var skeletonReader: ReaderTextView?
    private let skeletonScrollView: NSScrollView = {
        let scrollView = NSScrollView()
        scrollView.isHidden = true
        return scrollView
    }()
    /// What the skeleton reader shows, and the source content it came from.
    private var shownSkeleton: (source: ContentID, overview: SkeletonOverview)?
    /// The most recently used skeletons, last most recent.
    private var skeletonCache: [SkeletonEntry] = []
    private var skeletonTask: (source: SkeletonSource, scored: Bool, task: Task<Void, Never>)?
    /// Jev scoring for Overview; set only on a window's primary reader.
    /// Without it Overview never goes online.
    var overviewScoring: OverviewScoring?
    /// `run` tells a request from an earlier one for the same content.
    private var scoringTask: (source: SkeletonSource, run: Int, task: Task<Void, Never>)?
    private var scoringRuns = 0
    /// The key revision last seen, whether a key was saved then, and the
    /// content not to send again until the key changes (failed or too large).
    private var scoringKey: (revision: Int, configured: Bool)?
    private var scoringSkipped: Set<SkeletonSource> = []
    /// "Refining the overview…", in the skeleton's top trailing corner.
    private let scoringIndicator = NSStackView()
    /// Says in the same corner what made the shown skeleton; hovering gives the details.
    private let skeletonSourceIcon = NSImageView()
    /// The service that scored the shown skeleton; nil when the rules alone made it.
    private var shownSkeletonScorer: SkeletonQuestions.Service?
    /// Where to land once a pending skeleton arrives.
    private var pendingSkeletonLanding: (line: Int, marks: Bool)?
    /// Shown over the overlay while a large file's skeleton distils.
    private let skeletonPendingLabel = NSTextField(labelWithString: localized("main.overview.distilling"))
    /// The skeleton line a context menu was opened on.
    private var skeletonMenuLine: Int?
    /// Where the source reader was when Overview was entered, and the
    /// skeleton's top source line it landed on: leaving without scrolling
    /// the skeleton goes back there exactly.
    private var skeletonReturn: (contentID: ContentID, anchor: ViewportAnchor, top: Int?)?
    private let previewDerivedDataStore: ReaderDerivedDataStore
    private var previewUnwrappedX: CGFloat = 0
    private var previewRenderedText: String?
    private var previewLinkCount = 0
    private var previewAccessibilityLabel: String?
    private var previewHTMLJavaScriptEnabled: Bool?
    private var previewHTMLDataStorePersistent: Bool?
    private var previewHTMLContentSecurityPolicy: String?
    private var previewPDFPageCount: Int?
    private var previewImageSize: NSSize?
    private var previewHTMLSource: String?
    private var previewHTMLBaseURL: URL?
    /// The bytes the preview shows, so a same-content redisplay keeps it.
    private var previewContentID: ContentID?
    private var previewHTMLFinished = false
    private var previewHTMLLoadError: String?
    private var htmlInitialNavigationAllowed = false
    private var loadGeneration: UInt64 = 0
    private var isClosing = false
    private var syntaxLoadPending = false
    /// Large-file syntax work; cancelled whenever the displayed load changes.
    /// Publication is still fenced by `loadGeneration`.
    private var syntaxTask: Task<Void, Never>?
    private var pendingFocusNavigationOffset: UInt32?
    private var findTask: Task<Void, Never>?
    private var findWorker: Task<[ByteRange], Error>?
    private var findRequestID: UInt64 = 0
    private var savedSymbolOccurrenceByteOffset: UInt32?
    private var findWrapped = false
    private var findScanDelayForTesting = Duration.zero
    private(set) var findCancelledWorkerCountForTesting = 0
    private var contextMenuOffset: UInt32?

    @objc private func jumpToTypeDefinitionFromMenu(_ sender: Any?) {
        guard let offset = contextMenuOffset else { return }
        onTypeDefinitionClick?(offset)
    }
    private var readingPositionTask: Task<Void, Never>?
    private var emptyStateView: EmptyStateView?
    private var readerTheme = ReaderTheme(settings: ReaderSettings())
    private var scopeHeaderByteOffset: UInt32?
    nonisolated(unsafe) private var liveScrollObserver: NSObjectProtocol?
    nonisolated(unsafe) private var remoteImageObserver: NSObjectProtocol?

    init(showsCompareControls: Bool = false, derivedDataStore: ReaderDerivedDataStore = ReaderDerivedDataStore()) {
        textView = ReaderTextView(derivedDataStore: derivedDataStore)
        previewDerivedDataStore = derivedDataStore
        self.showsCompareControls = showsCompareControls
        super.init(nibName: nil, bundle: nil)
        findBar.isHidden = true
        textView.onIdentifierPreparationChanged = { [weak self] state in
            let notice = readerIdentifierPreparationNotice(state)
            self?.textView.view.setAccessibilityHelp(notice)
            self?.textView.view.toolTip = notice
            self?.onIdentifierPreparationChanged?()
        }
    }

    var onIdentifierPreparationChanged: (() -> Void)?
    var identifierPreparationNotice: String? {
        readerIdentifierPreparationNotice(textView.identifierPreparationState)
    }

    /// Context menu: toggle a name's highlight, or give it a chosen color slot.
    var onToggleHighlightName: ((String) -> Void)?
    var onAssignHighlightColor: ((String, UInt8) -> Void)?

    func setHighlightedNames(_ names: [String: UInt8]) {
        textView.setHighlightedNames(names)
    }

    var identifierAtCaret: String? { isShowingSkeleton ? nil : textView.identifierAtCaret }

    func occurrenceCount(ofName name: String) -> Int? {
        textView.occurrenceCount(ofName: name)
    }

    @discardableResult
    func revealOccurrence(ofName name: String, backwards: Bool) -> Bool {
        !isShowingSkeleton && textView.revealOccurrence(ofName: name, backwards: backwards)
    }

    @discardableResult
    func jumpToMatchingBracket() -> Bool { !isShowingSkeleton && textView.jumpToMatchingBracket() }

    @discardableResult
    func selectInsideBrackets() -> Bool { !isShowingSkeleton && textView.selectInsideBrackets() }

    @objc private func toggleHighlightFromMenu(_ sender: Any?) {
        guard let offset = contextMenuOffset, let name = textView.identifier(atByteOffset: offset) else { return }
        onToggleHighlightName?(name)
    }

    @objc private func assignHighlightColorFromMenu(_ sender: NSMenuItem) {
        guard let offset = contextMenuOffset, let name = textView.identifier(atByteOffset: offset),
              let slot = UInt8(exactly: sender.tag) else { return }
        onAssignHighlightColor?(name, slot)
    }

    private func cancelSyntaxLoad() {
        syntaxLoadPending = false
        syntaxTask?.cancel()
        syntaxTask = nil
    }

    /// Terminal window teardown, not a temporary pause. Preserve text for the final checkpoint.
    func cancelDerivedDataSubscription() {
        isClosing = true
        cancelRemoteRead()
        loadGeneration &+= 1
        cancelSyntaxLoad()
        pendingFocusNavigationOffset = nil
        readingPositionTask?.cancel()
        readingPositionTask = nil
        textView.stopPendingReaderWork()
        readingSetView.stopPendingLayout()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        findTask?.cancel()
        findWorker?.cancel()
        if let liveScrollObserver {
            NotificationCenter.default.removeObserver(liveScrollObserver)
        }
        if let remoteImageObserver {
            NotificationCenter.default.removeObserver(remoteImageObserver)
        }
    }

    override func loadView() {
        let scrollView = NSScrollView()
        self.scrollView = scrollView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.documentView = textView.view
        textView.view.frame = scrollView.contentView.bounds
        textView.configureGutter(in: scrollView, lineNumbers: true)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        liveScrollObserver = NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification,
            object: scrollView,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.textView.didLiveScrollWhileFocused()
                self?.onLiveScroll?()
            }
        }
        // Remote images in a Markdown preview arrive after it renders; the placeholders keep the text, so restyle.
        remoteImageObserver = NotificationCenter.default.addObserver(
            forName: RemotePreviewImages.didLoad,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.previewReader == nil,
                      let textView = (self.previewView as? NSScrollView)?.documentView as? MarkdownPreviewTextView
                else { return }
                _ = self.restylePreviewText(textView)
            }
        }

        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        readerArea.addSubview(scrollView)
        let overviewRuler = textView.overviewRuler
        overviewRuler.translatesAutoresizingMaskIntoConstraints = false
        readerArea.addSubview(overviewRuler)
        if !showsCompareControls { installSkeletonReader() }
        let overviewRulerWidth = overviewRuler.widthAnchor.constraint(equalToConstant: ReaderTextView.overviewRulerWidth)
        self.overviewRulerWidth = overviewRulerWidth
        readerArea.addSubview(readingSetView)
        readerArea.addSubview(previewArea)
        readerArea.addSubview(label)
        previewArea.translatesAutoresizingMaskIntoConstraints = false
        previewArea.wantsLayer = true
        let bottom = scrollView.bottomAnchor.constraint(equalTo: readerArea.bottomAnchor)
        let trailing = scrollView.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor)
        archaeologyBottom = bottom
        archaeologyRight = trailing
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: readerArea.leadingAnchor),
            // The ruler floats over the scroller's edge so its marks never reflow text.
            trailing,
            scrollView.topAnchor.constraint(equalTo: readerArea.topAnchor),
            bottom,
            overviewRuler.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor),
            overviewRuler.topAnchor.constraint(equalTo: readerArea.topAnchor),
            overviewRuler.bottomAnchor.constraint(equalTo: readerArea.bottomAnchor),
            overviewRulerWidth,
            readingSetView.leadingAnchor.constraint(equalTo: readerArea.leadingAnchor),
            readingSetView.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor),
            readingSetView.topAnchor.constraint(equalTo: readerArea.topAnchor),
            readingSetView.bottomAnchor.constraint(equalTo: readerArea.bottomAnchor),
            previewArea.leadingAnchor.constraint(equalTo: readerArea.leadingAnchor),
            previewArea.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor),
            previewArea.topAnchor.constraint(equalTo: readerArea.topAnchor),
            previewArea.bottomAnchor.constraint(equalTo: readerArea.bottomAnchor),
            label.centerXAnchor.constraint(equalTo: readerArea.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: readerArea.centerYAnchor),
        ])
        readingSetView.isHidden = true
        previewArea.isHidden = true
        readingSetView.onEdit = { [weak self] in self?.onEditReadingSet?($0, $1) }
        readingSetView.onOpen = { [weak self] in
            self?.onOpenReadingSetExcerpt?($0)
        }
        readingSetView.onExpand = { [weak self] in
            self?.onExpandReadingSetExcerpt?($0)
        }
        readingSetView.onViewEvidence = { [weak self] in
            self?.onViewReadingSetEvidence?($0)
        }
        readingSetView.onScroll = { [weak self] offset in
            self?.onReadingSetScrollChange?(offset)
        }
        if showsCompareControls {
            view = compareContainer(readerView: readerArea)
        } else {
            tabStripView.isHidden = true
            configureReaderHeader()
            pathControl.pathStyle = .standard
            pathControl.controlSize = .small
            pathControl.isEditable = false
            pathControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            pathControl.target = self
            pathControl.action = #selector(revealBreadcrumb(_:))
            pathControl.setAccessibilityLabel(localized("main.file.path"))
            pathControl.isHidden = true
            configureScopeHeader()
            configureFindBar()
            pathRow.isHidden = true
            let stack = NSStackView(views: [
                readerHeader,
                findBar,
                pathRow,
                readerArea,
            ])
            stack.orientation = .vertical
            stack.alignment = .width
            stack.distribution = .fill
            stack.spacing = 0
            NSLayoutConstraint.activate([
                readerArea.widthAnchor.constraint(equalTo: stack.widthAnchor),
                readerHeader.heightAnchor.constraint(equalToConstant: 32),
                findBar.heightAnchor.constraint(equalToConstant: 31),
                pathRow.heightAnchor.constraint(equalToConstant: 24),
                pathRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            ])
            view = stack
        }
        let hover = ArchaeologyHover(frame: readerArea.bounds)
        hover.autoresizingMask = [.width, .height]
        hover.context = { [weak self] in
            // The question icon takes the same place at the left edge.
            guard let self, showsHistoryClock, !textView.showsAskMarker,
                  canTraceHistory?() == true, let displayedDocument, let displayedFile else { return nil }
            return (displayedDocument, displayedFile.lastPathComponent, textView.visibleSourceRows(in: readerArea))
        }
        hover.choose = { [weak self] line, scope in self?.onTraceHistory?(line, scope) }
        readerArea.addSubview(hover)
        historyHover = hover
        textView.onAskMarkerShow = { [weak hover] in hover?.dismiss() }
        NotificationCenter.default.addObserver(hover, selector: #selector(ArchaeologyHover.viewportChanged(_:)),
                                               name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        focusBar.wantsLayer = true
        focusBar.isHidden = true
        focusBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(focusBar)
        NSLayoutConstraint.activate([
            focusBar.topAnchor.constraint(equalTo: view.topAnchor),
            focusBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            focusBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            focusBar.heightAnchor.constraint(equalToConstant: 2),
        ])
        textView.onClick = { [weak self] characterIndex, modifiers in
            guard let self,
                  let offset = self.textView.byteOffset(
                    forCharacterIndex: characterIndex
                  )
            else { return }
            self.onSelectionChange?(offset)
            let meaningful = modifiers.intersection([.command, .option, .control, .shift])
            // The symbol-documentation gesture keeps hover alive; anything
            // else dismisses it (same condition as the pre-table dispatch).
            let table = appKeyBindingTable()
            if meaningful != table.symbolDocClickFlags { self.onHoverDismiss?() }
            switch ReaderClickGesture.action(for: meaningful, table: table) {
            case .plain:
                self.onTokenClick?(offset, false)
            case .definition:
                self.onTokenClick?(offset, true)
            case .typeDefinition:
                self.onTypeDefinitionClick?(offset)
            case .symbolDoc:
                if let request = self.hoverRequest(self.textView.hoverTarget(atByteOffset: offset)) {
                    self.onHoverRequest?(request)
                }
            case nil:
                break
            }
        }
        textView.onHover = { [weak self] target in
            guard let self else { return }
            self.onHover?(self.hoverRequest(target))
        }
        textView.onHoverDismiss = { [weak self] in self?.onHoverDismiss?() }
        textView.onHoverEscape = { [weak self] in self?.onHoverEscape?() ?? false }
        textView.onViewportChange = { [weak self] in
            self?.scheduleReadingPositionChange()
        }
        textView.onCaretChange = { [weak self] byteOffset in
            self?.renderScopeHeader(at: byteOffset)
            self?.onSelectionChange?(byteOffset)
        }
        textView.onUserCaretChange = { [weak self] byteOffset in
            self?.onCaretFollow?(byteOffset)
        }
        textView.onBlockEndAnnotationActivate = { [weak self] byteOffset in
            guard let self else { return }
            if let onOpenScope { onOpenScope(byteOffset) } else { textView.reveal(byteOffset: byteOffset) }
        }

        let relationMenu = NSMenu(title: localized("main.relations"))
        relationMenu.autoenablesItems = false
        relationMenu.addItem(NSMenuItem(
            title: localized("main.type.definition"),
            action: #selector(jumpToTypeDefinitionFromMenu(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(.separator())
        relationMenu.addItem(NSMenuItem(
            title: localized("main.show.callers"),
            action: #selector(showCallers(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(NSMenuItem(
            title: localized("main.show.calls"),
            action: #selector(showCalls(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(NSMenuItem(
            title: localized("main.show.implementations"),
            action: #selector(showImplementations(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(NSMenuItem(
            title: localized("main.show.references"),
            action: #selector(showReferences(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(.separator())
        relationMenu.addItem(NSMenuItem(
            title: localized("main.highlight.toggle"),
            action: #selector(toggleHighlightFromMenu(_:)),
            keyEquivalent: ""
        ))
        let colorItem = NSMenuItem(title: localized("main.highlight.color"), action: nil, keyEquivalent: "")
        let colorMenu = NSMenu(title: localized("main.highlight.color"))
        colorMenu.autoenablesItems = false
        for slot in 1...Int(ReaderTheme.highlightSlotCount) {
            let item = NSMenuItem(
                title: localizedFormat("main.highlight.color.slot", Int64(slot)),
                action: #selector(assignHighlightColorFromMenu(_:)),
                keyEquivalent: ""
            )
            item.tag = slot
            item.target = self
            colorMenu.addItem(item)
        }
        colorItem.submenu = colorMenu
        relationMenu.addItem(colorItem)
        relationMenu.addItem(.separator())
        relationMenu.addItem(NSMenuItem(
            title: localized("main.copy.path.line"),
            action: #selector(copyPathLine(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(NSMenuItem(
            title: localized("main.reveal.in.finder"),
            action: #selector(revealInFinder(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(.separator())
        relationMenu.addItem(NSMenuItem(
            title: localized("main.open.in.dash"),
            action: #selector(openInDash(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(NSMenuItem(
            title: localized("main.show.in.docs.panel"),
            action: #selector(showInDocsPanel(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(.separator())
        relationMenu.addItem(NSMenuItem(
            title: localized("app.menu.ask.ai"),
            action: #selector(askAIFromMenu(_:)),
            keyEquivalent: ""
        ))
        relationMenu.addItem(NSMenuItem(
            title: localized("app.menu.archaeology"),
            action: #selector(traceFromMenu(_:)), keyEquivalent: ""
        ))
        if onCollectSource != nil || !showsCompareControls {
            relationMenu.addItem(NSMenuItem(
                title: localized("readingSet.add"),
                action: #selector(collectSource(_:)), keyEquivalent: ""
            ))
        }
        for item in relationMenu.items { item.target = self }
        textView.view.menu = relationMenu
        // After the click ends, so the box, not the window, takes the keyboard.
        textView.onAskMarkerClick = { [weak self] in DispatchQueue.main.async { self?.onAskAI?() } }
        // Leaving focus from Overview comes back to the skeleton.
        textView.onFocusEscape = { [weak self] in self?.toggleFocusCurrentScope() ?? false }
        textView.onContextMenu = { [weak self] characterIndex in
            guard let self else { return }
            contextMenuOffset = displayedDocument == nil
                ? nil
                : textView.byteOffset(forCharacterIndex: characterIndex)
            let location = contextMenuLocation()
            let highlightName = contextMenuOffset.flatMap { textView.identifier(atByteOffset: $0) }
            for item in textView.view.menu?.items ?? [] where item.submenu != nil {
                for colorItem in item.submenu?.items ?? [] {
                    colorItem.image = highlightSwatch(slot: UInt8(colorItem.tag))
                }
            }
            for item in textView.view.menu?.items ?? [] where !item.isSeparatorItem {
                let dashItem = item.action == #selector(openInDash(_:)) || item.action == #selector(showInDocsPanel(_:))
                if dashItem {
                    item.isHidden = !DashIntegration.isInstalled
                }
                item.isEnabled = if item.action == #selector(toggleHighlightFromMenu(_:)) || item.submenu != nil
                    || dashItem {
                    highlightName != nil
                } else if item.action == #selector(traceFromMenu(_:)) {
                    location != nil && canTraceHistory?() == true
                } else if item.action == #selector(revealInFinder(_:)) {
                    location.map {
                        FileManager.default.fileExists(atPath: $0.file.path)
                    } ?? false
                } else {
                    location != nil
                }
            }
        }
    }

    private func configureReaderHeader() {
        readerHeader.wantsLayer = true
        readerHeader.translatesAutoresizingMaskIntoConstraints = false
        fileNameLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        fileNameLabel.cell?.lineBreakMode = .byTruncatingMiddle
        fileNameLabel.setContentCompressionResistancePriority(
            .defaultLow,
            for: .horizontal)
        fileNameLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tabStripView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        tabStripView.setContentCompressionResistancePriority(
            .defaultLow,
            for: .horizontal
        )
        readingHeightControl.target = self
        readingHeightControl.action = #selector(changeReadingHeight(_:))

        let row = NSStackView(views: [
            fileNameLabel,
            tabStripView,
            readingHeightControl,
        ])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.distribution = .fill
        row.translatesAutoresizingMaskIntoConstraints = false
        readerHeaderDivider.wantsLayer = true
        readerHeaderDivider.translatesAutoresizingMaskIntoConstraints = false
        readerHeader.addSubview(row)
        readerHeader.addSubview(readerHeaderDivider)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(
                equalTo: readerHeader.leadingAnchor,
                constant: 13),
            row.trailingAnchor.constraint(
                equalTo: readerHeader.trailingAnchor,
                constant: -13),
            row.centerYAnchor.constraint(
                equalTo: readerHeader.centerYAnchor,
                constant: -0.5),
            readingHeightControl.widthAnchor.constraint(equalToConstant: 196),
            readingHeightControl.heightAnchor.constraint(equalToConstant: 24),
            tabStripView.heightAnchor.constraint(equalToConstant: 30),
            readerHeaderDivider.leadingAnchor.constraint(
                equalTo: readerHeader.leadingAnchor
            ),
            readerHeaderDivider.trailingAnchor.constraint(
                equalTo: readerHeader.trailingAnchor
            ),
            readerHeaderDivider.bottomAnchor.constraint(
                equalTo: readerHeader.bottomAnchor
            ),
            readerHeaderDivider.heightAnchor.constraint(equalToConstant: 1),
        ])
        readerHeader.setAccessibilityElement(false)
        fileNameLabel.setAccessibilityLabel(localized("main.current.file"))
        applyReaderHeaderTheme(ReaderSettings())
    }

    private func configureScopeHeader() {
        scopeHeader.wantsLayer = true
        scopeHeader.translatesAutoresizingMaskIntoConstraints = false
        scopeHeader.isHidden = true
        scopeHeaderContent.orientation = .horizontal
        scopeHeaderContent.alignment = .centerY
        scopeHeaderContent.spacing = 8
        scopeHeaderContent.translatesAutoresizingMaskIntoConstraints = false
        scopeHeaderDivider.wantsLayer = true
        scopeHeaderDivider.translatesAutoresizingMaskIntoConstraints = false
        readerArea.addSubview(scopeHeader)
        scopeHeader.addSubview(scopeHeaderContent)
        scopeHeader.addSubview(scopeHeaderDivider)
        NSLayoutConstraint.activate([
            scopeHeader.leadingAnchor.constraint(equalTo: readerArea.leadingAnchor),
            // The overview ruler stays uncovered: its top marks the file's start.
            scopeHeader.trailingAnchor.constraint(equalTo: textView.overviewRuler.leadingAnchor),
            scopeHeader.topAnchor.constraint(equalTo: readerArea.topAnchor),
            scopeHeader.heightAnchor.constraint(equalToConstant: 26),
            scopeHeaderContent.leadingAnchor.constraint(
                equalTo: scopeHeader.leadingAnchor,
                constant: 13
            ),
            scopeHeaderContent.trailingAnchor.constraint(
                lessThanOrEqualTo: scopeHeader.trailingAnchor,
                constant: -13
            ),
            scopeHeaderContent.centerYAnchor.constraint(
                equalTo: scopeHeader.centerYAnchor,
                constant: -0.5
            ),
            scopeHeaderDivider.leadingAnchor.constraint(
                equalTo: scopeHeader.leadingAnchor
            ),
            scopeHeaderDivider.trailingAnchor.constraint(
                equalTo: scopeHeader.trailingAnchor
            ),
            scopeHeaderDivider.bottomAnchor.constraint(
                equalTo: scopeHeader.bottomAnchor
            ),
            scopeHeaderDivider.heightAnchor.constraint(equalToConstant: 1),
        ])
        scopeHeader.setAccessibilityElement(true)
        scopeHeader.setAccessibilityLabel(localized("main.current.scope"))
        applyScopeHeaderTheme()
    }

    private func renderScopeHeader(at byteOffset: UInt32?) {
        scopeHeaderByteOffset = byteOffset
        guard !showsCompareControls, !isShowingSkeleton,
              let byteOffset,
              let file = displayedFile,
              let document = displayedDocument
        else {
            hideScopeHeader()
            return
        }
        let facets = textView.scopeHeaderFacets(at: byteOffset)
        guard !facets.isEmpty,
              let line = document.lineTable.lineColumn(at: byteOffset)?.line
        else {
            hideScopeHeader()
            return
        }

        for arranged in scopeHeaderContent.arrangedSubviews {
            scopeHeaderContent.removeArrangedSubview(arranged)
            arranged.removeFromSuperview()
        }
        for (index, facet) in facets.enumerated() {
            if index > 0 {
                scopeHeaderContent.addArrangedSubview(scopeLabel(
                    "▸",
                    color: readerTheme.chromeTertiaryColor
                ))
            }
            scopeHeaderContent.addArrangedSubview(scopeLabel(
                Self.scopeKindTitle(facet.kind),
                color: readerTheme.color(for: .keyword)
            ))
            let button = NSButton(title: facet.name, target: self, action: #selector(openScope(_:)))
            button.isBordered = false
            button.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            button.contentTintColor = readerTheme.foregroundColor
            button.tag = Int(facet.nameRange.lowerBound)
            button.toolTip = localizedFormat("main.go.to", facet.name)
            button.setAccessibilityLabel(localizedFormat("main.go.to", facet.name))
            scopeHeaderContent.addArrangedSubview(button)
        }
        let location = "\(file.lastPathComponent):\(line)"
        scopeHeaderContent.addArrangedSubview(scopeLabel(
            location,
            color: readerTheme.chromeSecondaryColor
        ))
        scopeHeader.isHidden = false
        let scopes = facets.map {
            "\(Self.scopeKindTitle($0.kind)) \($0.name)"
        }.joined(separator: ", ")
        scopeHeader.setAccessibilityElement(false)
        scopeHeader.setAccessibilityLabel(
            localizedFormat("main.scope.description", scopes, file.lastPathComponent, Int64(line))
        )
    }

    private func hideScopeHeader() {
        scopeHeader.isHidden = true
        scopeHeader.setAccessibilityLabel(localized("main.current.scope"))
    }

    @objc private func openScope(_ sender: NSButton) {
        guard let offset = UInt32(exactly: sender.tag) else { return }
        if let onOpenScope { onOpenScope(offset) }
        else { _ = textView.activate(atByteOffset: offset) }
    }

    @objc private func revealBreadcrumb(_ sender: NSPathControl) {
        guard let url = sender.clickedPathItem?.url else { return }
        onRevealPath?(url)
    }

    private func updatePathControl() {
        guard !showsCompareControls else { return }
        pathControl.isHidden = displayedFile == nil
        pathRow.isHidden = pathControl.isHidden
        guard let file = displayedFile else { pathControl.pathItems = []; return }
        pathControl.url = file
        pathControl.toolTip = file.path
        if let root = projectRoot,
           let index = pathControl.pathItems.firstIndex(where: { $0.url?.standardizedFileURL == root.standardizedFileURL }) {
            let items = Array(pathControl.pathItems.dropFirst(index))
            // A remote project's root is a placeholder named by a hash: show
            // the remote directory instead.
            if let remote = RemoteOrigin(placeholder: root) {
                items.first?.title = remote.path.split(separator: "/").last.map(String.init) ?? "/"
                let relative = file.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
                pathControl.toolTip = remote.displayName + "/" + relative
            }
            pathControl.pathItems = items
        }
    }

    private func scopeLabel(_ title: String, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        label.textColor = color
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityElement(false)
        return label
    }

    private static func scopeKindTitle(_ kind: OutlineKind) -> String {
        switch kind {
        case .fn: localized("main.scope.kind.fn")
        case .method: localized("main.scope.kind.method")
        case .struct: localized("main.scope.kind.struct")
        case .class: localized("main.scope.kind.class")
        case .enum: localized("main.scope.kind.enum")
        case .trait: localized("main.scope.kind.trait")
        case .impl: localized("main.scope.kind.impl")
        case .mod: localized("main.scope.kind.mod")
        case .const: localized("main.scope.kind.const")
        case .static: localized("main.scope.kind.static")
        case .typeAlias: localized("main.scope.kind.typeAlias")
        case .field: localized("main.scope.kind.field")
        case .enumMember: localized("main.scope.kind.enumMember")
        case .macro: localized("main.scope.kind.macro")
        case .variable: localized("main.scope.kind.variable")
        }
    }

    private func applyScopeHeaderTheme() {
        scopeHeader.layer?.backgroundColor = readerTheme.chromeColor.cgColor
        scopeHeaderDivider.layer?.backgroundColor =
            readerTheme.chromeDividerColor.cgColor
        renderScopeHeader(at: scopeHeaderByteOffset)
    }

    private func configureFindBar() {
        findBar.wantsLayer = true
        findBar.translatesAutoresizingMaskIntoConstraints = false
        findBar.isHidden = true
        findField.placeholderString = localized("main.find.in.file")
        findField.sendsSearchStringImmediately = true
        findField.sendsWholeSearchString = false
        findField.delegate = self
        findField.setAccessibilityLabel(localized("main.find.in.file"))

        findCaseButton.title = "Aa"
        findCaseButton.setButtonType(.toggle)
        findCaseButton.bezelStyle = .texturedRounded
        findCaseButton.target = self
        findCaseButton.action = #selector(toggleFindCase(_:))
        findCaseButton.toolTip = localized("main.match.case")
        findCaseButton.setAccessibilityLabel(localized("main.match.case"))

        findWordButton.setButtonType(.toggle)
        findWordButton.bezelStyle = .texturedRounded
        findWordButton.attributedTitle = NSAttributedString(string: "ab", attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .regular)),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        findWordButton.target = self
        findWordButton.action = #selector(toggleFindCase(_:))
        findWordButton.toolTip = localized("main.match.word")
        findWordButton.setAccessibilityLabel(localized("main.match.word"))

        findPreviousButton.title = "↑"
        findPreviousButton.bezelStyle = .inline
        findPreviousButton.target = self
        findPreviousButton.action = #selector(findPrevious(_:))
        findPreviousButton.setAccessibilityLabel(localized("main.previous.match"))

        findNextButton.title = "↓"
        findNextButton.bezelStyle = .inline
        findNextButton.target = self
        findNextButton.action = #selector(findNext(_:))
        findNextButton.setAccessibilityLabel(localized("main.next.match"))

        findStatusLabel.font = .systemFont(ofSize: 11)
        findStatusLabel.alignment = .right
        findStatusLabel.setContentCompressionResistancePriority(
            .defaultHigh,
            for: .horizontal
        )
        findStatusLabel.setAccessibilityLabel(localized("main.find.result"))

        findCloseButton.title = "×"
        findCloseButton.bezelStyle = .inline
        findCloseButton.target = self
        findCloseButton.action = #selector(closeFind(_:))
        findCloseButton.setAccessibilityLabel(localized("main.close.find.bar"))

        findField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        findField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [
            findField,
            findCaseButton,
            findWordButton,
            findPreviousButton,
            findNextButton,
            findStatusLabel,
            findCloseButton,
        ])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        findBarDivider.wantsLayer = true
        findBarDivider.translatesAutoresizingMaskIntoConstraints = false
        findBar.addSubview(row)
        findBar.addSubview(findBarDivider)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: findBar.leadingAnchor, constant: 13),
            row.trailingAnchor.constraint(equalTo: findBar.trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: findBar.centerYAnchor, constant: -0.5),
            findField.widthAnchor.constraint(greaterThanOrEqualToConstant: 140),
            findField.heightAnchor.constraint(equalToConstant: 22),
            findCaseButton.widthAnchor.constraint(equalToConstant: 34),
            findWordButton.widthAnchor.constraint(equalToConstant: 34),
            findPreviousButton.widthAnchor.constraint(equalToConstant: 24),
            findNextButton.widthAnchor.constraint(equalToConstant: 24),
            findCloseButton.widthAnchor.constraint(equalToConstant: 24),
            findBarDivider.leadingAnchor.constraint(equalTo: findBar.leadingAnchor),
            findBarDivider.trailingAnchor.constraint(equalTo: findBar.trailingAnchor),
            findBarDivider.bottomAnchor.constraint(equalTo: findBar.bottomAnchor),
            findBarDivider.heightAnchor.constraint(equalToConstant: 1),
        ])
        findBar.setAccessibilityElement(false)
        applyFindBarTheme(ReaderSettings())
    }

    @objc private func changeReadingHeight(_ sender: ReadingHeightControl) {
        _ = setReadingHeightLevel(sender.level)
    }

    @objc private func toggleFindCase(_ sender: NSButton) {
        scheduleFind()
    }

    @objc private func findPrevious(_ sender: Any?) {
        navigateFind(by: -1)
    }

    @objc private func findNext(_ sender: Any?) {
        navigateFind(by: 1)
    }

    @objc private func closeFind(_ sender: Any?) {
        closeFindBar()
    }

    func controlTextDidChange(_ notification: Notification) {
        guard notification.object as? NSSearchField === findField else { return }
        scheduleFind()
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        guard control === findField else { return false }
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            navigateFind(by: NSEvent.modifierFlags.contains(.shift) ? -1 : 1)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            closeFindBar()
            return true
        default:
            return false
        }
    }

    func textView(
        _ textView: NSTextView,
        clickedOnLink link: Any,
        at charIndex: Int
    ) -> Bool {
        guard let file = displayedFile,
              let resolved = resolvedPreviewLink(link, relativeTo: file)
        else { return true }
        let fragment = previewLinkFragment(link, relativeTo: file)
        if let fragment, resolved == file.standardizedFileURL {
            scrollPreview(toAnchor: fragment)
        } else {
            onOpenPreviewLink?(resolved, fragment)
        }
        return true
    }

    private func previewLinkFragment(_ value: Any, relativeTo file: URL) -> String? {
        let url = (value as? URL) ?? (value as? String).flatMap { URL(string: $0, relativeTo: file) }
        guard let url,
              let fragment = URLComponents(url: url, resolvingAgainstBaseURL: true)?.fragment,
              !fragment.isEmpty
        else { return nil }
        return fragment
    }

    /// Puts the Markdown heading named by `fragment` at the top of the
    /// preview; unknown fragments leave the position alone.
    @discardableResult
    func scrollPreview(toAnchor fragment: String) -> Bool {
        guard let scrollView = previewView as? NSScrollView,
              let textView = scrollView.documentView as? NSTextView,
              let storage = textView.textStorage,
              let range = (textView as? MarkdownPreviewTextView)?.revealAnchor(fragment)
                  ?? MarkdownPreviewRenderer.anchorRange(for: fragment, in: storage),
              let layout = textView.layoutManager,
              let container = textView.textContainer
        else { return false }
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        // In text-view coordinates: the view need not sit at the clip origin.
        textView.scroll(NSPoint(x: 0, y: max(0, rect.minY + textView.textContainerOrigin.y
            - textView.textContainerInset.height)))
        return true
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let result = htmlNavigationDecision(
            for: navigationAction.request.url,
            navigationAction.navigationType,
            isMainFrame: navigationAction.targetFrame?.isMainFrame != false
        )
        decisionHandler(result.policy)
        if let callback = result.callback {
            onOpenPreviewLink?(callback, nil)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard (previewView as? WKWebView) === webView else { return }
        previewHTMLFinished = true
        previewHTMLLoadError = nil
    }

    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        guard (previewView as? WKWebView) === webView else { return }
        previewHTMLFinished = false
        previewHTMLLoadError = error.localizedDescription
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        guard (previewView as? WKWebView) === webView else { return }
        previewHTMLFinished = false
        previewHTMLLoadError = error.localizedDescription
    }

    private func htmlNavigationDecision(
        for url: URL?,
        _ navigationType: WKNavigationType,
        isMainFrame: Bool
    ) -> (policy: WKNavigationActionPolicy, callback: URL?) {
        guard isMainFrame else { return (.cancel, nil) }
        if navigationType == .other,
           htmlInitialNavigationAllowed
        {
            htmlInitialNavigationAllowed = false
            return (.allow, nil)
        }
        guard navigationType == .linkActivated,
              let file = displayedFile,
              let url,
              let resolved = resolvedPreviewLink(url, relativeTo: file)
        else { return (.cancel, nil) }
        let components = URLComponents(
            url: url,
            resolvingAgainstBaseURL: true
        )
        let hasFragment = components?.fragment != nil
        let hasQuery = components?.query != nil
        if hasFragment,
           !hasQuery,
           resolved.standardizedFileURL == file.standardizedFileURL
        {
            return (.allow, nil)
        }
        return (.cancel, resolved)
    }

    private func htmlNavigationPolicy(
        for navigationType: WKNavigationType,
        isMainFrame: Bool
    ) -> WKNavigationActionPolicy {
        htmlNavigationDecision(
            for: nil,
            navigationType,
            isMainFrame: isMainFrame
        ).policy
    }

    func selfTestHTMLNavigationPolicy(
        for navigationType: WKNavigationType,
        initialLoad: Bool = false
    ) -> WKNavigationActionPolicy {
        if initialLoad { htmlInitialNavigationAllowed = true }
        return htmlNavigationPolicy(for: navigationType, isMainFrame: true)
    }

    func selfTestHTMLNavigationPolicy(
        for url: URL,
        navigationType: WKNavigationType,
        initialLoad: Bool = false
    ) -> WKNavigationActionPolicy {
        if initialLoad { htmlInitialNavigationAllowed = true }
        let result = htmlNavigationDecision(
            for: url,
            navigationType,
            isMainFrame: true
        )
        if let callback = result.callback {
            onOpenPreviewLink?(callback, nil)
        }
        return result.policy
    }

    var selfTestReaderHTMLFinished: Bool { previewHTMLFinished }
    var selfTestReaderHTMLLoadError: String? { previewHTMLLoadError }

    func selfTestActivatePreviewLink(at index: Int) -> Bool {
        guard index >= 0,
              let previewTextView = (previewView as? NSScrollView)?
                  .documentView as? NSTextView,
              let storage = previewTextView.textStorage
        else { return false }
        var ordinal = 0
        var value: Any?
        storage.enumerateAttribute(
            .link,
            in: NSRange(location: 0, length: storage.length)
        ) { attribute, _, stop in
            guard attribute != nil else { return }
            if ordinal == index {
                value = attribute
                stop.pointee = true
            }
            ordinal += 1
        }
        guard let value else { return false }
        return textView(
            previewTextView,
            clickedOnLink: value,
            at: 0
        )
    }

    private func resolvedPreviewLink(_ value: Any, relativeTo file: URL) -> URL? {
        let resolved: URL?
        if let url = value as? URL {
            resolved = URL(string: url.absoluteString, relativeTo: file)?.absoluteURL
        } else if let string = value as? String {
            resolved = URL(string: string, relativeTo: file)?.absoluteURL
        } else {
            resolved = nil
        }
        guard let resolved else { return nil }
        guard resolved.isFileURL,
              resolved.host == nil
                || resolved.host?.isEmpty == true
                || resolved.host?.caseInsensitiveCompare("localhost") == .orderedSame
        else { return nil }
        var components = URLComponents(
            url: resolved,
            resolvingAgainstBaseURL: true
        )
        components?.query = nil
        components?.fragment = nil
        return components?.url?.standardizedFileURL
    }

    private func applyReaderHeaderTheme(_ settings: ReaderSettings) {
        readerTheme = ReaderTheme(settings: settings)
        readerHeader.layer?.backgroundColor = readerTheme.chromeHeaderColor.cgColor
        readerHeaderDivider.layer?.backgroundColor =
            readerTheme.chromeDividerColor.cgColor
        pathRow.layer?.backgroundColor = readerTheme.chromeColor.cgColor
        fileNameLabel.textColor = readerTheme.foregroundColor
        readingHeightControl.apply(settings: settings)
        applyScopeHeaderTheme()
        applyFindBarTheme(settings)
    }

    private func applyFindBarTheme(_ settings: ReaderSettings) {
        let theme = ReaderTheme(settings: settings)
        findBar.layer?.backgroundColor = theme.chromeHeaderColor.cgColor
        findBarDivider.layer?.backgroundColor = theme.chromeDividerColor.cgColor
        findStatusLabel.textColor = theme.chromeSecondaryColor
    }

    private func compareContainer(readerView: NSView) -> NSView {
        compareVersionButton.title = localized("main.choose.comparison.version")
        compareVersionButton.bezelStyle = .rounded
        compareVersionButton.target = self
        compareVersionButton.action = #selector(chooseCompareVersion(_:))
        compareVersionButton.setAccessibilityLabel(localized("main.comparison.version"))
        compareVersionButton.lineBreakMode = .byTruncatingMiddle
        compareVersionButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        previousHunkButton.title = "↑"
        previousHunkButton.bezelStyle = .inline
        previousHunkButton.target = self
        previousHunkButton.action = #selector(previousDiffHunk(_:))
        previousHunkButton.setAccessibilityLabel(localized("main.previous.diff.hunk"))
        nextHunkButton.title = "↓"
        nextHunkButton.bezelStyle = .inline
        nextHunkButton.target = self
        nextHunkButton.action = #selector(nextDiffHunk(_:))
        nextHunkButton.setAccessibilityLabel(localized("main.next.diff.hunk"))

        let closeButton = compareCloseButton
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.isBordered = false
        closeButton.target = self
        closeButton.action = #selector(closeComparison(_:))
        closeButton.toolTip = localized("main.close.comparison.w")
        closeButton.setAccessibilityLabel(localized("main.close.comparison"))
        let spacer = NSView()
        referenceTitleLabel.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        referenceTitleLabel.lineBreakMode = .byTruncatingHead
        referenceTitleLabel.isHidden = true
        referenceTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let controls = NSStackView(views: [
            compareVersionButton, referenceTitleLabel, spacer, previousHunkButton, nextHunkButton, closeButton,
        ])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 6
        controls.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        functionSummaryStack.orientation = .horizontal
        functionSummaryStack.alignment = .centerY
        functionSummaryStack.spacing = 8
        functionSummaryStack.translatesAutoresizingMaskIntoConstraints = false
        let summaryScroll = NSScrollView()
        summaryScroll.documentView = functionSummaryStack
        summaryScroll.hasHorizontalScroller = true
        summaryScroll.drawsBackground = false
        summaryScroll.borderType = .noBorder
        summaryScroll.translatesAutoresizingMaskIntoConstraints = false

        readerView.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(controls)
        container.addSubview(summaryScroll)
        container.addSubview(readerView)
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            controls.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            controls.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            controls.heightAnchor.constraint(equalToConstant: 28),
            closeButton.widthAnchor.constraint(equalToConstant: 22),
            closeButton.heightAnchor.constraint(equalToConstant: 22),
            summaryScroll.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 2),
            summaryScroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            summaryScroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            {
                let height = summaryScroll.heightAnchor.constraint(equalToConstant: 30)
                summaryHeightConstraint = height
                return height
            }(),
            functionSummaryStack.leadingAnchor.constraint(
                equalTo: summaryScroll.contentView.leadingAnchor
            ),
            functionSummaryStack.topAnchor.constraint(
                equalTo: summaryScroll.contentView.topAnchor
            ),
            functionSummaryStack.bottomAnchor.constraint(
                equalTo: summaryScroll.contentView.bottomAnchor
            ),
            readerView.topAnchor.constraint(equalTo: summaryScroll.bottomAnchor, constant: 2),
            readerView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            readerView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            readerView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    @objc private func chooseCompareVersion(_ sender: Any?) {
        onChooseCompareVersion?()
    }

    @objc private func closeComparison(_ sender: Any?) {
        onCloseComparison?()
    }

    @objc private func previousDiffHunk(_ sender: Any?) {
        onPreviousDiffHunk?()
    }

    @objc private func nextDiffHunk(_ sender: Any?) {
        onNextDiffHunk?()
    }

    @objc private func openFunctionChange(_ sender: NSButton) {
        guard displayedFunctionChanges.indices.contains(sender.tag) else { return }
        onFunctionChange?(displayedFunctionChanges[sender.tag])
    }

    private static func title(_ kind: DiffCore.FunctionChange.Kind) -> String {
        switch kind {
        case .added: localized("main.added")
        case .removed: localized("main.removed")
        case .signatureChanged: localized("main.signature")
        case .bodyChanged: localized("main.body")
        }
    }

    func setHistoricalSnapshot(_ historical: Bool) {
        textView.historicalSnapshot = historical
        snapshotBadge.isHidden = !historical
    }

    func setExcludedByRules(_ excluded: Bool) {
        exclusionBadge.isHidden = !excluded
    }

    /// The 2pt accent edge that marks which reader drives Context and Outline.
    func setFocusIndicator(_ visible: Bool) {
        loadViewIfNeeded()
        focusBar.isHidden = !visible
        focusBar.layer?.backgroundColor = readerTheme.accentColor.cgColor
    }

    /// Switches the right-hand reader between Compare and the split
    /// reference pane, whose header shows the file path and a close button.
    func setReferenceMode(_ enabled: Bool, title: String = "") {
        guard showsCompareControls else { return }
        loadViewIfNeeded()
        isReferenceMode = enabled
        referenceTitleLabel.stringValue = title
        referenceTitleLabel.toolTip = title
        referenceTitleLabel.isHidden = !enabled
        compareVersionButton.isHidden = enabled
        previousHunkButton.isHidden = enabled
        nextHunkButton.isHidden = enabled
        functionSummaryStack.superview?.superview?.isHidden = enabled
        summaryHeightConstraint?.constant = enabled ? 0 : 30
        let closeTitle = enabled ? localized("app.menu.close.split") : localized("main.close.comparison")
        compareCloseButton.toolTip = enabled ? closeTitle : localized("main.close.comparison.w")
        compareCloseButton.setAccessibilityLabel(closeTitle)
    }

    func apply(settings: ReaderSettings) {
        loadViewIfNeeded()
        let previewWrapChanged = previewWrapLines != settings.wrapLines
        previewWrapLines = settings.wrapLines
        previewSettings = settings
        previewReader?.apply(settings: settings)
        let previousTheme = readerTheme
        readerTheme = ReaderTheme(settings: settings)
        snapshotBadge.update(style: .commit, text: localized("main.snapshot.readonly"), theme: readerTheme)
        exclusionBadge.update(style: .limited, text: localized("main.rules.fileExcluded"), theme: readerTheme)
        if showsCompareControls { renderFunctionSummary() }
        textView.apply(settings: settings)
        skeletonReader?.apply(settings: settings)
        skeletonScrollView.backgroundColor = readerTheme.backgroundColor
        scoringIndicator.layer?.backgroundColor = readerTheme.backgroundColor.withAlphaComponent(0.92).cgColor
        skeletonSourceIcon.layer?.backgroundColor = readerTheme.backgroundColor.withAlphaComponent(0.92).cgColor
        showsHistoryClock = settings.historyClock
        if !showsHistoryClock { historyHover?.dismiss() }
        showsOverviewRuler = settings.overviewRuler
        updateOverviewRulerVisibility()
        readingSetView.apply(settings: settings)
        emptyStateView?.apply(theme: readerTheme)
        previewArea.layer?.backgroundColor = readerTheme.backgroundColor.cgColor
        if previewReader == nil,
           let previewTextView = (previewView as? NSScrollView)?.documentView as? NSTextView {
            previewTextView.backgroundColor = readerTheme.backgroundColor
            previewTextView.linkTextAttributes?[.foregroundColor] = readerTheme.accentColor
            let restyled = previousTheme != readerTheme
                && restylePreviewText(previewTextView)
            if textPreviewKind == .plainText, previewWrapChanged || restyled,
               let previewScrollView = previewView as? NSScrollView {
                configurePlainTextPreview(previewTextView, in: previewScrollView)
            }
        }
        if let pdfView = previewView as? PDFView {
            pdfView.backgroundColor = readerTheme.backgroundColor
        }
        if let webView = previewView as? WKWebView {
            webView.underPageBackgroundColor = readerTheme.backgroundColor
        }
        // The HTML markup only carries the theme's text and background
        // colours; reloading for anything else would reset its scroll.
        let htmlColors = { (theme: ReaderTheme) in
            [theme.foregroundColor, theme.backgroundColor].map(self.cssColor)
        }
        if let webView = previewView as? WKWebView,
           let html = previewHTMLSource,
           let baseURL = previewHTMLBaseURL,
           htmlColors(previousTheme) != htmlColors(readerTheme)
        {
            previewHTMLFinished = false
            previewHTMLLoadError = nil
            htmlInitialNavigationAllowed = true
            webView.loadHTMLString(htmlPreviewMarkup(html), baseURL: baseURL)
        }
        if !showsCompareControls {
            tabStripView.apply(settings: settings)
            applyReaderHeaderTheme(settings)
        }
    }

    func configureTabs(
        _ model: TabStripModel,
        onActivate: @escaping (Int) -> Void,
        onClose: @escaping (Int) -> Void
    ) {
        guard !showsCompareControls else { return }
        loadViewIfNeeded()
        tabStripView.configure(
            model,
            onActivate: onActivate,
            onClose: onClose
        )
    }

    func refreshTabs() {
        guard !showsCompareControls else { return }
        loadViewIfNeeded()
        tabStripView.refresh()
        fileNameLabel.stringValue = tabStripView.activeTitle
        fileNameLabel.isHidden = !tabStripView.isHidden
    }

    func showEmptyState(
        recentPaths: [String],
        recentStatus: (trusted: Set<String>, lastRead: [String: Date]) = ([], [:]),
        failed: Bool,
        failureReason: String? = nil,
        onChooseProject: @escaping () -> Void,
        onOpenRecent: @escaping (URL) -> Void,
        onOpenDropped: @escaping (URL) -> Void,
        onRetry: @escaping () -> Void
    ) {
        loadViewIfNeeded()
        pathControl.isHidden = true
        pathRow.isHidden = true
        readingHeightControl.isEnabled = false
        label.isHidden = true
        setCodeViewHidden(true)
        if let emptyStateView {
            emptyStateView.updateRecentStatus(trusted: recentStatus.trusted, lastRead: recentStatus.lastRead)
            emptyStateView.update(
                recentPaths: recentPaths,
                failed: failed,
                reason: failureReason
            )
            return
        }
        let emptyStateView = EmptyStateView(
            recentPaths: recentPaths,
            failed: failed,
            onChooseProject: onChooseProject,
            onOpenRecent: onOpenRecent,
            onOpenDropped: onOpenDropped,
            onRetry: onRetry
        )
        emptyStateView.updateRecentStatus(trusted: recentStatus.trusted, lastRead: recentStatus.lastRead)
        emptyStateView.update(
            recentPaths: recentPaths,
            failed: failed,
            reason: failureReason
        )
        emptyStateView.apply(theme: readerTheme)
        emptyStateView.translatesAutoresizingMaskIntoConstraints = false
        readerArea.addSubview(emptyStateView)
        NSLayoutConstraint.activate([
            emptyStateView.leadingAnchor.constraint(equalTo: readerArea.leadingAnchor),
            emptyStateView.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor),
            emptyStateView.topAnchor.constraint(equalTo: readerArea.topAnchor),
            emptyStateView.bottomAnchor.constraint(equalTo: readerArea.bottomAnchor),
        ])
        self.emptyStateView = emptyStateView
    }

    /// The overview ruler belongs to the code view and hides with it.
    private func setCodeViewHidden(_ hidden: Bool) {
        scrollView?.isHidden = hidden
        updateOverviewRulerVisibility()
        refreshSkeleton()
    }

    private func updateOverviewRulerVisibility() {
        let hidden = !showsOverviewRuler || scrollView?.isHidden != false
        textView.overviewRuler.isHidden = hidden
        overviewRulerWidth?.constant = hidden ? 0 : ReaderTextView.overviewRulerWidth
    }

    func removeEmptyState(placeholder: String) {
        emptyStateView?.removeFromSuperview()
        emptyStateView = nil
        guard displayedReadingSetKey == nil else { return }
        setCodeViewHidden(false)
        readingHeightControl.isEnabled = displayedDocument != nil
        if displayedFile == nil {
            label.stringValue = placeholder
            label.isHidden = false
        }
    }

    var selfTestEmptyStateExists: Bool { emptyStateView != nil }
    var selfTestEmptyStateTexts: [String] {
        emptyStateView?.selfTestTextValues ?? []
    }
    var selfTestEmptyStateButtonTitles: [String] {
        emptyStateView?.selfTestButtonTitles ?? []
    }
    var selfTestEmptyStateAttachedToWindow: Bool {
        emptyStateView?.selfTestAttachedToWindow == true
    }
    var selfTestEmptyStateUnhidden: Bool {
        emptyStateView?.selfTestUnhidden == true
    }
    var selfTestEmptyStateFrameVisibleInWindow: Bool {
        emptyStateView?.selfTestFrameVisibleInWindow == true
    }
    var selfTestEmptyStateMarkVisibleInWindow: Bool {
        emptyStateView?.selfTestMarkVisibleInWindow == true
    }
    var selfTestEmptyStateMarkIs48Square: Bool {
        emptyStateView?.selfTestMarkIs48Square == true
    }
    var selfTestEmptyStateMarkUsesCairnDrawing: Bool {
        emptyStateView?.selfTestMarkUsesCairnDrawing == true
    }
    var selfTestEmptyStateNotCoveredByReader: Bool {
        emptyStateView?.superview === readerArea && scrollView?.isHidden == true
    }
    var selfTestEmptyStateTitleVisibleInWindow: Bool {
        emptyStateView?.selfTestTitleVisibleInWindow == true
    }
    var selfTestEmptyStateButtonVisibleInWindow: Bool {
        emptyStateView?.selfTestButtonVisibleInWindow == true
    }
    var selfTestEmptyStateOpenButtonIsVisibleDefaultAction: Bool {
        emptyStateView?.selfTestOpenButtonIsVisibleDefaultAction == true
    }
    var selfTestReaderDocumentVisibleInWindow: Bool {
        guard let scrollView else { return false }
        return !scrollView.isHiddenOrHasHiddenAncestor
            && scrollView.window != nil
            && scrollView.bounds.width > 0
            && scrollView.bounds.height > 0
            && !textView.view.isHiddenOrHasHiddenAncestor
            && textView.view.window != nil
            && textView.view.bounds.width > 0
            && textView.view.bounds.height > 0
            && textView.view.visibleRect.width > 0
            && textView.view.visibleRect.height > 0
    }
    var selfTestPreviewState: (
        kind: String?,
        renderedText: String?,
        linkCount: Int,
        editable: Bool,
        selectable: Bool,
        visible: Bool,
        sourceVisible: Bool,
        previewVisible: Bool,
        accessibilityLabel: String?,
        htmlJavaScriptEnabled: Bool?,
        htmlDataStorePersistent: Bool?,
        htmlContentSecurityPolicy: String?,
        pdfPageCount: Int?,
        imageSize: NSSize?
    ) {
        let previewTextView = (previewView as? NSScrollView)?.documentView as? NSTextView
        return (
            previewKind,
            previewRenderedText,
            previewLinkCount,
            previewTextView?.isEditable ?? false,
            previewTextView?.isSelectable ?? false,
            previewView != nil && !previewArea.isHidden,
            scrollView?.isHidden == false,
            !previewArea.isHidden,
            previewAccessibilityLabel,
            previewHTMLJavaScriptEnabled,
            previewHTMLDataStorePersistent,
            previewHTMLContentSecurityPolicy,
            previewPDFPageCount,
            previewImageSize
        )
    }
    /// The preview paragraph at the top of the visible area.
    var selfTestPreviewTopParagraph: String? {
        guard let scrollView = previewView as? NSScrollView,
              let textView = scrollView.documentView as? NSTextView,
              let layout = textView.layoutManager,
              let container = textView.textContainer
        else { return nil }
        let y = textView.visibleRect.minY + textView.textContainerInset.height
            - textView.textContainerOrigin.y + 1
        let glyph = layout.glyphIndex(for: NSPoint(x: 1, y: y), in: container)
        let index = layout.characterIndexForGlyph(at: glyph)
        let text = textView.string as NSString
        return text.substring(with: text.paragraphRange(for: NSRange(location: index, length: 0)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func selfTestPreviewFont(at substring: String) -> NSFont? {
        selfTestPreviewAttribute(.font, at: substring) as? NSFont
    }

    func selfTestPreviewAttribute(_ key: NSAttributedString.Key, at substring: String) -> Any? {
        guard !substring.isEmpty,
              let previewTextView = (previewView as? NSScrollView)?
                  .documentView as? NSTextView,
              let storage = previewTextView.textStorage
        else { return nil }
        let range = (storage.string as NSString).range(of: substring)
        guard range.location != NSNotFound else { return nil }
        return storage.attribute(key, at: range.location, effectiveRange: nil)
    }
    var selfTestPlaceholderText: String? {
        label.isHidden ? nil : label.stringValue
    }
    var selfTestPlaceholderVisible: Bool {
        !label.isHiddenOrHasHiddenAncestor
            && label.window != nil
            && label.frame.width > 0
            && label.frame.height > 0
    }
    var selfTestTabGeometry: (
        stripFrame: NSRect,
        headerFrame: NSRect,
        controlFrame: NSRect,
        scopeFrame: NSRect,
        readerFrame: NSRect,
        containerFrame: NSRect,
        stripHidden: Bool,
        scopeHidden: Bool,
        stripHiddenOrHasHiddenAncestor: Bool
    ) {
        (
            tabStripView.convert(tabStripView.bounds, to: nil),
            readerHeader.convert(readerHeader.bounds, to: nil),
            readingHeightControl.superview?.convert(
                readingHeightControl.alignmentRect(
                    forFrame: readingHeightControl.frame
                ),
                to: nil
            ) ?? .zero,
            scopeHeader.convert(scopeHeader.bounds, to: nil),
            readerArea.convert(readerArea.bounds, to: nil),
            readerArea.convert(readerArea.bounds, to: nil),
            tabStripView.isHidden,
            scopeHeader.isHidden,
            tabStripView.isHiddenOrHasHiddenAncestor
        )
    }

    var readingHeightLevel: ReadingHeightLevel { textView.readingHeightLevel }
    var isFindBarVisible: Bool { !findBar.isHidden }
    var canFindInFile: Bool { displayedDocument != nil && !showsCompareControls }

    @discardableResult
    func showFindBar() -> Bool {
        loadViewIfNeeded()
        guard canFindInFile else { return false }
        // Find searches the source: Overview leaves to Full on the same line.
        if isShowingSkeleton { setReadingHeightLevel(.full, landingOn: topSourceLine()) }
        if findBar.isHidden {
            savedSymbolOccurrenceByteOffset = textView.symbolOccurrenceByteOffset
            findBar.isHidden = false
            scheduleFind(immediate: true)
        }
        view.window?.makeFirstResponder(findField)
        findField.currentEditor()?.selectAll(nil)
        return true
    }

    @discardableResult
    func closeFindBar() -> Bool {
        guard !findBar.isHidden else { return false }
        invalidateFind()
        findBar.isHidden = true
        textView.clearFindMatches(
            restoringSymbolAt: savedSymbolOccurrenceByteOffset
        )
        savedSymbolOccurrenceByteOffset = nil
        findWrapped = false
        findStatusLabel.stringValue = ""
        view.window?.makeFirstResponder(textView.view)
        return true
    }

    func findNextMatch() {
        if findBar.isHidden { _ = showFindBar() }
        navigateFind(by: 1)
    }

    func findPreviousMatch() {
        if findBar.isHidden { _ = showFindBar() }
        navigateFind(by: -1)
    }

    private func scheduleFind(immediate: Bool = false) {
        invalidateFind()
        findWrapped = false
        let query = findField.stringValue
        guard !findBar.isHidden,
              let file = displayedFile?.standardizedFileURL,
              let document = displayedDocument
        else { return }
        guard !query.isEmpty else {
            textView.setFindMatches([], selectedIndex: nil)
            renderFindStatus()
            return
        }
        guard !query.contains("\n"), !query.contains("\r") else {
            textView.setFindMatches([], selectedIndex: nil)
            findStatusLabel.stringValue = localized("main.line.breaks.are.not.supported")
            findPreviousButton.isEnabled = false
            findNextButton.isEnabled = false
            return
        }

        let requestID = findRequestID
        let contentID = document.contentID
        let bytes = document.bytes
        let pattern = Array(query.utf8)
        let caseSensitive = findCaseButton.state == .on
        let wholeWord = findWordButton.state == .on
        let wordBoundary = wholeWord
            ? WordBoundary(allowsDollar: [.typescript, .javascript].contains(document.languageMode.language)) : nil
        let selectedRange = textView.selectedFindMatchRange
        let scanDelay = findScanDelayForTesting
        findStatusLabel.stringValue = localized("main.searching")
        findPreviousButton.isEnabled = false
        findNextButton.isEnabled = false
        findTask = Task { [weak self] in
            if !immediate {
                do {
                    try await Task.sleep(for: .milliseconds(150))
                } catch {
                    return
                }
            }
            guard let self, requestID == self.findRequestID else { return }
            let worker = Task.detached(priority: .userInitiated) {
                if scanDelay != .zero {
                    try await Task.sleep(for: scanDelay)
                }
                return try literalRanges(
                    pattern,
                    in: bytes,
                    caseSensitive: caseSensitive,
                    wordBoundary: wordBoundary
                )
            }
            self.findWorker = worker
            do {
                let ranges = try await worker.value
                guard requestID == self.findRequestID,
                      !self.findBar.isHidden,
                      self.displayedFile?.standardizedFileURL == file,
                      self.displayedDocument?.contentID == contentID,
                      self.findField.stringValue == query,
                      (self.findCaseButton.state == .on) == caseSensitive,
                      (self.findWordButton.state == .on) == wholeWord
                else { return }
                self.findWorker = nil
                let selectedIndex = selectedRange.flatMap { ranges.firstIndex(of: $0) }
                    ?? (ranges.isEmpty ? nil : 0)
                self.textView.setFindMatches(
                    ranges,
                    selectedIndex: selectedIndex
                )
                if let selectedIndex {
                    _ = self.textView.revealFindMatch(at: selectedIndex)
                }
                self.renderFindStatus()
            } catch is CancellationError {
                self.findCancelledWorkerCountForTesting += 1
                return
            } catch {
                guard requestID == self.findRequestID else { return }
                self.findStatusLabel.stringValue = localized("main.search.failed")
            }
        }
    }

    private func invalidateFind() {
        findRequestID &+= 1
        findTask?.cancel()
        findTask = nil
        findWorker?.cancel()
        findWorker = nil
    }

    private func navigateFind(by delta: Int) {
        let count = textView.findMatchCount
        guard count > 0 else { return }
        let previous = textView.selectedFindMatchIndex ?? (delta > 0 ? -1 : 0)
        let unwrapped = previous + delta
        let next = (unwrapped % count + count) % count
        findWrapped = unwrapped < 0 || unwrapped >= count
        _ = textView.revealFindMatch(at: next)
        renderFindStatus()
    }

    private func renderFindStatus() {
        let count = textView.findMatchCount
        findPreviousButton.isEnabled = count > 0
        findNextButton.isEnabled = count > 0
        guard count > 0, let selected = textView.selectedFindMatchIndex else {
            findStatusLabel.stringValue = localized("main.0.matches")
            return
        }
        findStatusLabel.stringValue = "\(selected + 1) / \(count)"
            + (findWrapped ? localized("main.wrapped") : "")
    }
    var isFocusMode: Bool { textView.isFocusMode }
    var canFocusCurrentScope: Bool { displayedDocument != nil }
    /// Byte offset of the Reader's current selection or caret, when a
    /// source document is displayed. Drives surface-scoped relation
    /// commands alongside the context menu.
    var currentSelectionByteOffset: UInt32? {
        guard displayedDocument != nil, displayedFile != nil, !isShowingSkeleton else { return nil }
        let range = textView.view.selectedRange()
        guard range.location != NSNotFound,
              let byteOffset = textView.byteOffset(
                  forCharacterIndex: range.location
              ),
              let offset = UInt32(exactly: byteOffset)
        else { return nil }
        return offset
    }
    /// Entering or leaving the Overview skeleton keeps the source line on
    /// top, or lands on `sourceLine` when given. Leaving a skeleton that was
    /// not scrolled, with no `sourceLine`, goes back to where Overview was entered.
    @discardableResult
    func setReadingHeightLevel(_ level: ReadingHeightLevel, landingOn sourceLine: Int? = nil) -> Bool {
        loadViewIfNeeded()
        let line = sourceLine ?? topSourceLine()
        let returning = sourceLine == nil ? untouchedSkeletonReturn() : nil
        let entering = isShowingSkeleton ? nil : textView.viewportAnchor()
        let changed = textView.setReadingHeightLevel(level)
        readingHeightControl.set(level: textView.readingHeightLevel)
        refreshSkeleton(landingOn: line, returningTo: returning)
        if let entering { noteSkeletonEntry(from: entering) }
        return changed
    }
    /// From the skeleton, focus takes the scope of the caret row's source
    /// line; the source reader keeps the Overview level, so leaving focus
    /// comes back to the skeleton.
    @discardableResult
    func toggleFocusCurrentScope() -> Bool {
        if textView.isFocusMode {
            let line = topSourceLine()
            let entering = textView.viewportAnchor()
            let exited = textView.exitFocusMode()
            refreshSkeleton(landingOn: line)
            if let entering { noteSkeletonEntry(from: entering) }
            return exited
        }
        let byteOffset = isShowingSkeleton
            ? skeletonCaretSourceLine().flatMap { sourceLineStart($0, skippingIndent: true) }
            : textView.byteOffset(forCharacterIndex: textView.view.selectedRange().location)
        guard let byteOffset, textView.focusCurrentScope(at: byteOffset) else {
            onNotice?(localized("main.no.enclosing.scope.to.focus"))
            return false
        }
        refreshSkeleton()
        return true
    }
    @discardableResult
    func toggleFoldAtSelection() -> Bool {
        if let (markdown, heading) = markdownHeadingAtSelection { return markdown.toggleHeadingFold(at: heading) }
        guard let (reader, line) = foldTargetAtSelection else { return false }
        return reader.toggleFold(atLine: line)
    }
    var canToggleFoldAtSelection: Bool {
        if markdownHeadingAtSelection != nil { return true }
        guard let (reader, line) = foldTargetAtSelection else { return false }
        return reader.canToggleFold(atLine: line)
    }
    private var markdownHeadingAtSelection: (MarkdownPreviewTextView, Int)? {
        guard let markdown = (previewView as? NSScrollView)?.documentView as? MarkdownPreviewTextView,
              let heading = markdown.heading(containing: markdown.selectedRange().location)
        else { return nil }
        return (markdown, heading)
    }
    private var foldTargetAtSelection: (ReaderTextView, Int)? {
        guard !isShowingSkeleton else { return nil }
        let reader = previewReader ?? textView
        guard let byteOffset = reader.byteOffset(
                forCharacterIndex: reader.view.selectedRange().location
            ),
            let line = reader.displayedLineTable?.lineColumn(at: byteOffset)?.line
        else { return nil }
        return (reader, Int(line))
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
        loadViewIfNeeded()
        view.layoutSubtreeIfNeeded()
        return (
            fileNameLabel.stringValue,
            readingHeightControl.level,
            (0..<readingHeightControl.segmentCount).compactMap {
                readingHeightControl.label(forSegment: $0)
            },
            readerHeader.convert(readerHeader.bounds, to: nil),
            readingHeightControl.superview?.convert(
                readingHeightControl.alignmentRect(
                    forFrame: readingHeightControl.frame
                ),
                to: nil
            ) ?? .zero,
            readingHeightControl.accessibilityLabel() ?? "",
            readingHeightControl.isHidden,
            readingHeightControl.isEnabled
        )
    }

    func configureCompareControls(
        versionTitle: String,
        functionChanges: [DiffCore.FunctionChange],
        selectedHunkIndex: Int?,
        hunkCount: Int,
        truncated: Bool,
        errorMessage: String?
    ) {
        guard showsCompareControls else { return }
        loadViewIfNeeded()
        compareVersionButton.title = versionTitle
        compareVersionButton.toolTip = versionTitle
        previousHunkButton.isEnabled = hunkCount > 0
        nextHunkButton.isEnabled = hunkCount > 0
        previousHunkButton.toolTip = hunkCount == 0
            ? localized("main.no.diff.hunks")
            : localized("main.previous.hunk")
        nextHunkButton.toolTip = hunkCount == 0
            ? localized("main.no.diff.hunks")
            : localized("main.next.hunk")
        if let selectedHunkIndex {
            nextHunkButton.title = "↓ \(selectedHunkIndex + 1)/\(hunkCount)"
        } else {
            nextHunkButton.title = "↓"
        }
        displayedFunctionChanges = functionChanges
        functionSummaryStatus = errorMessage
            ?? (truncated ? localized("main.large.diff.side.by.side.only") : nil)
        renderFunctionSummary()
    }

    /// Changed functions as theme chips: the kind in its diff color, then the name.
    private func renderFunctionSummary() {
        functionSummaryStack.arrangedSubviews.forEach {
            functionSummaryStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        let message = functionSummaryStatus
            ?? (displayedFunctionChanges.isEmpty ? localized("main.no.function.changes") : nil)
        if let message {
            let label = NSTextField(labelWithString: message)
            label.textColor = readerTheme.chromeSecondaryColor
            functionSummaryStack.addArrangedSubview(label)
            return
        }
        for (index, change) in displayedFunctionChanges.enumerated() {
            let button = NSButton(title: "", target: self, action: #selector(openFunctionChange(_:)))
            button.isBordered = false
            button.attributedTitle = functionChangeTitle(change)
            button.setAccessibilityLabel("\(Self.title(change.kind)) · \(change.displayName)")
            button.wantsLayer = true
            button.layer?.cornerRadius = 5
            button.layer?.backgroundColor = readerTheme.chipBackgroundColor.cgColor
            button.tag = index
            functionSummaryStack.addArrangedSubview(button)
            if change.kind == .removed {
                let find = NSButton(title: localized("compare.findMove"), target: self, action: #selector(findMove(_:)))
                find.controlSize = .small
                find.tag = index
                let help = localizedFormat("compare.findMove.help", change.displayName)
                find.toolTip = help
                find.setAccessibilityLabel(help)
                functionSummaryStack.addArrangedSubview(find)
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === candidatePopover else { return }
        candidateSearch?.cancel()
        candidateSearch = nil
        candidatePopover = nil
    }

    @objc private func findMove(_ button: NSButton) {
        guard let comparison, displayedFunctionChanges.indices.contains(button.tag) else { return }
        candidatePopover?.close()
        candidateSearch?.cancel()
        let change = displayedFunctionChanges[button.tag]
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSViewController()
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 540, height: 380)
        guard let text = scroll.documentView as? NSTextView else { return }
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.string = localized("main.searching")
        controller.view = scroll
        popover.contentViewController = controller
        candidatePopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
        let heading = "\(change.displayName) → \(compareVersionButton.title)"
        candidateSearch = Task { [weak popover] in
            guard let result = await comparison.candidates(for: change) else {
                popover?.close()
                return
            }
            var sections = [heading, localizedFormat("compare.candidateCount", result.matches.count)]
            if result.partial { sections.append(localized("compare.movePartial")) }
            for hit in result.matches {
                let reason = [
                    hit.sameSignature ? localized("compare.sameSignature") : nil,
                    hit.sameBody ? localized("compare.sameBody") : nil,
                ].compactMap { $0 }.joined(separator: " + ")
                sections.append("\(hit.path):\(hit.line) · \(hit.name) · \(reason)\n\(hit.excerpt)")
            }
            text.string = sections.joined(separator: "\n\n")
            text.scrollToBeginningOfDocument(nil)
        }
    }

    private func functionChangeTitle(_ change: DiffCore.FunctionChange) -> NSAttributedString {
        let marker: DiffCore.MarkerKind = switch change.kind {
        case .added: .added
        case .removed: .removed
        case .signatureChanged, .bodyChanged: .changed
        }
        let title = NSMutableAttributedString(string: "  \(Self.title(change.kind))", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: readerTheme.color(for: marker),
        ])
        title.append(NSAttributedString(string: "  \(change.displayName)  ", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: readerTheme.foregroundColor,
        ]))
        return title
    }

    func setChangeAges(_ ages: [(lines: ClosedRange<Int>, age: OverviewChangeAge)]) {
        loadViewIfNeeded()
        textView.setChangeAges(ages)
    }

    func setDiffMarkers(_ markers: [Int: DiffCore.MarkerKind]) {
        loadViewIfNeeded()
        if !markers.isEmpty,
           scrollView?.verticalRulerView == nil,
           let scrollView
        {
            textView.installDiffGutter(in: scrollView)
        }
        textView.setDiffMarkers(markers)
    }

    func setBookmarkMarkers(_ markers: [Int: [String]]) {
        loadViewIfNeeded()
        textView.setBookmarkMarkers(markers)
    }

    var selectedSourceText: String? { isShowingSkeleton ? nil : textView.selectedSourceText }
    func focusText() { view.window?.makeFirstResponder(isShowingSkeleton ? skeletonReader?.view : textView.view) }
    var journeyContext: (file: URL, span: ReaderTextView.SourceSpan)? {
        guard !isShowingSkeleton, let file = displayedFile, displayedDocument != nil,
              let span = textView.selectedSourceSpan ?? textView.caretSymbolSpan else { return nil }
        return (file, span)
    }

    func whenDisplayed(_ action: @escaping (Bool) -> Void) {
        if remoteRead != nil { afterRemoteRead = action }
        else { action(true) }
    }

    /// Prose and rich previews have different coordinates. Use their original
    /// source for a cited range, after checking the actual preview's identity.
    func revealJourney(_ range: ByteRange, in file: URL, bytes: [UInt8], expected: ContentID) -> Bool {
        guard displayedFile?.standardizedFileURL == file.standardizedFileURL else { return false }
        if displayedDocument?.contentID == expected {
            if isShowingSkeleton { setReadingHeightLevel(.full) }
            return textView.revealSearchMatch(range: range, revealEntireRange: true)
        }
        guard previewContentID == expected else { return false }
        if previewReader == nil {
            clearPreview()
            displayCodePreview(file, bytes: bytes, format: nil)
            previewContentID = expected
        }
        return previewReader?.revealSearchMatch(range: range, revealEntireRange: true) == true
    }

    func revealProjectSearchMatch(_ range: ByteRange, expectedContentID: ContentID?) {
        guard let expectedContentID, displayedDocument?.contentID == expectedContentID else { return }
        // A match is exact text: the source shows it, so Overview leaves to Full.
        if isShowingSkeleton { setReadingHeightLevel(.full) }
        textView.revealSearchMatch(range: range)
    }
    var displayedContentID: ContentID? { displayedDocument?.contentID }
    func setQueryHits(_ hits: [(range: ByteRange, condition: Int)], contentID: ContentID?) {
        loadViewIfNeeded()
        textView.setQueryHits(hits, contentID: contentID)
    }

    var displayedBytes: [UInt8]? { textView.displayedBytes }
    var bookmarkMarkerLines: [Int] { textView.bookmarkMarkerLines }
    var bookmarkMarkerAccessibilityLabel: String? {
        textView.bookmarkMarkerAccessibilityLabel
    }
    var isEditable: Bool { textView.view.isEditable }
    var diffMarkerCounts: [DiffCore.MarkerKind: Int] { textView.diffMarkerCounts }
    var gutterShowsLineNumbersAndDiff: Bool {
        textView.gutterShowsLineNumbersAndDiff
    }
    var selectedDiffLine: Int? { textView.selectedLineNumber }
    var selfTestOccurrenceCount: Int { textView.occurrenceCount }
    var selfTestFindState: (
        visible: Bool,
        query: String,
        status: String,
        count: Int,
        selectedIndex: Int?,
        previousEnabled: Bool,
        nextEnabled: Bool,
        barFrame: NSRect,
        fieldFrame: NSRect,
        caseFrame: NSRect,
        closeFrame: NSRect
    ) {
        loadViewIfNeeded()
        view.layoutSubtreeIfNeeded()
        return (
            !findBar.isHidden,
            findField.stringValue,
            findStatusLabel.stringValue,
            textView.findMatchCount,
            textView.selectedFindMatchIndex,
            findPreviousButton.isEnabled,
            findNextButton.isEnabled,
            findBar.frame,
            findField.frame,
            findCaseButton.frame,
            findCloseButton.frame
        )
    }
    func selfTestSetFind(
        _ query: String,
        caseSensitive: Bool = false,
        delay: Duration = .zero
    ) {
        findScanDelayForTesting = delay
        findCaseButton.state = caseSensitive ? .on : .off
        findField.stringValue = query
        scheduleFind(immediate: true)
        findScanDelayForTesting = .zero
    }
    func selfTestNavigateFind(by delta: Int) {
        navigateFind(by: delta)
    }
    var selfTestFindWorkerActive: Bool { findWorker != nil }
    var selfTestCurrentLineNumber: Int? { textView.currentLineNumber }
    var selfTestStyledFragmentCount: Int {
        textView.renderingCoordinator.styledFragmentCount
    }
    var selfTestReferenceStyledFragmentCount: Int {
        textView.renderingCoordinator.referenceStyledFragmentCount
    }
    var selfTestReferenceAttributeRunCount: Int {
        textView.renderingCoordinator.referenceAttributeRunCount
    }
    var selfTestReferenceScannedCount: Int {
        textView.renderingCoordinator.referenceScannedCount
    }
    func selfTestFontName(at byteOffset: UInt32) -> String? {
        textView.font(atByteOffset: byteOffset)?.fontName
    }
    func selfTestFontSize(at byteOffset: UInt32) -> CGFloat? {
        textView.font(atByteOffset: byteOffset)?.pointSize
    }
    var selfTestVisibleLineNumbers: [Int] {
        textView.captureVisibleDecorationState()
        return textView.visibleLineNumbers
    }
    var selfTestVisibleCurrentLineNumbers: [Int] {
        textView.captureVisibleDecorationState()
        return textView.visibleCurrentLineNumbers
    }
    var selfTestReaderDrawCount: Int { textView.backgroundDrawCount }
    var selfTestPlainTextDrawCount: Int {
        ((previewView as? NSScrollView)?.documentView as? PlainTextPreviewView)?.backgroundDrawCount ?? 0
    }
    var selfTestReadingSetDrawCount: Int { readingSetView.selfTestDrawCount }
    var selfTestReadingSetSurface: NSView { readingSetView }
    var selfTestReadingSetTextViews: [NSTextView] { readingSetView.selfTestTextViews }
    var selfTestSyntaxLoadPending: Bool { syntaxLoadPending }
    func selfTestWaitForIdentifierPreparation() async {
        await textView.waitForIdentifierPreparation()
    }
    var selfTestIdentifierPreparationState: ReaderIdentifierState {
        textView.identifierPreparationState
    }
    func selfTestActivate(at byteOffset: UInt32) -> Int {
        textView.activate(atByteOffset: byteOffset)
    }
    var selfTestJourneySelection: String? { (previewReader ?? textView).selectedSourceText }

    var selfTestPrimarySelectionRange: NSRange? {
        textView.primarySelectionRange
    }
    var selfTestReaderCaretByteOffset: UInt32? {
        textView.byteOffset(forCharacterIndex: textView.view.selectedRange().location)
    }
    func selfTestEmitOutlineFollow(at byteOffset: UInt32) {
        onOutlineFollowPositionChange?(byteOffset)
    }
    func selfTestPostLiveScroll() {
        guard let scrollView else { return }
        NotificationCenter.default.post(
            name: NSScrollView.didLiveScrollNotification,
            object: scrollView
        )
    }
    var selfTestReadingGeometry: (
        scrollFrame: NSRect,
        clipFrame: NSRect,
        contentFrame: NSRect,
        rulerFrame: NSRect,
        hasRuler: Bool,
        rulerThickness: CGFloat,
        firstGlyphGap: CGFloat?
    ) {
        loadViewIfNeeded()
        guard let scrollView else {
            return (.zero, .zero, .zero, .zero, false, 0, nil)
        }
        let ruler = scrollView.verticalRulerView
        let rulerFrame = ruler?.convert(ruler?.bounds ?? .zero, to: nil) ?? .zero
        let clipFrame = scrollView.contentView.convert(scrollView.contentView.bounds, to: nil)
        let visible = textView.view.convert(textView.view.visibleRect, to: nil)
            .intersection(clipFrame)
        let textMinX = rulerFrame.intersects(visible)
            ? max(visible.minX, rulerFrame.maxX) : visible.minX
        let contentFrame = NSRect(
            x: textMinX, y: visible.minY,
            width: max(0, visible.maxX - textMinX), height: visible.height
        )
        let firstGlyphGap: CGFloat?
        if let window = textView.view.window, !textView.view.string.isEmpty {
            let glyph = window.convertFromScreen(textView.view.firstRect(
                forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil
            ))
            firstGlyphGap = glyph.isEmpty ? nil : glyph.minX - contentFrame.minX
        } else {
            firstGlyphGap = nil
        }
        return (
            scrollView.convert(scrollView.bounds, to: nil),
            clipFrame,
            contentFrame,
            rulerFrame,
            scrollView.hasVerticalRuler,
            ruler?.ruleThickness ?? 0,
            firstGlyphGap
        )
    }
    var compareVersionAnchor: NSView {
        loadViewIfNeeded()
        return compareVersionButton
    }

    @discardableResult
    func revealDiffLine(_ line: Int) -> Bool {
        if isShowingSkeleton { setReadingHeightLevel(.full) }
        return textView.revealDiffLine(line)
    }

    func display(
        _ content: TabContent?,
        snapshotID: SnapshotID? = nil,
        source: DocumentLoader.ContentSource? = nil,
        languageMode: LanguageMode? = LanguageMode(language: .rust),
        readingSetAvailability: [(open: Bool, expand: Bool)]? = nil,
        readingSetSkippedReasons: [String] = []
    ) {
        switch content {
        case .file(let file):
            display(
                file,
                snapshotID: snapshotID,
                source: source,
                languageMode: languageMode
            )
        case .readingSet(let title, let excerpts):
            cancelRemoteRead()
            displayReadingSet(
                title: title,
                excerpts: excerpts,
                actionAvailability: readingSetAvailability,
                skippedReasons: readingSetSkippedReasons
            )
        case nil:
            display(
                URL?.none,
                snapshotID: snapshotID,
                source: source,
                languageMode: languageMode
            )
        }
    }

    private func displayReadingSet(
        title: String,
        excerpts: [ReadingSetExcerpt],
        actionAvailability: [(open: Bool, expand: Bool)]?,
        skippedReasons: [String]
    ) {
        loadViewIfNeeded()
        let key = title + excerpts.map {
            "\($0.path)-\($0.role)-\($0.symbol)-\($0.contentID.bytes)-\($0.byteRange.lowerBound)-\($0.byteRange.upperBound)"
        }.joined(separator: "|") + (actionAvailability?.map {
            "\($0.open)-\($0.expand)"
        }.joined(separator: "|") ?? "") + skippedReasons.joined(separator: "|")
        guard key != displayedReadingSetKey else { return }
        findTask?.cancel()
        findWorker?.cancel()
        readingPositionTask?.cancel()
        loadGeneration &+= 1
        cancelSyntaxLoad()
        displayedFile = nil
        updatePathControl()
        displayedSnapshotID = nil
        displayedLanguageMode = nil
        displayedDocument = nil
        displayedReadingSetKey = key
        contextMenuOffset = nil
        onOutlineChange?([])
        hideScopeHeader()
        findBar.isHidden = true
        label.isHidden = true
        clearPreview()
        textView.clear()
        setCodeViewHidden(true)
        readingSetView.isHidden = false
        readingHeightControl.isHidden = true
        readingHeightControl.isEnabled = false
        fileNameLabel.stringValue = localizedFormat("main.reading.set", title)
        readingSetView.display(
            title: title,
            excerpts: excerpts,
            canOpen: onOpenReadingSetExcerpt != nil,
            canExpand: onExpandReadingSetExcerpt != nil,
            canViewEvidence: onViewReadingSetEvidence != nil,
            openAvailability: actionAvailability?.map(\.open),
            expandAvailability: actionAvailability?.map(\.expand),
            skippedReasons: skippedReasons
        )
    }

    private static let previewContentSecurityPolicy =
        "default-src 'none'; style-src 'unsafe-inline'; img-src data:; "
            + "object-src 'none'; frame-src 'none'; connect-src 'none'; "
            + "media-src 'none'; base-uri 'none'; form-action 'none'"

    private func clearPreview() {
        if let webView = previewView as? WKWebView {
            webView.stopLoading()
            webView.navigationDelegate = nil
        }
        previewView?.removeFromSuperview()
        previewView = nil
        previewReader?.clear()
        previewReader = nil
        previewKind = nil
        textPreviewKind = nil
        previewRestyle = nil
        previewUnwrappedX = 0
        previewRenderedText = nil
        previewLinkCount = 0
        previewAccessibilityLabel = nil
        previewHTMLJavaScriptEnabled = nil
        previewHTMLDataStorePersistent = nil
        previewHTMLContentSecurityPolicy = nil
        previewPDFPageCount = nil
        previewImageSize = nil
        previewHTMLSource = nil
        previewHTMLBaseURL = nil
        previewContentID = nil
        previewHTMLFinished = false
        previewHTMLLoadError = nil
        htmlInitialNavigationAllowed = false
        previewArea.isHidden = true
    }

    private func installPreview(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        previewArea.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: previewArea.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: previewArea.trailingAnchor),
            view.topAnchor.constraint(equalTo: previewArea.topAnchor),
            view.bottomAnchor.constraint(equalTo: previewArea.bottomAnchor),
        ])
        previewView = view
        previewArea.layer?.backgroundColor = readerTheme.backgroundColor.cgColor
        previewArea.isHidden = false
        setCodeViewHidden(true)
        label.isHidden = true
        readingSetView.isHidden = true
    }

    private func displayPreview(
        _ file: URL,
        source: DocumentLoader.ContentSource?
    ) {
        // Consumed by this display whatever it shows, so it never fires later.
        let anchor = pendingPreviewAnchor.flatMap {
            $0.file.standardizedFileURL == file.standardizedFileURL ? $0.fragment : nil
        }
        pendingPreviewAnchor = nil
        findBar.isHidden = true
        invalidateFind()
        savedSymbolOccurrenceByteOffset = nil
        textView.clear()
        readingHeightControl.isHidden = true
        readingHeightControl.isEnabled = false
        cancelSyntaxLoad()
        pendingFocusNavigationOffset = nil
        displayedDocument = nil
        onDocumentChange?(file, nil)
        clearPreview()

        let bytes: [UInt8]
        do {
            if let source {
                bytes = try source(file)
            } else {
                bytes = Array(try Data(contentsOf: file, options: .mappedIfSafe))
            }
        } catch {
            displayPreviewError(openFailureText(file, error))
            return
        }
        defer { previewContentID = ContentID.sha256(of: bytes) }

        let extensionName = file.pathExtension.lowercased()
        if extensionName == "pdf" {
            guard let document = PDFDocument(data: Data(bytes)) else {
                displayPreviewError(localized("main.could.not.open.pdf"))
                return
            }
            let pdfView = PDFView()
            pdfView.document = document
            pdfView.autoScales = true
            pdfView.displayMode = .singlePageContinuous
            pdfView.displaysPageBreaks = true
            pdfView.backgroundColor = readerTheme.backgroundColor
            pdfView.setAccessibilityLabel(localized("main.pdf.preview"))
            previewKind = "PDF"
            previewAccessibilityLabel = localized("main.pdf.preview")
            previewPDFPageCount = document.pageCount
            installPreview(pdfView)
            return
        }

        if let image = NSImage(data: Data(bytes)) {
            let imageView = NSImageView()
            imageView.image = image
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.imageAlignment = .alignCenter
            imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
            imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
            imageView.setContentCompressionResistancePriority(
                .defaultLow,
                for: .horizontal
            )
            imageView.setContentCompressionResistancePriority(
                .defaultLow,
                for: .vertical
            )
            imageView.setAccessibilityLabel(localized("main.image.preview"))
            previewKind = "Image"
            previewAccessibilityLabel = localized("main.image.preview")
            previewImageSize = image.size
            installPreview(imageView)
            return
        }

        guard let string = String(bytes: bytes, encoding: .utf8) else {
            displayPreviewError(localized("main.unsupported.binary"))
            return
        }
        if extensionName == "md" || extensionName == "markdown" || extensionName == "mdx" {
            let render = { (theme: ReaderTheme) in
                MarkdownPreviewRenderer(theme: theme, baseURL: file).render(string)
            }
            guard let attributed = render(readerTheme) else {
                displayPreviewError(localized("main.unsupported.binary"))
                return
            }
            displayPreviewText(
                attributed,
                kind: .markdown,
                accessibilityLabel: localized("main.markdown.preview")
            )
            previewRestyle = render
            if let anchor { scrollPreview(toAnchor: anchor) }
            return
        }
        if extensionName == "ipynb", let notebook = NotebookMarkdown.markdown(fromNotebook: Data(bytes)) {
            let render = { (theme: ReaderTheme) in
                MarkdownPreviewRenderer(theme: theme, baseURL: file).render(notebook)
            }
            if let attributed = render(readerTheme) {
                displayPreviewText(
                    attributed,
                    kind: .markdown,
                    kindName: "Notebook",
                    accessibilityLabel: localized("main.notebook.preview")
                )
                previewRestyle = render
                if let anchor { scrollPreview(toAnchor: anchor) }
                return
            }
        }
        if extensionName == "html" || extensionName == "htm" {
            displayPreviewHTML(string, file: file)
            return
        }
        let firstLine = string.prefix(200).split(separator: "\n", maxSplits: 1).first.map(String.init)
        let format = TextFormat.detect(fileName: file.lastPathComponent, firstLine: firstLine)
        if format == nil, Self.isProsePreview(file) {
            displayPreviewText(
                NSAttributedString(string: string),
                kind: .plainText,
                accessibilityLabel: localized("main.plain.text.preview")
            )
            return
        }
        // Configuration, templates, scripts and unsupported source read as
        // code in a reader of their own: font, palette and folding, without
        // the source reader's navigation, outline or Exact.
        displayCodePreview(file, bytes: bytes, format: format)
    }

    private func displayCodePreview(_ file: URL, bytes: [UInt8], format: TextFormat?) {
        let reader = ReaderTextView(settings: previewSettings, derivedDataStore: previewDerivedDataStore)
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = reader.view
        reader.configureGutter(in: scrollView, lineNumbers: previewSettings.lineNumbers)
        reader.view.setAccessibilityLabel(format.map {
            localizedFormat("main.code.text.preview", $0.displayName)
        } ?? localized("main.plain.text.preview"))
        previewReader = reader
        previewKind = format?.displayName ?? "Plain text"
        previewAccessibilityLabel = reader.view.accessibilityLabel()
        installPreview(scrollView)
        view.layoutSubtreeIfNeeded()
        reader.display(document: TextFormat.previewDocument(bytes: bytes, format: format), fileURL: file)
        previewRenderedText = reader.view.string
    }

    /// Prose documents keep the proportional reading font.
    private static func isProsePreview(_ file: URL) -> Bool {
        let name = file.lastPathComponent
        let extensionName = file.pathExtension.lowercased()
        if ["txt", "text", "rst", "adoc", "asciidoc", "org"].contains(extensionName) { return true }
        return extensionName.isEmpty
            && name.contains(where: \.isLetter)
            && name.allSatisfy { $0.isUppercase || $0 == "_" || $0 == "-" }
    }

    private func displayPreviewText(
        _ attributed: NSAttributedString,
        kind: TextPreviewKind,
        kindName: String? = nil,
        accessibilityLabel: String
    ) {
        let styled = NSMutableAttributedString(attributedString: attributed)
        if styled.length > 0 {
            let fullRange = NSRange(location: 0, length: styled.length)
            styled.enumerateAttribute(.font, in: fullRange) { value, range, _ in
                guard value == nil else { return }
                styled.addAttribute(
                    .font,
                    value: NSFont.systemFont(ofSize: 14),
                    range: range
                )
            }
            styled.enumerateAttribute(.foregroundColor, in: fullRange) {
                value, range, _ in
                guard value == nil else { return }
                styled.addAttribute(
                    .foregroundColor,
                    value: readerTheme.foregroundColor,
                    range: range
                )
            }
        }
        let textView = kind == .plainText ? PlainTextPreviewView() : MarkdownPreviewTextView()
        textView.linkTextAttributes = [
            .foregroundColor: readerTheme.accentColor,
            .cursor: NSCursor.pointingHand,
        ]
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = true
        textView.backgroundColor = readerTheme.backgroundColor
        if kind == .plainText {
            textView.textContainerInset = NSSize(width: 24, height: 24)
        }
        if let markdown = textView as? MarkdownPreviewTextView {
            markdown.show(styled)
        } else {
            textView.textStorage?.setAttributedString(styled)
        }
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.setAccessibilityLabel(accessibilityLabel)
        let scrollView = NSScrollView()
        scrollView.documentView = textView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        var linkCount = 0
        if styled.length > 0 {
            styled.enumerateAttribute(
                .link,
                in: NSRange(location: 0, length: styled.length)
            ) { value, _, _ in
                if value != nil { linkCount += 1 }
            }
        }
        textPreviewKind = kind
        previewKind = kindName ?? (kind == .plainText ? "Plain text" : "Markdown")
        previewRenderedText = textView.string
        previewLinkCount = linkCount
        previewAccessibilityLabel = accessibilityLabel
        installPreview(scrollView)
        view.layoutSubtreeIfNeeded()
        if kind == .plainText {
            configurePlainTextPreview(textView, in: scrollView)
            (textView as? PlainTextPreviewView)?.onWidthChange = { [weak self, weak textView, weak scrollView] width in
                guard let self, let textView, let scrollView else { return }
                self.configurePlainTextPreview(textView, in: scrollView, width: width)
            }
        }
    }

    private func restylePreviewText(_ textView: NSTextView) -> Bool {
        guard let restyle = previewRestyle,
              let storage = textView.textStorage,
              let styled = restyle(readerTheme),
              styled.string == ((textView as? MarkdownPreviewTextView)?.document.string ?? storage.string)
        else { return false }
        let selection = textView.selectedRanges
        let origin = textView.enclosingScrollView?.contentView.bounds.origin
        if let markdown = textView as? MarkdownPreviewTextView {
            markdown.show(styled)
        } else {
            storage.setAttributedString(styled)
            textView.setSelectedRanges(selection, affinity: textView.selectionAffinity, stillSelecting: false)
        }
        if let origin, let scrollView = textView.enclosingScrollView {
            scrollView.contentView.scroll(to: origin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        return true
    }

    private func configurePlainTextPreview(
        _ textView: NSTextView, in scrollView: NSScrollView, width: CGFloat? = nil
    ) {
        guard let container = textView.textContainer,
              let layout = textView.layoutManager else { return }
        let plainTextView = textView as? PlainTextPreviewView
        plainTextView?.isReflowing = true
        defer { plainTextView?.isReflowing = false }
        let selection = textView.selectedRanges
        let affinity = textView.selectionAffinity
        let oldOrigin = scrollView.contentView.bounds.origin
        let wasUnwrapped = textView.isHorizontallyResizable
        if wasUnwrapped { previewUnwrappedX = oldOrigin.x }

        // Keep a local UTF-16 character at the same vertical viewport offset.
        // This preview uses TextKit 1; source/fold projection state does not apply.
        layout.ensureLayout(for: container)
        let point = NSPoint(
            x: max(0, oldOrigin.x - textView.textContainerOrigin.x),
            y: max(0, oldOrigin.y - textView.textContainerOrigin.y)
        )
        let glyph = layout.glyphIndex(for: point, in: container)
        let character = glyph < layout.numberOfGlyphs
            ? layout.characterIndexForGlyph(at: glyph) : nil
        let anchorY = character.map { _ in
            layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY
                + textView.textContainerOrigin.y
        }

        scrollView.hasHorizontalScroller = !previewWrapLines
        scrollView.tile()
        var viewport = scrollView.contentSize
        if let width { viewport.width = width }
        textView.isHorizontallyResizable = !previewWrapLines
        textView.autoresizingMask = previewWrapLines ? [.width] : []
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        container.widthTracksTextView = previewWrapLines
        textView.setFrameSize(NSSize(width: viewport.width, height: textView.frame.height))
        container.containerSize = NSSize(
            width: previewWrapLines
                ? max(1, viewport.width - 2 * textView.textContainerInset.width)
                : .greatestFiniteMagnitude,
            height: .greatestFiniteMagnitude
        )
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        textView.setFrameSize(NSSize(
            width: previewWrapLines ? viewport.width
                : max(viewport.width, ceil(used.maxX) + 2 * textView.textContainerInset.width),
            height: max(viewport.height, ceil(used.maxY) + 2 * textView.textContainerInset.height)
        ))
        textView.setSelectedRanges(selection, affinity: affinity, stillSelecting: false)
        var y = oldOrigin.y
        if let character, let anchorY {
            let newGlyph = layout.glyphIndexForCharacter(at: character)
            y += layout.lineFragmentRect(forGlyphAt: newGlyph, effectiveRange: nil).minY
                + textView.textContainerOrigin.y - anchorY
        }
        let restored = NSPoint(
            x: previewWrapLines ? 0 : min(previewUnwrappedX, max(0, textView.frame.width - viewport.width)),
            y: min(max(0, y), max(0, textView.frame.height - viewport.height))
        )
        scrollView.contentView.scroll(to: restored)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private func displayPreviewHTML(_ html: String, file: URL) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.underPageBackgroundColor = readerTheme.backgroundColor
        webView.setAccessibilityLabel(localized("main.html.preview"))
        previewKind = "HTML"
        previewAccessibilityLabel = localized("main.html.preview")
        previewHTMLJavaScriptEnabled = configuration
            .defaultWebpagePreferences.allowsContentJavaScript
        previewHTMLDataStorePersistent = false
        previewHTMLContentSecurityPolicy = Self.previewContentSecurityPolicy
        previewHTMLSource = html
        previewHTMLBaseURL = file
        previewHTMLFinished = false
        previewHTMLLoadError = nil
        installPreview(webView)
        htmlInitialNavigationAllowed = true
        webView.loadHTMLString(
            htmlPreviewMarkup(html),
            baseURL: file
        )
    }

    private func htmlPreviewMarkup(_ html: String) -> String {
        let style = "<style>body { color: \(cssColor(readerTheme.foregroundColor)); "
            + "background-color: \(cssColor(readerTheme.backgroundColor)); "
            + "font-family: -apple-system, BlinkMacSystemFont, sans-serif; }</style>"
        let meta = "<meta http-equiv=\"Content-Security-Policy\" content=\""
            + Self.previewContentSecurityPolicy + "\">"
        guard let headStart = html.range(
            of: "<head",
            options: [.caseInsensitive]
        ), let headEnd = html[headStart.upperBound...].firstIndex(of: ">") else {
            return "<head>\(meta)\(style)</head>\(html)"
        }
        let insertion = html.index(after: headEnd)
        return String(html[..<insertion]) + meta + style + String(html[insertion...])
    }

    private func cssColor(_ color: NSColor) -> String {
        let resolved = color.usingColorSpace(.deviceRGB) ?? .black
        return String(
            format: "#%02x%02x%02x",
            Int(resolved.redComponent * 255),
            Int(resolved.greenComponent * 255),
            Int(resolved.blueComponent * 255)
        )
    }

    private func displayPreviewError(_ message: String) {
        let errorLabel = NSTextField(labelWithString: message)
        errorLabel.alignment = .center
        // Pinned to the preview area on all sides: a label's default
        // hugging outranks the window's size and would shrink the window
        // to one line.
        errorLabel.setContentHuggingPriority(.defaultLow, for: .vertical)
        errorLabel.textColor = readerTheme.chromeSecondaryColor
        errorLabel.setAccessibilityLabel(localizedFormat("main.preview.failure", message))
        previewKind = "Error"
        previewRenderedText = message
        previewAccessibilityLabel = localizedFormat("main.preview.failure", message)
        installPreview(errorLabel)
    }

    var currentReadingSetScrollOffset: Double? {
        displayedReadingSetKey == nil ? nil : readingSetView.scrollOffset
    }

    func setReadingSetScrollOffsetForSelfTest(_ offset: Double) {
        readingSetView.restoreScrollOffset(offset)
    }

    var selfTestReadingSetState: (
        visible: Bool,
        title: String,
        subtitle: String,
        emptyVisible: Bool,
        cardCount: Int,
        cardFrames: [NSRect],
        cardAccessibility: [(String, String)],
        code: [(String, Bool, Bool)],
        codeGeometry: [(String, Bool, Bool)],
        actions: [[(String, Bool, Bool)]]
    ) {
        (
            !readingSetView.isHidden,
            readingSetView.selfTestTitle,
            readingSetView.selfTestSubtitle,
            readingSetView.selfTestEmptyVisible,
            readingSetView.selfTestCardCount,
            readingSetView.selfTestCardFrames,
            readingSetView.selfTestCardAccessibility,
            readingSetView.selfTestCodeState,
            readingSetView.selfTestCodeGeometry,
            readingSetView.selfTestActionState
        )
    }

    func restoreReadingSetScrollOffset(_ offset: Double?) {
        guard displayedReadingSetKey != nil else { return }
        readingSetView.restoreScrollOffset(offset)
    }

    func display(
        _ file: URL?,
        snapshotID: SnapshotID? = nil,
        source: DocumentLoader.ContentSource? = nil,
        languageMode: LanguageMode? = LanguageMode(language: .rust)
    ) {
        guard !isClosing else { return }
        loadViewIfNeeded()
        guard !isReading(file, snapshotID: snapshotID, languageMode: languageMode) else { return }
        cancelRemoteRead()
        guard !isDisplaying(file, snapshotID: snapshotID, languageMode: languageMode) else { return }
        if remoteGeneration != nil, let file, let source {
            // Never hand a transport-backed source to synchronous AppKit code.
            // Clear the old document before the selection can act on its text.
            if file != displayedFile {
                displayLoaded(nil, snapshotID: nil, source: nil, languageMode: nil)
                label.stringValue = localized("main.loading.files")
            }
            let task = Task { [weak self] in
                let result = await Self.readRemote(file, source: source)
                guard let self, !Task.isCancelled, !self.isClosing else { return }
                self.remoteRead = nil
                let resume = self.afterRemoteRead
                self.afterRemoteRead = nil
                self.displayLoaded(file, snapshotID: snapshotID, source: { _ in try result.get() },
                                   languageMode: languageMode)
                resume?((try? result.get()) != nil)
            }
            remoteRead = (file, snapshotID, languageMode, task)
            return
        }
        displayLoaded(file, snapshotID: snapshotID, source: source, languageMode: languageMode)
    }

    func isDisplaying(_ file: URL?, snapshotID: SnapshotID?, languageMode: LanguageMode?) -> Bool {
        file == displayedFile && snapshotID == displayedSnapshotID
            && languageMode == displayedLanguageMode && loadedRemoteGeneration == remoteGeneration
    }

    private func isReading(_ file: URL?, snapshotID: SnapshotID?, languageMode: LanguageMode?) -> Bool {
        guard let remoteRead else { return false }
        return file == remoteRead.file && snapshotID == remoteRead.snapshot && languageMode == remoteRead.mode
    }

    /// Shows `file`, already on screen, as another version has it. The same
    /// bytes keep the reader as it is; new ones land where `landing` says.
    func reload(
        _ file: URL,
        snapshotID: SnapshotID?,
        source: DocumentLoader.ContentSource?,
        languageMode: LanguageMode?,
        landing: @escaping (ReaderDocument) -> UInt32
    ) {
        // Asked again while the host answers: a jump made meanwhile keeps its landing.
        guard !isReading(file, snapshotID: snapshotID, languageMode: languageMode) else { return }
        let previous = displayedDocument?.contentID
        display(file, snapshotID: snapshotID, source: source, languageMode: languageMode)
        let land = { [weak self] in
            guard let self, let document = displayedDocument, document.contentID != previous else { return }
            revealLoaded(landing(document))
        }
        if remoteRead != nil {
            afterRemoteRead = { success in if success { land() } }
        } else {
            land()
        }
    }

    @concurrent
    static func readRemote(_ file: URL, source: DocumentLoader.ContentSource) async -> Result<[UInt8], Error> {
        Result {
            try Task.checkCancellation()
            return try source(file)
        }
    }

    /// The right-hand reader shows the file at whatever version is picked,
    /// so there a missing file is a fact about the version.
    private func openFailureText(_ file: URL, _ error: any Error) -> String {
        let missing = showsCompareControls && (error as? CocoaError)?.code == .fileReadNoSuchFile
        return localizedFormat(missing ? "main.split.missing" : "main.open.failure", file.lastPathComponent)
    }

    private func displayLoaded(
        _ file: URL?, snapshotID: SnapshotID?, source: DocumentLoader.ContentSource?, languageMode: LanguageMode?
    ) {
        loadedRemoteGeneration = remoteGeneration
        // A new snapshot with the same bytes (index refresh, a version that
        // did not touch this file) keeps the reader as it is: redisplaying
        // resets the caret and the laid-out geometry, so the viewport could
        // only come back line-aligned over estimated positions. Previews keep
        // their scroll and Markdown folds the same way.
        if let file, file == displayedFile, languageMode == displayedLanguageMode,
           let contentID = displayedDocument?.contentID ?? previewContentID,
           let bytes = try? source.map({ try $0(file) })
               ?? Array(Data(contentsOf: file, options: .mappedIfSafe)),
           ContentID.sha256(of: bytes) == contentID
        {
            displayedSnapshotID = snapshotID
            if let anchor = pendingPreviewAnchor,
               anchor.file.standardizedFileURL == file.standardizedFileURL {
                pendingPreviewAnchor = nil
                scrollPreview(toAnchor: anchor.fragment)
            }
            return
        }
        // Same file, new bytes: a replaced skeleton keeps the source line on top.
        let keptSkeletonLine = isShowingSkeleton && file == displayedFile ? topSourceLine() : nil
        displayedReadingSetKey = nil
        readingSetView.isHidden = true
        setCodeViewHidden(false)
        readingHeightControl.isHidden = false
        readingHeightControl.isEnabled = false
        let rerunFind = !findBar.isHidden
        if rerunFind {
            invalidateFind()
            savedSymbolOccurrenceByteOffset = nil
            textView.setFindMatches([], selectedIndex: nil)
        }
        displayedFile = file
        updatePathControl()
        if !showsCompareControls {
            fileNameLabel.stringValue = file?.lastPathComponent ?? ""
        }
        displayedSnapshotID = snapshotID
        displayedLanguageMode = languageMode
        contextMenuOffset = nil
        readingPositionTask?.cancel()
        readingPositionTask = nil
        cancelSyntaxLoad()
        pendingFocusNavigationOffset = nil
        loadGeneration &+= 1
        let generation = loadGeneration
        onOutlineChange?([])
        scopeHeaderByteOffset = nil
        hideScopeHeader()

        guard let file else {
            findBar.isHidden = true
            findStatusLabel.stringValue = ""
            displayedDocument = nil
            clearPreview()
            label.stringValue = localized("main.select.a.file.to.read.p.to.open")
            label.isHidden = false
            textView.clear()
            hideScopeHeader()
            // No file displayed: the source-only reading height controls
            // leave with it (§3.1 no-project surface).
            readingHeightControl.isHidden = true
            refreshSkeleton()
            return
        }

        // ponytail: minified JavaScript (one huge line) stalls TextKit with
        // syntax spans; past the preview's colouring limit it stays the plain
        // preview. Bytes, not UTF-16 units: a few non-ASCII files fall back early.
        guard let languageMode,
              languageMode.language != .javascript
                || (try? source.map { try $0(file) } ?? Array(Data(contentsOf: file, options: .mappedIfSafe)))
                    .map({ $0.count <= CodeSnippetHighlighter.snippetUTF16Limit }) == true
        else {
            displayPreview(file, source: source)
            return
        }

        clearPreview()
        do {
            let activeLoader = source.map { DocumentLoader(source: $0) } ?? loader
            let loaded = try activeLoader.load(
                file: file,
                languageMode: languageMode
            )
            displayedDocument = loaded.document
            readingHeightControl.isEnabled = true
            onDocumentChange?(file, loaded.document)
            label.isHidden = true
            // NSTextView already tracks its clip. Forcing the frame to the clip
            // left a same-content redisplay one screen tall whenever TextKit saw
            // no content-size change, so the next restore clamped to the top.
            view.layoutSubtreeIfNeeded()
            textView.display(document: loaded.document, fileURL: file)
            renderScopeHeader(at: textView.byteOffset(
                forCharacterIndex: textView.view.selectedRange().location
            ))
            if rerunFind { scheduleFind(immediate: true) }
            onOutlineChange?(loaded.document.outlineFacets)
            textView.view.textLayoutManager?
                .textViewportLayoutController.layoutViewport()
            refreshSkeleton(landingOn: keptSkeletonLine)
            if loaded.tier != .regular {
                syntaxLoadPending = true
                syntaxTask = activeLoader.loadSyntax(for: loaded.document) { [weak self] result in
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.loadGeneration == generation,
                              self.displayedLanguageMode == languageMode
                        else { return }
                        self.syntaxLoadPending = false
                        switch result {
                        case let .success(document):
                            self.displayedDocument = document
                            self.onDocumentChange?(file, document)
                            let wasFocused = self.textView.isFocusMode
                            let focusOffset = self.pendingFocusNavigationOffset
                            self.pendingFocusNavigationOffset = nil
                            self.textView.updateSyntax(
                                document: document,
                                focusByteOffset: focusOffset
                            )
                            self.renderScopeHeader(at: self.textView.byteOffset(
                                forCharacterIndex:
                                    self.textView.view.selectedRange().location
                            ))
                            if wasFocused,
                               let focusOffset,
                               self.textView.isFocusMode
                            {
                                _ = self.textView.followFocusForExplicitNavigation(
                                    to: focusOffset
                                )
                            }
                            if wasFocused && !self.textView.isFocusMode {
                                self.onNotice?(localized("main.focus.ended.no.enclosing.scope"))
                                self.refreshSkeleton()
                            }
                            self.onOutlineChange?(document.outlineFacets)
                        case .failure:
                            self.pendingFocusNavigationOffset = nil
                            if self.textView.isFocusMode {
                                _ = self.textView.exitFocusMode()
                                self.onNotice?(localized("main.focus.ended.syntax.unavailable"))
                                self.refreshSkeleton()
                            }
                            self.label.stringValue = localized("main.syntax.highlighting.failed")
                            self.label.isHidden = false
                            self.hideScopeHeader()
                        }
                    }
                }
            }
        } catch {
            if rerunFind {
                textView.setFindMatches([], selectedIndex: nil)
                renderFindStatus()
            }
            displayedDocument = nil
            onDocumentChange?(file, nil)
            label.stringValue = openFailureText(file, error)
            label.isHidden = false
            textView.clear()
            hideScopeHeader()
            refreshSkeleton()
        }
    }

    func navigate(
        to file: URL,
        byteOffset: UInt32,
        snapshotID: SnapshotID? = nil,
        source: DocumentLoader.ContentSource? = nil,
        languageMode: LanguageMode? = LanguageMode(language: .rust)
    ) {
        display(
            file,
            snapshotID: snapshotID,
            source: source,
            languageMode: languageMode
        )
        if remoteRead != nil {
            afterRemoteRead = { [weak self] success in if success { self?.revealLoaded(byteOffset) } }
            return
        }
        revealLoaded(byteOffset)
    }

    private func revealLoaded(_ byteOffset: UInt32) {
        if textView.isFocusMode {
            if syntaxLoadPending {
                pendingFocusNavigationOffset = byteOffset
            } else if !textView.followFocusForExplicitNavigation(to: byteOffset) {
                onNotice?(localized("main.focus.ended.no.enclosing.scope"))
            }
        }
        if isShowingSkeleton {
            // Covered by the skeleton, the source reader only keeps the place:
            // no find indicator or landing mark there; the skeleton shows the landing.
            textView.restore(scrollByteOffset: byteOffset, selectionByteOffset: byteOffset)
        } else {
            textView.reveal(byteOffset: byteOffset)
            _ = textView.activate(atByteOffset: byteOffset)
        }
        // A jump moves the place; leaving no longer goes back to the old one.
        skeletonReturn = nil
        refreshSkeleton(landingOn: sourceLineNumber(at: byteOffset), marksLanding: true)
        onSelectionChange?(byteOffset)
        onReadingPositionChange?(byteOffset)
    }

    func restoreReadingPosition(
        scrollByteOffset: UInt32?,
        selectionByteOffset: UInt32?
    ) {
        if remoteRead != nil {
            afterRemoteRead = { [weak self] success in
                guard success else { return }
                self?.restoreReadingPosition(scrollByteOffset: scrollByteOffset, selectionByteOffset: selectionByteOffset)
            }
            return
        }
        let generation = loadGeneration
        let languageMode = displayedLanguageMode
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  loadGeneration == generation,
                  displayedLanguageMode == languageMode
            else { return }
            // Already at that line (an index refresh that kept the document):
            // keep the exact offset instead of re-aligning the line to the top.
            let line = { (offset: UInt32?) in
                offset.flatMap { self.displayedDocument?.lineTable.lineColumn(at: $0)?.line }
            }
            let keepsViewport = scrollByteOffset != nil
                && line(scrollByteOffset) == line(textView.firstVisibleByteOffset())
            textView.restore(
                scrollByteOffset: keepsViewport ? nil : scrollByteOffset,
                selectionByteOffset: selectionByteOffset
            )
            if isShowingSkeleton, let target = scrollByteOffset.flatMap(sourceLineNumber(at:)),
               target != skeletonTopSourceLine()
            {
                refreshSkeleton(landingOn: target)
            }
        }
    }

    func currentReadingPosition(fallbackByteOffset: UInt32? = nil) -> (
        file: URL,
        contentID: ContentID,
        byteOffset: UInt32,
        line: UInt32,
        column: UInt32,
        symbolAnchor: String?
    )? {
        guard displayedFile != nil,
              let document = displayedDocument
        else { return nil }
        let top = isShowingSkeleton
            ? topSourceLine().flatMap { sourceLineStart($0) }
            : textView.firstVisibleByteOffset()
        let byteOffset = min(
            top ?? fallbackByteOffset ?? 0,
            UInt32(clamping: document.bytes.count)
        )
        return readingPosition(at: byteOffset)
    }

    func readingPosition(at byteOffset: UInt32?) -> (
        file: URL,
        contentID: ContentID,
        byteOffset: UInt32,
        line: UInt32,
        column: UInt32,
        symbolAnchor: String?
    )? {
        guard let byteOffset,
              let file = displayedFile,
              let document = displayedDocument,
              document.byteUTF16Map.utf16Offset(forByte: Int(byteOffset)) != nil
        else { return nil }
        guard let coordinate = document.lineTable.lineColumn(at: byteOffset) else {
            return nil
        }
        return (
            file: file,
            contentID: document.contentID,
            byteOffset: byteOffset,
            line: coordinate.line,
            column: coordinate.column,
            symbolAnchor: document.symbolAnchor(at: byteOffset)
        )
    }

    private func scheduleReadingPositionChange() {
        guard readingPositionTask == nil else { return }
        readingPositionTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            readingPositionTask = nil
            guard let offset = currentReadingPosition()?.byteOffset else { return }
            onReadingPositionChange?(offset)
            let anchor = isShowingSkeleton
                ? skeletonReader?.followAnchorByteOffset().flatMap(skeletonSourceLine(at:)).flatMap { sourceLineStart($0) }
                : textView.followAnchorByteOffset()
            if let anchor {
                onOutlineFollowPositionChange?(anchor)
            }
        }
    }

    @objc private func showCallers(_ sender: Any?) {
        showRelation(.callers)
    }

    @objc private func showCalls(_ sender: Any?) {
        showRelation(.calls)
    }

    @objc private func showImplementations(_ sender: Any?) {
        showRelation(.implementations)
    }

    @objc private func showReferences(_ sender: Any?) {
        showRelation(.references)
    }

    @objc private func copyPathLine(_ sender: Any?) {
        guard let location = contextMenuLocation() else { return }
        onCopyPathLine?(location.file, location.line)
    }

    @objc private func openInDash(_ sender: Any?) {
        guard let offset = contextMenuOffset, let document = displayedDocument,
              let identifier = textView.identifier(atByteOffset: offset)
        else { return }
        onOpenInDash?(identifier, offset, document)
    }

    @objc private func traceFromMenu(_ sender: Any?) {
        guard let location = contextMenuLocation() else { return }
        let clicked = Int(location.line)
        if let span = textView.selectedSourceSpan, (span.startLine...span.endLine).contains(clicked) {
            onTraceHistory?(span.startLine, "fn")
        } else {
            onTraceHistory?(clicked, "fn")
        }
    }

    @objc private func collectSource(_ sender: Any?) {
        guard let file = displayedFile, let document = displayedDocument, !isShowingSkeleton,
              let span = textView.selectedSourceSpan ?? textView.caretSymbolSpan,
              let onCollectSource else { NSSound.beep(); return }
        onCollectSource(file, document, span.startLine, span.endLine)
    }

    @objc private func askAIFromMenu(_ sender: Any?) { onAskAI?() }

    /// What asking AI is about: the selection, else the declaration at the
    /// caret; with the rect in `view` to anchor the ask box at.
    func aiAskTarget() -> (file: URL, span: ReaderTextView.SourceSpan, anchor: NSRect, view: NSView)? {
        guard displayedDocument != nil, let file = displayedFile, !isShowingSkeleton,
              let span = (textView.view.selectedRange().length >= ReaderTextView.askMinimumSelection
                  ? textView.selectedSourceSpan : nil) ?? textView.caretSymbolSpan,
              let anchor = textView.selectionAnchorRect
        else { return nil }
        return (file, span, anchor, textView.view)
    }

    @objc private func showInDocsPanel(_ sender: Any?) {
        guard let offset = contextMenuOffset, let document = displayedDocument,
              let identifier = textView.identifier(atByteOffset: offset)
        else { return }
        onShowInDocsPanel?(identifier, offset, document)
    }

    @objc private func revealInFinder(_ sender: Any?) {
        guard let location = contextMenuLocation(),
              FileManager.default.fileExists(atPath: location.file.path)
        else { return }
        onRevealInFinder?(location.file)
    }

    private func highlightSwatch(slot: UInt8) -> NSImage {
        let fill = readerTheme.highlightColor(slot: slot)
        let stroke = readerTheme.chromeDividerColor
        return NSImage(size: NSSize(width: 14, height: 12), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 3, yRadius: 3)
            fill.setFill()
            path.fill()
            stroke.setStroke()
            path.stroke()
            return true
        }
    }

    private func contextMenuLocation() -> (file: URL, line: UInt32)? {
        guard let contextMenuOffset,
              let file = displayedFile,
              let document = displayedDocument,
              let line = document.lineTable.lineColumn(
                  at: contextMenuOffset
              )?.line
        else { return nil }
        return (file, line)
    }

    private func showRelation(_ direction: RelationTreeModel.Direction) {
        guard let contextMenuOffset else { return }
        onShowRelation?(contextMenuOffset, direction)
    }

}

// MARK: - Overview skeleton

extension ReaderViewController {
    /// The skeleton overlay is up: the skeleton, or blank while it distils.
    /// Caret- and selection-driven source commands are unavailable then.
    var isShowingSkeleton: Bool { !skeletonScrollView.isHidden }

    /// The one entry point that shows, replaces in place or hides the
    /// Overview skeleton. It shows for a Rust, Python or TypeScript file at Overview,
    /// out of focus, whose skeleton is not empty; otherwise the source
    /// reader shows. With `sourceLine` the viewport lands on it (on the
    /// skeleton row the line map picks, or on that source line); without
    /// it the viewport stays put, and a new skeleton starts at its top.
    ///
    /// With Jev scoring on for the file, saved scores give the scored
    /// skeleton at once; without them the rule skeleton shows and the file
    /// is sent, and the scored skeleton replaces it in place on success.
    func refreshSkeleton(
        landingOn sourceLine: Int? = nil, marksLanding: Bool = false, returningTo anchor: ViewportAnchor? = nil
    ) {
        guard let reader = skeletonReader else { return }
        guard let document = displayedDocument, let file = displayedFile, scrollView?.isHidden == false,
              textView.readingHeightLevel == .overview, !textView.isFocusMode,
              [.rust, .python, .typescript, .javascript, .go].contains(document.languageMode.language)
        else { return hideSkeleton(landingOn: sourceLine, returningTo: anchor) }
        // The place to go back to belongs to one content.
        if skeletonReturn?.contentID != document.contentID { skeletonReturn = nil }
        if scoringTask?.source != SkeletonSource(document) { cancelScoring() }
        let scoring = scoringAllowed(for: file)
        guard let entry = skeletonEntry(for: document, scoring: scoring, landingOn: sourceLine, marksLanding: marksLanding)
        else { return }
        guard let overview = entry.overview else { return hideSkeleton(landingOn: sourceLine) }
        let replaced = shownSkeleton?.overview.document !== overview.document
        if replaced {
            reader.gutterLabels = overview.map.ranges.map { $0?.lowerBound }
            reader.display(document: overview.document)
            shownSkeleton = (document.contentID, overview)
            shownSkeletonScorer = entry.scored ? overviewScoring?.service() : nil
        }
        skeletonPendingLabel.isHidden = true
        showSkeletonOverlay()
        if scoring, !entry.scored { startScoring(document) }
        updateSkeletonSourceIcon()
        let lineStarts = overview.document.lineTable.lineStarts
        guard let row = sourceLine.flatMap(overview.map.row(forSourceLine:)) ?? (replaced ? 0 : nil),
              lineStarts.indices.contains(row)
        else { return }
        view.layoutSubtreeIfNeeded()
        reader.restore(scrollByteOffset: lineStarts[row], selectionByteOffset: lineStarts[row])
        if marksLanding { reader.markNavigationLanding(at: lineStarts[row]) }
    }

    /// The skeleton to show: scored when scoring is on and scores are saved,
    /// else by the rules. A regular file distils in this turn, like the
    /// syntax load, so there is never a blank frame; a large one distils off
    /// the main thread and gives nil meanwhile.
    private func skeletonEntry(
        for document: ReaderDocument, scoring: Bool, landingOn sourceLine: Int?, marksLanding: Bool
    ) -> SkeletonEntry? {
        let language = document.languageMode.language
        let source = SkeletonSource(document)
        func cached(scored: Bool) -> SkeletonEntry? {
            guard let index = skeletonCache.lastIndex(where: { $0.source == source && $0.scored == scored })
            else { return nil }
            let entry = skeletonCache.remove(at: index)
            skeletonCache.append(entry)
            return entry
        }
        if scoring, let entry = cached(scored: true) { return entry }
        let scores = scoring ? overviewScoring.flatMap {
            $0.cache.scores(contentHash: document.contentID.hex, language: language, variant: document.languageMode.variant, service: $0.service())
        } : nil
        if scores == nil, let entry = cached(scored: false) { return entry }
        guard FileTier(lineCount: document.lineTable.lineStarts.count) == .regular else {
            awaitSkeleton(for: document, scores: scores, landingOn: sourceLine, marksLanding: marksLanding)
            return nil
        }
        skeletonTask?.task.cancel()
        skeletonTask = nil
        pendingSkeletonLanding = nil
        let entry = SkeletonEntry(
            source: source, scored: scores != nil,
            overview: SkeletonOverview(source: document, scores: scores ?? [:])
        )
        remember(entry)
        return entry
    }

    // ponytail: eight entries cover switching between a few tabs at Overview.
    private func remember(_ entry: SkeletonEntry) {
        skeletonCache.removeAll { $0.source == entry.source && $0.scored == entry.scored }
        skeletonCache.append(entry)
        if skeletonCache.count > 8 { skeletonCache.removeFirst() }
    }

    /// Jev scoring needs a saved key and a file inside the project that its
    /// rules do not exclude; then saved scores are used and the file may be
    /// sent. Otherwise the skeleton follows the rules alone.
    private func scoringAllowed(for file: URL) -> Bool {
        guard let scoring = overviewScoring else { return false }
        let revision = scoring.keyRevision()
        if scoringKey?.revision != revision {
            // A new key or another service: content that failed before is tried
            // again, and skeletons the earlier one scored are not shown as this one's.
            scoringKey = (revision, scoring.isConfigured())
            scoringSkipped = []
            skeletonCache.removeAll { $0.scored }
        }
        return scoringKey?.configured == true && scoring.allows(file)
    }

    /// Sends the shown file's questions, once per content until the key
    /// changes; meanwhile the rule skeleton shows with a corner indicator.
    private func startScoring(_ document: ReaderDocument) {
        let source = SkeletonSource(document)
        guard let scoring = overviewScoring, scoringTask?.source != source,
              !scoringSkipped.contains(source), shownSkeleton?.source == document.contentID
        else { return }
        scoringIndicator.isHidden = false
        scoringRuns += 1
        let run = scoringRuns
        let service = scoring.service()
        scoringTask = (source, run, Task { [weak self] in
            let outcome = await Self.score(document, with: scoring, service: service)
            self?.finishScoring(outcome, for: document, run: run)
        })
    }

    private enum ScoringOutcome: Sendable {
        case scored(SkeletonOverview?)
        /// Too large to send, or nothing to ask.
        case notAsked
        case failed(any Error)
        case cancelled
    }

    /// Off the main thread: builds the questions, asks, saves the scores and
    /// distils with them.
    private nonisolated static func score(
        _ document: ReaderDocument, with scoring: OverviewScoring, service: SkeletonQuestions.Service
    ) async -> ScoringOutcome {
        // Switching files refreshes once more for the file being left; that
        // request is cancelled before it runs and must not go out.
        guard !Task.isCancelled else { return .cancelled }
        let language = document.languageMode.language
        guard let questions = SkeletonQuestions(
            bytes: document.bytes, language: language, variant: document.languageMode.variant, service: service
        ) else { return .notAsked }
        do {
            let scores = try await scoring.score(questions)
            scoring.cache.save(scores, contentHash: document.contentID.hex, language: language, variant: document.languageMode.variant, service: service)
            return .scored(SkeletonOverview(source: document, scores: scores))
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed(error)
        }
    }

    private func finishScoring(_ outcome: ScoringOutcome, for document: ReaderDocument, run: Int) {
        // Leaving Overview or another content cancelled it: a late result
        // never lands, on this file or another, nor ends a newer request.
        guard scoringTask?.run == run else { return }
        scoringTask = nil
        scoringIndicator.isHidden = true
        switch outcome {
        case .scored(let overview):
            let line = topSourceLine()
            remember(SkeletonEntry(source: SkeletonSource(document), scored: true, overview: overview))
            refreshSkeleton(landingOn: line)
        case .notAsked:
            scoringSkipped.insert(SkeletonSource(document))
        case .failed(let error):
            scoringSkipped.insert(SkeletonSource(document))
            onNotice?(Self.scoringFailure(error))
        case .cancelled:
            break
        }
        updateSkeletonSourceIcon()
    }

    /// Sparkles for a scored skeleton, a list for the rules alone; hidden
    /// while the request runs, whose indicator takes the corner.
    private func updateSkeletonSourceIcon() {
        guard isShowingSkeleton, let shown = shownSkeleton, scoringIndicator.isHidden
        else { return skeletonSourceIcon.isHidden = true }
        let tip = if let scorer = shownSkeletonScorer {
            localizedFormat("main.overview.source.scored", localized("settings.scoring.service.\(scorer.rawValue)"))
        } else if scoringSkipped.contains(where: { $0.contentID == shown.source }) {
            localized("main.overview.source.rules.unscored")
        } else {
            localized("main.overview.source.rules")
        }
        skeletonSourceIcon.image = NSImage(
            systemSymbolName: shownSkeletonScorer == nil ? "list.bullet.indent" : "sparkles", accessibilityDescription: tip
        )
        skeletonSourceIcon.toolTip = tip
        skeletonSourceIcon.isHidden = false
    }

    private static func scoringFailure(_ error: any Error) -> String {
        switch error as? ScoringClient.Failure {
        case .notConfigured?, .status(401)?, .status(403)?: localized("main.overview.refine.unauthorized")
        case .transport?: localized("main.overview.refine.network")
        case .status(let status)? where status == 429 || status >= 500: localized("main.overview.refine.busy")
        default: localized("main.overview.refine.failed")
        }
    }

    private func cancelScoring() {
        scoringTask?.task.cancel()
        scoringTask = nil
        scoringIndicator.isHidden = true
    }

    fileprivate func installSkeletonReader() {
        let reader = ReaderTextView(settings: previewSettings, derivedDataStore: previewDerivedDataStore)
        skeletonScrollView.hasVerticalScroller = true
        skeletonScrollView.hasHorizontalScroller = true
        skeletonScrollView.documentView = reader.view
        skeletonScrollView.translatesAutoresizingMaskIntoConstraints = false
        reader.configureGutter(in: skeletonScrollView, lineNumbers: previewSettings.lineNumbers)
        reader.onGutterLineClick = { [weak self] line in self?.openSourceLine(fromSkeletonLine: line) }
        reader.onViewportChange = { [weak self] in self?.scheduleReadingPositionChange() }
        reader.onUserCaretChange = { [weak self] offset in
            guard let self else { return }
            let source = skeletonSourceOffsets(at: offset)
            onSkeletonCaret?(source.symbol, source.line, false)
        }
        // A plain click reports no caret change, as in the source reader.
        reader.onClick = { [weak self, weak reader] index, modifiers in
            guard let self, modifiers.intersection([.command, .option, .control, .shift]).isEmpty,
                  let offset = reader?.byteOffset(forCharacterIndex: index)
            else { return }
            let source = skeletonSourceOffsets(at: offset)
            onSkeletonCaret?(source.symbol, source.line, true)
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        let copy = NSMenuItem(title: localized("app.menu.copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "")
        copy.target = reader.view
        menu.addItem(copy)
        let open = NSMenuItem(
            title: localized("main.overview.open.line"),
            action: #selector(openSkeletonLineFromMenu(_:)),
            keyEquivalent: ""
        )
        open.target = self
        menu.addItem(open)
        reader.view.menu = menu
        reader.onContextMenu = { [weak self, weak reader] index in
            guard let self, let reader else { return }
            skeletonMenuLine = reader.byteOffset(forCharacterIndex: index)
                .flatMap { reader.displayedLineTable?.lineColumn(at: $0) }
                .map { Int($0.line) }
            copy.isEnabled = reader.view.selectedRange().length > 0
            open.isEnabled = skeletonMenuLine.flatMap { shownSkeleton?.overview.map.label(ofRow: $0 - 1) } != nil
        }
        // Over the source reader and its overview ruler, whose marks are
        // source positions; under previews, reading sets and notices.
        readerArea.addSubview(skeletonScrollView)
        NSLayoutConstraint.activate([
            skeletonScrollView.leadingAnchor.constraint(equalTo: readerArea.leadingAnchor),
            skeletonScrollView.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor),
            skeletonScrollView.topAnchor.constraint(equalTo: readerArea.topAnchor),
            skeletonScrollView.bottomAnchor.constraint(equalTo: readerArea.bottomAnchor),
        ])
        skeletonPendingLabel.textColor = .secondaryLabelColor
        skeletonPendingLabel.translatesAutoresizingMaskIntoConstraints = false
        skeletonPendingLabel.isHidden = true
        readerArea.addSubview(skeletonPendingLabel)
        NSLayoutConstraint.activate([
            skeletonPendingLabel.centerXAnchor.constraint(equalTo: readerArea.centerXAnchor),
            skeletonPendingLabel.centerYAnchor.constraint(equalTo: readerArea.centerYAnchor),
        ])
        // Floats in the corner, clear of the scroller, so nothing moves.
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        let refining = NSTextField(labelWithString: localized("main.overview.refining"))
        refining.textColor = .secondaryLabelColor
        refining.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        scoringIndicator.setViews([spinner, refining], in: .leading)
        scoringIndicator.spacing = 6
        scoringIndicator.edgeInsets = NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8)
        scoringIndicator.wantsLayer = true
        scoringIndicator.layer?.cornerRadius = 6
        scoringIndicator.layer?.backgroundColor = readerTheme.backgroundColor.withAlphaComponent(0.92).cgColor
        scoringIndicator.isHidden = true
        scoringIndicator.translatesAutoresizingMaskIntoConstraints = false
        readerArea.addSubview(scoringIndicator)
        NSLayoutConstraint.activate([
            scoringIndicator.topAnchor.constraint(equalTo: readerArea.topAnchor, constant: 8),
            scoringIndicator.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor, constant: -24),
        ])
        skeletonSourceIcon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        skeletonSourceIcon.contentTintColor = .secondaryLabelColor
        skeletonSourceIcon.wantsLayer = true
        skeletonSourceIcon.layer?.cornerRadius = 6
        skeletonSourceIcon.layer?.backgroundColor = readerTheme.backgroundColor.withAlphaComponent(0.92).cgColor
        skeletonSourceIcon.isHidden = true
        skeletonSourceIcon.translatesAutoresizingMaskIntoConstraints = false
        readerArea.addSubview(skeletonSourceIcon)
        NSLayoutConstraint.activate([
            skeletonSourceIcon.topAnchor.constraint(equalTo: readerArea.topAnchor, constant: 8),
            skeletonSourceIcon.trailingAnchor.constraint(equalTo: readerArea.trailingAnchor, constant: -24),
            skeletonSourceIcon.widthAnchor.constraint(equalToConstant: 22),
            skeletonSourceIcon.heightAnchor.constraint(equalToConstant: 22),
        ])
        skeletonReader = reader
    }

    @objc private func openSkeletonLineFromMenu(_ sender: Any?) {
        guard let line = skeletonMenuLine else { return }
        openSourceLine(fromSkeletonLine: line)
    }

    /// Distilling a large file takes a noticeable moment, so it runs off the
    /// main thread; meanwhile the overlay says so rather than show the
    /// source folded.
    private func awaitSkeleton(
        for document: ReaderDocument, scores: [String: Double]?, landingOn sourceLine: Int?, marksLanding: Bool
    ) {
        let source = SkeletonSource(document)
        let scored = scores != nil
        if skeletonTask?.source != source || skeletonTask?.scored != scored {
            skeletonTask?.task.cancel()
            pendingSkeletonLanding = nil
            skeletonTask = (source, scored, Task.detached(priority: .userInitiated) { [weak self] in
                let overview = SkeletonOverview(source: document, scores: scores ?? [:])
                guard !Task.isCancelled else { return }
                await self?.finishSkeleton(overview, for: document, scored: scored)
            })
        }
        if let sourceLine { pendingSkeletonLanding = (sourceLine, marksLanding) }
        // A skeleton of the same content stays up until its replacement lands.
        if let shown = shownSkeleton, shown.source != document.contentID {
            skeletonReader?.clear()
            skeletonReader?.gutterLabels = []
            shownSkeleton = nil
        }
        skeletonPendingLabel.isHidden = shownSkeleton != nil
        showSkeletonOverlay()
        updateSkeletonSourceIcon()
    }

    private func finishSkeleton(_ overview: SkeletonOverview?, for document: ReaderDocument, scored: Bool) {
        let source = SkeletonSource(document)
        guard skeletonTask?.source == source, skeletonTask?.scored == scored else { return }
        skeletonTask = nil
        remember(SkeletonEntry(source: source, scored: scored, overview: overview))
        let landing = pendingSkeletonLanding
        pendingSkeletonLanding = nil
        // No skeleton: the ordinary Overview keeps its own viewport.
        refreshSkeleton(landingOn: overview == nil ? nil : landing?.line, marksLanding: landing?.marks ?? false)
        if skeletonReturn?.contentID == document.contentID, skeletonReturn?.top == nil {
            skeletonReturn?.top = skeletonTopSourceLine()
        }
    }

    /// Overview was just entered from `anchor`; remember it while the skeleton shows.
    private func noteSkeletonEntry(from anchor: ViewportAnchor) {
        guard isShowingSkeleton, let document = displayedDocument else { return }
        // Nil top while a large file distils: filled in when the skeleton lands.
        skeletonReturn = (document.contentID, anchor, skeletonTopSourceLine())
    }

    /// The remembered place, if the skeleton still shows the row it landed on.
    private func untouchedSkeletonReturn() -> ViewportAnchor? {
        guard isShowingSkeleton, let entry = skeletonReturn, entry.contentID == displayedDocument?.contentID,
              let top = entry.top, top == skeletonTopSourceLine()
        else { return nil }
        return entry.anchor
    }

    private func showSkeletonOverlay() {
        guard skeletonScrollView.isHidden, let reader = skeletonReader else { return }
        skeletonScrollView.isHidden = false
        closeFindBar()
        hideScopeHeader()
        if view.window?.firstResponder === textView.view { view.window?.makeFirstResponder(reader.view) }
    }

    private func hideSkeleton(landingOn sourceLine: Int?, returningTo anchor: ViewportAnchor? = nil) {
        skeletonTask?.task.cancel()
        skeletonTask = nil
        pendingSkeletonLanding = nil
        skeletonReturn = nil
        cancelScoring()
        skeletonSourceIcon.isHidden = true
        skeletonPendingLabel.isHidden = true
        guard !skeletonScrollView.isHidden else { return }
        skeletonScrollView.isHidden = true
        if let reader = skeletonReader, view.window?.firstResponder === reader.view {
            view.window?.makeFirstResponder(textView.view)
        }
        renderScopeHeader(at: textView.byteOffset(forCharacterIndex: textView.view.selectedRange().location))
        if let anchor {
            view.layoutSubtreeIfNeeded()
            textView.restore(scrollByteOffset: anchor.byteOffset, selectionByteOffset: nil, topInset: -anchor.offsetIntoLine)
            return
        }
        guard let sourceLine, let offset = sourceLineStart(sourceLine) else { return }
        view.layoutSubtreeIfNeeded()
        // The line goes where the reader's own first line is read from: the
        // first one wholly visible below the scope header.
        textView.restore(scrollByteOffset: offset, selectionByteOffset: nil, topInset: scopeHeaderInset)
        // Structure can fold that line away; then reveal it, as navigation does.
        if sourceTopLine() != sourceLine {
            textView.reveal(byteOffset: offset)
        }
    }

    /// A gutter number (or the context menu): Full, then navigate to that
    /// source line as any jump does, clear of the scope header and marked.
    private func openSourceLine(fromSkeletonLine line: Int) {
        guard let source = shownSkeleton?.overview.map.label(ofRow: line - 1),
              let file = displayedFile
        else { return }
        setReadingHeightLevel(.full, landingOn: source)
        guard let offset = sourceLineStart(source, skippingIndent: true) else { return }
        navigate(to: file, byteOffset: offset, snapshotID: displayedSnapshotID, languageMode: displayedLanguageMode)
        textView.markNavigationLanding(at: offset)
        view.window?.makeFirstResponder(textView.view)
    }

    /// The shown skeleton's text and the lines whose gutter number a fresh
    /// draw of the visible rows painted.
    var selfTestSkeleton: (text: String, numberedLines: Set<Int>)? {
        guard isShowingSkeleton, shownSkeleton != nil, let reader = skeletonReader,
              let ruler = skeletonScrollView.verticalRulerView,
              let rep = ruler.bitmapImageRepForCachingDisplay(in: ruler.bounds)
        else { return nil }
        ruler.cacheDisplay(in: ruler.bounds, to: rep)
        return (reader.view.string, Set(reader.lastRulerLabelDrawRectsForTesting.keys))
    }

    func selfTestClickSkeletonGutter(line: Int) {
        skeletonReader?.onGutterLineClick?(line)
    }

    var selfTestSkeletonPendingText: String? {
        isShowingSkeleton && !skeletonPendingLabel.isHidden ? skeletonPendingLabel.stringValue : nil
    }

    /// The source reader's top line and how far it is scrolled into it, its
    /// first line visible below the scope header, and whether the header shows.
    var selfTestSourceTop: (atTop: Int?, intoLine: CGFloat?, belowHeader: Int?, headerShown: Bool) {
        let anchor = textView.viewportAnchor()
        return (anchor.flatMap { sourceLineNumber(at: $0.byteOffset) }, anchor?.offsetIntoLine,
                sourceTopLine(), !scopeHeader.isHidden)
    }

    /// Puts a source line `topInset` points below the source reader's top
    /// (negative: scrolled that far into it).
    func selfTestScrollSource(toLine line: Int, topInset: CGFloat) {
        guard let offset = sourceLineStart(line) else { return }
        textView.restore(scrollByteOffset: offset, selectionByteOffset: nil, topInset: topInset)
    }

    /// Scrolls the skeleton so its row `row` (0-based) is on top.
    func selfTestScrollSkeleton(toRow row: Int) {
        guard let reader = skeletonReader, let starts = reader.displayedLineTable?.lineStarts,
              starts.indices.contains(row)
        else { return }
        reader.restore(scrollByteOffset: starts[row], selectionByteOffset: nil)
    }

    /// The scoring indicator's text while it shows over the skeleton.
    var selfTestScoringText: String? {
        guard isShowingSkeleton, !scoringIndicator.isHidden else { return nil }
        return scoringIndicator.views.compactMap { ($0 as? NSTextField)?.stringValue }.first
    }

    /// The source icon's hover text while it shows over the skeleton.
    var selfTestSkeletonSourceTip: String? {
        isShowingSkeleton && !skeletonSourceIcon.isHidden ? skeletonSourceIcon.toolTip : nil
    }

    /// Opens the skeleton's context menu on a line: titles and enabled states.
    func selfTestSkeletonContextMenu(line: Int) -> [(title: String, enabled: Bool)] {
        guard let reader = skeletonReader, let lineStarts = reader.displayedLineTable?.lineStarts,
              lineStarts.indices.contains(line - 1),
              let index = shownSkeleton?.overview.document.byteUTF16Map.utf16Offset(forByte: Int(lineStarts[line - 1]))
        else { return [] }
        reader.onContextMenu?(index)
        return reader.view.menu?.items.map { ($0.title, $0.isEnabled) } ?? []
    }

    func selfTestChooseSkeletonContextItem(_ index: Int) {
        guard let item = skeletonReader?.view.menu?.items[index], let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }

    /// The source line on top of what the reader shows now.
    private func topSourceLine() -> Int? {
        if isShowingSkeleton {
            if let line = skeletonTopSourceLine() { return line }
            if let pending = pendingSkeletonLanding { return pending.line }
        }
        return sourceTopLine()
    }

    /// The source reader's first line wholly visible below the scope header.
    private func sourceTopLine() -> Int? {
        textView.firstVisibleByteOffset(belowTopInset: scopeHeaderInset).flatMap(sourceLineNumber(at:))
    }

    private var scopeHeaderInset: CGFloat { scopeHeader.isHidden ? 0 : scopeHeader.frame.height }

    /// The source line of the skeleton's top row; nil while it distils.
    private func skeletonTopSourceLine() -> Int? {
        skeletonReader?.firstVisibleByteOffset().flatMap(skeletonSourceLine(at:))
    }

    private func skeletonCaretSourceLine() -> Int? {
        guard let reader = skeletonReader else { return nil }
        return reader.byteOffset(forCharacterIndex: reader.view.selectedRange().location)
            .flatMap(skeletonSourceLine(at:))
    }

    /// The source line a skeleton byte offset's row stands for.
    private func skeletonSourceLine(at skeletonOffset: UInt32) -> Int? {
        guard let map = shownSkeleton?.overview.map,
              let line = skeletonReader?.displayedLineTable?.lineColumn(at: skeletonOffset)?.line
        else { return nil }
        return map.sourceLine(ofRow: Int(line) - 1)
    }

    /// The source offsets a skeleton caret stands for: where the identifier
    /// under it first occurs in its row's source lines, and where that row's
    /// code starts. A blank row stands for neither.
    // ponytail: first occurrence in the row's lines; a shadowed name can pick the other binding.
    private func skeletonSourceOffsets(at skeletonOffset: UInt32) -> (symbol: UInt32?, line: UInt32?) {
        guard let map = shownSkeleton?.overview.map, let reader = skeletonReader,
              let row = reader.displayedLineTable?.lineColumn(at: skeletonOffset).map({ Int($0.line) - 1 }),
              map.ranges.indices.contains(row), let lines = map.ranges[row],
              let start = sourceLineStart(lines.lowerBound), let document = displayedDocument
        else { return (nil, nil) }
        let end = sourceLineStart(lines.upperBound + 1) ?? UInt32(document.bytes.count)
        // A caret at a name's trailing edge still stands for that name.
        let name = reader.identifier(atByteOffset: skeletonOffset)
            ?? (skeletonOffset > 0 ? reader.identifier(atByteOffset: skeletonOffset - 1) : nil)
        let symbol = name.flatMap {
            textView.firstOccurrence(ofName: $0, in: start..<max(start, end))
        }
        return (symbol, sourceLineStart(lines.lowerBound, skippingIndent: true))
    }

    private func sourceLineNumber(at byteOffset: UInt32) -> Int? {
        displayedDocument?.lineTable.lineColumn(at: byteOffset).map { Int($0.line) }
    }

    private func sourceLineStart(_ line: Int, skippingIndent: Bool = false) -> UInt32? {
        guard let document = displayedDocument, document.lineTable.lineStarts.indices.contains(line - 1)
        else { return nil }
        var offset = Int(document.lineTable.lineStarts[line - 1])
        while skippingIndent, offset < document.bytes.count,
              document.bytes[offset] == 0x20 || document.bytes[offset] == 0x09 {
            offset += 1
        }
        return UInt32(offset)
    }
}

/// A distilled skeleton of one content; a nil overview means it has none.
/// One content read in one grammar: the same bytes as `.ts` and `.tsx` parse
/// differently, so their skeletons and scores are separate.
private struct SkeletonSource: Hashable {
    let contentID: ContentID
    let mode: LanguageMode

    init(_ document: ReaderDocument) {
        contentID = document.contentID
        mode = document.languageMode
    }
}

private struct SkeletonEntry {
    let source: SkeletonSource
    /// Distilled with Jev scores.
    let scored: Bool
    let overview: SkeletonOverview?
}

/// What Overview needs to score skeletons with the service chosen in Settings.
struct OverviewScoring: Sendable {
    var service: @MainActor () -> SkeletonQuestions.Service = { ScoringSettings.service }
    /// Changes whenever the key is saved or removed, or the service or its account changes.
    var keyRevision: @MainActor () -> Int = {
        var hasher = Hasher()
        hasher.combine(ScoringSettings.service)
        hasher.combine(AIKeychain.scoring(ScoringSettings.service).revision)
        hasher.combine(ScoringSettings.cloudflareAccount)
        return hasher.finalize()
    }
    /// Whether the service's key is saved (and Cloudflare's account id);
    /// asks the Keychain without an access prompt.
    var isConfigured: @MainActor () -> Bool = {
        AIKeychain.scoring(ScoringSettings.service).exists()
            && (ScoringSettings.service != .cloudflare || !ScoringSettings.cloudflareAccount.isEmpty)
    }
    /// Inside the current project and not excluded by its rules.
    var allows: @MainActor (URL) -> Bool
    var cache = ScoreCache()
    var score: @Sendable (SkeletonQuestions) async throws -> [String: Double] = { try await ScoringClient().scores(for: $0) }
}

typealias ViewportAnchor = (byteOffset: UInt32, offsetIntoLine: CGFloat)

private extension ContentID {
    var hex: String { "\(algorithm)-" + bytes.map { String(format: "%02x", $0) }.joined() }
}
