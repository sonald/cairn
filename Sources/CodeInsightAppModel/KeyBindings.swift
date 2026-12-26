import Foundation

/// One key combination: a modifier set plus the pressed key (K-R1.2).
///
/// The canonical string (K0a) sorts modifiers `control, option, shift,
/// command` and appends the key name, e.g. `control+command+j`. It is the
/// persistence and test format; display order is a presentation concern.
public struct KeyChord: Hashable, Codable, Sendable {
    public enum Modifier: String, CaseIterable, Sendable {
        case control, option, shift, command
    }

    public enum Key: Hashable, Sendable {
        /// Lowercased key equivalent: "j", "[", ",", "+", "1".
        case character(String)
        case special(Special)
    }

    public enum Special: String, Sendable, CaseIterable {
        case left, right, up, down, `return`, escape, space, delete, tab
    }

    public let modifiers: Set<Modifier>
    public let key: Key

    public init(modifiers: Set<Modifier> = [], key: Key) {
        self.modifiers = modifiers
        if case let .character(character) = key {
            self.key = .character(character.lowercased())
        } else {
            self.key = key
        }
    }

    // MARK: Canonical string

    /// `control+command+j` — the canonical persistence form (K0a).
    public var canonicalString: String {
        let name = switch key {
        case let .character(character): character
        case let .special(special): special.rawValue
        }
        return (modifiers.names + [name]).joined(separator: "+")
    }

    public init?(canonicalString: String) {
        let parts = canonicalString.components(separatedBy: "+")
        let modifiers = parts.prefix { Modifier(rawValue: $0) != nil }
        let rest = parts.dropFirst(modifiers.count)
        // A literal "+" key splits into empty parts.
        guard rest.count == 1 || !rest.isEmpty && rest.allSatisfy(\.isEmpty) else { return nil }
        let name = rest.joined(separator: "+")
        guard let key = Special(rawValue: name).map(Key.special) ?? (name.count == 1 ? .character(name) : nil)
        else { return nil }
        self.modifiers = Set(modifiers.compactMap(Modifier.init))
        self.key = key
    }

    // MARK: Codable (single canonical string)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let chord = KeyChord(canonicalString: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "Invalid key chord: \(raw)")
        }
        self = chord
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(canonicalString)
    }
}

extension Set where Element == KeyChord.Modifier {
    /// The modifiers' names in canonical order.
    fileprivate var names: [String] { KeyChord.Modifier.allCases.filter(contains).map(\.rawValue) }

    /// macOS display order (K-R2.6): ⌃⌥⇧⌘.
    fileprivate var symbols: String {
        zip(KeyChord.Modifier.allCases, "⌃⌥⇧⌘").filter { contains($0.0) }.map { String($0.1) }.joined()
    }
}

/// A command binding: keyboard chord, reader mouse gesture, or a read-only
/// panel key that the settings page displays but cannot rebind (K-R1.2).
public enum KeyBinding: Hashable, Sendable {
    case keyboard(KeyChord)
    case click(Set<KeyChord.Modifier>)
    case fixed(KeyChord)

    /// The chord behind keyboard and fixed bindings; nil for click gestures.
    public var chord: KeyChord? {
        switch self {
        case let .keyboard(chord), let .fixed(chord): chord
        case .click: nil
        }
    }

    /// The form the settings store.
    fileprivate var stored: String {
        switch self {
        case let .keyboard(chord), let .fixed(chord): chord.canonicalString
        case let .click(modifiers): modifiers.names.sorted().joined(separator: "+") + "+click"
        }
    }

    fileprivate init?(stored: String) {
        if let chord = KeyChord(canonicalString: stored) {
            self = .keyboard(chord)
        } else if stored.hasSuffix("+click") {
            let names = stored.dropLast("+click".count).components(separatedBy: "+").filter { !$0.isEmpty }
            let modifiers = names.compactMap(KeyChord.Modifier.init)
            guard modifiers.count == names.count else { return nil }
            self = .click(Set(modifiers))
        } else {
            return nil
        }
    }
}

/// Stable command identifier (K-R1.1); the raw value is what is stored.
public enum CommandID: String, Sendable {
    case appAbout = "app.about"
    case appSettings = "app.settings"
    case appQuit = "app.quit"

