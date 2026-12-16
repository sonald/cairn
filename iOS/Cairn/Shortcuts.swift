import SwiftUI

// KeyBindings.swift also formats mouse gestures for the Mac settings panel.
func localized(_ key: String) -> String {
    if key.hasPrefix("model.") || key.hasPrefix("search.query.") { return analysisLabel(key) }
    return Bundle.main.localizedString(forKey: key, value: NSLocalizedString(key, comment: ""), table: "Shortcuts")
}

@Observable @MainActor
private final class Shortcuts {
    static let shared = Shortcuts()
    private let store = KeyBindingStore(defaults: .standard)
    var table: KeyBindingTable {
        didSet { store.save(table.overrides) }
    }

    private init() {
        // Only expose commands implemented by the phone and tablet views.
        let commands: [(CommandID, String)] = [
            (.fileOpenProject, "Open Folder"), (.fileQuickOpen, "Quick Open"),
            (.goBack, "Back"), (.goForward, "Forward"),
            (.findInFile, "Find in File"), (.findInProject, "Search Project"),
            (.viewPanelSymbols, "Project Symbols"), (.viewPanelOutline, "Outline"),
            (.viewPanelAI, "Ask AI"), (.viewPanelGuide, "File Guide"),
            (.nextProjectSearchResult, "Next Result"), (.previousProjectSearchResult, "Previous Result"),
            (.goMatchingBracket, "Matching Bracket"), (.goSelectInsideBrackets, "Select Inside Brackets"),
            (.viewFocusCurrentScope, "Focus Current Scope"), (.viewToggleFold, "Toggle Fold"),
            (.findToggleHighlight, "Toggle Highlight"), (.findClearHighlights, "Clear Highlights"),
            (.findNext, "Find Next"), (.findPrevious, "Find Previous"),
            (.viewShowBookmarks, "Reading"), (.fileRefreshIndex, "Reload Project")
        ]
        let mac = KeyBindingTable(scheme: .default)
        let definitions = commands.compactMap { id, title -> CommandDefinition? in
            guard let command = mac.definition(for: id) else { return nil }
            let binding: KeyBinding?
            switch id {
            case .viewPanelAI: binding = mac.bindings(for: .relationsAskAI).first
            case .viewPanelOutline: binding = .keyboard(KeyChord(modifiers: [.command, .shift], key: .character("o")))
            case .viewPanelGuide: binding = .keyboard(KeyChord(modifiers: [.command, .shift], key: .character("g")))
            default: binding = command.defaults.last
            }
            return CommandDefinition(id: id, group: command.group, titleKey: title,
                                     defaults: binding.map { [$0] } ?? [])
        }
        table = KeyBindingTable(scheme: KeyBindingScheme(id: "iOS", commands: definitions), overrides: store.load())
    }

    func shortcut(_ id: CommandID) -> KeyboardShortcut? {
        guard let chord = table.bindings(for: id).first?.chord,
              case .character(let key) = chord.key, let character = key.first else { return nil }
        var flags: EventModifiers = []
        if chord.modifiers.contains(.control) { flags.insert(.control) }
        if chord.modifiers.contains(.option) { flags.insert(.option) }
        if chord.modifiers.contains(.shift) { flags.insert(.shift) }
        if chord.modifiers.contains(.command) { flags.insert(.command) }
        return KeyboardShortcut(KeyEquivalent(character), modifiers: flags)
    }
}

extension View {
    @MainActor func cairnShortcut(_ id: CommandID) -> some View {
        keyboardShortcut(Shortcuts.shared.shortcut(id))
    }
}

struct ShortcutSettings: View {
    private let shortcuts = Shortcuts.shared
    @State private var resetting = false

    var body: some View {
        List {
            Section {
                ForEach(shortcuts.table.commands, id: \.id) { command in
                    let binding = shortcuts.table.bindings(for: command.id).first
                    NavigationLink {
                        ShortcutEditor(command: command, chord: binding?.chord ?? command.defaults.first?.chord)
                    } label: {
                        LabeledContent(localized(command.titleKey)) {
                            Text(binding.map(shortcuts.table.displayString) ?? localized("None")).monospaced()
                        }
                    }
                }
            } footer: {
                Text(localized("Connect a hardware keyboard to use these shortcuts."))
            }
            Button(localized("Restore Defaults"), role: .destructive) { resetting = true }
                .disabled(shortcuts.table.modifiedCommands.isEmpty)
                .confirmationDialog(localized("Restore all keyboard shortcuts?"), isPresented: $resetting, titleVisibility: .visible) {
                    Button(localized("Restore Defaults"), role: .destructive) { shortcuts.table.resetAll() }
                }
        }
        .navigationTitle(localized("Keyboard Shortcuts"))
    }
}

private struct ShortcutEditor: View {
    let command: CommandDefinition
    @State private var key: String
    @State private var modifiers: Set<KeyChord.Modifier>
    @Environment(\.dismiss) private var dismiss
    private let shortcuts = Shortcuts.shared

    init(command: CommandDefinition, chord: KeyChord?) {
        self.command = command
        _modifiers = State(initialValue: chord?.modifiers ?? [.command])
        if case .character(let key) = chord?.key { _key = State(initialValue: key) }
        else { _key = State(initialValue: "a") }
    }

    private var binding: KeyBinding { .keyboard(KeyChord(modifiers: modifiers, key: .character(key))) }
    private var error: String? {
        if modifiers == [.command], ["h", "z"].contains(key) { return localized("Reserved shortcut") }
        switch shortcuts.table.validate(binding, for: command.id) {
        case .ok, .duplicateOnSameCommand: return nil
        case .locked: return localized("Reserved shortcut")
        case .needsModifier: return localized("Choose Command, Control or Option.")
        case .conflict(let other):
            let title = shortcuts.table.titleKey(for: other) ?? other.rawValue
            return localized("Already used by") + " " + localized(title)
        }
    }

    var body: some View {
        Form {
            Section {
                Picker(localized("Key"), selection: $key) {
                    ForEach(Array("abcdefghijklmnopqrstuvwxyz0123456789[];'/.,-="), id: \.self) { character in
                        Text(String(character).uppercased()).tag(String(character))
                    }
                }
                ForEach(KeyChord.Modifier.allCases, id: \.self) { modifier in
                    Toggle(modifier.rawValue.capitalized, isOn: Binding {
                        modifiers.contains(modifier)
                    } set: { enabled in
                        if enabled { modifiers.insert(modifier) } else { modifiers.remove(modifier) }
                    })
                }
            } header: {
                Text(shortcuts.table.displayString(binding)).font(.title2.monospaced())
            } footer: {
                if let error { Text(error).foregroundStyle(.red) }
            }
            Button(localized("Save")) {
                shortcuts.table.setBindings([binding], for: command.id)
                dismiss()
            }.disabled(error != nil)
            if let original = command.defaults.first {
                Button(localized("Default") + "  " + shortcuts.table.displayString(original)) {
                    if case .character(let name) = original.chord?.key { key = name }
                    modifiers = original.chord?.modifiers ?? [.command]
                }
            }
            Button(localized("Remove Shortcut"), role: .destructive) {
                shortcuts.table.setBindings([], for: command.id)
                dismiss()
            }
        }.navigationTitle(localized(command.titleKey))
    }
}
