import AppKit
import CodeInsightAppModel

extension KeyChord.Modifier {
    var eventFlags: NSEvent.ModifierFlags {
        switch self {
        case .control: .control
        case .option: .option
        case .shift: .shift
        case .command: .command
        }
    }
}

extension Set where Element == KeyChord.Modifier {
    init(_ flags: NSEvent.ModifierFlags) {
        let relevant = flags.intersection([.command, .option, .control, .shift])
        self = Set(KeyChord.Modifier.allCases.filter { relevant.contains($0.eventFlags) })
    }

    var eventFlags: NSEvent.ModifierFlags {
        reduce(into: []) { $0.insert($1.eventFlags) }
    }
}

extension KeyChord {
    /// Reads back the chord an `NSMenuItem` carries — the inverse of
    /// `applyKeyChord`. Used by the menu wiring tests (K0a).
    init?(keyEquivalent: String, modifierMask: NSEvent.ModifierFlags) {
        let special = KeyChord.Special.allCases.first { $0.keyEquivalent == keyEquivalent }
        guard special != nil || keyEquivalent.count == 1 else { return nil }
        self.init(modifiers: Set<KeyChord.Modifier>(modifierMask), key: special.map(Key.special) ?? .character(keyEquivalent))
    }

    /// The `NSMenuItem.keyEquivalent` character for this chord.
    var keyEquivalent: String {
        switch key {
        case let .character(character): character
        case let .special(special): special.keyEquivalent
        }
    }

    /// Builds the chord typed into an event; nil when the event carries no
    /// recognizable key. Used by the option-only key monitor.
    init?(event: NSEvent) {
        self.init(keyEquivalent: event.charactersIgnoringModifiers ?? "", modifierMask: event.modifierFlags)
    }

    /// Key-monitor matcher (K0a): compares `charactersIgnoringModifiers` so
    /// ⌥Z matches even though Option alters the typed character (Ω).
    func matches(_ event: NSEvent) -> Bool {
        let relevant = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard relevant == modifiers.eventFlags else { return false }
        guard let characters = event.charactersIgnoringModifiers else { return false }
        switch key {
        case let .character(character):
            return characters.lowercased() == character.lowercased()
        case .special:
            return characters == keyEquivalent
        }
    }

}

extension KeyChord.Special {
    /// Function-key Unicode scalars for the arrows, `"\r"` for return.
    fileprivate var keyEquivalent: String {
        switch self {
        case .left: String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case .right: String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case .up: String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case .down: String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case .return: "\r"
        case .escape: "\u{1B}"
        case .space: " "
        case .delete: "\u{7F}"
        case .tab: "\t"
        }
    }
}

extension NSMenuItem {
    /// Applies a chord from the key binding table. The only place outside the
    /// initializer that may write key-equivalent state (CI gate K0a).
    func applyKeyChord(_ chord: KeyChord) {
        keyEquivalent = chord.keyEquivalent
        keyEquivalentModifierMask = chord.modifiers.eventFlags
    }
}

extension NSButton {
    /// Applies a chord from the key binding table, e.g. the fixed ⏎ on the
    /// welcome screen's open button.
    func applyKeyChord(_ chord: KeyChord) {
        keyEquivalent = chord.keyEquivalent
        keyEquivalentModifierMask = chord.modifiers.eventFlags
    }
}
