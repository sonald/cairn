import AppKit
import CodeInsightAppModel
import SwiftUI

/// One active recorder (K-R3.3). A local event monitor swallows key events
/// while recording, so menu key equivalents (⌘R …) never fire mid-recording;
/// Esc cancels, ⌫ clears the edited binding, modifier-only presses are
/// ignored, and gesture rows record the first click's modifier set.
@MainActor
final class KeyChordRecordingSession {
    enum Decision {
        /// Not for the recorder: the event goes on.
        case pass
        /// Swallowed while the recording goes on.
        case ignore
        case cancel
        case clear
        case record(KeyBinding)
    }

    private let isGesture: Bool
    private let onDecision: @MainActor (Decision) -> Void
    private var monitor: Any?
    /// The window the recording belongs to. The local monitor sees every
    /// window's events; one from another window (Settings closed or left
    /// mid-recording) ends the recording and passes through untouched, so
    /// it can never be captured as a binding. Nil accepts any window.
    private let windowNumber: Int?

    init(
        isGesture: Bool,
        windowNumber: Int? = nil,
        onDecision: @escaping @MainActor (Decision) -> Void
    ) {
        self.isGesture = isGesture
        self.windowNumber = windowNumber
        self.onDecision = onDecision
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) {
            [weak self] event in
            let swallowed = MainActor.assumeIsolated {
                self?.consume(event) ?? false
            }
            return swallowed ? nil : event
        }
    }

    /// Consumes an event while recording; true means the event was swallowed
    /// before it could reach menus or the responder chain.
    private func consume(_ event: NSEvent) -> Bool {
        if let windowNumber, event.windowNumber != windowNumber {
            onDecision(.cancel)
            return false
        }
        let decision = evaluate(event)
        if case .pass = decision { return false }
        onDecision(decision)
        return true
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func evaluate(_ event: NSEvent) -> Decision {
        switch event.type {
        case .keyDown:
            if event.keyCode == 53 { return .cancel } // Esc
            // A modifier-only press keeps recording (K-R3.3).
            guard let chord = KeyChord(event: event) else { return .ignore }
            if case .special(.delete) = chord.key { return .clear }
            // Gesture rows ignore plain typing.
            return isGesture ? .pass : .record(.keyboard(chord))
        case .leftMouseDown where isGesture:
            return .record(.click(Set(event.modifierFlags)))
        default:
            return .pass
        }
    }
}

/// Settings-page state (K0b): the effective table plus search, filter, and
/// recording state. Every mutation goes through `commit`, which hands the
/// new table to the application (persist + rebuild every surface) and gets
/// the authoritative table back via `applyCommitted`.
@MainActor
@Observable
final class KeyBindingSettingsModel {
    enum Tab: String {
        case reader
        case exact
        case ai
        case keybindings
    }

    struct PendingConflict: Equatable {
        let command: CommandID
        let slot: Int?
        let binding: KeyBinding
        let other: CommandID
    }

    struct RowError: Equatable {
        let command: CommandID
        let message: String
    }

    private(set) var table: KeyBindingTable
    var selectedTab: Tab = .reader {
        didSet {
            if selectedTab != .keybindings { endRecording() }
        }
    }
    private(set) var recording: (command: CommandID, slot: Int?)?
    private(set) var pendingConflict: PendingConflict?
    private(set) var rowError: RowError?
    var query = ""
    var keySearchChord: KeyChord?
    var filterModifiedOnly = false
    private let onCommit: @MainActor (KeyBindingTable) -> Void
    private var recordingSession: KeyChordRecordingSession?

    init(table: KeyBindingTable, onCommit: @escaping @MainActor (KeyBindingTable) -> Void) {
        self.table = table
        self.onCommit = onCommit
    }

    // MARK: Read points (self-test / tests)

    func isModified(_ id: CommandID) -> Bool {
        table.modifiedCommands.contains(id)
    }

    var modifiedCount: Int { table.modifiedCommands.count }

    func isLocked(_ id: CommandID) -> Bool {
        table.bindings(for: id).contains { table.isLocked($0) }
    }

    /// Commands added by the lens type-follow work (P1 / P3) carry the
    /// "新增" tag until the next release (K-R3.2).
    static let newCommands: Set<CommandID> = [
        .navigateTypeDefinition, .readerGestureTypeDefinition,
        .lensTrackSymbol, .lensTrackEnclosing, .lensTogglePin,
    ]

    func isNew(_ id: CommandID) -> Bool { Self.newCommands.contains(id) }

    // MARK: Search & filter (K-R3.4)

