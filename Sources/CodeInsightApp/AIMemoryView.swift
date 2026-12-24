import CodeInsightAI
import CodeInsightReaderCore
import SwiftUI

/// The sheet behind Memory in the AI panel: the notes and the earlier conversations kept about
/// the open project. Notes can be written, corrected, retracted and deleted; conversations only
/// read and deleted.
struct AIMemoryView: View {
    private enum Shown { case notes, conversations }

    /// A note being written; `old` is the one it corrects.
    private struct Draft {
        var title: String
        var text: String
        let old: AIMemoryModel.Note?
    }

    @State var model: AIMemoryModel
    let theme: ReaderTheme
    /// Opens a project-relative path at a line.
    let onOpen: (String, Int) -> Void
    let onClose: () -> Void

    @AppStorage(AIMemory.enabledKey) private var isEnabled = true
    @State private var shown = Shown.notes
    @State private var noteID: String?
    @State private var conversationID: String?
    @State private var draft: Draft?
    @State private var confirmsDeletion = false

    private var note: AIMemoryModel.Note? { model.notes.first { $0.id == noteID } }
    private var conversation: AIMemoryModel.Conversation? { model.conversations.first { $0.id == conversationID } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker(localized("ai.memory"), selection: $shown) {
                    Text(localizedFormat("ai.memory.notes", model.notes.count)).tag(Shown.notes)
                    Text(localizedFormat("ai.memory.conversations", model.conversations.count)).tag(Shown.conversations)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                TextField(localized("ai.memory.search"), text: $model.query)
                    .textFieldStyle(.roundedBorder)
                Button(localized("ai.memory.new")) {
                    shown = .notes
                    draft = Draft(title: "", text: "", old: nil)
                }
                .disabled(draft != nil)
            }
            .padding(12)
            Divider()
            HSplitView {
                list.frame(minWidth: 220, idealWidth: 260, maxWidth: 300, maxHeight: .infinity)
                ScrollView { detail.frame(maxWidth: .infinity, alignment: .leading).padding(16) }
                    .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            footer.padding(12)
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 420, idealHeight: 520)
        .task { await model.load() }
        .confirmationDialog(localized(shown == .notes ? "ai.memory.delete.note" : "ai.memory.delete.conversation"),
                            isPresented: $confirmsDeletion) {
            Button(localized("ai.memory.delete"), role: .destructive) {
                let (note, conversation) = (note, conversation)
                Task {
                    if shown == .notes { if let note { await model.delete(note) } } else if let conversation { await model.delete(conversation) }
                }
            }
        } message: {
            Text(localized("ai.memory.delete.message"))
        }
    }

    @ViewBuilder private var list: some View {
        switch shown {
        case .notes:
            List(model.notes, selection: $noteID) { note in
                VStack(alignment: .leading, spacing: 2) {
                    Text(note.note.title).lineLimit(2)
                    let line = Self.day(note.record.date) + " · " + Self.name(of: note.standing)
                    if note.standing == .holds { Text(line).font(.caption).foregroundStyle(.secondary) } else { warning(line) }
                }
                .padding(.vertical, 2)
            }
            .disabled(draft != nil)
        case .conversations:
            List(model.conversations, selection: $conversationID) { conversation in
                VStack(alignment: .leading, spacing: 2) {
                    Text(conversation.turns.first?.question ?? "").lineLimit(2)
                    Text((conversation.records.first.map { Self.day($0.date) + " · " } ?? "")
                        + localizedFormat("ai.memory.questions", conversation.turns.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let editing = draft, shown == .notes {
            editor(editing)
        } else if shown == .notes, let note {
            detail(of: note)
        } else if shown == .conversations, let conversation {
            detail(of: conversation)
        } else if model.isLoaded {
            Text(nothingShown).foregroundStyle(.secondary)
        }
    }

    private var nothingShown: String {
        let isNotes = shown == .notes
        guard isNotes ? model.notes.isEmpty : model.conversations.isEmpty else {
            return localized(isNotes ? "ai.memory.choose.note" : "ai.memory.choose.conversation")
        }
        if !model.query.trimmingCharacters(in: .whitespaces).isEmpty { return localized("ai.memory.noMatch") }
        return localized(isNotes ? "ai.memory.empty.notes" : "ai.memory.empty.conversations")
    }

    /// Orange letters are too faint on a light background, so only the sign is orange.
    private func warning(_ text: String) -> some View {
        Label { Text(text) } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
        }
        .labelStyle(.titleAndIcon)
        .font(.caption)
    }

    private func detail(of note: AIMemoryModel.Note) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(note.note.title).font(.headline).textSelection(.enabled)
            AIMarkdownText(markdown: note.note.text, theme: theme)
            ForEach(note.cited) { cited in
                switch cited.place {
                case .same(let path, let line, let endLine): link(path, line, endLine, isChanged: false)
                case .changed(let path, let line, let endLine): link(path, line, endLine, isChanged: true)
                case .gone:
                    Text(localizedFormat("ai.memory.gone", cited.cite.place))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            Text(origin(localized(note.record.by == .reader ? "ai.memory.by.reader" : "ai.memory.by.model"), note.record, note.note.at))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button(localized("ai.memory.edit")) { draft = Draft(title: note.note.title, text: note.note.text, old: note) }
                Button(localized("ai.memory.retract")) { Task { await model.retract(note) } }
                    .help(localized("ai.memory.retract.help"))
                Button(localized("ai.memory.delete.ask")) { confirmsDeletion = true }
            }
        }
    }

    private func link(_ path: String, _ line: Int, _ endLine: Int, isChanged: Bool) -> some View {
        HStack(spacing: 6) {
            Button("\(path):\(line)" + (endLine > line ? "–\(endLine)" : "")) { onOpen(path, line) }
                .buttonStyle(.link)
                .font(.system(.caption, design: .monospaced))
                .help(localized("ai.card.open"))
            if isChanged { warning(Self.name(of: .changed)) }
        }
    }

    private func detail(of conversation: AIMemoryModel.Conversation) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(zip(conversation.records, conversation.turns)), id: \.0.id) { record, turn in
                VStack(alignment: .leading, spacing: 6) {
                    Text(turn.question).font(.headline).textSelection(.enabled)
                    AIMarkdownText(markdown: turn.answer, theme: theme)
                    Text(origin(turn.model, record, turn.at)).font(.caption).foregroundStyle(.secondary)
                }
            }
            Button(localized("ai.memory.delete.ask")) { confirmsDeletion = true }
        }
    }

