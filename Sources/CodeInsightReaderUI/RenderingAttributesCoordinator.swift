@preconcurrency import AppKit
import CodeInsightCore
import CodeInsightReaderCore

@MainActor
public final class RenderingAttributesCoordinator {
    public private(set) var styledFragmentCount = 0
    public private(set) var referenceStyledFragmentCount = 0
    public private(set) var referenceAttributeRunCount = 0
    /// 引用查询实际扫描到的候选数（工作量，非输出量）。
    /// 输出计数会被 fragment 交集过滤，测不出 viewport 门控是否失效。
    public private(set) var referenceScannedCount = 0

    private var cachedRuns: [NSRange: [DecorationRun]] = [:]
    private var cachedRunCount = 0
    package private(set) var rangeCalculationCount = 0
    package private(set) var rangeCacheHitCount = 0

    /// Fragments that received this generation's attributes. TextKit may call
    /// the validator for a fragment outside the buffered viewport; `style`
    /// skips it there, so scrolling must style it once it becomes visible.
    private let styledFragments = NSHashTable<NSTextLayoutFragment>(
        options: [.weakMemory, .objectPointerPersonality]
    )

    private func clearRangeCache() {
        cachedRuns.removeAll(keepingCapacity: true)
        cachedRunCount = 0
        styledFragments.removeAllObjects()
    }

    private func resetCounts() {
        styledFragmentCount = 0
        referenceStyledFragmentCount = 0
        referenceAttributeRunCount = 0
        referenceScannedCount = 0
    }

    func needsStyle(_ fragment: NSTextLayoutFragment) -> Bool {
        !styledFragments.contains(fragment)
    }

    private var spans: [HighlightSpan] = []
    private var occurrenceRanges: [NSRange] = []
    /// Highlighted-name source ranges, sorted, with their color slots.
    private var highlightRanges: [ByteRange] = []
    private var highlightSlots: [UInt8] = []
    private var highlightContentID: ContentID?
    /// The clicked token; the background pass draws it, so no layer may fill it.
    private var primaryDisplayRange: NSRange?
    private var document: ReaderDocument?
    private var map: ReaderProjection?
    private var theme = ReaderTheme(settings: ReaderSettings())

    public init() {}

    func update(document: ReaderDocument, map: ReaderProjection, theme: ReaderTheme) {
        clearRangeCache()
        if highlightContentID != document.contentID { setHighlights([], contentID: nil) }
        spans = document.highlightSpans
        self.document = document
        self.map = map
        self.theme = theme
        resetCounts()
    }

    var hasRenderingAttributes: Bool { document != nil }

    /// Display ranges of the current click occurrence or find matches.
    var occurrenceDisplayRanges: [NSRange] { occurrenceRanges }

    func setHighlights(_ ranges: [(range: ByteRange, slot: UInt8)], contentID: ContentID?) {
        clearRangeCache()
        let sorted = ranges.sorted { $0.range.lowerBound < $1.range.lowerBound }
        highlightRanges = sorted.map(\.range)
        highlightSlots = sorted.map(\.slot)
        highlightContentID = contentID
    }

    func setOccurrences(_ ranges: [NSRange], primary: NSRange? = nil) {
        clearRangeCache()
        occurrenceRanges = ranges
        primaryDisplayRange = primary
        resetCounts()
    }

    func clear() {
        setHighlights([], contentID: nil)
        setOccurrences([])
        spans = []
        document = nil
        map = nil
    }

