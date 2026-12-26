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
                    let places = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    try run(
                        "SELECT contentKey, payload, lastAccess FROM contents WHERE contentKey IN (\(places))",
                        [chunk.map(Value.text)]
                    ) { row in
                        let key = try text(row, 0)
                        payloads[key] = sqlite3_column_blob(row, 1).map {
                            Data(bytes: $0, count: Int(sqlite3_column_bytes(row, 1)))
                        } ?? Data()
                        if sqlite3_column_int64(row, 2) < staleBefore { staleKeys.append(key) }
                        return true
                    }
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
            later {
                // An unchanging project never stores again after an upgrade, so
                // this write, every day or two, is what retires its old rows.
                try self.commit(touchedKeys) {
                    let now = Value.integer(Self.now)
                    try self.run(
                        "UPDATE contents SET lastAccess = ?2 WHERE contentKey = ?1", touchedKeys.map { [.text($0), now] }
                    )
                }
            }
        }
        return result
    }

    func removePayload(for key: String) {
        later { try self.delete([key]) }
    }

    func store(_ drafts: [ExtractionDraft]) {
        guard !drafts.isEmpty else { return }
        let lastAccess = Self.now
        later {
            try self.write(drafts.map { draft in
                (cacheKey(for: draft.index.key), ContentIndexDraftCodec.encode(draft), lastAccess)
            })
        }
    }

    func storeSynchronously(_ entries: [(String, Data, Int64)]) {
        later { try self.write(entries) }
        flush()
    }

    func flush() {
        queue.sync {}
    }

    /// Writes from the cache's queue; a failure costs only this write.
    private func later(_ work: @escaping @Sendable () throws -> Void) {
        queue.async {
            do {
                try work()
            } catch {
                self.recover(from: error)
            }
        }
    }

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
        sqlite3_busy_timeout(opened, 5_000)
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA synchronous=NORMAL")
        try run("""
            CREATE TABLE IF NOT EXISTS meta(
                schemaVersion INTEGER NOT NULL
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS contents(
                contentKey TEXT PRIMARY KEY,
                payload BLOB NOT NULL,
                lastAccess INTEGER NOT NULL
            ) WITHOUT ROWID
            """)
        var versions: [UInt32] = []
        try run("SELECT schemaVersion FROM meta") { row in
            guard let version = UInt32(exactly: sqlite3_column_int64(row, 0)) else {
                throw IndexCacheError.invalidMetadata
            }
            versions.append(version)
            return true
        }
        if versions.isEmpty {
            try run("INSERT INTO meta(schemaVersion) VALUES(?1)", [[.integer(Int64(metadata.schemaVersion))]])
        } else if versions != [metadata.schemaVersion] {
            throw IndexCacheError.metadataMismatch
        }
    }

    private func write(_ entries: [(String, Data, Int64)]) throws {
        guard !entries.isEmpty else { return }
        try commit(entries.map(\.0)) {
            try run("""
                INSERT INTO contents(contentKey, payload, lastAccess)
                VALUES(?1, ?2, ?3)
                ON CONFLICT(contentKey) DO UPDATE SET
                    payload = excluded.payload,
                    lastAccess = excluded.lastAccess
                """, entries.map { [.text($0), .blob($1), .integer($2)] })
        } evicting: {
            try evictIfNeeded()
        }
    }

    /// One transaction that writes `keys` and drops the rows they supersede.
    private func commit(
        _ keys: [String], _ change: () throws -> Void, evicting evict: () throws -> Void = {}
    ) throws {
        try run("BEGIN IMMEDIATE")
        do {
            try change()
            try pruneSuperseded(by: keys)
            try evict()
            try run("COMMIT")
        } catch {
            try? run("ROLLBACK")
            throw error
        }
        try reclaim()
    }

    /// Runs after every commit that may have deleted rows. Deleted rows only
    /// free pages inside the file; hand them back once they are most of it.
    /// The rebuilt file sits in the WAL until a checkpoint, which a small
    /// one never reaches by itself.
    private func reclaim() throws {
        if try integer("PRAGMA freelist_count") * 2 > integer("PRAGMA page_count") {
            try run("VACUUM")
            try run("PRAGMA wal_checkpoint(TRUNCATE)")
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
        try run("SELECT contentKey FROM contents WHERE lastAccess < ?1", [[.integer(Self.now - 7 * 86_400)]]) { row in
            let key = try text(row, 0)
            if let parsed = versions(key), let kept = current[parsed.language], kept != parsed.versions {
                victims.append(key)
            }
            return true
        }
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
        var total = try integer("SELECT COALESCE(SUM(length(payload)), 0) FROM contents")
        guard total > quotaBytes else { return }
        // One ordered pass picks every victim; a query per victim rescanned
        // the whole table each time (seconds per batch near quota).
        var victims: [String] = []
        try run("""
            SELECT contentKey, length(payload)
            FROM contents
            ORDER BY lastAccess ASC, contentKey ASC
            """) { row in
            victims.append(try text(row, 0))
            total -= sqlite3_column_int64(row, 1)
            return total > quotaBytes
        }
        try delete(victims)
    }

    private func delete(_ keys: [String]) throws {
        try run("DELETE FROM contents WHERE contentKey = ?1", keys.map { [.text($0)] })
    }

    private enum Value {
        case text(String)
        case blob(Data)
        case integer(Int64)
    }

    /// Runs `sql` once for each list of `parameters` and hands `row` every row
    /// it returns, until `row` answers false.
    private func run(
        _ sql: String,
        _ parameters: [[Value]] = [[]],
        row: (OpaquePointer) throws -> Bool = { _ in true }
    ) throws {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let statement = prepared
        else { throw IndexCacheError.sqlite(sqlite3_errcode(database)) }
        defer { sqlite3_finalize(statement) }
        let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for values in parameters {
            sqlite3_reset(statement)
            for (index, value) in zip(Int32(1)..., values) {
                let code = switch value {
                case let .text(text): sqlite3_bind_text(statement, index, text, -1, copied)
                case let .integer(number): sqlite3_bind_int64(statement, index, number)
                case let .blob(data) where data.isEmpty: sqlite3_bind_zeroblob(statement, index, 0)
                case let .blob(data):
                    data.withUnsafeBytes {
                        sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), copied)
                    }
                }
                guard code == SQLITE_OK else { throw IndexCacheError.sqlite(code) }
            }
            var code = sqlite3_step(statement)
            while code == SQLITE_ROW, try row(statement) { code = sqlite3_step(statement) }
            guard code == SQLITE_DONE || code == SQLITE_ROW else { throw IndexCacheError.sqlite(code) }
        }
    }

    private func text(_ row: OpaquePointer, _ column: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(row, column) else { throw IndexCacheError.sqlite(SQLITE_CORRUPT) }
        return String(cString: bytes)
    }

    private func integer(_ sql: String) throws -> Int64 {
        var result: Int64 = 0
        try run(sql) { row in
            result = sqlite3_column_int64(row, 0)
            return false
        }
        return result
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
        let digest = SHA256.hash(data: Data(path.utf8)).hex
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
    let variant = key.languageMode.variant.map {
        let bytes = Array($0.precomposedStringWithCanonicalMapping.utf8)
        return "v\(bytes.count)#" + bytes.hex
    } ?? "n"
    return "\(key.contentID.algorithm):\(key.contentID.bytes.count)#\(key.contentID.bytes.hex):"
        + "\(key.languageMode.language.rawValue):"
        + "\(variant):\(key.grammarVersion):\(key.extractorVersion)"
}

private enum IndexCacheError: Error {
    case invalidMetadata
    case metadataMismatch
    case sqlite(Int32)
}
