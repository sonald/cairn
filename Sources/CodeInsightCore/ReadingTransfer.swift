import Foundation

/// User-selected project data only. A receiving device always chooses its own project root.
public struct ReadingTransfer: Codable, Hashable, Sendable {
    public static let maxBytes = 8 * 1024 * 1024
    public let version: Int
    public let project: String
    public let bookmarks: [Bookmark]
    public let collections: [Collection]

    public init(project: String, bookmarks: [Bookmark], collections: [Collection]) {
        version = 1
        self.project = project
        self.bookmarks = bookmarks
        self.collections = collections
    }

    public struct Bookmark: Codable, Hashable, Sendable {
        public let id: UUID
        public let path: String
        public let revision: String?
        public let line: Int
        /// -1 means only a line number was available.
        public let byteOffset: Int
        public let contentID: String?
        public let note: String
        public let symbol: String?
        public let kind: String?
        public let context: [String]?

        public init(id: UUID, path: String, revision: String?, line: Int, byteOffset: Int, contentID: String?,
                    note: String, symbol: String? = nil, kind: String? = nil, context: [String]? = nil) {
            self.id = id
            self.path = path
            self.revision = revision
            self.line = line
            self.byteOffset = byteOffset
            self.contentID = contentID
            self.note = note
            self.symbol = symbol
            self.kind = kind
            self.context = context
        }
    }

    public struct Collection: Codable, Hashable, Sendable {
        public let id: UUID
        public let title: String
        public let items: [Item]
        public let note: String

        public init(id: UUID, title: String, items: [Item], note: String = "") {
            self.id = id
            self.title = title
            self.items = items
            self.note = note
        }
    }

    public struct Item: Codable, Hashable, Sendable {
        public let path: String
        public let revision: String?
        public let line: Int
        public let byteOffset: Int
        public let contentID: String?
        public let sourceText: String
        public let symbol: String?
        public let isAnswer: Bool
        public let firstLine: Int?
        public let column: Int?
        public let role: String?

        public init(path: String, revision: String?, line: Int, byteOffset: Int, contentID: String?,
                    sourceText: String, symbol: String?, isAnswer: Bool, firstLine: Int? = nil,
                    column: Int? = nil, role: String? = nil) {
            self.path = path
            self.revision = revision
            self.line = line
            self.byteOffset = byteOffset
            self.contentID = contentID
            self.sourceText = sourceText
            self.symbol = symbol
            self.isAnswer = isAnswer
            self.firstLine = firstLine
            self.column = column
            self.role = role
        }
    }

    public func encoded() throws -> Data {
        try validate()
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
    }

    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
        let result = try JSONDecoder().decode(Self.self, from: data)
        try result.validate()
        return result
    }

    private func validate() throws {
        let invalid = CocoaError(.fileReadCorruptFile)
        func location(_ path: String, _ revision: String?, _ line: Int, _ offset: Int, _ digest: String?) throws {
            guard !path.isEmpty, path.utf8.count <= 4096, !path.contains("\0"), !path.contains("\\"),
                  path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  (1...Int(UInt32.max)).contains(line), (-1...Int(UInt32.max)).contains(offset),
                  digest == nil || ContentID(transferHex: digest) != nil else { throw invalid }
            if let revision {
                guard [40, 64].contains(revision.utf8.count), revision.utf8.allSatisfy(Self.isHex) else { throw invalid }
            }
        }
        guard version == 1, project.utf8.count <= 1024,
              bookmarks.count <= 10000, collections.count <= 1000 else { throw invalid }
        for mark in bookmarks {
            try location(mark.path, mark.revision, mark.line, mark.byteOffset, mark.contentID)
            guard mark.note.utf8.count <= 2048, mark.path.utf8.count <= 1024,
                  (mark.symbol?.utf8.count ?? 0) <= 1024, (mark.kind?.utf8.count ?? 0) <= 1024,
                  mark.context.map({ $0.count == 3 && $0.allSatisfy { $0.utf8.count <= 164 } }) ?? true
            else { throw invalid }
        }
        for collection in collections {
            guard collection.title.utf8.count <= 4096, collection.note.utf8.count <= 4096,
                  collection.items.count <= 50 else { throw invalid }
            for item in collection.items {
                guard (item.symbol?.utf8.count ?? 0) <= 4096, (item.role?.utf8.count ?? 0) <= 4096 else { throw invalid }
                if item.isAnswer {
                    guard item.path.isEmpty, item.revision == nil, item.sourceText.utf8.count <= 65536 else { throw invalid }
                } else {
                    try location(item.path, item.revision, item.line, item.byteOffset, item.contentID)
                    guard item.sourceText.utf8.count <= 16384,
                          (1...item.line).contains(item.firstLine ?? item.line),
                          (0...Int(UInt32.max)).contains(item.column ?? 1),
                          item.byteOffset + item.sourceText.utf8.count <= Int(UInt32.max) else { throw invalid }
                }
            }
        }
    }

    fileprivate static func isHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (97...102).contains(byte)
    }
}

extension ContentID {
    public var transferHex: String { bytes.map { String(format: "%02x", $0) }.joined() }

    public init?(transferHex: String?) {
        guard let transferHex, transferHex.utf8.count == 64,
              transferHex.utf8.allSatisfy(ReadingTransfer.isHex) else { return nil }
        let digits = Array(transferHex.utf8)
        func value(_ digit: UInt8) -> UInt8 { digit < 58 ? digit - 48 : digit - 87 }
        self.init(algorithm: 1, bytes: stride(from: 0, to: 64, by: 2).map {
            value(digits[$0]) * 16 + value(digits[$0 + 1])
        })
    }
}
