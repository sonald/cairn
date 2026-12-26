import CodeInsightCore
import CodeInsightGoExtractor
import CodeInsightGit
import CodeInsightPythonExtractor
import CodeInsightRustExtractor
import CodeInsightTypeScriptExtractor
import Foundation

public struct IndexStats: Sendable {
    public let fileCount: Int
    public let uniqueContentCount: Int
    public let scopeCount: Int
    public let bindingCount: Int
    public let symbolCount: Int
    public let callCount: Int
    public let importCount: Int
    public internal(set) var elapsedMilliseconds: UInt64
    public let filesWithErrorNodes: Int
    public internal(set) var reusedCount: Int
    public internal(set) var extractedCount: Int
}

extension LanguageExtractor {
    /// What the index of a file is stored under; nil for a file in another
    /// language.
    func key(for contentID: ContentID, path: String) -> ContentIndexKey? {
        LanguageMode.classify(path: path, language: language).map {
            ContentIndexKey(
                contentID: contentID, languageMode: $0,
                grammarVersion: grammarVersion, extractorVersion: extractorVersion
            )
        }
    }
}

public struct ProjectIndexer: Sendable {
    /// One language of a snapshot: extraction runs once per language, and
    /// each of its analysis units gets its own session over the same store.
    public struct PreparedSnapshot: Sendable {
        /// One cached-only session per unit, in unit-root order.
        public let cachedSessions: [EngineSession]
        public var pendingExtractionCount: Int { missingInputs.count }

        fileprivate let store: ProjectIndexStore
        fileprivate let manifest: SnapshotManifest
        fileprivate let profiles: [AnalysisProfile]
        fileprivate let extractor: any LanguageExtractor
        fileprivate let missingInputs: [ExtractionInput]
        fileprivate let deferredDrafts: [ExtractionDraft]
        fileprivate let cache: IndexCache?
        fileprivate let sourceReader: SourceReader
        fileprivate let reusedCount: Int
        fileprivate let startedAt: Date
    }

    private let parallelism: Int
    private let cache: IndexCache?
    private let extractorOverride: (any LanguageExtractor)?

    /// `root` names the project whose persistent index cache is used.
    public init(persistingProjectAt root: URL? = nil) {
        self.init(
            parallelism: ProcessInfo.processInfo.activeProcessorCount,
            cache: root.flatMap { try? IndexCache(projectURL: $0) }
        )
    }

    init(
        parallelism: Int,
        cache: IndexCache? = nil,
        extractor: (any LanguageExtractor)? = nil
    ) {
        self.parallelism = max(1, parallelism)
        self.cache = cache
        extractorOverride = extractor
    }

    public func flushPersistentWrites() {
        cache?.flush()
    }

    /// Indexes a directory as one unit; only its sources are in the manifest.
    public func index(
        root: URL,
        language: LanguageID = .rust,
        pathRules: ProjectPathRules = ProjectPathRules()
    ) throws -> EngineSession {
        let extractor = try languageExtractor(for: language)
        let startedAt = Date()
        let root = root.standardizedFileURL
        let walked = try ProjectTreeWalk.regularFiles(under: root, rules: pathRules)
        func relativePath(_ file: URL) -> String {
            file.standardizedFileURL.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        }
        let sources = walked.files.filter { LanguageMode.classify(path: $0.path, language: language) != nil }
            .map { (relativePath($0), $0) }.sorted { $0.0 < $1.0 }
        // Go packages take their import paths from the module files.
        let modules = language == .go
            ? walked.files.filter { $0.lastPathComponent == "go.mod" }.map { (relativePath($0), $0) } : []

        let store = ProjectIndexStore()
        var occurrences: [FileOccurrence] = []
        var inputs: [ExtractionInput] = []
        var seenKeys: Set<ContentIndexKey> = []
        var bytesByContent: [ContentID: [UInt8]] = [:]
        for (path, url) in sources + modules {
            let bytes = try [UInt8](Data(contentsOf: url, options: .mappedIfSafe))
            let contentID = ContentID.sha256(of: bytes)
            bytesByContent[contentID] = bytes
            let key = extractor.key(for: contentID, path: path)
            if let key, seenKeys.insert(key).inserted {
                inputs.append(ExtractionInput(order: inputs.count, bytes: bytes, key: key))
            }
            occurrences.append(FileOccurrence(
                occurrenceID: Self.occurrenceID(occurrences.count),
                pathID: store.paths.intern(path),
                contentID: contentID,
                detectedLanguage: key?.languageMode.language,
                sourceKind: .untracked,
                fileMode: .regular,
                size: UInt64(bytes.count)
            ))
        }

        let cached = loadCachedDrafts(for: inputs)
        let extracted = try extract(uncached(inputs, cached), using: extractor)
        store.insert((cached + extracted).sorted { $0.order < $1.order })
        cache?.store(extracted)
        let manifest = SnapshotManifest(
            snapshotID: SnapshotID(rawValue: UUID()),
            files: occurrences,
            ruleExcludedPathCount: walked.ruleExcluded.count,
            nonSourcePathCount: walked.files.count - sources.count
        )
        store.insert(bytesByContent)
        return EngineSession(store: store, snapshotView: try SnapshotView(
            store: store,
            manifest: manifest,
            stats: stats(
                of: manifest, in: store, extractor: extractor,
                reusedCount: cached.count, extractedCount: extracted.count, startedAt: startedAt
            ),
            analysisProfile: ProfileDetector.detect(
                projectURL: root, language: language, projectRoot: store.paths.intern(".")
            ),
            extractor: extractor,
            // A directory index reads the file again, and the cache checks
            // that it still has the indexed content.
            sourceReader: SourceReader(vouchesIdentity: false) { path in
                try [UInt8](Data(contentsOf: root.appendingPathComponent(path)))
            }
        ))
    }