    var visibleCommands: [CodeInsightAppModel.CommandGroup: [CommandDefinition]] {
        let queryKey = query.trimmingCharacters(in: .whitespaces).lowercased()
        let visible = table.commands.filter { definition in
            let bindings = table.bindings(for: definition.id)
            if filterModifiedOnly, !isModified(definition.id) { return false }
            if let chord = keySearchChord, !bindings.contains(.keyboard(chord)) { return false }
            return queryKey.isEmpty || [
                localized(definition.titleKey),
                Self.groupTitle(definition.group),
                bindings.map { table.displayString($0) }.joined(separator: " "),
                definition.id.rawValue,
            ].contains { $0.lowercased().contains(queryKey) }
        }
        return Dictionary(grouping: visible, by: \.group)
    }

    static func groupTitle(_ group: CodeInsightAppModel.CommandGroup) -> String {
        localized("keybinding.group.\(group.rawValue)")
    }

    // MARK: Mutations

    /// Begins recording for a command; `slot` nil means "add a new binding".
    func beginRecording(command: CommandID, slot: Int?, in window: NSWindow? = nil) {
        guard pendingConflict == nil else { return }
        endRecording()
        rowError = nil
        recording = (command, slot)
        recordingSession = KeyChordRecordingSession(
            isGesture: table.definition(for: command)?.group == .readerGestures,
            windowNumber: window?.windowNumber
        ) { [weak self] decision in
            guard let self else { return }
            switch decision {
            case .cancel: endRecording()
            case .clear:
                commit { Self.put(nil, at: slot, of: command, in: &$0) }
                endRecording()
            case .record(let binding): record(binding, for: command, slot: slot)
            case .pass, .ignore: break
            }
        }
        recordingSession?.start()
    }

    /// Puts `binding` in the slot, or adds it when there is no such slot; nil empties the slot.
    private static func put(
        _ binding: KeyBinding?, at slot: Int?, of command: CommandID, in table: inout KeyBindingTable
    ) {
        var bindings = table.bindings(for: command)
        if let slot, bindings.indices.contains(slot) {
            bindings.replaceSubrange(slot...slot, with: binding.map { [$0] } ?? [])
        } else if let binding {
            bindings.append(binding)
        }
        table.setBindings(bindings, for: command)
    }

    func endRecording() {
        recordingSession?.stop()
        recordingSession = nil
        recording = nil
    }

    /// Applies a recorded binding: validates (K-R2), then either applies,
    /// surfaces the conflict bar, or shows the red error under the row.
    func record(_ binding: KeyBinding, for command: CommandID, slot: Int?) {
        func refuse(_ message: String) { rowError = RowError(command: command, message: message) }
        switch table.validate(binding, for: command) {
        case .ok: commit { Self.put(binding, at: slot, of: command, in: &$0) }
        case let .conflict(other):
            pendingConflict = PendingConflict(command: command, slot: slot, binding: binding, other: other)
        case .locked: refuse(localized("keybinding.error.locked"))
        case .needsModifier: refuse(localized("keybinding.error.needsModifier"))
        case .duplicateOnSameCommand: refuse(localized("keybinding.error.duplicate"))
        }
        endRecording()
    }

    func cancelConflict() {
        pendingConflict = nil
    }

    /// K-R2.3: the conflict bar's "替换". Removes the edited slot (when the
    /// recording started on an existing keycap), takes the binding from the
    /// other command, and applies both as one commit.
    func replaceConflict() {
        guard let pending = pendingConflict else { return }
        commit { table in
            Self.put(nil, at: pending.slot, of: pending.command, in: &table)
            table.replace(pending.binding, for: pending.command, takingFrom: pending.other)
        }
        pendingConflict = nil
    }

    /// Gives a command back a binding another one holds.
    func takeBack(_ withheld: KeyBindingTable.Withheld, for id: CommandID) {
        commit { $0.replace(withheld.binding, for: id, takingFrom: withheld.owner) }
        endRecording()
        rowError = nil
    }

    func reset(_ id: CommandID) {
        commit { $0.reset(id) }
        rowError = nil
    }

    func resetAll() {
        commit { $0.resetAll() }
        endRecording()
        rowError = nil
    }

    /// The one-shot recorder behind "按键搜索" (K-R3.4): the first chord,
    /// Esc, or a key from another window ends it — it must never keep
    /// swallowing the application's keys.
    func makeKeySearchSession(in window: NSWindow?) -> KeyChordRecordingSession {
        var session: KeyChordRecordingSession?
        let created = KeyChordRecordingSession(
            isGesture: false,
            windowNumber: window?.windowNumber
        ) { [weak self] decision in
            if case .ignore = decision { return }
            session?.stop()
            session = nil
            if case let .record(.keyboard(chord)) = decision { self?.keySearchChord = chord }
        }
        session = created
        return created
    }

