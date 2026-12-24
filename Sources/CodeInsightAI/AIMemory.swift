import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import Darwin
import Foundation

/// What the questions about one project left for later ones: the finished questions with their
/// answers, and notes. JSON Lines files, one per month, that every window and process appends to.
///
/// A line is never changed. Most changes to the code a reader sees are another commit checked
/// out, and what was true at this one is true again on the way back, so a note stays as it was
/// written and whether it holds is found out each time (see `AIMemoryCheck`); a later line
/// corrects or retracts it. Only the reader deletes.
package struct AIMemory: Sendable {
    /// The project's own folder, named by a hash.
    let directory: URL
    /// Written beside the log, so that the reader can tell the folders apart.
    package let project: Project
    /// The question being answered, which the notes it leads to name, and the conversation it is in.
    var turn: String?
    var question = ""
    var conversation: String?

    package struct Project: Codable, Equatable, Sendable {
        package let path: String
        package let name: String
    }

    package enum Author: String, Codable, Sendable { case reader, model }

    /// The version something was read at.
    package struct Version: Codable, Equatable, Sendable {
        /// Of a working tree, the commit checked out then; nil without one.
        package var commit: String?
        /// The working tree had changes that were not committed.
        package var dirty = false
    }

    /// Code a note is about, whole, so that it can be compared with any version later and shown
    /// even when no commit has it any more.
    package struct Cite: Codable, Equatable, Sendable {
        package let path: String
        /// At the note's version.
        package let line: Int
        package let endLine: Int
        /// The declaration the lines are of; nil for lines on their own.
        package let symbol: String?
        package let kind: String?
        package let code: String
        /// Of the whole file.
        let fileHash: String

        package var place: String { AIMemory.place(path, line, endLine) }
    }

    package struct Note: Codable, Equatable, Sendable {
        package enum Because: String, Codable, Sendable {
            /// The older note is out, at every version.
            case wrong
            /// Both stand, each where its own code is.
            case changed
        }
        package struct Replaced: Codable, Equatable, Sendable {
            package let id: String
            package let because: Because
        }

        package let title: String
        package let text: String
        package let at: Version
        package let cites: [Cite]
        /// The question it came from.
        package var turn: String?
        package var replaces: Replaced?
    }

    package struct Turn: Codable, Equatable, Sendable {
        package struct Selection: Codable, Equatable, Sendable {
            package let path: String
            package let line: Int
            package let endLine: Int
            package let text: String
            /// The commit it was read at when not the conversation's.
            package let revision: String?
        }
        package struct Step: Codable, Equatable, Sendable {
            package let kind: String
            package let subject: String
            /// The script, when it was one.
            package let code: String?
        }

        /// The first question of its conversation.
        package let conversation: String
        package let question: String
        package let selection: Selection?
        package let answer: String
        /// The code the answer cites; nil when it is about past versions, when that was too much
        /// to keep, or when Cairn did not keep it yet.
        package var cites: [Cite]?
        package let steps: [Step]
        package let at: Version
        package let model: String
        package let input: Int
        package let output: Int
        package let seconds: Double
    }

    package enum Content: Equatable, Sendable {
        case turn(Turn)
        case note(Note)
        /// The reader took back the note with this ID.
        case retract(String)
    }

    /// One line of the log.
    package struct Record: Equatable, Sendable, Identifiable {
        package let id: String
        package let date: Date
        package let by: Author
        package let content: Content

        init(id: String? = nil, date: Date = Date(), by: Author, _ content: Content) {
            let prefix = switch content {
            case .turn: "t"
            case .note: "n"
            case .retract: "r"
            }
            self.id = id ?? AIMemory.newID(prefix)
            // As it reads back from the file.
            self.date = Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
            self.by = by
            self.content = content
        }
    }

    enum Problem: Error, CustomStringConvertible {
        case file(String, Int32)
        var description: String {
            switch self {
            case .file(let name, let code): "\(name): \(String(cString: strerror(code)))"
            }
        }
    }

    // MARK: Where

    package static let enabledKey = "ai.memory.enabled"
    package static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    package static var defaultParent: URL {
        AIGuideModel.defaultDirectory.deletingLastPathComponent().appendingPathComponent("memory", isDirectory: true)
    }

    /// The memory of the project at `root`; nil where the reader turned it off.
    package static func configured(for root: URL) -> AIMemory? {
        isEnabled ? AIMemory(root: root, in: defaultParent) : nil
    }

    package init(root: URL, in parent: URL) {
        directory = parent.appendingPathComponent(Self.identity(of: root), isDirectory: true)
        project = Project(path: root.standardizedFileURL.path, name: RemoteOrigin.displayName(for: root))
    }

    private init(directory: URL, project: Project) {
        self.directory = directory
        self.project = project
    }

    /// The same for every worktree of a repository. A project on another host has a folder of its
    /// own on this Mac, named after both.
    static func identity(of root: URL) -> String {
        func directory(_ path: String, in base: URL) -> URL {
            URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines), isDirectory: true, relativeTo: base)
        }
        let root = URL(fileURLWithPath: root.path, isDirectory: true), git = root.appendingPathComponent(".git")
        var shared = root
        if let pointer = try? String(contentsOf: git, encoding: .utf8), pointer.hasPrefix("gitdir:") {
            // A linked worktree, or a submodule.
            shared = directory(String(pointer.dropFirst("gitdir:".count)), in: root)
            if let common = try? String(contentsOf: shared.appendingPathComponent("commondir"), encoding: .utf8) {
                shared = directory(common, in: shared)
            }
        } else if FileManager.default.fileExists(atPath: git.path) {
            shared = git
        }
        return hash(Array(shared.standardizedFileURL.resolvingSymlinksInPath().path.utf8))
    }

    package struct Stored: Identifiable, Sendable {
        package let memory: AIMemory
        package let bytes: Int
        package var id: URL { memory.directory }
    }

    /// Every project with something kept.
    package static func all(in parent: URL = defaultParent) -> [Stored] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(projectFile)),
                  let project = try? JSONDecoder().decode(Project.self, from: data)
            else { return nil }
            let memory = AIMemory(directory: folder, project: project)
            let bytes = memory.files().reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            return bytes == 0 ? nil : Stored(memory: memory, bytes: bytes)
        }.sorted { ($0.memory.project.name, $0.memory.project.path) < ($1.memory.project.name, $1.memory.project.path) }
    }

    /// The other projects whose folder is no longer where it was: this may be one of them, moved.
    package var moved: [Stored] {
        Self.all(in: directory.deletingLastPathComponent()).filter {
            $0.memory.directory != directory && !FileManager.default.fileExists(atPath: $0.memory.project.path)
        }
    }

    // MARK: The log

    private static let projectFile = "project.json"
    private static let fileMode: mode_t = 0o600

    /// Oldest first.
    private func files() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Only one process at a time writes to the folder.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = try siblingFileLock(for: directory.appendingPathComponent("log"))
        defer { close(lock) }
        return try body()
    }

    /// Everything kept, oldest first. A line that is not whole, or was written by a newer Cairn, is
    /// passed over and stays where it is.
    // ponytail: reads and decodes the whole log each time; keep it by the files' sizes and dates if a large one shows.
    package func records() -> [Record] {
        var seen = Set<String>()
        return files().flatMap { file in
            (try? Data(contentsOf: file))?.split(separator: 0x0A).compactMap { try? Self.decoder.decode(Record.self, from: $0) } ?? []
        }.filter { seen.insert($0.id).inserted }
    }

    package func append(_ record: Record) throws {
        try append(Self.encoder.encode(record) + Data("\n".utf8), to: Self.month(of: record.date) + ".jsonl")
    }

    private func append(_ lines: Data, to name: String) throws {
        try locked {
            try describe()
            let log = open(directory.appendingPathComponent(name).path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, Self.fileMode)
            guard log >= 0 else { throw Problem.file(name, errno) }
            defer { close(log) }
            let size = lseek(log, 0, SEEK_END)
            var last: UInt8 = 0x0A
            // The writer before this one may have died in the middle of its line.
            if size > 0 { pread(log, &last, 1, size - 1) }
            let bytes = last == 0x0A ? lines : Data("\n".utf8) + lines
            let written = bytes.withUnsafeBytes { write(log, $0.baseAddress, $0.count) }
            guard written == bytes.count else {
                let code = written < 0 ? errno : ENOSPC
                ftruncate(log, size)
                throw Problem.file(name, code)
            }
        }
    }

    /// Takes over what was kept while the project was somewhere else. Stopped halfway it can be
    /// done again: a record that is there twice counts once.
    package func adopt(_ other: AIMemory) throws {
        for file in other.files() { try append(Data(contentsOf: file), to: file.lastPathComponent) }
        try other.clear()
    }

    /// Takes lines out for good: the one thing that rewrites a file, and only when the reader asks.
    package func delete(_ ids: Set<String>) throws {
        struct Identified: Decodable { let id: String }
        try locked {
            for file in files() {
                let lines = try Data(contentsOf: file).split(separator: 0x0A)
                let kept = lines.filter { line in
                    (try? Self.decoder.decode(Identified.self, from: line)).map { !ids.contains($0.id) } ?? true
                }
                guard kept.count < lines.count else { continue }
                if kept.isEmpty { try FileManager.default.removeItem(at: file) } else {
                    try replace(file, with: Data(kept.joined(separator: [0x0A])) + Data("\n".utf8))
                }
            }
        }
    }

    /// Deletes all of it. The folder stays, with the lock that another process may be waiting for.
    package func clear() throws {
        try locked {
            for file in files() + [directory.appendingPathComponent(Self.projectFile)]
            where FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }

    private func describe() throws {
        let file = directory.appendingPathComponent(Self.projectFile)
        let data = try Self.encoder.encode(project)
        if (try? Data(contentsOf: file)) != data { try replace(file, with: data) }
    }

    private func replace(_ file: URL, with data: Data) throws {
        let new = directory.appendingPathComponent(".new")
        try? FileManager.default.removeItem(at: new)
        guard FileManager.default.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: Int(Self.fileMode)]),
              rename(new.path, file.path) == 0
        else { throw Problem.file(file.lastPathComponent, errno) }
    }

    // MARK: Writing things down

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    /// Short, since a model writes it back: what it is of, then ten random characters without the
    /// ones that look alike.
    static func newID(_ prefix: String) -> String {
        prefix + String((0..<10).map { _ in "0123456789abcdefghjkmnpqrstvwxyz".randomElement()! })
    }

    /// The month in UTC, so that a line's file does not depend on where the Mac is.
    private static func month(of date: Date) -> String { String(date.ISO8601Format().prefix(7)) }

    static func hash(_ bytes: [UInt8]) -> String {
        ContentID.sha256(of: bytes).bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func place(_ path: String, _ line: Int, _ endLine: Int) -> String {
        "\(path):\(line)" + (endLine > line ? "-\(endLine)" : "")
    }
}