    /// Builds a manifest and queryable cached-only sessions. S4 can publish
    /// `cachedSessions` for first paint, then run `completeSnapshot` off-thread.
    public func prepareSnapshot(
        _ snapshot: any Snapshot,
        into store: ProjectIndexStore,
        language: LanguageID = .rust
    ) throws -> PreparedSnapshot {
        try prepareSnapshots(snapshot, into: store, languages: [language])[0]
    }

    /// One pass over the snapshot for every language in the project's set:
    /// each file is read once into one shared manifest, and each language
    /// gets one prepared snapshot with a session per unit over the shared
    /// store.
    public func prepareSnapshots(
        _ snapshot: any Snapshot,
        into store: ProjectIndexStore,
        languages: [LanguageID]
    ) throws -> [PreparedSnapshot] {
        let extractors = try languages.map(languageExtractor(for:))
        try Task.checkCancellation()
        let startedAt = Date()
        let stored = store.snapshot()
        let files = snapshot.listFiles().sorted { $0.path < $1.path }
        let sourcePaths = files.compactMap { $0.fileMode.isRegularFile ? $0.path : nil }
        let profiles = try languages.map { language in
            try ProfileDetector.detect(
                snapshot: snapshot,
                language: language,
                sourcePaths: sourcePaths,
                configurationPaths: snapshot.configurationPaths,
                internPath: { store.paths.intern($0) }
            )
        }
        var occurrences: [FileOccurrence] = []
        var newInputs = Array(repeating: [ExtractionInput](), count: languages.count)
        var missingKeys = Array(repeating: Set<ContentIndexKey>(), count: languages.count)
        var reusedKeys = missingKeys
        var sourceContentIDs = Set<ContentID>()
        let sourceReader = SourceReader.reading(snapshot)
        let configurationPaths = Set(snapshot.configurationPaths)

        for file in files {
            try Task.checkCancellation()
            let mode = file.fileMode.isRegularFile
                ? LanguageMode.classify(path: file.path, languages: languages) : nil
            // Only semantic sources and real configuration are read and
            // reach the store; non-source payloads stay in the snapshot,
            // where previews and the manifest read them by path. A commit's
            // source already in the shared cache is not read again.
            var bytes: [UInt8]?
            if file.fileMode.isRegularFile && (
                mode != nil || configurationPaths.contains(file.path)
                    || (languages.contains(.go) && (file.path == "go.mod" || file.path.hasSuffix("/go.mod")))
            ) {
                // A file that changed on disk since the worktree capture (or
                // a blob that cannot be read) is listed but not indexed, like
                // a rejected file; reads of it report it unavailable, and
                // opening it shows the stale-index notice.
                sourceContentIDs.insert(file.contentID)
                do {
                    bytes = try sourceReader.bytes(for: file.contentID, path: file.path, in: store.sourceBytes)
                } catch is SourceByteCache.Unavailable {
                    // Registered without bytes, so later reads throw rather
                    // than call it a non-source.
                }
            }
            let size = try bytes.map { UInt64($0.count) } ?? snapshot.fileSize(path: file.path)
            occurrences.append(FileOccurrence(
                occurrenceID: Self.occurrenceID(occurrences.count),
                pathID: store.paths.intern(file.path),
                contentID: file.contentID,
                detectedLanguage: mode?.language,
                sourceKind: snapshot.sourceKind,
                fileMode: file.fileMode,
                size: size
            ))
            guard let mode, let bytes, file.fileMode != .lfsPointer,
                  let slot = languages.firstIndex(of: mode.language),
                  let key = extractors[slot].key(for: file.contentID, path: file.path)
            else { continue }
            if stored.contentIndexes[key] != nil {
                reusedKeys[slot].insert(key)
            } else if missingKeys[slot].insert(key).inserted {
                newInputs[slot].append(ExtractionInput(order: newInputs[slot].count, bytes: bytes, key: key))
            }
        }
        try Task.checkCancellation()
        // The bytes went through the cache already.
        store.registerSourceContentIDs(sourceContentIDs)
        let drafts = newInputs.map { inputs in
            let cached = loadCachedDrafts(for: inputs)
            let missing = uncached(inputs, cached)
            // Drafts enter the store in path order: those behind the first
            // file that still needs extraction wait for it.
            let ready = cached.prefix { $0.order < missing.first?.order ?? .max }
            store.insert(ready)
            return (ready: ready, deferred: Array(cached[ready.endIndex...]), missing: missing)
        }

        let manifest = SnapshotManifest(
            snapshotID: snapshot.snapshotID,
            files: occurrences,
            ruleExcludedPathCount: snapshot.ruleExcludedPaths.count,
            nonSourcePathCount: occurrences.filter { $0.detectedLanguage == nil }.count,
            unreadablePathCount: snapshot.unreadablePaths.count
        )
        return try languages.indices.map { slot in
            let (ready, deferred, missing) = drafts[slot]
            let reusedCount = reusedKeys[slot].count + ready.count
            return PreparedSnapshot(
                cachedSessions: try unitSessions(
                    store: store,
                    manifest: manifest,
                    stats: stats(
                        of: manifest, in: store, extractor: extractors[slot],
                        reusedCount: reusedCount, extractedCount: 0, startedAt: startedAt
                    ),
                    profiles: profiles[slot],
                    extractor: extractors[slot],
                    sourceReader: sourceReader
                ),
                store: store,
                manifest: manifest,
                profiles: profiles[slot],
                extractor: extractors[slot],
                missingInputs: missing,
                deferredDrafts: deferred,
                cache: cache,
                sourceReader: sourceReader,
                reusedCount: reusedCount + deferred.count,
                startedAt: startedAt
            )
        }
    }