    case fileOpenProject = "file.openProject"
    case fileOpenRemote = "file.openRemote"
    case fileNewWindow = "file.newWindow"
    case fileQuickOpen = "file.quickOpen"
    case fileOpenInNewTab = "file.openInNewTab"
    case fileCloseTab = "file.closeTab"
    case fileCloseWindow = "file.closeWindow"
    case fileExportReading = "file.exportReading"
    case fileImportReading = "file.importReading"
    case fileClearReadingSession = "file.clearReadingSession"
    case fileRefreshIndex = "file.refreshIndex"
    case fileExclusionRules = "file.exclusionRules"
    case fileTrustRepository = "file.trustRepository"

    case editCut = "edit.cut"
    case editCopy = "edit.copy"
    case editPaste = "edit.paste"
    case editSelectAll = "edit.selectAll"

    case findInFile = "find.inFile"
    case findNext = "find.next"
    case findPrevious = "find.previous"
    case findInProject = "find.inProject"
    case nextProjectSearchResult = "find.nextProjectSearchResult"
    case previousProjectSearchResult = "find.previousProjectSearchResult"
    case toggleProjectSearchResults = "find.toggleProjectSearchResults"
    case findToggleHighlight = "find.toggleHighlight"
    case findClearHighlights = "find.clearHighlights"

    case goCommandPalette = "go.commandPalette"
    case goOpenSymbol = "go.openSymbol"
    case goToLine = "go.toLine"
    case goBack = "go.back"
    case goForward = "go.forward"
    case goPreviousTab = "go.previousTab"
    case goNextTab = "go.nextTab"
    case goPreviousDiffHunk = "go.previousDiffHunk"
    case goNextDiffHunk = "go.nextDiffHunk"
    case navigateTypeDefinition = "navigate.typeDefinition"
    case goMatchingBracket = "go.matchingBracket"
    case goSelectInsideBrackets = "go.selectInsideBrackets"

    case viewPresetReading = "view.preset.reading"
    case viewPresetRelations = "view.preset.relations"
    case viewPresetCompare = "view.preset.compare"
    case viewPresetFocus = "view.preset.focus"
    case viewCloseComparison = "view.closeComparison"
    case viewPanelFiles = "view.panel.files"
    case viewPanelOutline = "view.panel.outline"
    case viewPanelContext = "view.panel.context"
    case viewPanelDocs = "view.panel.docs"
    case viewPanelSymbols = "view.panel.symbols"
    case viewPanelAI = "view.panel.ai"
    case viewPanelGuide = "view.panel.guide"
    case viewLocateProjectSymbol = "view.symbols.locate"
    case viewRestoreDefaultLayout = "view.restoreDefaultLayout"
    case viewOpenToSide = "view.openToSide"
    case viewCloseSplit = "view.closeSplit"
    case viewToggleFold = "view.toggleFold"
    case viewReadingHeightFull = "view.readingHeight.full"
    case viewReadingHeightStructure = "view.readingHeight.structure"
    case viewReadingHeightOverview = "view.readingHeight.overview"
    case viewFocusCurrentScope = "view.focusCurrentScope"
    case viewArchaeology = "view.archaeology"
    case viewToggleBookmark = "view.toggleBookmark"
    case viewShowBookmarks = "view.showBookmarks"
    case viewHideBookmarks = "view.hideBookmarks"
    case viewIncreaseFontSize = "view.increaseFontSize"
    case viewDecreaseFontSize = "view.decreaseFontSize"
    case viewWrapLines = "view.wrapLines"
    case viewShowReadingTrail = "view.showReadingTrail"

    case relationsToggle = "relations.toggle"
    case relationsShowCallers = "relations.showCallers"
    case relationsShowCalls = "relations.showCalls"
    case relationsShowImplementations = "relations.showImplementations"
    case relationsShowSymbolDocumentation = "relations.showSymbolDocumentation"
    case relationsShowResolutionInspector = "relations.showResolutionInspector"
    case relationsShowInDocsPanel = "relations.showInDocsPanel"
    case relationsAskAI = "relations.askAI"

