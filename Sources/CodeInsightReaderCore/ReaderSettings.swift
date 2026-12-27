import Foundation

public enum CodeFontSelection: Hashable, Sendable {
    case systemMonospaced
    case postScriptName(String)

    fileprivate var validated: Self {
        if case let .postScriptName(name) = self,
           name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .systemMonospaced
        }
        return self
    }
}

public enum CodeLigatureMode: String, CaseIterable, Sendable {
    case fontDefault
    case enabled
    case disabled
}

public struct ReaderTypographyKey: Hashable, Sendable {
    public let codeFont: CodeFontSelection
    public let codeLigatures: CodeLigatureMode
    public let fontSize: Double
    public let functionNameDelta: Double
    public let typeNameDelta: Double
    public let functionDeclarationFontWeight: Double
    public let declarationEmphasisFontWeight: Double
    public let lineHeightMultiple: Double
    public let syntaxFormatting: Bool
    public let humanistComments: Bool
    public let tabWidth: Int

    public init(settings: ReaderSettings) {
        codeFont = settings.codeFont
        codeLigatures = settings.codeLigatures
        fontSize = settings.fontSize
        functionNameDelta = settings.functionNameDelta
        typeNameDelta = settings.typeNameDelta
        functionDeclarationFontWeight = settings.functionDeclarationFontWeight
        declarationEmphasisFontWeight = settings.declarationEmphasisFontWeight
        lineHeightMultiple = settings.lineHeightMultiple
        syntaxFormatting = settings.syntaxFormatting
        humanistComments = settings.humanistComments
        tabWidth = settings.tabWidth
    }
}

public struct ReaderSettings: Equatable, Sendable {
    /// A theme by its stored string: the four built-ins keep their historical
    /// ones; base16 themes are `base16:<file name>`.
    public struct Theme: RawRepresentable, Hashable, Sendable {
        public let rawValue: String

        public init(rawValue: String) {
            self.rawValue = rawValue
        }

        public static let auto = Theme(rawValue: "Auto")
        public static let light = Theme(rawValue: "Light")
        public static let dark = Theme(rawValue: "Dark")
        public static let siClassic = Theme(rawValue: "SI Classic")
        public static let builtIns: [Theme] = [.auto, .light, .dark, .siClassic]
    }

    public static let lineHeightRange = 1.0...2.0
    public static let tabWidthRange = 1...8
    public static let fontSizeRange = 10.0...24.0
    public static let functionNameDeltaRange = 0.0...8.0
    public static let typeNameDeltaRange = 0.0...6.0
    /// Bumped when a default changes in a way stored settings should adopt once.
    static let defaultsRevision = 2
    public static let parameterReferenceAlphaRange = 0.0...1.0
    public static let declarationMarkerAlphaRange = 0.0...1.0
    public static let functionDeclarationFontWeightRange = -1.0...1.0
    public static let declarationEmphasisFontWeightRange = -1.0...1.0

    public var lineHeightMultiple: Double {
        didSet { lineHeightMultiple = lineHeightMultiple.clamped(to: Self.lineHeightRange) }
    }
    public var fontSize: Double {
        didSet { fontSize = fontSize.clamped(to: Self.fontSizeRange) }
    }
    public var functionNameDelta: Double {
        didSet { functionNameDelta = functionNameDelta.clamped(to: Self.functionNameDeltaRange) }
    }
    public var typeNameDelta: Double {
        didSet { typeNameDelta = typeNameDelta.clamped(to: Self.typeNameDeltaRange) }
    }
    public var parameterReferenceAlpha: Double {
        didSet { parameterReferenceAlpha = parameterReferenceAlpha.clamped(to: Self.parameterReferenceAlphaRange) }
    }
    public var declarationMarkerAlpha: Double {
        didSet { declarationMarkerAlpha = declarationMarkerAlpha.clamped(to: Self.declarationMarkerAlphaRange) }
    }
    public var functionDeclarationFontWeight: Double {
        didSet {
            functionDeclarationFontWeight = functionDeclarationFontWeight
                .clamped(to: Self.functionDeclarationFontWeightRange)
        }
    }
    public var declarationEmphasisFontWeight: Double {
        didSet {
            declarationEmphasisFontWeight = declarationEmphasisFontWeight
                .clamped(to: Self.declarationEmphasisFontWeightRange)
        }
    }
    public var codeFont: CodeFontSelection {
        didSet { codeFont = codeFont.validated }
    }
    public var codeLigatures: CodeLigatureMode
    public var theme: Theme
    /// The pair Auto switches between with the system appearance.
    public var autoLightTheme = Theme.light
    public var autoDarkTheme = Theme.dark
    /// Base16 themes keep calls, properties and parameters in body text,
    /// function names in body text and types in blue; off follows the base16
    /// conventions fully. Built-in themes ignore it.
    public var quietSyntax = true
    public var syntaxFormatting: Bool
    public var humanistComments: Bool
    public var lineNumbers: Bool
    /// Gutter shows distance from the caret line; the caret line keeps its number.
    public var relativeLineNumbers = false
    package var wrapLines = false
    /// Show the symbol documentation card when the pointer rests on a symbol.
    /// Keyboard and ⌥-click requests work either way.
    public var hoverDocs = true
    /// Show the code archaeology clock when the pointer rests on a line.
    public var historyClock = true
    /// Name long blocks after their closing `}` (Rust, TypeScript).
    public var blockEndAnnotations = true
    /// Dotted lines down each block's body at its header's indent.
    public var indentGuides = true
    /// Columns a tab advances to; clamped to `tabWidthRange`.
    public var tabWidth = 4 {
        didSet { tabWidth = tabWidth.clamped(to: Self.tabWidthRange) }
    }
    /// Show the overview ruler beside the reader's scroller.
    public var overviewRuler = true
    /// Color the overview ruler's right edge by when each line last changed (Git).
    public var overviewChangeAge = false
    public var showQuerySuggestions = true