    private static func occurrenceID(_ offset: Int) -> FileOccurrenceID {
        FileOccurrenceID(rawValue: UInt32(offset))
    }

    /// The inputs no draft was cached for.
    private func uncached(_ inputs: [ExtractionInput], _ cached: [ExtractionDraft]) -> [ExtractionInput] {
        let orders = Set(cached.map(\.order))
        return inputs.filter { !orders.contains($0.order) }
    }

    /// Extracts the language once, then builds every unit's session from
    /// the same store state, so no unit depends on another finishing first.
    public func completeSnapshot(
        _ prepared: PreparedSnapshot
    ) throws -> [EngineSession] {
        try Task.checkCancellation()
        // Every content was already installed for the cached sessions and
        // the store has no new indexes since: they are the complete
        // sessions. Bytes are not part of a view, so they cannot be stale.
        if prepared.missingInputs.isEmpty, prepared.deferredDrafts.isEmpty,
           let state = prepared.cachedSessions.first?.snapshotView.storeState,
           prepared.store.snapshot().contentIndexes.count == state.contentIndexes.count
        {
            return prepared.cachedSessions
        }
        let extractedDrafts = try extract(
            prepared.missingInputs,
            using: prepared.extractor
        )
        // Extraction is pure and completes before the shared store changes;
        // failed work therefore leaves no partially extracted snapshot behind.
        try Task.checkCancellation()
        prepared.store.insert((prepared.deferredDrafts + extractedDrafts).sorted { $0.order < $1.order })
        (prepared.cache ?? cache)?.store(extractedDrafts)
        return try unitSessions(
            store: prepared.store,
            manifest: prepared.manifest,
            stats: stats(
                of: prepared.manifest, in: prepared.store, extractor: prepared.extractor,
                reusedCount: prepared.reusedCount, extractedCount: extractedDrafts.count,
                startedAt: prepared.startedAt
            ),
            profiles: prepared.profiles,
            extractor: prepared.extractor,
            sourceReader: prepared.sourceReader
        )
    }

