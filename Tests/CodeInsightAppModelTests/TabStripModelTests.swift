import CodeInsightAppModel
import CodeInsightCore
import CodeInsightReaderCore
import Foundation
import Testing

@Test
@MainActor
func tabStripFocusesDuplicatesAndPreservesAnchors() {
    let model = TabStripModel()
    let a = URL(fileURLWithPath: "/tmp/a.rs")
    let b = URL(fileURLWithPath: "/tmp/b.rs")
    let c = URL(fileURLWithPath: "/tmp/c.rs")

    model.open(a, inNewTab: false)
    #expect(model.activeTab?.isPreview == true)
    model.updateActiveAnchors(scrollByteOffset: 41, selectionByteOffset: 57)
    let document = ReaderDocument(bytes: Array("fn a() {}".utf8))
    model.setActiveDocument(document, for: a)
    model.open(a, inNewTab: true)
    #expect(model.tabs.count == 1)
    #expect(model.activeDocument === document)
    #expect(model.activeTab?.isPreview == false)

    model.open(b, inNewTab: false)
    #expect(model.tabs.compactMap(\.fileURL) == [a, b])
    model.activate(0)
    model.open(c, inNewTab: false)
    #expect(model.tabs.compactMap(\.fileURL) == [a, c])
    #expect(model.tabs.filter(\.isPreview).count == 1)
    #expect(model.activeTab?.fileURL == c)
    model.open(a, inNewTab: true)

    #expect(model.tabs.count == 2)
    #expect(model.activeIndex == 0)
    #expect(model.activeTab?.scrollByteOffset == 41)
    #expect(model.activeTab?.selectionByteOffset == 57)

    model.open(c, inNewTab: true, selectionByteOffset: 73)
    #expect(model.tabs.count == 2)
    #expect(model.activeTab?.selectionByteOffset == 73)
    model.open(b, inNewTab: false)
    #expect(model.tabs.compactMap(\.fileURL) == [a, c, b])
    let activeBeforeKeep = model.activeIndex
    model.keepOpen(0)
    #expect(model.activeIndex == activeBeforeKeep)
    model.keepOpen(2)
    #expect(model.tabs.allSatisfy { !$0.isPreview })
}

@Test
@MainActor
func restoredTabBatchReinstatesPreviewFlagsAndLRUEvictionOrder() {
    let model = TabStripModel(maximumCount: 3)
    let a = URL(fileURLWithPath: "/tmp/a.rs")
    let b = URL(fileURLWithPath: "/tmp/b.rs")
    let c = URL(fileURLWithPath: "/tmp/c.rs")
    let d = URL(fileURLWithPath: "/tmp/d.rs")

    // Realistic saved strip: the active tab always carries the freshest
    // rank; the preview is the least recently used tab here.
    model.beginRestoredBatch()
    #expect(model.installRestoredFileTab(
        a,
        isPreview: true,
        activationRank: 0,
        anchorContentID: nil,
        scrollAnchor: nil,
        selectionAnchor: nil
    ) == 0)
    #expect(model.installRestoredFileTab(
        b,
        isPreview: false,
        activationRank: 2,
        anchorContentID: nil,
        scrollAnchor: nil,
        selectionAnchor: nil
    ) == 1)
    #expect(model.installRestoredFileTab(
        c,
        isPreview: false,
        activationRank: 1,
        anchorContentID: nil,
        scrollAnchor: nil,
        selectionAnchor: nil
    ) == 2)
    // Duplicate files keep the first occurrence, like a live open would.
    #expect(model.installRestoredFileTab(
        a,
        isPreview: false,
        activationRank: 9,
        anchorContentID: nil,
        scrollAnchor: nil,
        selectionAnchor: nil
    ) == nil)
    model.endRestoredBatch(activating: 1)

    #expect(model.tabs.compactMap(\.fileURL) == [a, b, c])
    #expect(model.activeIndex == 1)
    #expect(model.tabs[0].isPreview == true)

    // The next overflow open evicts by the restored LRU order: a (rank 0)
    // goes first, and the strip's only preview goes with it.
    model.open(d, inNewTab: true)
    #expect(model.tabs.compactMap(\.fileURL) == [b, c, d])
    #expect(model.tabs.allSatisfy { !$0.isPreview })
    // A subsequent preview replaces its own slot only.
    let e = URL(fileURLWithPath: "/tmp/e.rs")
    model.open(e, inNewTab: false)
    #expect(model.tabs.compactMap(\.fileURL) == [b, d, e])
    let f = URL(fileURLWithPath: "/tmp/f.rs")
    model.open(f, inNewTab: false)
    #expect(model.tabs.compactMap(\.fileURL) == [b, d, f])
    #expect(model.tabs.filter(\.isPreview).count == 1)
    #expect(model.activeTab?.fileURL == f)
}

