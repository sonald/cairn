import CodeInsightCore
import CodeInsightRustExtractor
import Foundation

public protocol SnapshotContentSource: Sendable {
    var manifest: SnapshotManifest { get }
    func path(for pathID: PathID) -> String?
    func bytes(for contentID: ContentID) -> [UInt8]?
    /// The bytes of each content that are at hand without reading (nil
    /// where not), in order, in one call; the parallel scan takes them
    /// before its workers start. Empty means none.
    func cachedBytes(for contentIDs: [ContentID]) -> [[UInt8]?]
    func searchIndex(for pathID: PathID) -> ContentIndex?
    func searchName(for nameID: NameID) -> String?
    var searchProjectExcludedPathCount: Int? { get }
    /// Whether text search covers this manifest file; a unit session
    /// searches only its own sources.
    func searchIncludes(pathID: PathID) -> Bool
}

public extension SnapshotContentSource {
    func cachedBytes(for contentIDs: [ContentID]) -> [[UInt8]?] { [] }
    func searchIndex(for pathID: PathID) -> ContentIndex? { nil }
    func searchName(for nameID: NameID) -> String? { nil }
    var searchProjectExcludedPathCount: Int? { nil }
    func searchIncludes(pathID: PathID) -> Bool { true }
}

public struct ContentSearchQuery: Sendable {
    public let pattern: String
    public let isRegex: Bool
    public let caseSensitive: Bool
    /// Hits may not touch an identifier character on either side.
    public let wholeWord: Bool
    /// Project-relative path globs; empty means every path.
    public let includeGlobs: [String]
    public let excludeGlobs: [String]

    public init(
        pattern: String,
        isRegex: Bool = false,
        caseSensitive: Bool = false,
        wholeWord: Bool = false,
        includeGlobs: [String] = [],
        excludeGlobs: [String] = []
    ) {
        self.pattern = pattern
        self.isRegex = isRegex
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.includeGlobs = includeGlobs
        self.excludeGlobs = excludeGlobs
    }
}

public struct SearchMatch: Sendable {
    public let pathID: PathID
    public let byteRange: ByteRange
    public let line: UInt32
    public let column: UInt32
    public let lineText: String
    public let lineTextRange: ByteRange
    public internal(set) var conditionIndices: [Int]
    public internal(set) var conditionRanges: [Int: [ByteRange]]
    public internal(set) var symbolName: String?

    public init(
        pathID: PathID,
        byteRange: ByteRange,
        line: UInt32,
        column: UInt32,
        lineText: String,
        lineTextRange: ByteRange,
        conditionIndices: [Int] = [],
        conditionRanges: [Int: [ByteRange]] = [:],
        symbolName: String? = nil
    ) {
        self.pathID = pathID
        self.byteRange = byteRange
        self.line = line
        self.column = column
        self.lineText = lineText
        self.lineTextRange = lineTextRange
        self.conditionIndices = conditionIndices
        self.conditionRanges = conditionRanges
        self.symbolName = symbolName
    }
}

public struct SearchBatch: Sendable {
    public internal(set) var matchesByPath: [PathID: [SearchMatch]]
    public internal(set) var isFinal: Bool
    public internal(set) var completeness: Completeness
    public internal(set) var truncatedPathIDs: Set<PathID>
    /// Files of the session's language that the query's path filters kept,
    /// and those they removed; the same on every batch of one search.
    public let searchedPathCount: Int
    public let excludedPathCount: Int
    public let searchedLanguages: [LanguageID]
    public let nonSourcePathCount: Int
    public let projectExcludedPathCount: Int?
    public internal(set) var regexSkippedPathCount: Int
    public internal(set) var truncatedConditionIndices: Set<Int>

    public init(
        matchesByPath: [PathID: [SearchMatch]],
        isFinal: Bool,
        completeness: Completeness,
        truncatedPathIDs: Set<PathID> = [],
        searchedPathCount: Int = 0,
        excludedPathCount: Int = 0,
        searchedLanguages: [LanguageID] = [],
        nonSourcePathCount: Int = 0,
        projectExcludedPathCount: Int? = nil,
        regexSkippedPathCount: Int = 0,
        truncatedConditionIndices: Set<Int> = []
    ) {
        self.matchesByPath = matchesByPath
        self.isFinal = isFinal
        self.completeness = completeness
        self.truncatedPathIDs = truncatedPathIDs
        self.searchedPathCount = searchedPathCount
        self.excludedPathCount = excludedPathCount
        self.searchedLanguages = searchedLanguages
        self.nonSourcePathCount = nonSourcePathCount
        self.projectExcludedPathCount = projectExcludedPathCount
        self.regexSkippedPathCount = regexSkippedPathCount
        self.truncatedConditionIndices = truncatedConditionIndices
    }