    /// Stats are language-level facts shared by every unit's view. One pass
    /// over the manifest gives each source to the deepest unit holding it,
    /// so nested units never share files and each view only reads its own.
    private func unitSessions(
        store: ProjectIndexStore,
        manifest: SnapshotManifest,
        stats: IndexStats,
        profiles: [AnalysisProfile],
        extractor: any LanguageExtractor,
        sourceReader: SourceReader
    ) throws -> [EngineSession] {
        let roots = profiles.map { store.paths.resolve($0.projectRoot) }
        let unitRoot = deepestUnitRootLookup(among: roots)
        var filesByRoot: [String: [FileOccurrence]] = [:]
        for file in manifest.files {
            let path = store.paths.resolve(file.pathID)
            guard file.detectedLanguage == extractor.language,
                  let root = unitRoot(path)
            else { continue }
            filesByRoot[root, default: []].append(file)
        }
        let sourcePaths = SnapshotView.sourcePaths(manifest: manifest, store: store)
        return try zip(profiles, roots).map { profile, root in
            EngineSession(store: store, snapshotView: try SnapshotView(
                store: store,
                manifest: manifest,
                stats: stats,
                analysisProfile: profile,
                extractor: extractor,
                unitFiles: filesByRoot[root] ?? [],
                sourceReader: sourceReader,
                sourcePaths: sourcePaths
            ))
        }
    }

    /// The language's unit with the most source files; a tie keeps the
    /// earlier unit root.
    public func indexSnapshot(
        _ snapshot: any Snapshot,
        into store: ProjectIndexStore,
        language: LanguageID = .rust
    ) throws -> EngineSession {
        let sessions = try completeSnapshot(prepareSnapshot(snapshot, into: store, language: language))
        return sessions.dropFirst().reduce(sessions[0]) { best, next in
            next.activePathIDs.count > best.activePathIDs.count ? next : best
        }
    }

    private func stats(
        of manifest: SnapshotManifest,
        in store: ProjectIndexStore,
        extractor: any LanguageExtractor,
        reusedCount: Int,
        extractedCount: Int,
        startedAt: Date
    ) -> IndexStats {
        let stored = store.snapshot()
        let keys = manifest.files.compactMap { file in
            file.detectedLanguage == extractor.language
                ? extractor.key(for: file.contentID, path: store.paths.resolve(file.pathID)) : nil
        }
        let indexes = Set(keys).compactMap { stored.contentIndexes[$0] }
        return IndexStats(
            fileCount: keys.count,
            uniqueContentCount: indexes.count,
            scopeCount: indexes.reduce(0) { $0 + $1.scopes.count },
            bindingCount: indexes.reduce(0) { $0 + $1.bindings.count },
            symbolCount: indexes.reduce(0) { $0 + $1.symbols.count },
            callCount: indexes.reduce(0) { $0 + $1.calls.count },
            importCount: indexes.reduce(0) { $0 + $1.imports.count },
            elapsedMilliseconds: UInt64(max(0, Date().timeIntervalSince(startedAt) * 1_000)),
            filesWithErrorNodes: keys.filter { stored.containsErrorNodes[$0] == true }.count,
            reusedCount: reusedCount,
            extractedCount: extractedCount
        )
    }

    private func languageExtractor(
        for language: LanguageID
    ) throws -> any LanguageExtractor {
        if let extractorOverride {
            guard extractorOverride.language == language else {
                throw invalidIdentity(
                    "Requested \(String(describing: language)) does not match extractor "
                        + "\(String(describing: extractorOverride.language))"
                )
            }
            return extractorOverride
        }
        switch language {
        case .rust: return RustExtractor()
        case .python: return PythonExtractor()
        case .typescript: return TypeScriptExtractor()
        case .go: return GoExtractor()
        case .swift: return SwiftExtractor()
        case .javascript:
            throw CocoaError(.featureUnsupported, userInfo: [
                NSLocalizedFailureReasonErrorKey:
                    "ProjectIndexer does not support \(String(describing: language))",
            ])
        }
    }

    private func invalidIdentity(_ reason: String) -> CocoaError {
        CocoaError(.coderInvalidValue, userInfo: [
            NSLocalizedFailureReasonErrorKey: reason,
        ])
    }

