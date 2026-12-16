import CodeInsightCore
import CryptoKit
import Foundation
import SQLite3

final class IndexCache: @unchecked Sendable {
    struct Metadata: Equatable, Sendable {
        let schemaVersion: UInt32
    }

    static let defaultQuotaBytes = 512 * 1024 * 1024
    private static let schemaVersion: UInt32 = 4

    let metadata: Metadata
    private let fileURL: URL
    private let quotaBytes: Int64
    private let sweepsSiblings: Bool
    private var sweptSiblings = false
    private let queue: DispatchQueue
    private var database: OpaquePointer?

    convenience init(projectURL: URL) throws {
        try self.init(fileURL: Self.fileURL(for: projectURL), sweepsSiblings: true)
    }

    init(
        fileURL: URL,
        quotaBytes: Int = IndexCache.defaultQuotaBytes,
        schemaVersionOverride: UInt32? = nil,
        sweepsSiblings: Bool = false
    ) throws {
        self.fileURL = fileURL
        self.sweepsSiblings = sweepsSiblings
        self.quotaBytes = Int64(max(0, quotaBytes))
        metadata = Metadata(
            schemaVersion: schemaVersionOverride ?? Self.schemaVersion
        )
        queue = DispatchQueue(label: "CodeInsight.IndexCache.\(fileURL.lastPathComponent)")
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        do {
            try openAndPrepare()
        } catch where Self.indicatesCorruption(error, opening: true) {
            closeAndRemoveDatabase()
            try openAndPrepare()
        }
    }

    deinit {
        if let database { sqlite3_close_v2(database) }
    }

    func payload(for key: String) -> Data? {
        payloads(for: [key])[key]
    }

    func payloads(for keys: [String]) -> [String: Data] {
        guard !keys.isEmpty else { return [:] }
        // Touching a row rewrites its leaf page, so a warm load used to
        // write every row it read (codex: about 50 ms of SQLite writes).
        // A day is fine-grained enough for the eviction order.
        let staleBefore = Self.now - 86_400
        var staleKeys: [String] = []
        let result: [String: Data] = queue.sync {
            do {
                var payloads: [String: Data] = [:]
                for start in stride(from: 0, to: keys.count, by: 500) {
                    let chunk = keys[start..<min(start + 500, keys.count)]
                    let placeholders = chunk.indices.map { "?\($0 - chunk.startIndex + 1)" }
                        .joined(separator: ",")
                    let statement = try prepare(
                        "SELECT contentKey, payload, lastAccess FROM contents "
                            + "WHERE contentKey IN (\(placeholders))"
                    )
                    defer { sqlite3_finalize(statement) }
                    for (offset, key) in chunk.enumerated() {
                        try bind(key, at: Int32(offset + 1), to: statement)
                    }
                    var code = sqlite3_step(statement)
                    while code == SQLITE_ROW {
                        guard let keyBytes = sqlite3_column_text(statement, 0) else {
                            throw IndexCacheError.sqlite(SQLITE_CORRUPT)
                        }
                        let count = Int(sqlite3_column_bytes(statement, 1))
                        let key = String(cString: keyBytes)
                        payloads[key] = sqlite3_column_blob(
                            statement,
                            1
                        ).map { Data(bytes: $0, count: count) } ?? Data()
                        if sqlite3_column_int64(statement, 2) < staleBefore {
                            staleKeys.append(key)
                        }
                        code = sqlite3_step(statement)
                    }
                    guard code == SQLITE_DONE else { throw IndexCacheError.sqlite(code) }
                }
                return payloads
            } catch {
                recover(from: error)
                staleKeys = []
                return [:]
            }
        }
        let touchedKeys = staleKeys
        if !touchedKeys.isEmpty {
            queue.async {
                do {
                    try self.touch(touchedKeys, at: Self.now)
                } catch {
                    self.recover(from: error)
                }
            }
        }
        return result
    }

    func removePayload(for key: String) {
        queue.async {
            do {
                let statement = try self.prepare(
                    "DELETE FROM contents WHERE contentKey = ?1"
                )
                defer { sqlite3_finalize(statement) }
                try self.bind(key, at: 1, to: statement)
                try self.stepDone(statement)
            } catch {
                self.recover(from: error)
            }
        }
    }