    case lensPreviousCandidate = "lens.previousCandidate"
    case lensNextCandidate = "lens.nextCandidate"
    // K-R4 (P3): the tracking-mode commands carry no default chords.
    case lensTrackSymbol = "lens.trackSymbol"
    case lensTrackEnclosing = "lens.trackEnclosing"
    case lensTogglePin = "lens.togglePin"

    case readerGestureDefinition = "reader.gesture.definition"
    case readerGestureSymbolDoc = "reader.gesture.symbolDoc"
    case readerGestureTypeDefinition = "reader.gesture.typeDefinition"

    case panelMoveSelection = "panel.moveSelection"
    case panelOpenSelection = "panel.openSelection"
    case panelClosePanel = "panel.closePanel"
}

/// Settings-page section; case order is the display order (K1=A). Mirrors the
/// menu bar, plus the gesture and read-only panel sections from the prototype.
public enum CommandGroup: String, CaseIterable, Sendable {
    case application, file, edit, find, go, view, relations, lens, readerGestures, panels
}

public struct CommandDefinition: Sendable {
    public let id: CommandID
    public let group: CommandGroup
    /// Localization key; reuses the existing `app.menu.*` keys (K0a).
    public let titleKey: String
    public let defaults: [KeyBinding]

    public init(id: CommandID, group: CommandGroup, titleKey: String, defaults: [KeyBinding]) {
        self.id = id
        self.group = group
        self.titleKey = titleKey
        self.defaults = defaults
    }
}

/// K-R1.4: a scheme (only `default` today) plus the per-command defaults.
public struct KeyBindingScheme: Sendable {
    public let id: String
    public let commands: [CommandDefinition]

    public init(id: String, commands: [CommandDefinition]) {
        self.id = id
        self.commands = commands
    }
}