    public init(
        lineHeightMultiple: Double = 1.3,
        fontSize: Double = 13,
        functionNameDelta: Double = 4.5,
        typeNameDelta: Double = 2,
        parameterReferenceAlpha: Double = 0.9,
        declarationMarkerAlpha: Double = 0.7,
        functionDeclarationFontWeight: Double = 0.23,
        declarationEmphasisFontWeight: Double = 0.23,
        theme: Theme = .auto,
        syntaxFormatting: Bool = true,
        humanistComments: Bool = true,
        lineNumbers: Bool = true,
        codeFont: CodeFontSelection = .systemMonospaced,
        codeLigatures: CodeLigatureMode = .fontDefault
    ) {
        self.lineHeightMultiple = lineHeightMultiple.clamped(to: Self.lineHeightRange)
        self.fontSize = fontSize.clamped(to: Self.fontSizeRange)
        self.functionNameDelta = functionNameDelta.clamped(to: Self.functionNameDeltaRange)
        self.typeNameDelta = typeNameDelta.clamped(to: Self.typeNameDeltaRange)
        self.parameterReferenceAlpha = parameterReferenceAlpha.clamped(to: Self.parameterReferenceAlphaRange)
        self.declarationMarkerAlpha = declarationMarkerAlpha.clamped(to: Self.declarationMarkerAlphaRange)
        self.functionDeclarationFontWeight = functionDeclarationFontWeight
            .clamped(to: Self.functionDeclarationFontWeightRange)
        self.declarationEmphasisFontWeight = declarationEmphasisFontWeight
            .clamped(to: Self.declarationEmphasisFontWeightRange)
        self.codeFont = codeFont.validated
        self.codeLigatures = codeLigatures
        self.theme = theme
        self.syntaxFormatting = syntaxFormatting
        self.humanistComments = humanistComments
        self.lineNumbers = lineNumbers
    }

    // Every setting under its stored key, after `reader.`, but for the ones
    // `init(defaults:)` and `save(to:)` spell out.
    private static var numbers: [(String, WritableKeyPath<Self, Double>)] {
        [
            ("lineHeightMultiple", \.lineHeightMultiple), ("fontSize", \.fontSize),
            ("functionNameDelta", \.functionNameDelta), ("typeNameDelta", \.typeNameDelta),
            ("parameterReferenceAlpha", \.parameterReferenceAlpha),
            ("declarationMarkerAlpha", \.declarationMarkerAlpha),
            ("functionDeclarationFontWeight", \.functionDeclarationFontWeight),
            ("declarationEmphasisFontWeight", \.declarationEmphasisFontWeight),
        ]
    }
    private static var switches: [(String, WritableKeyPath<Self, Bool>)] {
        [
            ("theme.quietSyntax", \.quietSyntax), ("syntaxFormatting", \.syntaxFormatting),
            ("humanistComments", \.humanistComments), ("lineNumbers", \.lineNumbers), ("wrapLines", \.wrapLines),
            ("relativeLineNumbers", \.relativeLineNumbers), ("hoverDocs", \.hoverDocs),
            ("historyClock", \.historyClock), ("blockEndAnnotations", \.blockEndAnnotations),
            ("indentGuides", \.indentGuides), ("overviewRuler", \.overviewRuler),
            ("overviewChangeAge", \.overviewChangeAge), ("showQuerySuggestions", \.showQuerySuggestions),
        ]
    }
    private static var themes: [(String, WritableKeyPath<Self, Theme>)] {
        [("theme", \.theme), ("theme.light", \.autoLightTheme), ("theme.dark", \.autoDarkTheme)]
    }