    func store(_ drafts: [ExtractionDraft]) {
        guard !drafts.isEmpty else { return }
        let lastAccess = Self.now
        queue.async {
            let entries = drafts.map { draft in
                (cacheKey(for: draft.index.key), ContentIndexDraftCodec.encode(draft), lastAccess)
            }
            self.storeSynchronously(entries)
        }
    }

    func storeSynchronously(_ entries: [(String, Data, Int64)]) {
        let work = {
            do {
                try self.write(entries)
            } catch {
                self.recover(from: error)
            }
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            work()
        } else {
            queue.sync(execute: work)
        }
    }

    func flush() {
        queue.sync {}
    }

    private let queueKey = DispatchSpecificKey<UInt8>()

    private func openAndPrepare() throws {
        var opened: OpaquePointer?
        let code = fileURL.withUnsafeFileSystemRepresentation { path in
            sqlite3_open_v2(
                path,
                &opened,
                SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
                nil
            )
        }
        guard code == SQLITE_OK, let opened else {
            if let opened { sqlite3_close_v2(opened) }
            throw IndexCacheError.sqlite(code)
        }
        database = opened
        queue.setSpecific(key: queueKey, value: 1)
        sqlite3_busy_timeout(opened, 5_000)
        try execute("PRAGMA journal_mode=WAL")
        try execute("PRAGMA synchronous=NORMAL")
        try execute("""
            CREATE TABLE IF NOT EXISTS meta(
                schemaVersion INTEGER NOT NULL
            )
            """)
        try execute("""
            CREATE TABLE IF NOT EXISTS contents(
                contentKey TEXT PRIMARY KEY,
                payload BLOB NOT NULL,
                lastAccess INTEGER NOT NULL
            ) WITHOUT ROWID
            """)
        let rows = try metadataRows()
        if rows.isEmpty {
            let statement = try prepare(
                "INSERT INTO meta(schemaVersion) VALUES(?1)"
            )
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_int64(statement, 1, Int64(metadata.schemaVersion))
            try stepDone(statement)
        } else if rows != [metadata] {
            throw IndexCacheError.metadataMismatch
        }
    }

