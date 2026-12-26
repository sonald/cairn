import CodeInsightCore
import CodeInsightReaderCore
import Foundation

@MainActor
public final class TabStripModel {
    public struct Tab {
        package fileprivate(set) var content: TabContent
        public var fileURL: URL? { content.fileURL }
        public fileprivate(set) var isPreview = false
        public fileprivate(set) var scrollByteOffset: UInt32?
        public fileprivate(set) var selectionByteOffset: UInt32?
        package fileprivate(set) var readingSetScrollOffset: Double?
        package fileprivate(set) var readingSetSkippedReasons: [String] = []
        package fileprivate(set) var collectionID: UUID? = nil
        package fileprivate(set) var collectionNote: String? = nil
        package fileprivate(set) var anchorContentID: ContentID?
        package fileprivate(set) var scrollAnchor: SessionCodec.Anchor?
        package fileprivate(set) var selectionAnchor: SessionCodec.Anchor?

        package var title: String { content.title }

        package var lastActivated: UInt64 = 0
    }

    public private(set) var tabs: [Tab] = []
    public private(set) var activeIndex: Int?
    public private(set) var activeDocument: ReaderDocument?
    public let maximumCount: Int
    /// Reading Sets exist only in their tabs, so none is ever evicted; one
    /// place stays free for a file.
    package var maximumReadingSetCount: Int { maximumCount - 1 }
    package var readingSetCount: Int { tabs.count { $0.fileURL == nil } }
    /// Opening one more tab closes the least recently used file.
    package var isFull: Bool { tabs.count >= maximumCount }

    public var activeTab: Tab? {
        guard let activeIndex else { return nil }
        return tabs[activeIndex]
    }

    private var activationClock: UInt64 = 0
    private var isRestoringBatch = false

    public init(maximumCount: Int = 10) {
        precondition(maximumCount > 0)
        self.maximumCount = maximumCount
    }

    public func reset() {
        tabs.removeAll(keepingCapacity: true)
        activeIndex = nil
        activeDocument = nil
        activationClock = 0
        isRestoringBatch = false
    }

    /// Batch restoration installs the saved strip verbatim: no preview
    /// replacement, deduplication-driven activation, or LRU eviction runs
    /// per tab (the snapshot was validated to fit the strip's contract),
    /// and relative activation ranks rebuild the LRU order without the
    /// runtime activation clock ever crossing process boundaries.
    package func beginRestoredBatch() {
        isRestoringBatch = true
    }

    @discardableResult
    package func installRestoredFileTab(
        _ file: URL,
        isPreview: Bool,
        activationRank: Int?,
        anchorContentID: ContentID?,
        scrollAnchor: SessionCodec.Anchor?,
        selectionAnchor: SessionCodec.Anchor?
    ) -> Int? {
        let file = file.standardizedFileURL
        guard index(of: file) == nil else { return nil }
        return installRestored(Tab(
            content: .file(file),
            isPreview: isPreview,
            scrollByteOffset: scrollAnchor?.byteOffset,
            selectionByteOffset: selectionAnchor?.byteOffset,
            anchorContentID: anchorContentID,
            scrollAnchor: scrollAnchor,
            selectionAnchor: selectionAnchor
        ), rank: activationRank)
    }

    private func installRestored(_ tab: Tab, rank: Int?) -> Int? {
        guard isRestoringBatch else { return nil }
        tabs.append(tab)
        tabs[tabs.count - 1].lastActivated = UInt64(max(rank ?? tabs.count - 1, 0))
        return tabs.count - 1
    }

    private func index(of file: URL) -> Int? {
        tabs.firstIndex { $0.fileURL?.standardizedFileURL == file }
    }

    @discardableResult
    package func installRestoredReadingSetTab(
        title: String,
        excerpts: [ReadingSetExcerpt],
        skippedReasons: [String],
        collectionID: UUID? = nil,
        collectionNote: String? = nil,
        scrollOffset: Double?,
        activationRank: Int?
    ) -> Int? {
        installRestored(Tab(
            content: .readingSet(title: title, excerpts: excerpts),
            readingSetScrollOffset: scrollOffset,
            readingSetSkippedReasons: skippedReasons,
            collectionID: collectionID ?? UUID(),
            collectionNote: collectionNote
        ), rank: activationRank)
    }

    /// Ends a restore batch: the active tab gets the freshest activation,
    /// and the clock resumes above every restored rank so subsequent
    /// opens, activations, and LRU evictions behave exactly as they did
    /// before the restart.
    package func endRestoredBatch(activating index: Int?) {
        guard isRestoringBatch else { return }
        isRestoringBatch = false
        activationClock = max(
            activationClock,
            tabs.map(\.lastActivated).max() ?? 0
        )
        guard let index, tabs.indices.contains(index) else {
            activeIndex = tabs.indices.first
            return
        }
        activate(index)
    }

    public func open(
        _ file: URL,
        inNewTab: Bool,
        selectionByteOffset: UInt32? = nil
    ) {
        let file = file.standardizedFileURL
        if let existing = index(of: file) {
            if inNewTab { keepOpen(existing) }
            activate(existing)
            if let selectionByteOffset {
                tabs[existing].selectionByteOffset = selectionByteOffset
            }
            return
        }

        install(Tab(content: .file(file), isPreview: !inNewTab, selectionByteOffset: selectionByteOffset))
    }