public extension KeyBindingScheme {
    /// Every shortcut in the current app, migrated verbatim from
    /// `makeMainMenu()` plus the monitored ⌥Z, reader gestures, and the
    /// read-only panel keys (K0a). Multi-binding commands list the visible
    /// item's binding first, hidden alternates after.
    static let `default`: KeyBindingScheme = {
        func def(
            _ id: CommandID, _ group: CommandGroup, _ titleKey: String, _ defaults: KeyBinding...
        ) -> CommandDefinition {
            CommandDefinition(id: id, group: group, titleKey: titleKey, defaults: defaults)
        }
        func key(_ character: String, _ modifiers: KeyChord.Modifier...) -> KeyBinding {
            .keyboard(KeyChord(modifiers: Set(modifiers), key: .character(character)))
        }
        func key(_ special: KeyChord.Special, _ modifiers: KeyChord.Modifier...) -> KeyBinding {
            .keyboard(KeyChord(modifiers: Set(modifiers), key: .special(special)))
        }
        func fixed(_ special: KeyChord.Special) -> KeyBinding { .fixed(KeyChord(key: .special(special))) }
        return KeyBindingScheme(id: "default", commands: [
            def(.appAbout, .application, "app.menu.about.cairn"),
            def(.appSettings, .application, "app.menu.settings", key(",", .command)),
            def(.appQuit, .application, "app.menu.quit.cairn", key("q", .command)),

            def(.fileOpenProject, .file, "app.menu.open.project", key("o", .command)),
            def(.fileOpenRemote, .file, "app.menu.open.remote", key("o", .shift, .command)),
            def(.fileNewWindow, .file, "app.menu.new.window", key("n", .command)),
            def(.fileQuickOpen, .file, "app.menu.quick.open", key("p", .command)),
            def(.fileOpenInNewTab, .file, "app.menu.open.in.new.tab", key(.return, .shift, .command)),
            def(.fileCloseTab, .file, "app.menu.close.tab", key("w", .command)),
            def(.fileCloseWindow, .file, "app.menu.close.window", key("w", .shift, .command)),
            def(.fileExportReading, .file, "app.menu.exportReading"),
            def(.fileImportReading, .file, "app.menu.importReading"),
            def(.fileClearReadingSession, .file, "app.menu.clear.reading.session"),
            def(.fileRefreshIndex, .file, "app.menu.refresh.index", key("r", .command)),
            def(.fileExclusionRules, .file, "app.menu.exclusion.rules"),
            def(.fileTrustRepository, .file, "app.menu.trust.this.repository"),

            def(.editCut, .edit, "app.menu.cut", key("x", .command)),
            def(.editCopy, .edit, "app.menu.copy", key("c", .command)),
            def(.editPaste, .edit, "app.menu.paste", key("v", .command)),
            def(.editSelectAll, .edit, "app.menu.select.all", key("a", .command)),

            def(.findInFile, .find, "app.menu.find.in.file", key("f", .command)),
            def(.findNext, .find, "app.menu.find.next", key("g", .command)),
            def(.findPrevious, .find, "app.menu.find.previous", key("g", .shift, .command)),
            def(.findInProject, .find, "app.menu.find.in.project", key("f", .shift, .command)),
            def(.nextProjectSearchResult, .find, "app.menu.find.project.next", key("g", .option, .command)),
            def(.previousProjectSearchResult, .find, "app.menu.find.project.previous",
                key("g", .option, .shift, .command)),
            def(.toggleProjectSearchResults, .find, "app.menu.find.project.toggle.results"),
            def(.findToggleHighlight, .find, "app.menu.toggle.highlight", key("h", .control, .command)),
            def(.findClearHighlights, .find, "app.menu.clear.highlights", key("h", .control, .option, .command)),

            def(.goCommandPalette, .go, "app.menu.command.palette", key("p", .shift, .command)),
            def(.goOpenSymbol, .go, "app.menu.open.symbol", key("t", .command)),
            def(.goToLine, .go, "app.menu.go.to.line", key("l", .command)),
            def(.goBack, .go, "app.menu.back", key(.left, .control, .command), key("[", .command)),
            def(.goForward, .go, "app.menu.forward", key(.right, .control, .command), key("]", .command)),
            def(.goPreviousTab, .go, "app.menu.previous.tab", key("[", .shift, .command)),
            def(.goNextTab, .go, "app.menu.next.tab", key("]", .shift, .command)),
            def(.goPreviousDiffHunk, .go, "app.menu.previous.diff.hunk", key(.up, .option, .command)),
            def(.goNextDiffHunk, .go, "app.menu.next.diff.hunk", key(.down, .option, .command)),
            // K-R4 (P1): 跳到类型定义 — menu ⌃⌘J and the ⌘⇧+click gesture.
            def(.navigateTypeDefinition, .go, "app.menu.type.definition", key("j", .control, .command)),
            def(.goMatchingBracket, .go, "app.menu.matching.bracket", key("m", .control, .command)),
            def(.goSelectInsideBrackets, .go, "app.menu.select.inside.brackets", key("m", .control, .shift, .command)),

            def(.viewPresetReading, .view, "app.menu.reading", key("1", .command)),
            def(.viewPresetRelations, .view, "app.menu.relations", key("2", .command)),
            def(.viewPresetCompare, .view, "app.menu.compare", key("3", .command)),
            def(.viewPresetFocus, .view, "app.menu.focus", key("4", .command)),
            def(.viewCloseComparison, .view, "app.menu.close.comparison", key("w", .control, .command)),
            def(.viewPanelFiles, .view, "app.menu.show.hide.files"),
            def(.viewPanelOutline, .view, "app.menu.show.hide.outline"),
            def(.viewPanelContext, .view, "app.menu.show.hide.context"),
            def(.viewPanelDocs, .view, "app.menu.show.hide.docs"),
            def(.viewPanelSymbols, .view, "app.menu.show.hide.symbols", key("s", .control, .command)),
            def(.viewPanelAI, .view, "app.menu.show.hide.ai"),
            def(.viewPanelGuide, .view, "app.menu.show.hide.guide"),
            def(.viewLocateProjectSymbol, .view, "panel.symbols.locate"),
            def(.viewRestoreDefaultLayout, .view, "app.menu.restore.default.layout"),
            def(.viewOpenToSide, .view, "app.menu.open.to.side", key("\\", .command)),
            def(.viewCloseSplit, .view, "app.menu.close.split"),
            def(.viewToggleFold, .view, "app.menu.toggle.fold", key("[", .control, .command)),
            def(.viewReadingHeightFull, .view, "app.menu.full", key("0", .option, .command)),
            def(.viewReadingHeightStructure, .view, "app.menu.structure", key("1", .option, .command)),
            def(.viewReadingHeightOverview, .view, "app.menu.overview", key("2", .option, .command)),
            def(.viewFocusCurrentScope, .view, "app.menu.focus.current.scope", key("f", .option, .command)),
            def(.viewArchaeology, .view, "app.menu.archaeology", key("a", .option, .command)),
            def(.viewToggleBookmark, .view, "app.menu.toggle.bookmark", key("m", .shift, .command)),
            def(.viewShowBookmarks, .view, "app.menu.show.bookmarks", key("b", .option, .command)),
            def(.viewHideBookmarks, .view, "app.menu.hide.bookmarks"),
            def(.viewIncreaseFontSize, .view, "app.menu.increase.font.size", key("+", .command)),
            def(.viewDecreaseFontSize, .view, "app.menu.decrease.font.size", key("-", .command)),
            def(.viewWrapLines, .view, "app.menu.wrap.lines", key("z", .option)),
            def(.viewShowReadingTrail, .view, "app.menu.show.reading.trail", key("t", .option, .command)),

            def(.relationsToggle, .relations, "app.menu.show.hide.relations", key("r", .control, .command)),
            def(.relationsShowCallers, .relations, "app.menu.show.callers", key("h", .shift, .command)),
            def(.relationsShowCalls, .relations, "app.menu.show.calls"),
            def(.relationsShowImplementations, .relations, "app.menu.show.implementations"),
            def(.relationsShowSymbolDocumentation, .relations, "app.menu.show.symbol.documentation",
                key(.space, .control, .shift)),
            def(.relationsShowResolutionInspector, .relations, "app.menu.show.resolution.inspector",
                key("i", .option, .command)),
            // ⌃⌘D is the system's Look Up in text views and never reaches the menu.
            def(.relationsShowInDocsPanel, .relations, "main.show.in.docs.panel", key("d", .control, .shift)),
            def(.relationsAskAI, .relations, "app.menu.ask.ai", key("i", .command)),

            def(.lensTrackSymbol, .lens, "lens.trackSymbol"),
            def(.lensTrackEnclosing, .lens, "lens.trackEnclosing"),
            def(.lensTogglePin, .lens, "lens.togglePin"),
            def(.lensPreviousCandidate, .lens, "app.menu.previous.context.candidate", key(.left, .option, .command)),
            def(.lensNextCandidate, .lens, "app.menu.next.context.candidate", key(.right, .option, .command)),

            def(.readerGestureDefinition, .readerGestures, "keybinding.gesture.definition", .click([.command])),
            def(.readerGestureSymbolDoc, .readerGestures, "app.menu.show.symbol.documentation", .click([.option])),
            def(.readerGestureTypeDefinition, .readerGestures, "app.menu.type.definition", .click([.command, .shift])),

            def(.panelMoveSelection, .panels, "keybinding.panel.move", fixed(.up), fixed(.down)),
            def(.panelOpenSelection, .panels, "keybinding.panel.open", fixed(.return)),
            def(.panelClosePanel, .panels, "keybinding.panel.close", fixed(.escape)),
        ])
    }()
}

