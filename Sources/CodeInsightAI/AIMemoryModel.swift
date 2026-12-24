import Foundation
import Observation

/// What is kept about the open project, for its reader to look through, correct and delete. Each
/// note says whether it holds at the version showing.
@MainActor
@Observable
package final class AIMemoryModel {
    package struct Note: Identifiable, Sendable {
        package let record: AIMemory.Record
        package let note: AIMemory.Note
        package let standing: AIMemoryCheck.Standing
        package let cited: [Cited]
        package var id: String { record.id }
    }

    /// Cited code and where it is now; `id` is its place in the note.
    package struct Cited: Identifiable, Sendable {
        package let id: Int
        package let cite: AIMemory.Cite
        package let place: AIMemoryCheck.Place
    }

    package struct Conversation: Identifiable, Sendable {
        package let id: String
        package let records: [AIMemory.Record]
        package let turns: [AIMemory.Turn]
    }

    /// Newest first, those that match `query`.
    package var notes: [Note] { allNotes.filter { matches([$0.note.title, $0.note.text] + $0.note.cites.flatMap { [$0.path, $0.symbol ?? ""] }) } }
    package var conversations: [Conversation] { allConversations.filter { matches($0.turns.flatMap { [$0.question, $0.answer] }) } }
    package var query = ""
    /// Other projects' memories whose folder is gone, which may be this one's from before it moved.
    package private(set) var moved: [AIMemory.Stored] = []
    package private(set) var isLoaded = false
    /// Why the last change was not written.
    package private(set) var error: String?

    private var allNotes: [Note] = []
    private var allConversations: [Conversation] = []
    @ObservationIgnored private var contents = AIMemoryContents([])
    @ObservationIgnored private let memory: AIMemory
    @ObservationIgnored private let snapshot: AISnapshot

    package init(memory: AIMemory, snapshot: AISnapshot) {
        self.memory = memory
        self.snapshot = snapshot
    }

    private func matches(_ texts: [String]) -> Bool {
        let query = query.trimmingCharacters(in: .whitespaces)
        return query.isEmpty || texts.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    package func load() async {
        let (memory, snapshot) = (memory, snapshot)
        let (contents, notes, moved) = await Task.detached(priority: .userInitiated) {
            let contents = AIMemoryContents(memory.records())
            var check = AIMemoryCheck(snapshot)
            let notes = contents.notes.map { record, note in
                Note(record: record, note: note, standing: check.standing(of: note),
                     cited: note.cites.enumerated().map { Cited(id: $0, cite: $1, place: check.place(of: $1)) })
            }
            return (contents, notes, memory.moved)
        }.value
        self.contents = contents
        allNotes = notes
        self.moved = moved
        // The newest conversation first, its questions in order.
        var order: [String] = []
        let byConversation = Dictionary(grouping: contents.turns) { $0.turn.conversation }
        for (_, turn) in contents.turns where !order.contains(turn.conversation) { order.append(turn.conversation) }
        allConversations = order.map { id in
            let turns = byConversation[id]!.reversed()
            return Conversation(id: id, records: turns.map(\.record), turns: turns.map(\.turn))
        }
        isLoaded = true
    }

    /// The reader's own words: a new note, or in place of one, about the same code.
    package func save(title: String, text: String, inPlaceOf old: Note? = nil) async {
        let snapshot = snapshot
        await change { memory in
            try memory.append(.init(by: .reader, .note(.init(
                title: title.trimmingCharacters(in: .whitespacesAndNewlines), text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                at: old?.note.at ?? .current(in: snapshot), cites: old?.note.cites ?? [], turn: old?.note.turn,
                replaces: old.map { .init(id: $0.id, because: .wrong) }))))
        }
    }

    package static func canSave(title: String, text: String) -> Bool {
        (try? AIMemory.check(title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                             text: text.trimmingCharacters(in: .whitespacesAndNewlines))) != nil
    }

    /// The note is no longer used but stays in the log.
    package func retract(_ note: Note) async {
        await change { try $0.append(.init(by: .reader, .retract(note.id))) }
    }

    package func delete(_ note: Note) async {
        let ids = contents.versions(of: note.id)
        await change { try $0.delete(ids) }
    }

    package func delete(_ conversation: Conversation) async {
        await change { try $0.delete(Set(conversation.records.map(\.id))) }
    }

    package func adopt(_ other: AIMemory.Stored) async {
        await change { try $0.adopt(other.memory) }
    }

    private func change(_ body: @escaping @Sendable (AIMemory) throws -> Void) async {
        let memory = memory
        error = await Task.detached(priority: .userInitiated) { () -> String? in
            do { try body(memory) } catch { return "\(error)" }
            return nil
        }.value
        await load()
    }
}