    /// Records files that were not searched to the end, and the conditions
    /// that are unknown for them.
    mutating func truncate(_ paths: some Sequence<PathID>, conditions: some Sequence<Int> = []) {
        completeness = .truncated
        truncatedPathIDs.formUnion(paths)
        truncatedConditionIndices.formUnion(conditions)
    }
}

public enum SnapshotSearchError: Error {
    case emptyPattern
}

public struct SnapshotSearchService: Sendable {
    private typealias Batches = AsyncThrowingStream<SearchBatch, Error>
    private static let filesPerBatch = 16
    private static let matchesPerBatch = 200

    let source: any SnapshotContentSource
    let language: LanguageID
    let extractor: any LanguageExtractor
    let wallClockLimit: Duration
    let batchInterval: Duration
    let workerCount: Int
    let matchesPerFile: Int
    let totalMatches: Int

    public init(source: any SnapshotContentSource) {
        self.init(source: source, language: .rust, extractor: RustExtractor())
    }

    init(
        source: any SnapshotContentSource,
        language: LanguageID,
        extractor: any LanguageExtractor,
        wallClockLimit: Duration = .seconds(5),
        batchInterval: Duration = .milliseconds(50),
        workerCount: Int = ProcessInfo.processInfo.activeProcessorCount,
        matchesPerFile: Int = 200,
        totalMatches: Int = 5_000
    ) {
        precondition(extractor.language == language)
        precondition(workerCount > 0 && matchesPerFile > 0 && totalMatches > 0)
        self.source = source
        self.language = language
        self.extractor = extractor
        self.wallClockLimit = wallClockLimit
        self.batchInterval = batchInterval
        self.workerCount = workerCount
        self.matchesPerFile = matchesPerFile
        self.totalMatches = totalMatches
    }

    public func search(
        _ query: ContentSearchQuery,
        context: QueryContext
    ) throws -> AsyncThrowingStream<SearchBatch, Error> {
        guard !query.pattern.isEmpty else { throw SnapshotSearchError.emptyPattern }
        return try search(
            ProjectSearchQuery(
                includes: [[.init(text: query.pattern)]],
                includeGlobs: query.includeGlobs, excludeGlobs: query.excludeGlobs
            ),
            caseSensitive: query.caseSensitive, wholeWord: query.wholeWord, isRegex: query.isRegex, context: context
        )
    }

    /// `wholeWord` and `isRegex` apply to the query's plain words.
    public func search(
        _ query: ProjectSearchQuery,
        caseSensitive: Bool = false,
        wholeWord: Bool = false,
        isRegex: Bool = false,
        context: QueryContext
    ) throws -> AsyncThrowingStream<SearchBatch, Error> {
        guard !query.includes.isEmpty else { throw SnapshotSearchError.emptyPattern }
        try validate(context)
        let conditions = try (query.includes + query.excludes.map { [$0] }).map { terms in
            try terms.map { term in
                let isWord = term.kind == .word
                return Matcher(
                    regex: term.kind == .regex || isWord && isRegex
                        ? try NSRegularExpression(
                            pattern: term.text, options: caseSensitive ? [] : [.caseInsensitive]
                        ) : nil,
                    literal: Array(term.text.utf8),
                    caseSensitive: caseSensitive,
                    boundary: isWord && wholeWord ? WordBoundary(allowsDollar: language == .typescript) : nil
                )
            }
        }
        let includes = query.includeGlobs.compactMap(PathGlob.init)
        let excludes = query.excludeGlobs.compactMap(PathGlob.init)
        let isPlainText = source is ProjectTextSource
        let candidates = isPlainText ? source.manifest.files : activeFiles().map(\.file)
        let files = candidates.filter {
            guard let path = source.path(for: $0.pathID) else { return false }
            return (includes.isEmpty || includes.contains { $0.matches(path) }) && !excludes.contains { $0.matches(path) }
        }
        let plan = Plan(query: query, conditions: conditions, files: files, batch: SearchBatch(
            matchesByPath: [:],
            isFinal: false,
            completeness: .complete,
            searchedPathCount: files.count,
            excludedPathCount: candidates.count - files.count,
            searchedLanguages: isPlainText ? [] : [language],
            nonSourcePathCount: source.manifest.nonSourcePathCount ?? source.manifest.files.filter { file in
                source.path(for: file.pathID).map { LanguageMode.classify(path: $0) == nil } ?? false
            }.count,
            projectExcludedPathCount: source.searchProjectExcludedPathCount
        ))
        return coalescing(query.groupsMatchesByLine ? evaluate(plan) : scan(plan))
    }

    private func validate(_ context: QueryContext) throws {
        guard context.snapshotID == source.manifest.snapshotID else {
            throw EngineError.snapshotMismatch(expected: source.manifest.snapshotID, actual: context.snapshotID)
        }
    }