/// K-R2.1–K-R2.4 validation result for a recorded binding.
public enum KeyBindingValidation: Equatable, Sendable {
    case ok
    /// No ⌘/⌃/⌥ modifier (K-R2.1) or a modifier-less click (K-R2.4).
    case needsModifier
    /// Occupies a locked system chord (K-R2.2).
    case locked
    /// The command already carries this exact binding.
    case duplicateOnSameCommand
    /// Another command already carries the binding.
    case conflict(with: CommandID)
}

/// Effective bindings for a scheme: defaults plus the override layer. A
/// binding the user gave one command is withheld from every other command
/// that has it, as after an update adds a default or one command is reset;
/// it comes back by itself once it is free. The
/// model stays AppKit-free; NSEvent conversion lives in the App target.
public struct KeyBindingTable: Sendable {
    public var displayString: @Sendable (KeyBinding) -> String

    private let scheme: KeyBindingScheme
    /// What the user set, as stored; `bindings(for:)` is what applies.
    public private(set) var overrides: [CommandID: [KeyBinding]] {
        didSet { resolve() }
    }
    private let definitionsByID: [CommandID: CommandDefinition]
    private var effective: [CommandID: [KeyBinding]] = [:]
    private var withheldByID: [CommandID: [Withheld]] = [:]