    public init(defaults: UserDefaults) {
        self.init()
        func number(_ key: String) -> NSNumber? { defaults.object(forKey: "reader." + key) as? NSNumber }
        func text(_ key: String) -> String? { defaults.object(forKey: "reader." + key) as? String }
        for (key, path) in Self.numbers {
            if let value = number(key) { self[keyPath: path] = value.doubleValue }
        }
        for (key, path) in Self.switches {
            if let value = number(key) { self[keyPath: path] = value.boolValue }
        }
        for (key, path) in Self.themes {
            if let name = text(key) { self[keyPath: path] = Theme(rawValue: name) }
        }
        // An initializer's own assignments skip `didSet`, unlike key paths.
        if let width = number("tabWidth") { tabWidth = width.intValue.clamped(to: Self.tabWidthRange) }
        if text("codeFont.kind") == "postScriptName" {
            codeFont = CodeFontSelection.postScriptName(text("codeFont.postScriptName") ?? "").validated
        }
        if let mode = text("codeLigatures").flatMap(CodeLigatureMode.init) { codeLigatures = mode }
        self = validatingThemes()
        // Revision 2 (UI redesign): settings saved before it hold the old
        // defaults for every key; adopt the new ones once where unchanged.
        if defaults.integer(forKey: "reader.defaultsRevision") < 2 {
            if number("functionNameDelta")?.doubleValue == 0 { functionNameDelta = 4.5 }
            humanistComments = true
        }
    }

    public func save(to defaults: UserDefaults) {
        let validated = validatingThemes()
        func set(_ value: Any, _ key: String) { defaults.set(value, forKey: "reader." + key) }
        for (key, path) in Self.numbers { set(validated[keyPath: path], key) }
        for (key, path) in Self.switches { set(validated[keyPath: path], key) }
        for (key, path) in Self.themes { set(validated[keyPath: path].rawValue, key) }
        set(tabWidth, "tabWidth")
        set(codeLigatures.rawValue, "codeLigatures")
        set(Self.defaultsRevision, "defaultsRevision")
        switch codeFont {
        case .systemMonospaced:
            set("systemMonospaced", "codeFont.kind")
            defaults.removeObject(forKey: "reader.codeFont.postScriptName")
        case let .postScriptName(name):
            set("postScriptName", "codeFont.kind")
            set(name, "codeFont.postScriptName")
        }
    }

    /// Settings whose theme ids all name catalog themes: an unknown theme
    /// (its file was deleted) becomes Auto, and an Auto slot holding an
    /// unknown theme or one of the other variant gets the slot's default.
    public func validatingThemes() -> ReaderSettings {
        var validated = self
        if ThemeCatalog.entry(for: theme) == nil { validated.theme = .auto }
        if ThemeCatalog.entry(for: autoLightTheme)?.variant != .light { validated.autoLightTheme = .light }
        if ThemeCatalog.entry(for: autoDarkTheme)?.variant != .dark { validated.autoDarkTheme = .dark }
        return validated
    }
}

/// How code is drawn under some settings: its typography, whose fields read
/// as the theme's own, and a palette for each appearance.
@dynamicMemberLookup
public struct ReaderTheme: Equatable, Sendable {
    public let typography: ReaderTypographyKey
    public let selection: ReaderSettings.Theme
    public let parameterReferenceAlpha: Double
    public let declarationMarkerAlpha: Double
    public let blockEndAnnotations: Bool
    public let indentGuides: Bool
    /// The palettes used under a light and a dark system appearance; a fixed
    /// theme uses the same palette for both.
    private let lightPalette: ThemePalette
    private let darkPalette: ThemePalette
    /// The appearance the theme implies; nil when it follows the system.
    public let variant: ThemePalette.Variant?

    public init(settings: ReaderSettings) {
        typography = ReaderTypographyKey(settings: settings)
        selection = settings.theme
        parameterReferenceAlpha = settings.parameterReferenceAlpha
        declarationMarkerAlpha = settings.declarationMarkerAlpha
        blockEndAnnotations = settings.blockEndAnnotations
        indentGuides = settings.indentGuides
        let quiet = settings.quietSyntax
        if let fixed = ThemeCatalog.entry(for: settings.theme)?.palette(quiet: quiet) {
            lightPalette = fixed
            darkPalette = fixed
            variant = fixed.variant
        } else {
            // Auto, or an id the catalog no longer has: follow the system
            // with the Auto pair, each slot falling back to its default.
            func slot(_ theme: ReaderSettings.Theme, _ fallback: ThemePalette) -> ThemePalette {
                let palette = ThemeCatalog.entry(for: theme)?.palette(quiet: quiet)
                return palette?.variant == fallback.variant ? palette! : fallback
            }
            lightPalette = slot(settings.autoLightTheme, .light)
            darkPalette = slot(settings.autoDarkTheme, .dark)
            variant = nil
        }
    }

    public subscript<Value>(dynamicMember path: KeyPath<ReaderTypographyKey, Value>) -> Value {
        typography[keyPath: path]
    }

    public var functionNameFontSize: Double { typography.fontSize + typography.functionNameDelta }
    public var typeNameFontSize: Double { typography.fontSize + typography.typeNameDelta }

    public func palette(isDark: Bool) -> ThemePalette {
        isDark ? darkPalette : lightPalette
    }

    /// Number of colors a reader can assign to highlighted names.
    public static let highlightSlotCount: UInt8 = 6
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