@Test
@MainActor
func restoredTabBatchOutsideABatchInstallsNothing() {
    let model = TabStripModel()
    let a = URL(fileURLWithPath: "/tmp/a.rs")
    #expect(model.installRestoredFileTab(
        a,
        isPreview: false,
        activationRank: 0,
        anchorContentID: nil,
        scrollAnchor: nil,
        selectionAnchor: nil
    ) == nil)
    #expect(model.installRestoredReadingSetTab(
        title: "frozen",
        excerpts: [],
        skippedReasons: [],
        scrollOffset: nil,
        activationRank: 0
    ) == nil)
    // Ending a batch that never began is a no-op.
    model.endRestoredBatch(activating: 0)
    #expect(model.tabs.isEmpty)
}

@Test
@MainActor
func switchingTabsReleasesTheInactiveReaderDocument() {
    let model = TabStripModel()
    let file = URL(fileURLWithPath: "/tmp/a.rs")
    model.open(file, inNewTab: false)
    var document: ReaderDocument? = ReaderDocument(bytes: Array("fn a() {}".utf8))
    let probe = WeakDocumentProbe(document)
    model.setActiveDocument(document, for: file)
    document = nil

    model.open(URL(fileURLWithPath: "/tmp/b.rs"), inNewTab: true)

    #expect(model.activeDocument == nil)
    #expect(probe.document == nil)
}

@Test
@MainActor
func readingSetsShareFileTabLifecycleWithoutPretendingToBeFiles() {
    let model = TabStripModel(maximumCount: 3)
    let fileA = URL(fileURLWithPath: "/tmp/a.rs")
    let fileB = URL(fileURLWithPath: "/tmp/b.rs")
    model.open(fileA, inNewTab: true)
    model.updateActiveAnchors(scrollByteOffset: 10, selectionByteOffset: 12)
    model.openReadingSet(
        title: "spawn",
        excerpts: [readingSetExcerpt()],
        skippedReasons: ["recorded source is unreadable"]
    )
    model.updateActiveReadingSetScroll(144)
    model.open(fileB, inNewTab: false)

    #expect(model.tabs.count == 3)
    #expect(model.tabs[1].fileURL == nil)
    #expect(model.tabs[1].title == "spawn")
    #expect(model.tabs[1].isPreview == false)
    #expect(model.tabs[1].readingSetScrollOffset == 144)
    #expect(model.tabs[1].readingSetSkippedReasons == [
        "recorded source is unreadable",
    ])
    #expect(model.tabs[0].scrollByteOffset == 10)
    #expect(model.tabs[0].selectionByteOffset == 12)

    model.activate(1)
    #expect(model.activeDocument == nil)
    model.openReadingSet(
        title: "spawn",
        excerpts: [readingSetExcerpt()],
        skippedReasons: ["recorded source is unreadable"]
    )
    #expect(model.tabs.count == 3)
    #expect(model.tabs.compactMap(\.fileURL) == [fileA, fileB])
    #expect(model.tabs.filter { $0.fileURL == nil }.count == 1)
    #expect(model.activeIndex == 1)

    let fileC = URL(fileURLWithPath: "/tmp/c.rs")
    model.open(fileC, inNewTab: false)
    #expect(model.tabs.compactMap(\.fileURL) == [fileA, fileC])
    #expect(model.tabs[1].readingSetScrollOffset == 144)
    let fileD = URL(fileURLWithPath: "/tmp/d.rs")
    model.open(fileD, inNewTab: true)
    #expect(model.tabs.count == 3)
    #expect(model.tabs[0].title == "spawn")
    #expect(model.tabs.compactMap(\.fileURL) == [fileC, fileD])
}