    /// A binding of a command that another command holds.
    public struct Withheld: Hashable, Sendable {
        public let binding: KeyBinding
        public let owner: CommandID
    }

    public init(scheme: KeyBindingScheme, overrides: [CommandID: [KeyBinding]] = [:]) {
        self.scheme = scheme
        self.overrides = overrides
        self.definitionsByID = Dictionary(
            uniqueKeysWithValues: scheme.commands.map { ($0.id, $0) })
        self.displayString = Self.defaultDisplayString
        resolve()
    }

    /// Overrides claim their bindings first, in scheme order; defaults give
    /// way to them. Locked chords stay with their command whatever is stored.
    private mutating func resolve() {
        var owners: [KeyBinding: CommandID] = [:]
        effective = [:]
        withheldByID = [:]
        func claim(_ binding: KeyBinding, for id: CommandID, records: Bool) {
            if let owner = owners[binding], owner != id {
                withheldByID[id, default: []].append(Withheld(binding: binding, owner: owner))
            } else {
                if records { owners[binding] = id }
                effective[id, default: []].append(binding)
            }
        }
        for command in scheme.commands {
            for binding in overrides[command.id] ?? []
            where !isLocked(binding) || command.defaults.contains(binding) {
                claim(binding, for: command.id, records: true)
            }
        }
        for command in scheme.commands where overrides[command.id] == nil {
            for binding in command.defaults { claim(binding, for: command.id, records: false) }
        }
    }

    public var commands: [CommandDefinition] { scheme.commands }

    public func definition(for id: CommandID) -> CommandDefinition? {
        definitionsByID[id]
    }

    public func titleKey(for id: CommandID) -> String? {
        definitionsByID[id]?.titleKey
    }

    /// Effective bindings: the override when present, otherwise the defaults,
    /// without what another command holds.
    public func bindings(for id: CommandID) -> [KeyBinding] {
        effective[id] ?? []
    }

    /// The command's bindings that do not apply because another holds them.
    public func withheld(for id: CommandID) -> [Withheld] {
        withheldByID[id] ?? []
    }

    /// Commands the user customized.
    public var modifiedCommands: [CommandID] {
        scheme.commands.map(\.id).filter { overrides[$0] != nil }
    }

    /// K-R1.4: an override is only kept while it differs from the defaults;
    /// setting bindings back to the default deletes the override.
    public mutating func setBindings(_ bindings: [KeyBinding], for id: CommandID) {
        overrides[id] = bindings == definitionsByID[id]?.defaults ?? [] ? nil : bindings
    }

    /// Drops one command's override (K-R2.3 "恢复").
    public mutating func reset(_ id: CommandID) {
        overrides[id] = nil
    }

    /// Restores every command to the scheme defaults.
    public mutating func resetAll() {
        overrides = [:]
    }

    /// K-R2.3 "替换": removes `binding` from `other` and adds it to `id` as
    /// one atomic step, so both commands end up in the override layer.
    public mutating func replace(
        _ binding: KeyBinding, for id: CommandID, takingFrom other: CommandID
    ) {
        let otherBindings = bindings(for: other).filter { $0 != binding }
        setBindings(otherBindings, for: other)
        // Free now, a withheld binding is already back in place.
        var ownBindings = bindings(for: id)
        if !ownBindings.contains(binding) { ownBindings.append(binding) }
        setBindings(ownBindings, for: id)
    }

    /// Locked system chords (K-R2.2): occupying commands cannot be rebound
    /// and no other command may record them.
    public static let lockedKeyboardChords = Set(["q", "w", "c", "v", "a", "x", ","].map {
        KeyChord(modifiers: [.command], key: .character($0))
    })

