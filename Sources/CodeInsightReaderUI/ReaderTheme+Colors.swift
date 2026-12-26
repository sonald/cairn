@preconcurrency import AppKit
import CodeInsightReaderCore

@MainActor
public extension ReaderTheme {
    /// A palette color that follows the appearance it is drawn in. AppKit may
    /// ask for it off the main thread.
    private nonisolated func color(
        _ rgb: @escaping @Sendable (ThemePalette) -> UInt32,
        alpha: @escaping @Sendable (ThemePalette) -> Double = { _ in 1 }
    ) -> NSColor {
        NSColor(name: nil) { appearance in
            let palette = palette(isDark: appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
            let rgb = rgb(palette)
            return NSColor(
                red: CGFloat((rgb >> 16) & 0xff) / 255,
                green: CGFloat((rgb >> 8) & 0xff) / 255,
                blue: CGFloat(rgb & 0xff) / 255,
                alpha: alpha(palette)
            )
        }
    }

    func color(for kind: HighlightKind) -> NSColor { color { $0.syntax(kind) } }
    func color(for kind: DiffCore.MarkerKind) -> NSColor { color { $0.diff(kind) } }
    func highlightColor(slot: UInt8) -> NSColor { color { $0.highlight(slot: slot) } }
    func overviewHighlightColor(slot: UInt8) -> NSColor { color { $0.overviewHighlight(slot: slot) } }
    /// Project-search condition color; drawn as an underline, never a fill.
    func queryConditionColor(index: Int) -> NSColor { color { $0.queryCondition(index) } }

    var backgroundColor: NSColor { color { $0.background } }
    var foregroundColor: NSColor { color { $0.foreground } }
    var lineNumberColor: NSColor { color { $0.lineNumber } }
    var currentLineColor: NSColor { color { $0.currentLine } }
    var occurrenceColor: NSColor { color { $0.occurrence } }
    var overviewOccurrenceColor: NSColor { color { $0.overviewOccurrence } }

    var chromeColor: NSColor { color { $0.chrome } }
    var chromeHeaderColor: NSColor { color { $0.chromeHeader } }
    var chromeDividerColor: NSColor { color { $0.chromeDivider } }
    /// Custom rows keep their normal foreground, so they use this subdued
    /// fill rather than AppKit's white-text selection fill.
    var chromeSelectionColor: NSColor { color { $0.chromeSelection } }
    var chromeSecondaryColor: NSColor { color { $0.chromeSecondary } }
    var chromeTertiaryColor: NSColor { color { $0.chromeTertiary } }
    var accentColor: NSColor { color { $0.accent } }
    var primarySelectionFillColor: NSColor { color({ $0.accent }, alpha: { $0.primarySelectionFillAlpha }) }
    var chipForegroundColor: NSColor { color { $0.chipForeground } }

    var verifiedColor: NSColor { color { $0.verified } }
    var inferredColor: NSColor { color { $0.inferred } }
    var unresolvedColor: NSColor { color { $0.unresolved } }
    var warningColor: NSColor { color { $0.warning } }
    var warningBackgroundColor: NSColor { color({ $0.warning }, alpha: { $0.warningFillAlpha }) }
    var warningBorderColor: NSColor { color { $0.warningBorder } }
    var amberMarkColor: NSColor { color { $0.amberMark } }
    var amberSoftColor: NSColor { color { $0.amberSoft } }
    var histColor: NSColor { color { $0.hist } }
    var histSoftColor: NSColor { color { $0.histSoft } }
    var histReaderColor: NSColor { color { $0.histReader } }
    var mossSoftColor: NSColor { color { $0.mossSoft } }
    var slateSoftColor: NSColor { color { $0.slateSoft } }
    var rustSoftColor: NSColor { color { $0.rustSoft } }
}