    public func style(
        fragment: NSTextLayoutFragment,
        in manager: NSTextLayoutManager
    ) {
        let bounds = manager.textViewportLayoutController.viewportBounds
        let bufferedViewport = bounds.insetBy(dx: 0, dy: -bounds.height * 2)
        guard fragment.layoutFragmentFrame.intersects(bufferedViewport),
              let map, let content = manager.textContentManager,
              let fragmentNSRange = content.displayRange(of: fragment.rangeInElement),
              let sourceRanges = map.visibleSourceRanges(forDisplay: fragmentNSRange)
        else { return }
        /// The parts of a source range that show inside this fragment.
        func shown(_ range: ByteRange, except hidden: NSRange? = nil) -> [NSRange] {
            (map.project(byteRange: range)?.visible ?? []).compactMap {
                guard $0 != hidden else { return nil }
                let part = NSIntersectionRange($0, fragmentNSRange)
                return part.length > 0 ? part : nil
            }
        }

        if let runs = cachedRuns[fragmentNSRange] {
            rangeCacheHitCount += 1
            submit(runs, for: fragmentNSRange, in: manager, content: content)
            styledFragments.add(fragment)
            return
        }
        rangeCalculationCount += 1
        let syntaxRanges = sourceRanges.flatMap { sourceRange in
            ViewportGating.spans(
                spans, intersectingBytes: sourceRange.lowerBound..<sourceRange.upperBound, buffer: 0
            ).flatMap { span in shown(span.range).map { (range: $0, kind: span.kind) } }
        }
        var referenceRanges: [(range: NSRange, isParameter: Bool)] = []
        if theme.syntaxFormatting, let document {
            for sourceRange in sourceRanges {
                let references = document.localReferences(
                    intersectingBytes: sourceRange.lowerBound..<sourceRange.upperBound
                )
                referenceScannedCount += references.count
                for reference in references where reference.kind == .param || reference.kind == .letBinding {
                    referenceRanges += shown(reference.range).map { ($0, reference.kind == .param) }
                }
            }
        }
        let firstOccurrence = occurrenceRanges.sortedIndex { NSMaxRange($0) > fragmentNSRange.location }
        let visibleOccurrences = occurrenceRanges[firstOccurrence...]
            .prefix { $0.location < NSMaxRange(fragmentNSRange) }
            .map { NSIntersectionRange($0, fragmentNSRange) }
            .filter { $0.length > 0 }

        var visibleHighlights: [(range: NSRange, slot: UInt8)] = []
        for sourceRange in sourceRanges {
            let first = highlightRanges.sortedIndex { $0.upperBound > sourceRange.lowerBound }
            for index in first..<highlightRanges.count {
                let range = highlightRanges[index]
                guard range.lowerBound < sourceRange.upperBound else { break }
                visibleHighlights += shown(range, except: primaryDisplayRange).map { ($0, highlightSlots[index]) }
            }
        }
        visibleHighlights.sort { $0.range.location < $1.range.location }

        let styledRanges = DecorationComposer.compose([
            DecorationLayer(ranges: syntaxRanges.map(\.range)) { index, run in
                run.syntax = syntaxRanges[index].kind
            },
            DecorationLayer(ranges: visibleOccurrences) { _, run in
                run.occurrence = true
            },
            DecorationLayer(ranges: visibleHighlights.map(\.range)) { index, run in
                run.highlightSlot = visibleHighlights[index].slot
            },
            DecorationLayer(ranges: referenceRanges.map(\.range)) { index, run in
                run.parameterReference = referenceRanges[index].isParameter
            },
        ])

        if styledRanges.count <= 8_192 {
            if cachedRuns.count >= 128 || cachedRunCount + styledRanges.count > 8_192 {
                // Capacity eviction only; published fragments stay valid.
                cachedRuns.removeAll(keepingCapacity: true)
                cachedRunCount = 0
            }
            cachedRuns[fragmentNSRange] = styledRanges
            cachedRunCount += styledRanges.count
        }
        submit(styledRanges, for: fragmentNSRange, in: manager, content: content)
        styledFragments.add(fragment)
    }

    private func submit(
        _ styledRanges: [DecorationRun], for fragmentRange: NSRange,
        in manager: NSTextLayoutManager, content: NSTextContentManager
    ) {
        // Validator callbacks must always republish: TextKit may have discarded
        // its attributes even when our pure range calculations are unchanged.
        if let textRange = content.textRange(of: fragmentRange) {
            ReaderWorkCounters.record(\.renderingAttributeUpdatedUTF16Units, fragmentRange.length)
            manager.setRenderingAttributes([.foregroundColor: theme.foregroundColor], for: textRange)
        }
        var wroteAttributes = false
        var wroteReferenceAttributes = false
        for styled in styledRanges {
            guard let textRange = content.textRange(of: styled.range) else { continue }
            var foregroundColor = styled.syntax.map {
                theme.color(for: $0)
            } ?? theme.foregroundColor
            if styled.parameterReference == true {
                foregroundColor = foregroundColor.withAlphaComponent(
                    theme.parameterReferenceAlpha
                )
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .foregroundColor: foregroundColor,
            ]
            if let slot = styled.highlightSlot {
                if !styled.occurrence {
                    attributes[.backgroundColor] = theme.highlightColor(slot: slot)
                }
            } else if styled.occurrence {
                attributes[.backgroundColor] = theme.occurrenceColor
            }
            ReaderWorkCounters.record(\.renderingAttributeUpdatedUTF16Units, styled.range.length)
            manager.setRenderingAttributes(attributes, for: textRange)
            wroteAttributes = true
            if styled.parameterReference != nil {
                referenceAttributeRunCount += 1
                wroteReferenceAttributes = true
            }
        }
        if wroteAttributes { styledFragmentCount += 1 }
        if wroteReferenceAttributes { referenceStyledFragmentCount += 1 }
    }
}