    /// false, with nothing changed, when no further Reading Set fits.
    @discardableResult
    package func openReadingSet(
        title: String,
        excerpts: [ReadingSetExcerpt],
        skippedReasons: [String] = [],
        collectionID: UUID? = nil,
        collectionNote: String? = nil
    ) -> Bool {
        if let existing = tabs.firstIndex(where: { tab in
            guard case .readingSet(let openTitle, let openExcerpts) = tab.content,
                  openTitle == title,
                  tab.readingSetSkippedReasons == skippedReasons,
                  tab.collectionNote == collectionNote,
                  openExcerpts.count == excerpts.count
            else { return false }
            return zip(openExcerpts, excerpts).allSatisfy { open, requested in
                open.role == requested.role
                    && open.path == requested.path
                    && open.byteRange == requested.byteRange
                    && open.contentID == requested.contentID
                    && open.sourceText == requested.sourceText
            }
        }) {
            activate(existing)
            return true
        }
        guard readingSetCount < maximumReadingSetCount else { return false }

        install(Tab(
            content: .readingSet(title: title, excerpts: excerpts),
            readingSetSkippedReasons: skippedReasons,
            collectionID: collectionID ?? UUID(),
            collectionNote: collectionNote
        ))
        return true
    }

    private func install(_ new: Tab) {
        activationClock &+= 1
        var tab = new
        tab.lastActivated = activationClock
        activeDocument = nil
        if tab.isPreview, let preview = tabs.firstIndex(where: \.isPreview) {
            tabs[preview] = tab
            activeIndex = preview
        } else {
            // A session saved before Reading Sets had a limit may hold nothing
            // else. Its first file then takes one place more than usual.
            if isFull, let lru = tabs.indices.filter({ tabs[$0].fileURL != nil }).min(by: {
                tabs[$0].lastActivated < tabs[$1].lastActivated
            }) {
                tabs.remove(at: lru)
            }
            tabs.append(tab)
            activeIndex = tabs.count - 1
        }
    }

    package func keepOpen(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        tabs[index].isPreview = false
    }

    public func activate(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        if index != activeIndex { activeDocument = nil }
        activationClock &+= 1
        tabs[index].lastActivated = activationClock
        activeIndex = index
    }

    @discardableResult
    public func close(_ index: Int) -> Tab? {
        guard tabs.indices.contains(index), let activeIndex else {
            return activeTab
        }
        tabs.remove(at: index)
        if tabs.isEmpty {
            self.activeIndex = nil
            activeDocument = nil
        } else if index == activeIndex {
            activeDocument = nil
            let next = min(index, tabs.count - 1)
            self.activeIndex = next
            activate(next)
        } else if index < activeIndex {
            self.activeIndex = activeIndex - 1
        }
        return activeTab
    }

    public func selectRelative(_ delta: Int) {
        guard let activeIndex, tabs.count > 1 else { return }
        activate(
            (activeIndex + (delta % tabs.count) + tabs.count) % tabs.count
        )
    }

    public func updateActiveAnchors(
        scrollByteOffset: UInt32?,
        selectionByteOffset: UInt32?
    ) {
        guard let activeIndex else { return }
        tabs[activeIndex].scrollByteOffset = scrollByteOffset
        tabs[activeIndex].selectionByteOffset = selectionByteOffset
    }

    public func updateActiveScroll(_ byteOffset: UInt32?) {
        guard let activeIndex else { return }
        tabs[activeIndex].scrollByteOffset = byteOffset
    }

    public func updateActiveSelection(_ byteOffset: UInt32?) {
        guard let activeIndex else { return }
        tabs[activeIndex].selectionByteOffset = byteOffset
    }

    package func updateActiveReadingSetScroll(_ offset: Double?) {
        guard let activeIndex,
              case .readingSet = tabs[activeIndex].content
        else { return }
        tabs[activeIndex].readingSetScrollOffset = offset
    }

    package func updateActiveSessionAnchors(
        contentID: ContentID?,
        scrollAnchor: SessionCodec.Anchor?,
        selectionAnchor: SessionCodec.Anchor?
    ) {
        guard let activeIndex,
              case .file = tabs[activeIndex].content
        else { return }
        tabs[activeIndex].anchorContentID = contentID
        tabs[activeIndex].scrollAnchor = scrollAnchor
        tabs[activeIndex].selectionAnchor = selectionAnchor
        tabs[activeIndex].scrollByteOffset = scrollAnchor?.byteOffset
        tabs[activeIndex].selectionByteOffset = selectionAnchor?.byteOffset
    }

    package func setActiveReadingSetExcerpts(_ excerpts: [ReadingSetExcerpt]) {
        guard let activeIndex, excerpts.count <= 50,
              case .readingSet(let title, _) = tabs[activeIndex].content else { return }
        tabs[activeIndex].content = .readingSet(title: title, excerpts: excerpts)
    }

    package func updateActiveReadingSetExcerpt(
        at index: Int,
        to excerpt: ReadingSetExcerpt
    ) {
        guard let activeIndex,
              case .readingSet(let title, var excerpts) = tabs[activeIndex].content,
              excerpts.indices.contains(index)
        else { return }
        excerpts[index] = excerpt
        tabs[activeIndex].content = .readingSet(title: title, excerpts: excerpts)
    }

    public func setActiveDocument(
        _ document: ReaderDocument?,
        for file: URL
    ) {
        guard let activeFile = activeTab?.fileURL else { return }
        if activeFile.standardizedFileURL != file.standardizedFileURL {
            return
        }
        activeDocument = document
    }
}