    private func commit(_ mutate: (inout KeyBindingTable) -> Void) {
        var table = self.table
        mutate(&table)
        onCommit(table)
    }

    /// Called back by the application after a commit was applied and
    /// persisted; also the path for external table updates.
    func applyCommitted(_ table: KeyBindingTable) {
        self.table = table
    }
}

/// The "快捷键" settings page (K-R3): grouped single-column list with
/// sticky section headers, recording keycaps, inline conflicts, and search.
struct KeybindingsSettingsView: View {
    @Bindable var model: KeyBindingSettingsModel
    @State private var confirmsResetAll = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar.padding(12)
            Divider()
            listBody
            Divider()
            footer.padding(12)
        }
    }

    private var toolbar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField(
                    localized("keybinding.search"), text: $model.query
                )
                .textFieldStyle(.plain)
                .accessibilityIdentifier("keybinding.search")
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                keySearchButton
            }
            HStack(spacing: 8) {
                filterChip(
                    title: localized("keybinding.filter.all"),
                    active: !model.filterModifiedOnly,
                    identifier: "keybinding.filter.all"
                ) {
                    model.filterModifiedOnly = false
                }
                filterChip(
                    title: localizedFormat(
                        "keybinding.filter.modified", model.modifiedCount
                    ),
                    active: model.filterModifiedOnly,
                    identifier: "keybinding.filter.modified"
                ) {
                    model.filterModifiedOnly = true
                }
                Spacer()
            }
        }
    }

    @ViewBuilder
    private var keySearchButton: some View {
        if let chord = model.keySearchChord {
            Button {
                model.keySearchChord = nil
            } label: {
                KeyCap(text: model.table.displayString(.keyboard(chord)))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("keybinding.keySearch.clear")
            .help(localized("keybinding.keySearch.clear.hint"))
        } else {
            Button {
                startKeySearch()
            } label: {
                Image(systemName: "keyboard")
            }
            .accessibilityIdentifier("keybinding.keySearch")
            .help(localized("keybinding.keySearch.hint"))
        }
    }

    @State private var keySearchSession: KeyChordRecordingSession?

    private func startKeySearch() {
        keySearchSession?.stop()
        keySearchSession = model.makeKeySearchSession(in: NSApp.keyWindow)
        keySearchSession?.start()
    }

    private func filterChip(
        title: String, active: Bool, identifier: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(active ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .overlay(Capsule().stroke(Color.secondary.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private var listBody: some View {
        let visible = model.visibleCommands
        if visible.isEmpty {
            VStack(spacing: 6) {
                Text(localized("keybinding.empty.title"))
                    .font(.headline)
                Text(localized("keybinding.empty.hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(CodeInsightAppModel.CommandGroup.allCases, id: \.self) { group in
                        if let commands = visible[group], !commands.isEmpty {
                            Section {
                                ForEach(commands, id: \.id) { definition in
                                    KeyBindingRow(model: model, definition: definition)
                                    Divider()
                                }
                            } header: {
                                HStack {
                                    Text(KeyBindingSettingsModel.groupTitle(group))
                                        .font(.subheadline.weight(.semibold))
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(.bar)
                            }
                        }
                    }
                }
            }
            .accessibilityIdentifier("keybinding.list")
        }
    }

    private var footer: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(localized("keybinding.footer"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(localized("keybinding.resetAll")) {
                confirmsResetAll = true
            }
            .accessibilityIdentifier("keybinding.resetAll")
            .confirmationDialog(
                localized("keybinding.resetAll.confirm"),
                isPresented: $confirmsResetAll,
                titleVisibility: .visible
            ) {
                Button(localized("keybinding.resetAll"), role: .destructive) {
                    model.resetAll()
                }
                Button(localized("settings.cancel"), role: .cancel) {}
            }
        }
    }
}

private struct KeyBindingRow: View {
    @Bindable var model: KeyBindingSettingsModel
    let definition: CommandDefinition
    @State private var hovering = false

    private var bindings: [KeyBinding] {
        model.table.bindings(for: definition.id)
    }

    private var isLockedRow: Bool { model.isLocked(definition.id) }
    private var isFixedRow: Bool { definition.group == .panels }
    private var isGestureRow: Bool { definition.group == .readerGestures }
    private var isRecording: Bool {
        model.recording?.command == definition.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.isModified(definition.id) ? Color.accentColor : Color.clear)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(localized(definition.titleKey))
                    .lineLimit(1)
                if model.isNew(definition.id) {
                    Text(localized("keybinding.newTag"))
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                }
                Spacer()
                keycaps
                if model.isModified(definition.id) {
                    Button(localized("keybinding.reset")) {
                        model.reset(definition.id)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .accessibilityIdentifier("keybinding.reset.\(definition.id.rawValue)")
                }
                if isLockedRow {
                    Image(systemName: "lock.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help(localized("keybinding.error.locked"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            if isRecording {
                recordingHint
            }
            if let error = model.rowError, error.command == definition.id {
                Text(error.message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("keybinding.error.\(definition.id.rawValue)")
            }
            if let pending = model.pendingConflict, pending.command == definition.id {
                conflictBar(pending)
            } else {
                ForEach(model.table.withheld(for: definition.id), id: \.self) { withheld in
                    assignedBar(withheld.binding, to: withheld.owner) {
                        Button(localized("keybinding.takeBack")) {
                            model.takeBack(withheld, for: definition.id)
                        }
                        .accessibilityIdentifier("keybinding.takeBack.\(definition.id.rawValue)")
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keybinding.row.\(definition.id.rawValue)")
    }

    @ViewBuilder
    private var keycaps: some View {
        if isRecording {
            // Adding to a row that has bindings always asks for the keyboard.
            let gesture = isGestureRow && (model.recording?.slot != nil || bindings.isEmpty)
            KeyCap(text: localized(gesture ? "keybinding.recording.gesture" : "keybinding.recording.keyboard"),
                   isPlaceholder: true)
        } else if bindings.isEmpty {
            KeyCap(text: localized("keybinding.none"), isPlaceholder: true)
        } else {
            HStack(spacing: 4) {
                ForEach(bindings, id: \.self) { binding in
                    KeyCap(
                        text: model.table.displayString(binding),
                        isFixed: isFixedRow,
                        isLocked: model.table.isLocked(binding)
                    )
                    .accessibilityIdentifier(keycapIdentifier(binding))
                    .onTapGesture {
                        guard !isFixedRow, !isLockedRow,
                              let slot = bindings.firstIndex(of: binding)
                        else { return }
                        model.beginRecording(command: definition.id, slot: slot, in: NSApp.keyWindow)
                    }
                }
                if hovering, !isFixedRow, !isLockedRow {
                    Button {
                        model.beginRecording(command: definition.id, slot: nil, in: NSApp.keyWindow)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("keybinding.add.\(definition.id.rawValue)")
                    .help(localized("keybinding.add.hint"))
                }
            }
        }
    }

    private var recordingHint: some View {
        Text(localized(
            isGestureRow ? "keybinding.recording.gesture.hint" : "keybinding.recording.hint"
        ))
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
    }

    private func conflictBar(_ pending: KeyBindingSettingsModel.PendingConflict) -> some View {
        assignedBar(pending.binding, to: pending.other) {
            Button(localized("keybinding.conflict.replace")) {
                model.replaceConflict()
            }
            .accessibilityIdentifier("keybinding.conflict.replace")
            Button(localized("keybinding.conflict.cancel")) {
                model.cancelConflict()
            }
            .accessibilityIdentifier("keybinding.conflict.cancel")
        }
        .accessibilityIdentifier("keybinding.conflict")
    }

    /// Names the command that holds `binding`, with what can be done about it.
    private func assignedBar(
        _ binding: KeyBinding, to owner: CommandID, @ViewBuilder actions: () -> some View
    ) -> some View {
        HStack(spacing: 8) {
            Text(localizedFormat(
                "keybinding.conflict.format",
                model.table.displayString(binding),
                localized(model.table.titleKey(for: owner) ?? owner.rawValue)
            ))
            .font(.caption)
            .lineLimit(2)
            Spacer()
            actions()
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.yellow.opacity(0.18))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.yellow.opacity(0.55), lineWidth: 1)
        )
        .padding(.horizontal, 12)
    }

    private func keycapIdentifier(_ binding: KeyBinding) -> String {
        "keybinding.keycap.\(definition.id.rawValue)."
            + model.table.displayString(binding)
    }
}

/// A keycap: bordered monospaced capsule. Fixed panel keys render filled and
/// read-only; placeholders ("按下组合键…", "未设置") render dashed.
struct KeyCap: View {
    let text: String
    var isPlaceholder = false
    var isFixed = false
    var isLocked = false

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isFixed ? Color.secondary.opacity(0.12) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .stroke(
                        isPlaceholder ? Color.secondary.opacity(0.4) : Color.secondary.opacity(0.7),
                        style: StrokeStyle(lineWidth: 1, dash: isPlaceholder ? [3] : [])
                    )
            )
            .foregroundStyle(isPlaceholder ? .secondary : .primary)
    }
}