    public func isLocked(_ binding: KeyBinding) -> Bool {
        guard let chord = binding.chord, case .keyboard = binding else { return false }
        return Self.lockedKeyboardChords.contains(chord)
    }

    /// Recording validation (K-R2.1–K-R2.4). Keyboard chords need ⌘/⌃/⌥;
    /// click gestures need at least one modifier and conflict only among
    /// themselves.
    public func validate(_ binding: KeyBinding, for id: CommandID) -> KeyBindingValidation {
        switch binding {
        case let .keyboard(chord):
            if Self.lockedKeyboardChords.contains(chord) { return .locked }
            if chord.modifiers.isDisjoint(with: [.command, .control, .option]) { return .needsModifier }
        case let .click(modifiers):
            if modifiers.isEmpty { return .needsModifier }
        case .fixed:
            // Fixed panel keys are read-only and never re-recorded.
            return .locked
        }
        if bindings(for: id).contains(binding) { return .duplicateOnSameCommand }
        if let other = commands(boundTo: binding).first(where: { $0 != id }) {
            return .conflict(with: other)
        }
        return .ok
    }

    /// Every command whose effective bindings contain `binding`, in scheme order.
    public func commands(boundTo binding: KeyBinding) -> [CommandID] {
        scheme.commands.map(\.id).filter { bindings(for: $0).contains(binding) }
    }

    /// Duplicated bindings across commands: keyboard chords among themselves
    /// and click gestures among themselves (K-R2.5). Fixed keys are per-panel
    /// and never conflict.
    public func conflicts() -> [(KeyBinding, [CommandID])] {
        var commands: [KeyBinding: [CommandID]] = [:]
        for command in scheme.commands {
            for binding in bindings(for: command.id) {
                if case .fixed = binding { continue }
                commands[binding, default: []].append(command.id)
            }
        }
        return commands.filter { $0.value.count > 1 }
            .sorted { $0.key.stored < $1.key.stored }
            .map { ($0.key, $0.value) }
    }

    private static func defaultDisplayString(_ binding: KeyBinding) -> String {
        switch binding {
        case let .keyboard(chord), let .fixed(chord): chord.modifiers.symbols + displayKey(chord.key)
        case let .click(modifiers): modifiers.symbols + " + " + localized("keybinding.click.word")
        }
    }

    private static func displayKey(_ key: KeyChord.Key) -> String {
        switch key {
        case let .character(character):
            character.count == 1 && character.first?.isLetter == true ? character.uppercased() : character
        case .special(.left): "←"
        case .special(.right): "→"
        case .special(.up): "↑"
        case .special(.down): "↓"
        case .special(.return): "⏎"
        case .special(.escape): "⎋"
        case .special(.space): "␣"
        case .special(.delete): "⌫"
        case .special(.tab): "⇥"
        }
    }
}

/// K-R1.4 persistence: the override layer as JSON
/// `[CommandID.rawValue: [canonical chord strings]]` in UserDefaults.
/// Unknown command IDs and unparseable strings are dropped individually so
/// one bad entry never discards the rest of the user's customizations.
public struct KeyBindingStore: Sendable {
    public static let overridesKey = "keyBindings.v1.overrides"

    private let defaults: @Sendable () -> UserDefaults

    public init(defaults: @autoclosure @escaping @Sendable () -> UserDefaults) {
        self.defaults = defaults
    }

    public func load() -> [CommandID: [KeyBinding]] {
        guard let raw = defaults().string(forKey: Self.overridesKey),
              let decoded = try? JSONDecoder().decode([String: [String]].self, from: Data(raw.utf8))
        else { return [:] }
        let known = Set(KeyBindingScheme.default.commands.map(\.id))
        return Dictionary(uniqueKeysWithValues: decoded.compactMap { name, bindings in
            guard let id = CommandID(rawValue: name), known.contains(id) else { return nil }
            return (id, bindings.compactMap(KeyBinding.init(stored:)))
        })
    }

    public func save(_ overrides: [CommandID: [KeyBinding]]) {
        let stored = Dictionary(uniqueKeysWithValues: overrides.map { ($0.key.rawValue, $0.value.map(\.stored)) })
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults().set(String(decoding: data, as: UTF8.self), forKey: Self.overridesKey)
    }
}