    private func metadataRows() throws -> [Metadata] {
        let statement = try prepare(
            "SELECT schemaVersion FROM meta"
        )
        defer { sqlite3_finalize(statement) }
        var rows: [Metadata] = []
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            guard let schema = UInt32(exactly: sqlite3_column_int64(statement, 0))
            else { throw IndexCacheError.invalidMetadata }
            rows.append(Metadata(schemaVersion: schema))
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw IndexCacheError.sqlite(code) }
        return rows
    }

    private func write(_ entries: [(String, Data, Int64)]) throws {
        guard !entries.isEmpty else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            for (key, payload, lastAccess) in entries {
                let statement = try prepare("""
                    INSERT INTO contents(contentKey, payload, lastAccess)
                    VALUES(?1, ?2, ?3)
                    ON CONFLICT(contentKey) DO UPDATE SET
                        payload = excluded.payload,
                        lastAccess = excluded.lastAccess
                    """)
                defer { sqlite3_finalize(statement) }
                try bind(key, at: 1, to: statement)
                try bind(payload, at: 2, to: statement)
                sqlite3_bind_int64(statement, 3, lastAccess)
                try stepDone(statement)
            }
            try pruneSuperseded(by: entries.map(\.0))
            try evictIfNeeded()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        try reclaim()
    }

    /// Runs after every commit that may have deleted rows. Deleted rows only
    /// free pages inside the file; hand them back once they are most of it.
    /// The rebuilt file sits in the WAL until a checkpoint, which a small
    /// one never reaches by itself.
    private func reclaim() throws {
        if try pragma("freelist_count") * 2 > pragma("page_count") {
            try execute("VACUUM")
            try execute("PRAGMA wal_checkpoint(TRUNCATE)")
        }
        if sweepsSiblings, !sweptSiblings {
            sweptSiblings = true
            sweepSiblings()
        }
    }

    /// A row another extractor or grammar version wrote is dead once this
    /// build has stored or read its own. A release and a development build
    /// may share the file, so only rows nobody has read for a week go.
    private func pruneSuperseded(by keys: [String]) throws {
        func versions(_ key: String) -> (language: Substring, versions: [Substring])? {
            // algorithm:count#content:language:variant:grammar:extractor
            let fields = key.split(separator: ":", omittingEmptySubsequences: false)
            return fields.count == 6 ? (fields[2], Array(fields[4...])) : nil
        }
        var current: [Substring: [Substring]] = [:]
        for key in keys {
            if let parsed = versions(key) { current[parsed.language] = parsed.versions }
        }
        guard !current.isEmpty else { return }
        var victims: [String] = []
        let statement = try prepare("SELECT contentKey FROM contents WHERE lastAccess < ?1")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Self.now - 7 * 86_400)
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            guard let keyBytes = sqlite3_column_text(statement, 0) else {
                throw IndexCacheError.sqlite(SQLITE_CORRUPT)
            }
            let key = String(cString: keyBytes)
            if let parsed = versions(key), let kept = current[parsed.language],
               kept != parsed.versions {
                victims.append(key)
            }
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else { throw IndexCacheError.sqlite(code) }
        try delete(victims)
    }

    /// The file name is a hash of the project path and nothing maps it back,
    /// so a project that is gone is told by age: no write for 30 days. A
    /// project in use is written every day or two (see `payloads`).
    private func sweepSiblings() {
        let directory = fileURL.deletingLastPathComponent().path
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        func modified(_ path: String) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory)) ?? [] {
            guard name.count == 72, name.hasSuffix(".sqlite3"),
                  name.dropLast(8).allSatisfy(\.isHexDigit)
            else { continue }
            let path = directory + "/" + name
            // Not -shm: merely opening the file rewrites it.
            guard let written = [path, path + "-wal"].compactMap(modified).max(),
                  written < cutoff
            else { continue }
            Self.removeDatabase(atPath: path)
        }
    }

    private func evictIfNeeded() throws {
        var total = try payloadBytes()
        guard total > quotaBytes else { return }
        // One ordered pass picks every victim; a query per victim rescanned
        // the whole table each time (seconds per batch near quota).
        var victims: [String] = []
        let statement = try prepare("""
            SELECT contentKey, length(payload)
            FROM contents
            ORDER BY lastAccess ASC, contentKey ASC
            """)
        defer { sqlite3_finalize(statement) }
        while total > quotaBytes {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW,
                  let keyBytes = sqlite3_column_text(statement, 0)
            else { throw IndexCacheError.sqlite(code) }
            victims.append(String(cString: keyBytes))
            total -= sqlite3_column_int64(statement, 1)
        }
        sqlite3_reset(statement)
        try delete(victims)
    }

    private func delete(_ keys: [String]) throws {
        let deletion = try prepare(
            "DELETE FROM contents WHERE contentKey = ?1"
        )
        defer { sqlite3_finalize(deletion) }
        for key in keys {
            sqlite3_reset(deletion)
            try bind(key, at: 1, to: deletion)
            try stepDone(deletion)
        }
    }

    private func pragma(_ name: String) throws -> Int64 {
        let statement = try prepare("PRAGMA \(name)")
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw IndexCacheError.sqlite(sqlite3_errcode(database))
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func payloadBytes() throws -> Int64 {
        let statement = try prepare(
            "SELECT COALESCE(SUM(length(payload)), 0) FROM contents"
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw IndexCacheError.sqlite(sqlite3_errcode(database))
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func touch(_ keys: [String], at lastAccess: Int64) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            let statement = try prepare(
                "UPDATE contents SET lastAccess = ?2 WHERE contentKey = ?1"
            )
            defer { sqlite3_finalize(statement) }
            for key in keys {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                try bind(key, at: 1, to: statement)
                sqlite3_bind_int64(statement, 2, lastAccess)
                try stepDone(statement)
            }
            // An unchanging project never stores again after an upgrade, so
            // this write, every day or two, is what retires its old rows.
            try pruneSuperseded(by: keys)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        try reclaim()
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement
        else { throw IndexCacheError.sqlite(sqlite3_errcode(database)) }
        return statement
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw IndexCacheError.sqlite(sqlite3_errcode(database))
        }
    }

    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) throws {
        let code = value.withCString {
            sqlite3_bind_text(
                statement,
                index,
                $0,
                -1,
                unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            )
        }
        guard code == SQLITE_OK else { throw IndexCacheError.sqlite(code) }
    }

    private func bind(_ value: Data, at index: Int32, to statement: OpaquePointer) throws {
        let code = value.isEmpty
            ? sqlite3_bind_zeroblob(statement, index, 0)
            : value.withUnsafeBytes {
                sqlite3_bind_blob(
                    statement,
                    index,
                    $0.baseAddress,
                    Int32($0.count),
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
            }
        guard code == SQLITE_OK else { throw IndexCacheError.sqlite(code) }
    }

    private func stepDone(_ statement: OpaquePointer) throws {
        let code = sqlite3_step(statement)
        guard code == SQLITE_DONE else { throw IndexCacheError.sqlite(code) }
    }

    /// Only a damaged or foreign database is deleted. Anything else, notably
    /// SQLITE_BUSY/LOCKED while another window or the CLI writes the same
    /// file, fails just this call and keeps the shared cache.
    private func recover(from error: Error) {
        guard database == nil || Self.indicatesCorruption(error) else { return }
        try? rebuild()
    }

    /// Opening also resets on a plain SQLITE_ERROR: a valid file with a
    /// foreign table layout fails there and would otherwise never be cached.
    private static func indicatesCorruption(_ error: Error, opening: Bool = false) -> Bool {
        switch error as? IndexCacheError {
        case .invalidMetadata, .metadataMismatch:
            return true
        case .sqlite(let code):
            return [SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_FORMAT].contains(code & 0xff)
                || (opening && code == SQLITE_ERROR)
        case nil:
            return false
        }
    }

    private func rebuild() throws {
        closeAndRemoveDatabase()
        try openAndPrepare()
    }

    private func closeAndRemoveDatabase() {
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
        Self.removeDatabase(atPath: fileURL.path)
    }

    private static func removeDatabase(atPath path: String) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: path + suffix)
        }
    }

    private static var now: Int64 {
        Int64(Date().timeIntervalSince1970)
    }

    /// A test runner without CODEINSIGHT_INDEX_CACHE_ROOT gets one scratch root
    /// per process, removed at exit, so no test target can fill the user's cache.
    // ponytail: matches the runners `swift test` launches (Swift Testing helper,
    // XCTest); add another name if a new runner appears.
    private static let testProcessRoot: URL? = {
        let runners = ["swiftpm-testing-helper", "xctest"]
        guard runners.contains(ProcessInfo.processInfo.processName) else { return nil }
        atexit { try? FileManager.default.removeItem(at: IndexCache.scratchRoot(pid: getpid())) }
        return scratchRoot(pid: getpid())
    }()

    private static func scratchRoot(pid: Int32) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("CodeInsightTestIndexCache-\(pid)", isDirectory: true)
    }

    static func fileURL(for projectURL: URL) -> URL {
        let path = projectURL.resolvingSymlinksInPath().standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let root = ProcessInfo.processInfo.environment["CODEINSIGHT_INDEX_CACHE_ROOT"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? testProcessRoot
            ?? FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first?.appendingPathComponent("CodeInsight/index-cache", isDirectory: true)
            ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent(
                    "Library/Application Support/CodeInsight/index-cache",
                    isDirectory: true
                )
        return root
            .appendingPathComponent("\(digest).sqlite3")
    }
}

func cacheKey(for key: ContentIndexKey) -> String {
    func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
    }
    let content = hex(key.contentID.bytes)
    let variant = key.languageMode.variant.map {
        let normalized = $0.precomposedStringWithCanonicalMapping
        let bytes = Array(normalized.utf8)
        return "v\(bytes.count)#" + hex(bytes)
    } ?? "n"
    return "\(key.contentID.algorithm):\(key.contentID.bytes.count)#\(content):"
        + "\(key.languageMode.language.rawValue):"
        + "\(variant):\(key.grammarVersion):\(key.extractorVersion)"
}

private enum IndexCacheError: Error {
    case invalidMetadata
    case metadataMismatch
    case sqlite(Int32)
}