@Test
@MainActor
func fullStripClosesFilesAndNeverReadingSets() {
    let model = TabStripModel(maximumCount: 3)
    func file(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/\(name).rs") }
    #expect(model.openReadingSet(title: "one", excerpts: []))
    model.open(file("a"), inNewTab: true)
    model.open(file("b"), inNewTab: true)
    // The Reading Set is the least recently used tab.
    model.open(file("c"), inNewTab: true)
    #expect(model.tabs.map(\.title) == ["one", "b.rs", "c.rs"])
    #expect(model.openReadingSet(title: "two", excerpts: []))
    #expect(model.tabs.map(\.title) == ["one", "c.rs", "two"])
    // One place is always left for a file; an open Reading Set still activates.
    #expect(!model.openReadingSet(title: "three", excerpts: []))
    #expect(model.tabs.map(\.title) == ["one", "c.rs", "two"])
    #expect(model.activeTab?.title == "two")
    #expect(model.openReadingSet(title: "one", excerpts: []))
    #expect(model.activeTab?.title == "one")
    model.open(file("d"), inNewTab: true)
    #expect(model.tabs.map(\.title) == ["one", "two", "d.rs"])
}

@Test
@MainActor
func stripRestoredWithOnlyReadingSetsStillOpensFiles() {
    let model = TabStripModel(maximumCount: 3)
    model.beginRestoredBatch()
    for title in ["one", "two", "three"] {
        model.installRestoredReadingSetTab(
            title: title, excerpts: [], skippedReasons: [], scrollOffset: nil, activationRank: nil)
    }
    model.endRestoredBatch(activating: 0)
    for name in ["a", "b"] {
        model.open(URL(fileURLWithPath: "/tmp/\(name).rs"), inNewTab: true)
        #expect(model.tabs.map(\.title) == ["one", "two", "three", "\(name).rs"])
        #expect(model.activeIndex == 3)
    }
}

/// Random opens, activations and closes: only an explicit close removes a
/// Reading Set, the strip stays within its size, and a file always opens.
@Test(arguments: UInt64(1)...20)
@MainActor
func readingSetsLeaveTheStripOnlyWhenClosed(seed: UInt64) {
    var state = seed
    func next(_ bound: Int) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((state >> 33) % UInt64(bound))
    }
    let model = TabStripModel(maximumCount: 1 + next(6))
    var sets: Set<String> = []
    for step in 0..<400 {
        switch next(6) {
        case 0, 1, 2:
            let file = URL(fileURLWithPath: "/tmp/\(next(12)).rs")
            model.open(file, inNewTab: next(2) == 0)
            #expect(model.activeTab?.fileURL == file, "step \(step)")
        case 3:
            let title = "set \(next(8))"
            let fits = sets.contains(title) || sets.count < model.maximumCount - 1
            #expect(model.openReadingSet(title: title, excerpts: []) == fits, "step \(step)")
            if fits {
                sets.insert(title)
                #expect(model.activeTab?.title == title, "step \(step)")
            }
        case 4 where !model.tabs.isEmpty:
            let index = next(model.tabs.count)
            if model.tabs[index].fileURL == nil { sets.remove(model.tabs[index].title) }
            model.close(index)
        default:
            if !model.tabs.isEmpty { model.activate(next(model.tabs.count)) }
        }
        #expect(Set(model.tabs.filter { $0.fileURL == nil }.map(\.title)) == sets, "step \(step)")
        #expect(model.readingSetCount == sets.count, "step \(step)")
        #expect(model.tabs.count <= model.maximumCount, "step \(step)")
        #expect(model.tabs.filter(\.isPreview).count <= 1, "step \(step)")
        #expect(model.activeIndex.map(model.tabs.indices.contains) ?? model.tabs.isEmpty, "step \(step)")
    }
}

private func readingSetExcerpt() -> ReadingSetExcerpt {
    let capturedAt = Date(timeIntervalSince1970: 1_786_200_000)
    let source = "pub fn spawn() {}\n"
    let inspector = ReadingSetExcerpt.FrozenInspectorDisplay(
        nodeTitle: "spawn",
        badge: .verified,
        why: "rust-analyzer returned this target.",
        sourceBody: "Matched a declaration in the same file.",
        verificationTitle: "VERIFICATION",
        verificationBody: "Verified at capture.",
        correctionBody: "",
        availabilityBody: "rust-analyzer ready at capture",
        environmentBody: "default · Trusted at capture",
        auditRows: [
            .init(label: "Source", value: "worktree captured"),
        ],
        accessibilityValue: "Verified spawn at capture",
        capturedAt: capturedAt,
        formerCandidateAvailable: false
    )
    return ReadingSetExcerpt(
        role: "Definition",
        symbol: "spawn",
        path: "src/lib.rs",
        line: 1,
        column: 1,
        firstLine: 1,
        byteRange: ByteRange(lowerBound: 0, upperBound: UInt32(source.utf8.count)),
        sourceText: source,
        contentID: .sha256(of: Array(source.utf8)),
        revision: nil,
        capturedAt: capturedAt,
        sourceKind: .worktreeCaptured,
        inspector: inspector
    )
}

private final class WeakDocumentProbe {
    weak var document: ReaderDocument?

    init(_ document: ReaderDocument?) {
        self.document = document
    }
}