    /// In input order.
    private func loadCachedDrafts(
        for inputs: [ExtractionInput]
    ) -> [ExtractionDraft] {
        guard let cache else { return [] }
        let payloads = cache.payloads(for: inputs.map { cacheKey(for: $0.key) })
        let drafts = try? parallelMap(inputs.count, width: parallelism) {
            index -> ExtractionDraft? in
            let input = inputs[index]
            guard let payload = payloads[cacheKey(for: input.key)] else {
                return nil
            }
            do {
                return try ContentIndexDraftCodec.decode(
                    payload,
                    order: input.order,
                    bytes: input.bytes,
                    expectedKey: input.key
                )
            } catch {
                cache.removePayload(for: cacheKey(for: input.key))
                return nil
            }
        }
        return (drafts ?? []).compactMap { $0 }
    }

    private func extract(
        _ inputs: [ExtractionInput],
        using extractor: any LanguageExtractor
    ) throws -> [ExtractionDraft] {
        let drafts = try parallelMap(inputs.count, width: parallelism) {
            index -> ExtractionDraft? in
            let input = inputs[index]
            let names = Interner<NameID>()
            let strings = Interner<StringID>()
            // A file the extractor rejects (the TypeScript extractor refuses
            // a BOM or invalid UTF-8) must not fail the project: like an LFS
            // pointer it stays in the manifest with its bytes but no index.
            guard let result = try? extractor.extractWithDiagnostics(
                bytes: input.bytes,
                key: input.key,
                interner: ExtractionInterners(names: names, strings: strings)
            ) else { return nil }
            guard result.index.key == input.key else {
                throw invalidIdentity("Extractor returned a different ContentIndexKey")
            }
            return ExtractionDraft(
                order: input.order,
                bytes: input.bytes,
                index: result.index,
                names: names,
                strings: strings,
                containsErrorNodes: result.containsErrorNodes
            )
        }
        return drafts.compactMap { $0 }
    }

    fileprivate struct ExtractionInput: Sendable {
        let order: Int
        let bytes: [UInt8]
        let key: ContentIndexKey
    }
}

package struct ExtractionDraft: Sendable {
    let order: Int
    let bytes: [UInt8]
    let index: ContentIndex
    let names: Interner<NameID>
    let strings: Interner<StringID>
    let containsErrorNodes: Bool

    package init(
        order: Int,
        bytes: [UInt8],
        index: ContentIndex,
        names: Interner<NameID>,
        strings: Interner<StringID>,
        containsErrorNodes: Bool
    ) {
        self.order = order
        self.bytes = bytes
        self.index = index
        self.names = names
        self.strings = strings
        self.containsErrorNodes = containsErrorNodes
    }
}

/// Runs `work` for every index on dedicated worker threads and waits for all
/// of them. The indexer API is synchronous and is usually called from Swift
/// concurrency tasks, so the caller may be blocking a cooperative thread. The
/// workers therefore must not need the cooperative pool. Global concurrent
/// queues are not enough either: with every cooperative thread blocked, work
/// sent there was observed to get no thread at all. Each worker is its own
/// `Thread` with a large stack: extractors recurse once per syntax node, and
/// the 512 KB stack of a Dispatch worker overflowed on a 500-term `+` chain.
private func parallelMap<Value>(
    _ count: Int,
    width: Int,
    _ work: @escaping @Sendable (Int) throws -> Value
) throws -> [Value] {
    guard count > 0 else { return [] }
    let state = ParallelMapState<Value>(count: count)
    let group = DispatchGroup()
    for _ in 0..<min(max(1, width), count) {
        group.enter()
        let worker = Thread {
            defer { group.leave() }
            while let index = state.next() {
                state.finish(index, Result { try work(index) })
            }
        }
        worker.name = "CodeInsight.ProjectIndexer.worker"
        worker.qualityOfService = .userInitiated
        worker.stackSize = 64 << 20
        worker.start()
    }
    group.wait()
    return try state.values()
}

private final class ParallelMapState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var nextIndex = 0
    private var failed = false
    private var results: [Result<Value, Error>?]

    init(count: Int) {
        results = Array(repeating: nil, count: count)
    }

    func next() -> Int? {
        lock.withLock {
            guard !failed, nextIndex < results.count else { return nil }
            defer { nextIndex += 1 }
            return nextIndex
        }
    }

    func finish(_ index: Int, _ result: Result<Value, Error>) {
        lock.withLock {
            if case .failure = result { failed = true }
            results[index] = result
        }
    }

    func values() throws -> [Value] {
        try lock.withLock { try results.compactMap { try $0?.get() } }
    }
}