    private func editor(_ editing: Draft) -> some View {
        let title = Binding { draft?.title ?? "" } set: { draft?.title = $0 }
        let text = Binding { draft?.text ?? "" } set: { draft?.text = $0 }
        return VStack(alignment: .leading, spacing: 10) {
            TextField(localizedFormat("ai.memory.title", AIMemory.maxTitle), text: title)
            TextEditor(text: text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(6)
                .frame(minHeight: 160)
                .background(Color(nsColor: .textBackgroundColor))
                .border(.separator)
                .accessibilityLabel(localized("ai.memory.text"))
            let length = localizedFormat("ai.memory.length", editing.text.count, AIMemory.maxText)
            if editing.text.count > AIMemory.maxText { warning(length) } else { Text(length).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button(localized("ai.memory.save")) {
                    draft = nil
                    Task {
                        await model.save(title: editing.title, text: editing.text, inPlaceOf: editing.old)
                        // What could not be kept is still there to save again.
                        if model.error == nil { noteID = model.notes.first?.id } else { draft = editing }
                    }
                }
                .disabled(!AIMemoryModel.canSave(title: editing.title, text: editing.text))
                Button(localized("main.cancel")) { draft = nil }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.moved) { other in
                HStack {
                    Text(localizedFormat("ai.memory.moved", other.memory.project.path))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Spacer()
                    Button(localized("ai.memory.adopt")) { Task { await model.adopt(other) } }.controlSize(.small)
                }
            }
            if let error = model.error { warning(localizedFormat("ai.memory.failed", error)) }
            HStack {
                Text(localized(isEnabled ? "ai.memory.about" : "ai.memory.off"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(localized("ai.memory.done"), action: onClose).keyboardShortcut(.cancelAction)
            }
        }
    }

    private func origin(_ author: String, _ record: AIMemory.Record, _ version: AIMemory.Version) -> String {
        let commit = version.commit.map { String($0.prefix(7)) }
        let place = commit.map { version.dirty ? localizedFormat("ai.memory.at.dirty", $0) : $0 }
        return ([author, Self.day(record.date)] + (place.map { [$0] } ?? [])).joined(separator: " · ")
    }

    private static func day(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .omitted) }

    private static func name(of standing: AIMemoryCheck.Standing) -> String {
        localized("ai.memory.standing.\(standing.rawValue)")
    }
}

/// Markdown as the AI panel shows it. A model wrote it, perhaps about another version, so its links
/// only show where they lead.
private struct AIMarkdownText: NSViewRepresentable {
    let markdown: String
    let theme: ReaderTheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AIAnswerTextView { .make() }

    func updateNSView(_ view: AIAnswerTextView, context: Context) {
        guard context.coordinator.shown != markdown else { return }
        context.coordinator.shown = markdown
        let text = AIAnswerTextView.rendered(markdown, theme: theme)
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { link, range, _ in
            guard let link else { return }
            text.removeAttribute(.link, range: range)
            text.addAttributes([.toolTip: (link as? URL)?.absoluteString ?? "\(link)", .foregroundColor: theme.foregroundColor], range: range)
        }
        view.textStorage?.setAttributedString(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AIAnswerTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite, let container = nsView.textContainer else { return nil }
        // SwiftUI tries widths it does not use; the text stays laid out for the one it has.
        let own = container.size
        defer { container.size = own }
        container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }

    final class Coordinator {
        var shown: String?
    }
}