extension AIMemory.Record: Codable {
    private static let version = 1
    private enum Keys: String, CodingKey { case v, id, t, type, by }
    private enum Kind: String, Codable { case turn, note, retract }
    private struct Retraction: Codable { let retracts: String }

    package init(from decoder: Decoder) throws {
        let line = try decoder.container(keyedBy: Keys.self)
        guard try line.decode(Int.self, forKey: .v) <= Self.version else {
            throw DecodingError.dataCorruptedError(forKey: .v, in: line, debugDescription: "written by a newer Cairn")
        }
        id = try line.decode(String.self, forKey: .id)
        date = try line.decode(Date.self, forKey: .t)
        by = try line.decode(AIMemory.Author.self, forKey: .by)
        content = switch try line.decode(Kind.self, forKey: .type) {
        case .turn: .turn(try AIMemory.Turn(from: decoder))
        case .note: .note(try AIMemory.Note(from: decoder))
        case .retract: .retract(try Retraction(from: decoder).retracts)
        }
    }

    package func encode(to encoder: Encoder) throws {
        var line = encoder.container(keyedBy: Keys.self)
        try line.encode(Self.version, forKey: .v)
        try line.encode(id, forKey: .id)
        try line.encode(date, forKey: .t)
        try line.encode(by, forKey: .by)
        switch content {
        case .turn(let turn):
            try line.encode(Kind.turn, forKey: .type)
            try turn.encode(to: encoder)
        case .note(let note):
            try line.encode(Kind.note, forKey: .type)
            try note.encode(to: encoder)
        case .retract(let id):
            try line.encode(Kind.retract, forKey: .type)
            try Retraction(retracts: id).encode(to: encoder)
        }
    }
}