    /// The session's own sources, and what each is indexed under.
    private func activeFiles() -> [(file: FileOccurrence, key: ContentIndexKey)] {
        source.manifest.files.compactMap { file in
            guard source.searchIncludes(pathID: file.pathID),
                  let key = source.path(for: file.pathID).flatMap({ extractor.key(for: file.contentID, path: $0) })
            else { return nil }
            return (file, key)
        }
    }

    /// A stream that `produce` fills from a task that ends with it.
    private func stream(
        _ produce: @escaping @Sendable (Batches.Continuation) async throws -> Void
    ) -> Batches {
        Batches { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try await produce(continuation)
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Publishes the first matches at once, and later ones by the file, match
    /// or time limit of a batch, even while a later file is still searched.
    /// What a match says beyond its line is added on the way, beside the search.
    private func coalescing(_ batches: Batches) -> Batches {
        stream { output in
            // nil asks for what is pending.
            let events = AsyncThrowingStream<SearchBatch?, Error>.makeStream()
            @Sendable func forward() async {
                do {
                    for try await var batch in batches {
                        for (path, var matches) in batch.matchesByPath {
                            let symbolName = symbolNames(in: source.searchIndex(for: path))
                            for index in matches.indices {
                                let range = matches[index].byteRange
                                matches[index].symbolName = symbolName(range.lowerBound)
                                // One term is one condition.
                                if matches[index].conditionIndices.isEmpty {
                                    matches[index].conditionIndices = [0]
                                    matches[index].conditionRanges = [0: [range]]
                                }
                            }
                            batch.matchesByPath[path] = matches
                        }
                        events.continuation.yield(batch)
                    }
                    events.continuation.finish()
                } catch { events.continuation.finish(throwing: error) }
            }
            // A child task: cancelling this one stops the search at once.
            async let _ = forward()
            var timer: Task<Void, Error>?
            defer { timer?.cancel(); events.continuation.finish() }
            var pending: [PathID: [SearchMatch]] = [:]
            var latest: SearchBatch?
            var hasSentMatches = false
            var lastSent = ContinuousClock.now
            for try await event in events.stream {
                try Task.checkCancellation()
                if let event {
                    latest = event
                    pending.merge(event.matchesByPath, uniquingKeysWith: +)
                }
                guard var batch = latest, batch.isFinal || !pending.isEmpty else { continue }
                guard batch.isFinal || event == nil || !hasSentMatches || pending.count >= Self.filesPerBatch
                    || pending.values.reduce(0, { $0 + $1.count }) >= Self.matchesPerBatch
                else {
                    if timer == nil {
                        let deadline = lastSent.advanced(by: batchInterval)
                        timer = Task {
                            try await ContinuousClock().sleep(until: deadline)
                            events.continuation.yield(nil)
                        }
                    }
                    continue
                }
                timer?.cancel()
                timer = nil
                batch.matchesByPath = pending
                output.yield(batch)
                if batch.isFinal { return }
                hasSentMatches = true
                pending.removeAll(keepingCapacity: true)
                lastSent = .now
            }
        }
    }

    // MARK: One term

    /// Searches a single-term query with parallel workers. They report
    /// ranges; only this task projects them, in manifest order.
    private func scan(_ plan: Plan) -> Batches {
        stream { output in
            let deadline = Deadline(limit: wallClockLimit)
            let filesByContent = Dictionary(grouping: plan.files, by: \.contentID)
            var seenContentIDs: Set<ContentID> = []
            // Equal bytes can have different syntax in .ts and .tsx. Region
            // filters must use each path's actual index; plain text can deduplicate.
            let groups = plan.usesAreas ? plan.files.map { [$0] } : plan.files.compactMap {
                seenContentIDs.insert($0.contentID).inserted ? filesByContent[$0.contentID] : nil
            }
            var batch = plan.batch
            var unprocessed = Set(plan.files.map(\.pathID))
            var totalCount = 0
            // One cache lookup for the whole scan: workers that each took
            // the cache lock per file queued behind one another at start.
            let cached = source.cachedBytes(for: groups.map { $0[0].contentID })
            // nil says that a worker is done.
            let scans = AsyncThrowingStream<Scan?, Error>.makeStream()
            try await withThrowingTaskGroup(of: Void.self) { workers in
                defer {
                    workers.cancelAll()
                    scans.continuation.finish()
                }
                let count = min(workerCount, groups.count)
                for worker in 0..<count {
                    workers.addTask {
                        defer { scans.continuation.yield(nil) }
                        for offset in worker * groups.count / count..<(worker + 1) * groups.count / count {
                            try Task.checkCancellation()
                            if deadline.hasPassed { return }
                            let file = groups[offset][0]
                            let bytes = (offset < cached.count ? cached[offset] : nil) ?? source.bytes(for: file.contentID)
                            guard let scan = try scan(file, bytes, at: offset, plan, deadline) else { return }
                            scans.continuation.yield(scan)
                        }
                    }
                }
                var workingCount = count
                var next = 0
                var pending: [Int: Scan] = [:]
                if count == 0 { return }
                for try await event in scans.stream {
                    try Task.checkCancellation()
                    if deadline.hasPassed { return }
                    guard let event else {
                        workingCount -= 1
                        if workingCount == 0 { return }
                        continue
                    }
                    pending[event.offset] = event
                    while let scan = pending.removeValue(forKey: next) {
                        let paths = groups[next].map(\.pathID)
                        next += 1
                        guard let bytes = scan.bytes, let ranges = scan.ranges, !ranges.isEmpty else {
                            unprocessed.subtract(paths)
                            if scan.ranges == nil { batch.truncate(paths, conditions: scan.incomplete) }
                            if scan.regexSkipped { batch.regexSkippedPathCount += paths.count }
                            continue
                        }
                        let lineTable = LineTable(bytes: bytes)
                        for path in paths {
                            try Task.checkCancellation()
                            if deadline.hasPassed { return }
                            unprocessed.remove(path)
                            let shown = ranges.prefix(min(matchesPerFile, totalMatches - totalCount))
                            totalCount += shown.count
                            if shown.count < ranges.count { batch.truncate([path], conditions: [0]) }
                            let rows = rows(of: path, bytes, lineTable)
                            batch.matchesByPath = [path: shown.map { rows($0, [:]) }]
                            output.yield(batch)
                            if totalCount == totalMatches { return }
                        }
                    }
                }
            }
            if !unprocessed.isEmpty {
                batch.truncate(unprocessed, conditions: deadline.hasPassed ? plan.conditions.indices : 0..<1)
            }
            batch.matchesByPath = [:]
            batch.isFinal = true
            output.yield(batch)
        }
    }

    /// What a worker found in one file; nil when time is up.
    private func scan(
        _ file: FileOccurrence, _ bytes: [UInt8]?, at offset: Int, _ plan: Plan, _ deadline: Deadline
    ) throws -> Scan? {
        var result = Scan(offset: offset, bytes: bytes)
        let index = plan.usesAreas ? source.searchIndex(for: file.pathID) : nil
        guard let bytes, !plan.usesAreas || index != nil else {
            result.incomplete = Set(plan.conditions.indices)
            return result
        }
        // Negative predicates come first and only ask whether a match exists
        // in this file. They never consume the positive match budget.
        for condition in Array(plan.conditions.indices.dropFirst()) + [0] {
            let found = try plan.conditions[condition][0].ranges(
                in: bytes, limit: condition == 0 ? matchesPerFile : 0, deadline,
                accepting: plan.usesAreas ? { plan.query.accepts($0, in: index) } : nil
            )
            try Task.checkCancellation()
            if deadline.hasPassed { return nil }
            guard let found else {
                result.regexSkipped = true
                result.incomplete = [condition]
                break
            }
            if condition == 0 {
                result.ranges = found
            } else if !found.isEmpty {
                result.ranges = []
                break
            }
        }
        return result
    }

    // MARK: Several terms

    /// Searches every condition file by file, then shows the lines that meet
    /// them all within the query's scope.
    private func evaluate(_ plan: Plan) -> Batches {
        stream { output in
            let query = plan.query
            let isScoped = query.near != nil || query.sameFunction
            let near = query.near ?? .max
            var batch = plan.batch
            var totals = plan.conditions.map { _ in 0 }
            var elapsed = plan.conditions.map { _ in Duration.zero }
            var evaluationElapsed = Duration.zero
            for file in plan.files {
                try Task.checkCancellation()
                let path = file.pathID
                guard evaluationElapsed < wallClockLimit else {
                    batch.truncate([path], conditions: query.includes.indices)
                    continue
                }
                let index = source.searchIndex(for: path)
                guard let bytes = source.bytes(for: file.contentID),
                      index != nil || !(query.sameFunction || plan.usesAreas)
                else {
                    batch.truncate([path], conditions: plan.conditions.indices)
                    continue
                }
                let lineTable = index?.lineTable ?? LineTable(bytes: bytes)
                func line(of range: ByteRange) -> Int { Int(lineTable.lineColumn(at: range.lowerBound)?.line ?? 0) }
                let scopes = query.sameFunction ? Self.functionScopes(index: index) : []
                func unit(of range: ByteRange) -> ScopeID? {
                    query.sameFunction ? Self.functionUnit(at: range.lowerBound, scopes: scopes) : nil
                }
                // One presence per line/unit suffices; never materialize every
                // exclusion occurrence or spend the positive match budget on it.
                var excludedLines: [ScopeID?: Set<Int>] = [:]
                var isExcluded = false
                var skippedRegex = false
                var hits: [[ByteRange]] = []
                for (condition, matchers) in plan.conditions.enumerated() {
                    try Task.checkCancellation()
                    let isExclusion = condition >= query.includes.count
                    let limit = isExclusion ? .max : min(matchesPerFile, totalMatches - totals[condition])
                    let deadline = Deadline(limit: wallClockLimit - elapsed[condition])
                    var ranges: Set<ByteRange> = []
                    var isComplete = limit > 0 && !deadline.hasPassed
                    for matcher in matchers where limit > 0 && elapsed[condition] < wallClockLimit {
                        let found = try matcher.ranges(
                            in: bytes, limit: !isExclusion ? matchesPerFile : isScoped ? nil : 0, deadline
                        ) { range in
                            guard query.accepts(range, in: index) else { return false }
                            guard isExclusion && isScoped else { return true }
                            let unit = unit(of: range)
                            if !query.sameFunction || unit != nil {
                                excludedLines[unit, default: []].insert(query.near == nil ? 0 : line(of: range))
                            }
                            return false
                        }
                        if found == nil { skippedRegex = true; isComplete = false }
                        ranges.formUnion(found ?? [])
                    }
                    elapsed[condition] += deadline.start.duration(to: .now)
                    if !isComplete || ranges.count > limit || elapsed[condition] >= wallClockLimit {
                        batch.truncate([path], conditions: [condition])
                        // An unfinished negative predicate is unknown, not false.
                        if isExclusion { isExcluded = true }
                    }
                    if isExclusion {
                        if !ranges.isEmpty { isExcluded = true }
                    } else {
                        hits.append(Array(ranges.sorted {
                            ($0.lowerBound, $0.upperBound) < ($1.lowerBound, $1.upperBound)
                        }.prefix(limit)))
                        totals[condition] += hits[condition].count
                    }
                }
                if skippedRegex { batch.regexSkippedPathCount += 1 }
                if isExcluded { continue }

                let deadline = Deadline(limit: wallClockLimit - evaluationElapsed)
                let positions = hits.map { $0.map { (line: line(of: $0), unit: unit(of: $0)) } }
                let sortedExclusions = excludedLines.mapValues { $0.sorted() }
                var rowsByLine: [Int: [Int: [ByteRange]]] = [:]
                var isExpired = false
                evaluating: for condition in query.includes.indices {
                    for (range, position) in zip(hits[condition], positions[condition]) {
                        try Task.checkCancellation()
                        if deadline.hasPassed {
                            isExpired = true
                            break evaluating
                        }
                        if query.sameFunction && position.unit == nil { continue }
                        if let excluded = sortedExclusions[position.unit] {
                            let first = excluded.sortedIndex { $0 >= position.line - near }
                            if first < excluded.count && excluded[first] - position.line <= near { continue }
                        }
                        if positions.allSatisfy({ others in
                            others.contains { $0.unit == position.unit && abs($0.line - position.line) <= near }
                        }) {
                            rowsByLine[position.line, default: [:]][condition, default: []].append(range)
                        }
                    }
                }
                evaluationElapsed += deadline.start.duration(to: .now)
                if isExpired {
                    batch.truncate([path], conditions: query.includes.indices)
                } else if !rowsByLine.isEmpty {
                    let rows = rows(of: path, bytes, lineTable)
                    batch.matchesByPath = [path: rowsByLine.sorted { $0.key < $1.key }.map { _, ranges in
                        rows(ranges.sorted { $0.key < $1.key }.flatMap(\.value).min()!, ranges)
                    }]
                    output.yield(batch)
                }
            }
            batch.matchesByPath = [:]
            batch.isFinal = true
            output.yield(batch)
        }
    }

    private static func functionScopes(index: ContentIndex?) -> [ScopeRecord] {
        guard let index else { return [] }
        let regions = Dictionary(grouping: index.executableRegions.filter {
            $0.kind == .function || $0.kind == .method
        }, by: \.enclosingScopeID)
        return index.scopes.filter { $0.kind == .function || $0.kind == .closure }.map { scope in
            guard scope.kind == .function, let region = regions[scope.id]?.first else { return scope }
            let range = index.facet(region.associatedFacetIndex)?.range ?? region.range
            return ScopeRecord(id: scope.id, parent: scope.parent, kind: scope.kind, range: range)
        }.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    private static func functionUnit(at offset: UInt32, scopes: [ScopeRecord]) -> ScopeID? {
        let low = scopes.sortedIndex { $0.range.lowerBound > offset }
        var closure: ScopeID?
        for i in (0..<low).reversed() where scopes[i].range.contains(offset) {
            if scopes[i].kind == .function { return scopes[i].id }
            // Without a named function, the outermost enclosing closure is the
            // top-level function unit; closures nested inside it belong to it.
            closure = scopes[i].id
        }
        return closure
    }

    // MARK: References

    /// The identifiers spelled `query.pattern`, one range left out.
    func searchReferences(
        _ query: ContentSearchQuery,
        excludingPathID: PathID,
        excludingRange: ByteRange,
        context: QueryContext
    ) throws -> AsyncThrowingStream<SearchBatch, Error> {
        guard !query.pattern.isEmpty else { throw SnapshotSearchError.emptyPattern }
        try validate(context)
        let files = activeFiles()
        #if DEBUG
        let parseObserver = RustExtractor.parseObserver
        #endif
        return stream { output in
            let deadline = Deadline(limit: wallClockLimit)
            let filesByKey = Dictionary(grouping: files, by: \.key)
            var seenKeys: Set<ContentIndexKey> = []
            var unprocessed = Set(files.map(\.file.pathID))
            var batch = SearchBatch(matchesByPath: [:], isFinal: false, completeness: .complete)
            var totalCount = 0
            scanning: for key in files.map(\.key) where seenKeys.insert(key).inserted {
                try Task.checkCancellation()
                if deadline.hasPassed { break }
                let paths = (filesByKey[key] ?? []).map(\.file.pathID)
                guard let bytes = source.bytes(for: key.contentID) else {
                    batch.truncate(paths)
                    unprocessed.subtract(paths)
                    continue
                }
                let found = try literalRanges(
                    Array(query.pattern.utf8), in: bytes, caseSensitive: query.caseSensitive,
                    wallClockExpired: { deadline.hasPassed }
                )
                try Task.checkCancellation()
                if deadline.hasPassed { break }
                if found.isEmpty {
                    unprocessed.subtract(paths)
                    continue
                }
                func identifierRanges() throws -> [ByteRange] {
                    try extractor.identifierRanges(named: query.pattern, in: bytes, mode: key.languageMode)
                }
                #if DEBUG
                let identifiers = try RustExtractor.$parseObserver.withValue(parseObserver, operation: identifierRanges)
                #else
                let identifiers = try identifierRanges()
                #endif
                let offsets = Set(identifiers.map(\.lowerBound))
                let references = found.filter { offsets.contains($0.lowerBound) }
                let lineTable = LineTable(bytes: bytes)
                for path in paths {
                    try Task.checkCancellation()
                    unprocessed.remove(path)
                    let ranges = references.filter { path != excludingPathID || $0 != excludingRange }
                    let shown = ranges.prefix(min(matchesPerFile, totalMatches - totalCount))
                    totalCount += shown.count
                    if shown.count < ranges.count { batch.truncate([path]) }
                    if !shown.isEmpty {
                        let rows = rows(of: path, bytes, lineTable)
                        batch.matchesByPath[path] = shown.map { rows($0, [:]) }
                    }
                    if batch.matchesByPath.count >= Self.filesPerBatch
                        || batch.matchesByPath.values.reduce(0, { $0 + $1.count }) >= Self.matchesPerBatch
                    {
                        output.yield(batch)
                        batch.matchesByPath = [:]
                    }
                    if totalCount == totalMatches, !unprocessed.isEmpty { break scanning }
                }
            }
            if !unprocessed.isEmpty { batch.truncate(unprocessed) }
            batch.isFinal = true
            output.yield(batch)
        }
    }

    // MARK: Rows

    /// Makes the rows of one file: a match and the ranges of each condition
    /// it shows, with its line.
    private func rows(
        of path: PathID, _ bytes: [UInt8], _ lineTable: LineTable
    ) -> (ByteRange, [Int: [ByteRange]]) -> SearchMatch {
        { range, conditions in
            let start = lineTable.lineColumn(at: range.lowerBound)
            let excerpt = Self.lineExcerpt(in: bytes, range: range, lineTable: lineTable)
            return SearchMatch(
                pathID: path,
                byteRange: range,
                line: start?.line ?? 0,
                column: start?.column ?? 1,
                lineText: excerpt.text,
                lineTextRange: excerpt.range,
                conditionIndices: conditions.keys.sorted(),
                conditionRanges: conditions
            )
        }
    }

    private static func lineExcerpt(
        in bytes: [UInt8],
        range: ByteRange,
        lineTable: LineTable
    ) -> (text: String, range: ByteRange) {
        guard let coordinate = lineTable.lineColumn(at: range.lowerBound) else {
            return ("", range)
        }
        let lineIndex = Int(coordinate.line - 1)
        let lineStart = Int(lineTable.lineStarts[lineIndex])
        var lineEnd = lineIndex + 1 < lineTable.lineStarts.count
            ? Int(lineTable.lineStarts[lineIndex + 1]) - 1
            : bytes.count
        if lineEnd > lineStart && bytes[lineEnd - 1] == 0x0D {
            lineEnd -= 1
        }

        let maximumBytes = 240
        var excerptStart = lineStart
        var excerptEnd = lineEnd
        if lineEnd - lineStart > maximumBytes {
            let hitStart = Int(range.lowerBound)
            let hitEnd = min(Int(range.upperBound), lineEnd)
            let center = hitStart + max(0, hitEnd - hitStart) / 2
            excerptStart = min(
                max(lineStart, center - maximumBytes / 2),
                lineEnd - maximumBytes
            )
            excerptEnd = excerptStart + maximumBytes
            // Cut on character boundaries: a split UTF-8 sequence decodes to
            // U+FFFD and the excerpt's bytes no longer line up with its range.
            while excerptStart < excerptEnd, bytes[excerptStart] & 0xC0 == 0x80 { excerptStart += 1 }
            while excerptEnd > excerptStart, excerptEnd < lineEnd, bytes[excerptEnd] & 0xC0 == 0x80 { excerptEnd -= 1 }
        }
        return (
            String(decoding: bytes[excerptStart..<excerptEnd], as: UTF8.self),
            ByteRange(
                lowerBound: UInt32(excerptStart),
                upperBound: UInt32(excerptEnd)
            )
        )
    }

    private static let functionKinds: Set<DeclarationKind> = [
        .rustFn, .rustMethod, .pythonFunction, .typescriptFunction, .goFunction, .goMethod, .swiftFunction,
    ]
    /// What a method can belong to.
    private static let ownerKinds: Set<DeclarationKind> = [
        .rustImpl, .rustStruct, .rustEnum, .rustTrait, .pythonClass, .typescriptClass, .goInterface,
        .swiftStruct, .swiftEnum, .swiftClass, .swiftProtocol, .swiftExtension,
    ]
    private static let namedKinds = functionKinds.union(ownerKinds).union([.rustMod, .goStruct])

    /// Names the innermost declaration around an offset.
    private func symbolNames(in index: ContentIndex?) -> (UInt32) -> String? {
        guard let index else { return { _ in nil } }
        let facets = index.symbols.indices.filter { Self.namedKinds.contains(index.symbols[$0].kind) }
            .sorted { index.symbols[$0].range.lowerBound < index.symbols[$1].range.lowerBound }
        func name(_ id: NameID) -> String? {
            source.searchName(for: id).flatMap { $0.isEmpty ? nil : $0 }
        }
        func implementedType(_ facet: Int) -> NameID? {
            index.implRelations.first { $0.implFacetIndex == UInt32(facet) }?.typeNameID
        }
        func name(of facet: Int) -> String? {
            let symbol = index.symbols[facet]
            return name(symbol.kind == .rustImpl ? implementedType(facet) ?? symbol.nameID : symbol.nameID)
        }
        return { offset in
            let end = facets.sortedIndex { index.symbols[$0].range.lowerBound > offset }
            guard let closest = facets[..<end].last(where: { index.symbols[$0].range.contains(offset) }),
                  let ownName = name(of: closest)
            else { return nil }
            // Functions display their name; methods add only their immediate owning
            // type. Module and outer-function chains are not method ownership.
            // A Go method's owner is its receiver type, not a parent facet.
            let facet = index.symbols[closest]
            var owner: String?
            if facet.kind == .goMethod, facet.parentFacetIndex == nil {
                owner = implementedType(closest).flatMap(name)
            } else if Self.functionKinds.contains(facet.kind), let parent = facet.parentFacetIndex,
                      let kind = index.facet(parent)?.kind, Self.ownerKinds.contains(kind)
            {
                owner = name(of: Int(parent))
            }
            return owner.map { $0 + (language == .rust ? "::" : ".") + ownName } ?? ownName
        }
    }
}

/// A query over the files it covers.
private struct Plan: Sendable {
    let query: ProjectSearchQuery
    /// The terms any of which meets each condition; the excluded terms, one a
    /// condition, come last.
    let conditions: [[Matcher]]
    let files: [FileOccurrence]
    /// What every batch says of the whole search.
    let batch: SearchBatch

    var usesAreas: Bool { !query.includedAreas.isEmpty || !query.excludedAreas.isEmpty }
}

/// What a worker reports of one file.
private struct Scan: Sendable {
    let offset: Int
    let bytes: [UInt8]?
    /// nil when the file could not be searched.
    var ranges: [ByteRange]?
    var regexSkipped = false
    /// The conditions that stay unknown.
    var incomplete: Set<Int> = []
}

private struct Deadline: Sendable {
    let start = ContinuousClock.now
    let limit: Duration

    var hasPassed: Bool { start.duration(to: .now) >= limit }
}

/// A search term, ready to run over files.
private struct Matcher: Sendable {
    static let regexContentBytes = 4 * 1_024 * 1_024

    let regex: NSRegularExpression?
    let literal: [UInt8]
    let caseSensitive: Bool
    let boundary: WordBoundary?

    /// The matches `accepts` lets through; past `limit` it stops after one
    /// more. nil when the file is too large, or not UTF-8, for a regular
    /// expression.
    func ranges(
        in bytes: [UInt8], limit: Int?, _ deadline: Deadline, accepting accepts: ((ByteRange) -> Bool)?
    ) throws -> [ByteRange]? {
        guard let regex else {
            return try literalRanges(
                literal, in: bytes, caseSensitive: caseSensitive, wordBoundary: boundary,
                maximumMatches: limit, accepting: accepts, wallClockExpired: { deadline.hasPassed }
            )
        }
        guard bytes.count <= Self.regexContentBytes, let string = String(bytes: bytes, encoding: .utf8)
        else { return nil }
        var ranges: [ByteRange] = []
        var progressCallbacks = 0
        regex.enumerateMatches(
            in: string, options: .reportProgress, range: NSRange(string.startIndex..., in: string)
        ) { result, _, stop in
            if result == nil {
                // Foundation can report progress at every candidate position.
                // Sample these callbacks; always check when a match is delivered.
                progressCallbacks += 1
                guard progressCallbacks & 63 == 0 else { return }
            }
            guard !Task.isCancelled, !deadline.hasPassed else {
                stop.pointee = true
                return
            }
            guard let result else { return }
            guard let range = Range(result.range, in: string),
                  let lower = range.lowerBound.samePosition(in: string.utf8),
                  let upper = range.upperBound.samePosition(in: string.utf8)
            else {
                stop.pointee = true
                return
            }
            let hit = ByteRange(
                lowerBound: UInt32(string.utf8.distance(from: string.utf8.startIndex, to: lower)),
                upperBound: UInt32(string.utf8.distance(from: string.utf8.startIndex, to: upper))
            )
            guard boundary?.isWholeWord(hit, in: bytes) != false, accepts?(hit) != false else { return }
            ranges.append(hit)
            if let limit, ranges.count > limit { stop.pointee = true }
        }
        return ranges
    }
}

private extension ProjectSearchQuery {
    /// Whether the query searches the area that `range` starts in.
    func accepts(_ range: ByteRange, in index: ContentIndex?) -> Bool {
        let regions = index?.regions ?? []
        let next = regions.sortedIndex { $0.range.lowerBound > range.lowerBound }
        let isInRegion = next > 0 && regions[next - 1].range.contains(range.lowerBound)
        let area: Area = !isInRegion ? .code : regions[next - 1].kind == .comment ? .comment : .string
        return (includedAreas.isEmpty || includedAreas.contains(area)) && !excludedAreas.contains(area)
    }
}

extension EngineSession: SnapshotContentSource {
    public func searchIndex(for pathID: PathID) -> ContentIndex? { content(at: pathID)?.1 }
    public func searchName(for nameID: NameID) -> String? { names.resolve(nameID) }
    public var searchProjectExcludedPathCount: Int? { manifest.ruleExcludedPathCount }
    public func searchIncludes(pathID: PathID) -> Bool { activePathIDs.contains(pathID) }
    public func path(for pathID: PathID) -> String? { paths.resolve(pathID) }

    /// A content that cannot be read back is nil here; search reports
    /// its files as truncated.
    public func bytes(for contentID: ContentID) -> [UInt8]? {
        (try? sourceBytes(for: contentID)) ?? nil
    }

    public func cachedBytes(for contentIDs: [ContentID]) -> [[UInt8]?] {
        store.sourceBytes.cachedBytes(contentIDs)
    }

    private var searchService: SnapshotSearchService {
        SnapshotSearchService(source: self, language: analysisProfile.language, extractor: extractor)
    }

    public func search(
        _ query: ContentSearchQuery,
        context: QueryContext
    ) throws -> AsyncThrowingStream<SearchBatch, Error> {
        try validate(context)
        return try searchService.search(query, context: context)
    }

    public func search(
        _ query: ProjectSearchQuery,
        caseSensitive: Bool = false,
        wholeWord: Bool = false,
        isRegex: Bool = false,
        context: QueryContext
    ) throws -> AsyncThrowingStream<SearchBatch, Error> {
        try validate(context)
        return try searchService.search(
            query, caseSensitive: caseSensitive, wholeWord: wholeWord, isRegex: isRegex, context: context
        )
    }

    public func searchReferences(
        _ query: ContentSearchQuery,
        excludingPathID: PathID,
        excludingRange: ByteRange,
        context: QueryContext
    ) throws -> AsyncThrowingStream<SearchBatch, Error> {
        try validate(context)
        return try searchService.searchReferences(
            query, excludingPathID: excludingPathID, excludingRange: excludingRange, context: context
        )
    }
}
