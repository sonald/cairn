import CodeInsightCore
@testable import CodeInsightEngine
import CodeInsightGit
import CodeInsightPythonExtractor
import CodeInsightTypeScriptExtractor
import Foundation
import SQLite3
import Testing

private let snapshotIndexerRepositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

@Test
func cacheKeyUsesStableLengthFramedLanguageModeIdentity() {
    let key = ContentIndexKey(
        contentID: ContentID(algorithm: 1, bytes: [0x00, 0xab]),
        languageMode: LanguageMode(language: .rust),
        grammarVersion: 1,
        extractorVersion: 7
    )

    #expect(cacheKey(for: key) == "1:2#00ab:0:n:1:7")
    #expect(cacheKey(for: ContentIndexKey(
        contentID: key.contentID,
        languageMode: LanguageMode(language: .python),
        grammarVersion: key.grammarVersion,
        extractorVersion: key.extractorVersion
    )) == "1:2#00ab:1:n:1:7")

    func typescriptKey(variant: String?) -> String {
        cacheKey(for: ContentIndexKey(
            contentID: key.contentID,
            languageMode: LanguageMode(language: .typescript, variant: variant),
            grammarVersion: key.grammarVersion,
            extractorVersion: key.extractorVersion
        ))
    }

    #expect(Set([
        typescriptKey(variant: nil),
        typescriptKey(variant: ""),
        typescriptKey(variant: "a:b"),
    ]).count == 3)
    #expect(typescriptKey(variant: "ts") == "1:2#00ab:2:v2#7473:1:7")
    #expect(typescriptKey(variant: "tsx") == "1:2#00ab:2:v3#747378:1:7")
    #expect(typescriptKey(variant: "caf\u{e9}")
        == typescriptKey(variant: "cafe\u{301}"))
    #expect(typescriptKey(variant: "caf\u{e9}") == "1:2#00ab:2:v5#636166c3a9:1:7")
}

@Test
func snapshotIndexerReusesContentAndResolvesEachCommit() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }

    let store = ProjectIndexStore()
    let indexer = ProjectIndexer(parallelism: 2)
    let newerSnapshot = try CommitSnapshot(repositoryURL: fixture.root)
    let newer = try indexer.indexSnapshot(newerSnapshot, into: store)
    let olderSnapshot = try CommitSnapshot(
        repositoryURL: fixture.root,
        revision: "HEAD~1"
    )
    let preparedOlder = try indexer.prepareSnapshot(olderSnapshot, into: store)

    #expect(preparedOlder.pendingExtractionCount == 1)
    #expect(preparedOlder.cachedSessions[0].stats.reusedCount == 1)
    #expect(preparedOlder.cachedSessions[0].stats.extractedCount == 0)
    let olderContentIDs = Set(preparedOlder.cachedSessions[0].manifest.files.compactMap {
        $0.detectedLanguage == .rust ? $0.contentID : nil
    })
    #expect(preparedOlder.cachedSessions[0].contentIndexes.keys.allSatisfy {
        olderContentIDs.contains($0.contentID)
    })
    #expect(try preparedOlder.cachedSessions[0].definitions(
        of: "shared",
        context: snapshotQueryContext(for: preparedOlder.cachedSessions[0])
    ).count == 1)
    #expect(try preparedOlder.cachedSessions[0].definitions(
        of: "a",
        context: snapshotQueryContext(for: preparedOlder.cachedSessions[0])
    ).isEmpty)

    let older = try indexer.completeSnapshot(preparedOlder)[0]
    #expect(newer.stats.reusedCount == 0)
    #expect(newer.stats.extractedCount == 2)
    #expect(older.stats.reusedCount == 1)
    #expect(older.stats.extractedCount == 1)
    #expect(try resolvedName("b", in: newer) == "b")
    #expect(try resolvedName("a", in: older) == "a")

    let package = try #require(older.manifest.files.first {
        older.paths.resolve($0.pathID) == "Package.swift"
    })
    #expect(package.detectedLanguage == nil)
    if case .tracked = package.sourceKind {} else {
        Issue.record("Commit snapshot files must be tracked")
    }
    #expect(!older.contentIndexes.keys.contains {
        $0.contentID == package.contentID
    })
    // S4b-2 contract: non-source payloads stay out of the semantic store;
    // their raw bytes remain available through the snapshot itself.
    #expect(try older.sourceBytes(for: package.contentID) == nil)
    #expect(try !olderSnapshot.readBytes(path: "Package.swift").isEmpty)

    let repeated = try indexer.indexSnapshot(olderSnapshot, into: store)
    #expect(repeated.stats.reusedCount == 2)
    #expect(repeated.stats.extractedCount == 0)
    #expect(repeated.contentIndexes.count == older.contentIndexes.count)

    let worktree = try indexer.indexSnapshot(
        WorktreeSnapshot(repositoryURL: fixture.root),
        into: ProjectIndexStore()
    )
    #expect(worktree.manifest.files.allSatisfy {
        if case .untracked = $0.sourceKind { return true }
        return false
    })
}

@Test
func explicitRustIndexerMatchesEveryCompatibilityPipeline() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }
    let indexer = ProjectIndexer(parallelism: 2)

    let compatibilityRoot = try indexer.index(root: fixture.root)
    let explicitRoot = try indexer.index(root: fixture.root, language: .rust)
    try expectEquivalentContent(compatibilityRoot, explicitRoot)
    #expect(compatibilityRoot.analysisProfile.id == explicitRoot.analysisProfile.id)
    #expect(manifestDump(compatibilityRoot) == manifestDump(explicitRoot))

    let snapshot = try CommitSnapshot(repositoryURL: fixture.root)
    let compatibilitySnapshot = try indexer.indexSnapshot(
        snapshot,
        into: ProjectIndexStore()
    )
    let explicitSnapshot = try indexer.indexSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .rust
    )
    let prepared = try indexer.prepareSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .rust
    )
    let explicitPrepared = try indexer.completeSnapshot(prepared)[0]

    for session in [explicitSnapshot, explicitPrepared] {
        try expectEquivalentContent(compatibilitySnapshot, session)
        #expect(compatibilitySnapshot.analysisProfile.id == session.analysisProfile.id)
        #expect(manifestDump(compatibilitySnapshot) == manifestDump(session))
    }
}

@Test
func moduleMapIgnoresForeignOccurrenceWithActiveContentID() throws {
    let parent = Array("mod child;\nfn root() {}\n".utf8)
    let child = Array("use super::root;\nfn call() { root(); }\n".utf8)
    let snapshot = CountingSnapshot(files: [
        "child.rs": child,
        "main.rs": parent,
        "z.py": parent,
    ])
    let session = try ProjectIndexer(parallelism: 1).indexSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .rust
    )
    let childPath = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "child.rs"
    }?.pathID)
    let childIndex = try #require(session.content(at: childPath)?.1)
    let importBinding = try #require(childIndex.imports.first)
    let target = try #require(session.moduleMap.targetFile(
        for: importBinding,
        from: childPath,
        names: session.names,
        strings: session.strings
    ))

    #expect(session.paths.resolve(target) == "main.rs")
}

@Test
func unsupportedIndexerLanguageFailsBeforeFilesystemSnapshotOrStoreAccess() {
    let indexer = ProjectIndexer(parallelism: 1)
    let snapshot = CountingSnapshot(
        files: ["never.js": Array("never".utf8)]
    )
    let store = ProjectIndexStore()

    do {
        _ = try indexer.prepareSnapshot(snapshot, into: store, language: .javascript)
        Issue.record("JavaScript snapshot indexing unexpectedly succeeded")
    } catch let error as CocoaError {
        #expect(error.code == .featureUnsupported)
        #expect((error as NSError).localizedFailureReason?.contains("javascript") == true)
    } catch {
        Issue.record("Unexpected unsupported snapshot error: \(error)")
    }
    #expect(snapshot.counts.list == 0)
    #expect(snapshot.counts.read == 0)
    #expect(store.contentIndexes.isEmpty)
    #expect(store.retainedContentIDs().isEmpty)

    let nonexistent = FileManager.default.temporaryDirectory
        .appendingPathComponent("CodeInsightUnsupportedIndexer-\(UUID().uuidString)")
    do {
        _ = try indexer.index(root: nonexistent, language: .javascript)
        Issue.record("JavaScript filesystem indexing unexpectedly succeeded")
    } catch let error as CocoaError {
        #expect(error.code == .featureUnsupported)
        #expect((error as NSError).localizedFailureReason?.contains("javascript") == true)
    } catch {
        Issue.record("Unsupported preflight happened after filesystem access: \(error)")
    }
}

@Test
func pythonIndexerIndexesFixtureCountsAndProfileAndSearchView() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightPythonIndexerFixture-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root.appendingPathComponent("pkg"),
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: root) }
    try "".write(to: root.appendingPathComponent("pkg/__init__.py"), atomically: true, encoding: .utf8)
    try """
        class Model:
            def build(self):
                return 1

        def make():
            return Model().build()
        """.write(
        to: root.appendingPathComponent("pkg/models.py"),
        atomically: true,
        encoding: .utf8
    )
    try """
        from .models import make as go

        go()
        """.write(
        to: root.appendingPathComponent("main.py"),
        atomically: true,
        encoding: .utf8
    )

    let session = try ProjectIndexer(parallelism: 1).index(
        root: root,
        language: .python
    )

    #expect(session.analysisProfile.language == .python)
    #expect(session.stats.fileCount == 3)
    #expect(session.stats.uniqueContentCount == 3)
    #expect(session.stats.symbolCount == 3)
    #expect(session.stats.callCount == 3)
    #expect(session.stats.importCount == 1)
    let files = session.manifest.files.map { session.paths.resolve($0.pathID) }
    #expect(files == ["main.py", "pkg/__init__.py", "pkg/models.py"])
    #expect(try session.searchSymbols(
        query: "Model",
        limit: 10,
        boost: SearchBoost(),
        context: snapshotQueryContext(for: session)
    ).map(\.path).contains("pkg/models.py"))
}

@Test
func pythonAndRustSameContentKeysStayIsolated() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightPythonRustSameContent-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let bytes = Array("fn same() {}\n".utf8)
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true
    )
    try Data(bytes).write(to: root.appendingPathComponent("same.py"))
    try Data(bytes).write(to: root.appendingPathComponent("same.rs"))

    let python = try ProjectIndexer(parallelism: 1).index(
        root: root,
        language: .python
    )
    let rust = try ProjectIndexer(parallelism: 1).index(
        root: root,
        language: .rust
    )

    #expect(python.manifest.files.allSatisfy {
        $0.detectedLanguage == .python
    })
    #expect(rust.manifest.files.allSatisfy {
        $0.detectedLanguage == .rust
    })
    #expect(python.contentIndexes.count == 1)
    #expect(rust.contentIndexes.count == 1)
    #expect(Set(python.contentIndexes.keys.map(\.languageMode.language))
        == [.python])
    #expect(Set(rust.contentIndexes.keys.map(\.languageMode.language))
        == [.rust])
    #expect(python.contentIndexes.keys.first?.contentID
        == rust.contentIndexes.keys.first?.contentID)
}

@Test
func typescriptIndexerIndexesTsAndTsxTogether() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightTypeScriptIndexerFixture-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try """
        export function greet(name: string) {
            return name
        }
        """.write(
        to: root.appendingPathComponent("greet.ts"),
        atomically: true,
        encoding: .utf8
    )
    try """
        export function Welcome() {
            return greet("hi")
        }
        """.write(
        to: root.appendingPathComponent("Welcome.tsx"),
        atomically: true,
        encoding: .utf8
    )
    try "ignored".write(
        to: root.appendingPathComponent("legacy.js"),
        atomically: true,
        encoding: .utf8
    )

    let session = try ProjectIndexer(parallelism: 1).index(
        root: root,
        language: .typescript
    )

    #expect(session.analysisProfile.language == .typescript)
    #expect(session.analysisProfile.projectUnitName == root.lastPathComponent)
    #expect(session.stats.fileCount == 2)
    #expect(session.stats.uniqueContentCount == 2)
    #expect(Set(session.contentIndexes.keys.map(\.languageMode.language))
        == [.typescript])
    #expect(Set(session.contentIndexes.keys.compactMap(\.languageMode.variant))
        == Set(["tsx"] as [String?]))
    let files = session.manifest.files.map { session.paths.resolve($0.pathID) }
    #expect(files == ["Welcome.tsx", "greet.ts"])
    #expect(files.allSatisfy {
        LanguageMode.classify(path: $0, language: .typescript) != nil
    })
    #expect(try session.searchSymbols(
        query: "Welcome",
        limit: 10,
        boost: SearchBoost(),
        context: snapshotQueryContext(for: session)
    ).map(\.path).contains("Welcome.tsx"))
}

@Test
func typescriptPersistentCacheExtractsOnceThenVariantOnlyMisses() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightTypeScriptCache-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = """
        export const value = "value"
        export function run() { return value }
        """
    try source.write(to: root.appendingPathComponent("a.ts"), atomically: true, encoding: .utf8)
    try source.write(to: root.appendingPathComponent("b.tsx"), atomically: true, encoding: .utf8)
    try "fn keep() {}\n".write(
        to: root.appendingPathComponent("keep.rs"),
        atomically: true,
        encoding: .utf8
    )
    try "def keep():\n    pass\n".write(
        to: root.appendingPathComponent("keep.py"),
        atomically: true,
        encoding: .utf8
    )

    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    var cache: IndexCache? = try IndexCache(fileURL: cacheURL)
    let writer = ProjectIndexer(parallelism: 1, cache: cache!)
    let cold = try writer.index(root: root, language: .typescript)
    _ = try writer.index(root: root, language: .rust)
    _ = try writer.index(root: root, language: .python)
    writer.flushPersistentWrites()
    cache?.flush()
    cache = nil

    let hot = try ProjectIndexer(
        parallelism: 1,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: root, language: .typescript)
    cache = try IndexCache(fileURL: cacheURL)
    let hotRust = try ProjectIndexer(
        parallelism: 1,
        cache: cache
    ).index(root: root, language: .rust)
    cache?.flush()
    cache = nil
    let hotPython = try ProjectIndexer(
        parallelism: 1,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: root, language: .python)

    #expect(cold.stats.fileCount == 2)
    #expect(cold.stats.uniqueContentCount == 2)
    #expect(cold.stats.extractedCount == 2)
    #expect(hot.stats.uniqueContentCount == 2)
    #expect(hot.stats.reusedCount == 2)
    #expect(hot.stats.extractedCount == 0)
    #expect(hotRust.stats.reusedCount == 1)
    #expect(hotRust.stats.extractedCount == 0)
    #expect(hotPython.stats.reusedCount == 1)
    #expect(hotPython.stats.extractedCount == 0)

    cache = try IndexCache(fileURL: cacheURL)
    let bumped = try ProjectIndexer(
        parallelism: 1,
        cache: cache!,
        extractor: VersionedTypeScriptExtractor(version: TypeScriptExtractor.extractorVersion + 1) // never the real version
    ).index(root: root, language: .typescript)
    cache?.flush()
    cache = nil
    let rustAfterTypeScriptMiss = try ProjectIndexer(
        parallelism: 1,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: root, language: .rust)
    let pythonAfterTypeScriptMiss = try ProjectIndexer(
        parallelism: 1,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: root, language: .python)

    #expect(bumped.stats.reusedCount == 0)
    #expect(bumped.stats.extractedCount == 2)
    #expect(rustAfterTypeScriptMiss.stats.reusedCount == 1)
    #expect(rustAfterTypeScriptMiss.stats.extractedCount == 0)
    #expect(pythonAfterTypeScriptMiss.stats.reusedCount == 1)
    #expect(pythonAfterTypeScriptMiss.stats.extractedCount == 0)
}

@Test
func typescriptVariantOnlyMissExtractsSecondVariantAfterTsCacheHit() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightTypeScriptVariantCache-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let source = """
        export const value = 1
        export function identical() {}
        """
    try source.write(to: root.appendingPathComponent("a.ts"), atomically: true, encoding: .utf8)

    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    var cache: IndexCache? = try IndexCache(fileURL: cacheURL)
    let indexer = ProjectIndexer(parallelism: 1, cache: cache!)
    let first = try indexer.index(root: root, language: .typescript)
    indexer.flushPersistentWrites()
    cache?.flush()
    cache = nil

    try source.write(to: root.appendingPathComponent("b.tsx"), atomically: true, encoding: .utf8)
    let second = try ProjectIndexer(
        parallelism: 1,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: root, language: .typescript)

    #expect(first.stats.fileCount == 1)
    #expect(first.stats.uniqueContentCount == 1)
    #expect(first.stats.extractedCount == 1)
    #expect(second.stats.fileCount == 2)
    #expect(second.stats.uniqueContentCount == 2)
    #expect(second.stats.reusedCount == 1)
    #expect(second.stats.extractedCount == 1)
    #expect(Set(second.contentIndexes.keys.map(\.languageMode.variant))
        == Set([nil, "tsx"] as [String?]))
}

@Test
func typescriptSnapshotExtractsWithoutForeignActiveFiles() throws {
    let snapshot = CountingSnapshot(files: [
        "src/main.ts": Array("export function main() {}\n".utf8),
        "src/component.tsx": Array("export function View() { return null }\n".utf8),
        "legacy.js": Array("function legacy() {}\n".utf8),
        "types.d.ts": Array("export type T = string\n".utf8),
    ])
    let session = try ProjectIndexer(parallelism: 1).indexSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .typescript
    )

    #expect(session.analysisProfile.language == .typescript)
    #expect(session.stats.fileCount == 2)
    #expect(session.stats.uniqueContentCount == 2)
    #expect(session.manifest.files.map { session.paths.resolve($0.pathID) }
        == ["legacy.js", "src/component.tsx", "src/main.ts", "types.d.ts"])
    #expect(Set(session.contentIndexes.keys.map(\.languageMode.variant))
        == Set([nil, "tsx"] as [String?]))
}

@Test
func typescriptCommitAndWorktreeIndexAreContentEquivalent() throws {
    let fixture = try SnapshotGitFixture(typescript: true)
    defer { fixture.remove() }
    let root = fixture.root

    let worktree = try ProjectIndexer(parallelism: 1).indexSnapshot(
        WorktreeSnapshot(repositoryURL: root),
        into: ProjectIndexStore(),
        language: .typescript
    )
    let commit = try ProjectIndexer(parallelism: 1).indexSnapshot(
        CommitSnapshot(repositoryURL: root),
        into: ProjectIndexStore(),
        language: .typescript
    )

    #expect(worktree.analysisProfile.id == commit.analysisProfile.id)
    #expect(worktree.analysisProfile.language == .typescript)
    let worktreeActive = worktree.contentIndexes
    let commitActive = commit.contentIndexes
    #expect(Set(worktreeActive.keys) == Set(commitActive.keys))
    #expect(worktreeActive.count == 2)
    for key in worktreeActive.keys {
        #expect(try encodedIndex(worktreeActive[key]!)
            == encodedIndex(commitActive[key]!))
        #expect(try worktree.sourceBytes(for: key.contentID)
            == commit.sourceBytes(for: key.contentID))
        #expect(CanonicalDump.render(
            worktreeActive[key]!,
            names: worktree.names,
            strings: worktree.strings
        ) == CanonicalDump.render(
            commitActive[key]!,
            names: commit.names,
            strings: commit.strings
        ))
    }
    #expect(Set(worktree.manifest.files.map(\.sourceKind))
        == Set([SourceKind.untracked]))
    #expect(Set(commit.manifest.files.map(\.sourceKind))
        == Set([SourceKind.tracked]))
    #expect(commit.manifest.files.contains {
        commit.paths.resolve($0.pathID) == "tsconfig.json"
            && $0.detectedLanguage == nil
    })
}

@Test
func pythonPersistentCacheExtractsOnceThenOnlyVersionMissesPython() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightPythonCache-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let pythonBytes = Array("""
        class Model:
            def build(self):
                return 1
        """.utf8)
    let rustBytes = Array("fn keep() {}\n".utf8)
    try Data(pythonBytes).write(to: root.appendingPathComponent("models.py"))
    try Data(rustBytes).write(to: root.appendingPathComponent("keep.rs"))

    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    var cache: IndexCache? = try IndexCache(fileURL: cacheURL)
    let writer = ProjectIndexer(parallelism: 1, cache: cache!)
    let coldPython = try writer.index(root: root, language: .python)
    _ = try writer.index(root: root, language: .rust)
    writer.flushPersistentWrites()
    cache?.flush()
    cache = nil

    let hotPython = try ProjectIndexer(
        parallelism: 1,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: root, language: .python)
    cache = try IndexCache(fileURL: cacheURL)
    let hotRust = try ProjectIndexer(
        parallelism: 1,
        cache: cache
    ).index(root: root, language: .rust)
    cache?.flush()
    cache = nil

    #expect(coldPython.stats.uniqueContentCount == 1)
    #expect(coldPython.stats.extractedCount == 1)
    #expect(hotPython.stats.uniqueContentCount == 1)
    #expect(hotPython.stats.reusedCount == 1)
    #expect(hotPython.stats.extractedCount == 0)
    #expect(hotRust.stats.uniqueContentCount == 1)
    #expect(hotRust.stats.extractedCount == 0)
    #expect(hotRust.stats.reusedCount == 1)

    cache = try IndexCache(fileURL: cacheURL)
    let bumped = try ProjectIndexer(
        parallelism: 1,
        cache: cache!,
        extractor: VersionedPythonExtractor(version: PythonExtractor.extractorVersion + 1) // never the real version
    ).index(root: root, language: .python)
    cache?.flush()
    cache = nil
    let rustAfterPythonMiss = try ProjectIndexer(
        parallelism: 1,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: root, language: .rust)
    #expect(bumped.stats.reusedCount == 0)
    #expect(bumped.stats.extractedCount == 1)
    #expect(bumped.stats.uniqueContentCount == 1)
    #expect(rustAfterPythonMiss.stats.reusedCount == 1)
    #expect(rustAfterPythonMiss.stats.extractedCount == 0)
}

@Test
func indexerRejectsExtractorAndResultIdentityMismatches() throws {
    let snapshot = CountingSnapshot()
    let mismatchedExtractor = ProjectIndexer(
        parallelism: 1,
        cache: nil,
        extractor: ContractExtractor(language: .python, returnsForeignKey: false)
    )
    do {
        _ = try mismatchedExtractor.prepareSnapshot(
            snapshot,
            into: ProjectIndexStore(),
            language: .rust
        )
        Issue.record("Rust request accepted a Python extractor")
    } catch let error as CocoaError {
        #expect(error.code == .coderInvalidValue)
    }
    #expect(snapshot.counts.list == 0)
    #expect(snapshot.counts.read == 0)

    let foreignResult = ProjectIndexer(
        parallelism: 1,
        cache: nil,
        extractor: ContractExtractor(language: .rust, returnsForeignKey: true)
    )
    let prepared = try foreignResult.prepareSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .rust
    )
    do {
        _ = try foreignResult.completeSnapshot(prepared)
        Issue.record("Indexer accepted a foreign ContentIndexKey")
    } catch let error as CocoaError {
        #expect(error.code == .coderInvalidValue)
        #expect((error as NSError).localizedFailureReason?
            .contains("different ContentIndexKey") == true)
    }
}

@Test
func independentUnitRootsBecomeUnitsThatEachSeeOnlyTheirOwnSources() throws {
    let snapshot = CountingSnapshot(files: [
        "a/src/main.rs": Array("fn main() {}\n".utf8),
        "b/src/main.rs": Array("fn b() {}\n".utf8),
        "root.rs": Array("fn root() {}\n".utf8),
        "a/Cargo.toml": Array("[package]\nname = \"a\"\n".utf8),
        "b/Cargo.toml": Array("[package]\nname = \"b\"\n".utf8),
    ], configurationPaths: [
        "a/Cargo.toml",
        "b/Cargo.toml",
    ])
    let indexer = ProjectIndexer(parallelism: 1)
    let prepared = try indexer.prepareSnapshots(
        snapshot,
        into: ProjectIndexStore(),
        languages: [.rust]
    )
    #expect(prepared.count == 1)
    let cached = try #require(prepared.first).cachedSessions
    #expect(cached.map { $0.paths.resolve($0.analysisProfile.projectRoot) }
        == [".", "a", "b"])

    let sessions = try indexer.completeSnapshot(prepared[0])
    let roots = sessions.map { $0.paths.resolve($0.analysisProfile.projectRoot) }
    #expect(roots == [".", "a", "b"])
    #expect(Set(sessions.map { ObjectIdentifier($0.store) }).count == 1)
    #expect(sessions.map { $0.stats.extractedCount } == [3, 3, 3])
    #expect(sessions.map { $0.activePathIDs.count } == [1, 1, 1])
    let owner = ["root.rs": ".", "a/src/main.rs": "a", "b/src/main.rs": "b"]
    for (session, root) in zip(sessions, roots) {
        for (path, unit) in owner {
            let pathID = try #require(session.manifest.files.first {
                session.paths.resolve($0.pathID) == path
            }?.pathID)
            #expect((session.content(at: pathID) != nil) == (unit == root),
                    "\(path) in unit \(root)")
        }
    }
}

@Test
func textSearchOnOneUnitReturnsOnlyThatUnitsFiles() async throws {
    let snapshot = CountingSnapshot(files: [
        "a/src/main.rs": Array("fn main() {}\n".utf8),
        "b/src/main.rs": Array("fn b() {}\n".utf8),
        "root.rs": Array("fn root() {}\n".utf8),
        "a/Cargo.toml": Array("[package]\nname = \"a\"\n".utf8),
        "b/Cargo.toml": Array("[package]\nname = \"b\"\n".utf8),
    ], configurationPaths: [
        "a/Cargo.toml",
        "b/Cargo.toml",
    ])
    let indexer = ProjectIndexer(parallelism: 1)
    let prepared = try indexer.prepareSnapshots(
        snapshot,
        into: ProjectIndexStore(),
        languages: [.rust]
    )
    let expected = [".": ["root.rs"], "a": ["a/src/main.rs"], "b": ["b/src/main.rs"]]
    for session in try indexer.completeSnapshot(prepared[0]) {
        let root = session.paths.resolve(session.analysisProfile.projectRoot)
        var paths: [String] = []
        for try await batch in try session.search(
            ContentSearchQuery(pattern: "fn"),
            context: snapshotQueryContext(for: session)
        ) {
            paths += batch.matchesByPath.keys.map { session.paths.resolve($0) }
        }
        #expect(paths.sorted() == expected[root], "unit \(root)")
    }
}

@Test
func projectSymbolsListEachFileOnceWithItsModulePath() throws {
    let same = Array("pub fn same() {}\n".utf8)
    let snapshot = CountingSnapshot(files: [
        "app/Cargo.toml": Array("[package]\nname = \"app\"\n".utf8),
        "app/src/main.rs": Array("mod net;\nmod util;\nmod inline { pub fn deep() {} }\nfn main() {}\n".utf8),
        "app/src/net/mod.rs": Array("pub mod tcp;\n".utf8),
        "app/src/net/tcp.rs": Array("pub struct Conn;\n".utf8),
        "app/src/util.rs": same,
        "app/src/copy.rs": same,
        "app/src/bin/tool.rs": Array("fn main() {}\n".utf8),
        "app/examples/demo.rs": Array("fn demo() {}\n".utf8),
        "lib/Cargo.toml": Array("[package]\nname = \"lib\"\n".utf8),
        "lib/src/lib.rs": Array("pub trait Engine {}\n".utf8),
    ], configurationPaths: ["app/Cargo.toml", "lib/Cargo.toml"])
    let indexer = ProjectIndexer(parallelism: 1)
    let prepared = try indexer.prepareSnapshots(snapshot, into: ProjectIndexStore(), languages: [.rust])
    let listings = try indexer.completeSnapshot(prepared[0]).map {
        try $0.projectSymbols(context: snapshotQueryContext(for: $0))
    }
    #expect(listings.map(\.unitRoot) == ["app", "lib"])

    // Every source file sits in exactly one unit, duplicates included.
    let paths = listings.flatMap { $0.files.map(\.path) }
    #expect(paths.sorted() == [
        "app/examples/demo.rs", "app/src/bin/tool.rs", "app/src/copy.rs", "app/src/main.rs",
        "app/src/net/mod.rs", "app/src/net/tcp.rs", "app/src/util.rs", "lib/src/lib.rs",
    ])
    let app = listings[0]
    func file(_ path: String) -> ProjectSymbolListing.File? { app.files.first { $0.path == path } }
    #expect(file("app/src/main.rs")?.modulePath == [])
    #expect(file("app/src/net/mod.rs")?.modulePath == ["net"])
    #expect(file("app/src/net/tcp.rs")?.modulePath == ["net", "tcp"])
    #expect(file("app/src/util.rs")?.modulePath == ["util"])
    #expect(file("app/src/bin/tool.rs")?.crateRoot == "app/src/bin/tool.rs")
    #expect(file("app/src/net/tcp.rs")?.crateRoot == "app/src/main.rs")
    // Unmounted files have no module path; the panel lists them apart.
    #expect(file("app/examples/demo.rs")?.modulePath == nil)
    #expect(file("app/src/copy.rs")?.modulePath == nil)
    #expect(file("app/src/copy.rs")?.crateRoot == nil)

    // Identical bytes share one content index but list one row per file.
    let sameRows = app.symbols.filter { $0.name == "same" }
    #expect(sameRows.map { app.files[$0.fileIndex].path }.sorted() == ["app/src/copy.rs", "app/src/util.rs"])
    #expect(Set(sameRows.map(\.occurrence)).count == 2)

    // An inline `mod` reaches its items through the parent facet.
    let deep = try #require(app.symbols.first { $0.name == "deep" })
    let parent = try #require(app.symbols.first {
        $0.fileIndex == deep.fileIndex && $0.facetIndex == deep.parentFacetIndex
    })
    #expect(parent.kind == .rustMod && parent.name == "inline")
    #expect(deep.visibility == .public && parent.visibility == .private)

    // Counts agree with the content indexes the dump renders.
    for (session, listing) in zip(try indexer.completeSnapshot(prepared[0]), listings) {
        let expected = session.manifest.files.reduce(0) { total, file in
            total + (session.content(at: file.pathID)?.1.symbols.count ?? 0)
        }
        #expect(listing.symbols.count == expected)
    }
}

@Test
func nestedMarkerInsidePartitionBelongsToTheDeepestUnit() throws {
    let snapshot = CountingSnapshot(files: [
        "a/src/x.rs": Array("fn x() {}\n".utf8),
        "a/sub/src/y.rs": Array("fn y() {}\n".utf8),
        "b/src/z.rs": Array("fn z() {}\n".utf8),
        "a/Cargo.toml": Array("[package]\nname = \"a\"\n".utf8),
        "a/sub/Cargo.toml": Array("[package]\nname = \"sub\"\n".utf8),
        "b/Cargo.toml": Array("[package]\nname = \"b\"\n".utf8),
    ], configurationPaths: [
        "a/Cargo.toml",
        "a/sub/Cargo.toml",
        "b/Cargo.toml",
    ])
    let indexer = ProjectIndexer(parallelism: 1)
    let prepared = try indexer.prepareSnapshots(
        snapshot,
        into: ProjectIndexStore(),
        languages: [.rust]
    )
    let sessions = try indexer.completeSnapshot(prepared[0])
    #expect(sessions.map { $0.paths.resolve($0.analysisProfile.projectRoot) }
        == ["a", "a/sub", "b"])
    let a = try #require(sessions.first)
    let y = try #require(a.manifest.files.first {
        a.paths.resolve($0.pathID) == "a/sub/src/y.rs"
    }?.pathID)
    #expect(a.content(at: y) == nil)
    #expect(!a.activePathIDs.contains(y))
    #expect(sessions.dropFirst().first?.content(at: y) != nil)
}

@Test
func markerCoveringEverySourceStillYieldsOneUnit() throws {
    let snapshot = CountingSnapshot(files: [
        "crates/x/src/lib.rs": Array("pub fn x() {}\n".utf8),
        "crates/y/src/lib.rs": Array("pub fn y() {}\n".utf8),
        "Cargo.toml": Array("[workspace]\nmembers = [\"crates/x\", \"crates/y\"]\n".utf8),
        "crates/x/Cargo.toml": Array("[package]\nname = \"x\"\n".utf8),
        "crates/y/Cargo.toml": Array("[package]\nname = \"y\"\n".utf8),
    ], configurationPaths: [
        "Cargo.toml",
        "crates/x/Cargo.toml",
        "crates/y/Cargo.toml",
    ])
    let prepared = try ProjectIndexer(parallelism: 1).prepareSnapshots(
        snapshot,
        into: ProjectIndexStore(),
        languages: [.rust]
    )
    let sessions = try #require(prepared.first).cachedSessions
    #expect(sessions.map { $0.paths.resolve($0.analysisProfile.projectRoot) } == ["."])
    #expect(sessions.first?.activePathIDs.count == 2)
}

@Test
func collidingUnitIdentitiesFallBackToOneRootUnit() throws {
    let pyproject = Array("[project]\nname = \"core\"\n".utf8)
    let snapshot = CountingSnapshot(files: [
        "a/core/m.py": Array("def m():\n    pass\n".utf8),
        "b/core/n.py": Array("def n():\n    pass\n".utf8),
        "a/core/pyproject.toml": pyproject,
        "b/core/pyproject.toml": pyproject,
    ], configurationPaths: [
        "a/core/pyproject.toml",
        "b/core/pyproject.toml",
    ])
    let prepared = try ProjectIndexer(parallelism: 1).prepareSnapshots(
        snapshot,
        into: ProjectIndexStore(),
        languages: [.python]
    )
    let sessions = try #require(prepared.first).cachedSessions
    #expect(sessions.count == 1)
    #expect(sessions.map { $0.paths.resolve($0.analysisProfile.projectRoot) } == ["."])
    #expect(sessions.first?.activePathIDs.count == 2)
}

@Test
func languageWithoutSourcesInThisSnapshotStillGetsOneEmptyRootUnit() throws {
    let snapshot = CountingSnapshot(files: [
        "src/lib.rs": Array("pub fn rs() {}\n".utf8),
    ])
    let prepared = try ProjectIndexer(parallelism: 1).prepareSnapshots(
        snapshot,
        into: ProjectIndexStore(),
        languages: [.rust, .typescript]
    )
    #expect(prepared.count == 2)
    let typescript = try #require(prepared.last).cachedSessions
    #expect(typescript.count == 1)
    #expect(typescript.first?.analysisProfile.language == .typescript)
    #expect(typescript.first.map { $0.paths.resolve($0.analysisProfile.projectRoot) } == ".")
    #expect(typescript.first?.activePathIDs.isEmpty == true)
}

@Test
func mixedPrepareReadsEachFileOnceSharesOneStoreAndKeepsLanguageAndTsVariantIdentity() throws {
    let snapshot = CountingSnapshot(files: [
        "src/lib.rs": Array("pub fn rs() {}\n".utf8),
        "src/app.py": Array("def py():\n    pass\n".utf8),
        "src/a.ts": Array("export function ts() {}\n".utf8),
        "src/a.tsx": Array("export const tsx = view\n".utf8),
        "Cargo.toml": Array("[package]\nname = \"x\"\n".utf8),
        "pyproject.toml": Array("[project]\nname = \"x\"\n".utf8),
        "tsconfig.json": Array("{}".utf8),
    ], configurationPaths: ["Cargo.toml", "pyproject.toml", "tsconfig.json"])
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    var cache: IndexCache? = try IndexCache(fileURL: cacheURL)
    let coldStore = ProjectIndexStore()
    let coldIndexer = ProjectIndexer(parallelism: 1, cache: cache)
    let cold = try coldIndexer.prepareSnapshots(
        snapshot, into: coldStore, languages: [.rust, .python, .typescript]
    )
    let (coldRust, coldPython, coldTS) = (cold[0], cold[1], cold[2])
    for file in snapshot.listFiles() {
        #expect(snapshot.reads(of: file.path) == 1, "\(file.path) is read once for all languages")
    }
    let coldCached = [coldRust, coldPython, coldTS].map(\.cachedSessions[0])
    #expect(coldCached.map { $0.analysisProfile.language }
        == [.rust, .python, .typescript])
    #expect(Set(coldCached.map { $0.snapshotID }).count == 1)
    #expect(Set(coldCached.map { ObjectIdentifier($0.store) }).count == 1)

    var coldFull: [EngineSession] = []
    for prepared in [coldRust, coldPython, coldTS] {
        coldFull.append(try coldIndexer.completeSnapshot(prepared)[0])
    }
    #expect(coldFull.map { $0.stats.extractedCount } == [1, 1, 2])
    #expect(coldFull.map { $0.stats.reusedCount } == [0, 0, 0])
    #expect(Set(coldFull[2].contentIndexes.keys.map(\.languageMode.variant))
        == Set([nil, "tsx"] as [String?]))
    coldIndexer.flushPersistentWrites()
    cache?.flush()
    cache = nil

    let hotCache: IndexCache? = try IndexCache(fileURL: cacheURL)
    let hotStore = ProjectIndexStore()
    let hotIndexer = ProjectIndexer(parallelism: 1, cache: hotCache)
    let hot = try hotIndexer.prepareSnapshots(
        snapshot, into: hotStore, languages: [.rust, .python, .typescript]
    )
    let (hotRust, hotPython, hotTS) = (hot[0], hot[1], hot[2])
    #expect([hotRust, hotPython, hotTS].map(\.pendingExtractionCount) == [0, 0, 0])
    let hotCached = [hotRust, hotPython, hotTS].map(\.cachedSessions[0])
    #expect(Set(hotCached.map { ObjectIdentifier($0.store) }).count == 1)
    #expect(Set(hotCached.map { $0.analysisProfile.id }).count == 3)

    var hotFull: [EngineSession] = []
    for hot in [hotRust, hotPython, hotTS] {
        hotFull.append(try hotIndexer.completeSnapshot(hot)[0])
    }
    #expect(hotFull.map { $0.stats.reusedCount } == [1, 1, 2])
    #expect(hotFull.map { $0.stats.extractedCount } == [0, 0, 0])
    hotIndexer.flushPersistentWrites()
}

@Test
func singleLanguageEntryDiscoversTheUnitRootThatCoversEverySource() throws {
    let snapshot = CountingSnapshot(files: [
        "nested/src/inside.rs": Array("fn inside() {}\n".utf8),
        "nested/Cargo.toml": Array("[package]\nname = \"nested\"\n".utf8),
    ], configurationPaths: [
        "nested/Cargo.toml",
    ])

    let session = try ProjectIndexer(parallelism: 1).indexSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .rust
    )
    #expect(session.paths.resolve(session.analysisProfile.projectRoot) == "nested")
}

@Test
func nestedPythonActiveViewTrimsUnitRootBeforeModuleIdentity() throws {
    let files: [String: [UInt8]] = [
        "tools/py/src/pkg/__init__.py": Array("\n".utf8),
        "tools/py/src/pkg/a.py": Array("def f():\n    return 1\n".utf8),
        "tools/py/src/main.py": Array("from pkg.a import f\nf()\n".utf8),
        "tools/py/pyproject.toml": Array("[project]\nname = \"tools-py\"\n".utf8),
    ]
    let snapshot = CountingSnapshot(files: files, configurationPaths: [
        "tools/py/pyproject.toml",
    ])
    let prepared = try ProjectIndexer(parallelism: 1).prepareSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .python
    )
    let session = try ProjectIndexer().completeSnapshot(prepared)[0]

    #expect(session.paths.resolve(session.analysisProfile.projectRoot)
        == "tools/py")
    #expect(session.manifest.files.map { session.paths.resolve($0.pathID) }
        == [
            "tools/py/src/main.py",
            "tools/py/src/pkg/__init__.py",
            "tools/py/src/pkg/a.py",
        ])
    let mainPath = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "tools/py/src/main.py"
    }?.pathID)
    let callOffset = try #require(utf8Offset(
        of: "f()",
        in: "from pkg.a import f\nf()\n"
    ))
    let resolved = try session.resolve(
        file: mainPath,
        offset: callOffset,
        context: snapshotQueryContext(for: session)
    )
    let top = try #require(resolved.first)
    #expect(session.paths.resolve(top.target.pathID) == "tools/py/src/pkg/a.py")
    #expect(top.certainty == .strong)
    #expect(top.evidence.contains {
        if case .uniqueImport = $0 { return true }
        return false
    })
}

@Test
func nestedRustCrateAndSuperStayInsideUnitRoot() throws {
    let libSource = "pub mod child;\npub fn root() {}\n"
    let childSource = "use super::root;\nfn call() { root(); }\n"
    let snapshot = CountingSnapshot(files: [
        "crates/x/src/lib.rs": Array(libSource.utf8),
        "crates/x/src/child.rs": Array(childSource.utf8),
        "crates/x/Cargo.toml": Array("[package]\nname = \"x\"\n".utf8),
    ], configurationPaths: [
        "crates/x/Cargo.toml",
    ])
    let prepared = try ProjectIndexer(parallelism: 1).prepareSnapshot(
        snapshot,
        into: ProjectIndexStore(),
        language: .rust
    )
    let session = try ProjectIndexer().completeSnapshot(prepared)[0]

    #expect(session.paths.resolve(session.analysisProfile.projectRoot)
        == "crates/x")
    let child = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "crates/x/src/child.rs"
    }?.pathID)
    let offset = try #require(utf8Offset(of: "root()", in: childSource))
    let resolved = try session.resolve(
        file: child,
        offset: offset,
        context: snapshotQueryContext(for: session)
    )
    let top = try #require(resolved.first)
    #expect(session.paths.resolve(top.target.pathID) == "crates/x/src/lib.rs")
    #expect(top.certainty == .strong)
    #expect(top.evidence.contains {
        if case .uniqueImport = $0 { return true }
        return false
    })
}

@Test
func activeViewKeepsUnionManifestButExcludesPathsOutsideManualUnitRoot() throws {
    let appSource = """
        import { b } from './b'
        import { outside } from '../../../outside'
        b()
        outside()
        """
    let files: [String: [UInt8]] = [
        "tools/ts/src/app.ts": Array(appSource.utf8),
        "tools/ts/src/b.ts": Array("export function b() {}\n".utf8),
        "outside.ts": Array("export const outside = 1\n".utf8),
        "tools/ts/tsconfig.json": Array("{}".utf8),
    ]
    let snapshot = CountingSnapshot(files: files, configurationPaths: [
        "tools/ts/tsconfig.json",
    ])
    let store = ProjectIndexStore()
    let base = try ProjectIndexer(parallelism: 1).indexSnapshot(
        snapshot,
        into: store,
        language: .typescript
    )
    let nestedRoot = store.paths.intern("tools/ts")
    let nestedProfile = AnalysisProfile(
        language: .typescript,
        projectRoot: nestedRoot,
        projectUnitName: "tsconfig.json",
        configFingerprint: base.analysisProfile.configFingerprint,
        environmentFingerprint: base.analysisProfile.environmentFingerprint,
        featureSelection: .defaultFeatures,
        featureNames: [],
        edition: nil,
        trustMode: .safe
    )
    let view = try SnapshotView(
        store: store,
        manifest: base.manifest,
        stats: base.stats,
        analysisProfile: nestedProfile,
        extractor: base.extractor
    )
    let session = EngineSession(store: store, snapshotView: view)

    #expect(session.manifest.files.map { session.paths.resolve($0.pathID) }
        == ["outside.ts", "tools/ts/src/app.ts", "tools/ts/src/b.ts"])
    let outside = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "outside.ts"
    }?.pathID)
    #expect(session.content(at: outside) == nil)
    #expect(try session.definitions(
        of: "outside",
        context: snapshotQueryContext(for: session)
    ).isEmpty)
    let app = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "tools/ts/src/app.ts"
    }?.pathID)
    #expect(session.content(at: app) != nil)
    #expect(session.content(at: outside) == nil)
    let appIndex = try #require(session.content(at: app)?.1)
    let specs = appIndex.imports.map {
        session.strings.resolve($0.moduleSpecifier)
    }
    #expect(Set(specs) == Set(["./b", "../../../outside"]))
    for importBinding in appIndex.imports {
        let specifier = session.strings.resolve(importBinding.moduleSpecifier)
        let target = session.moduleMap.targetFile(
            for: importBinding,
            from: app,
            names: session.names,
            strings: session.strings
        )
        #expect(target.map { session.paths.resolve($0) }
            == (specifier == "./b" ? "tools/ts/src/b.ts" : nil))
    }
    #expect(session.contentIndexes.count == 2)
}

@Test
func snapshotIndexingIsDeterministicForTheSameSequence() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }

    let newer = try CommitSnapshot(repositoryURL: fixture.root)
    let older = try CommitSnapshot(repositoryURL: fixture.root, revision: "HEAD~1")

    func runSequence() throws -> String {
        let indexer = ProjectIndexer(parallelism: 4)
        let store = ProjectIndexStore()
        let first = try indexer.indexSnapshot(newer, into: store)
        let second = try indexer.indexSnapshot(older, into: store)
        return try [first, second].map(snapshotQueryDump).joined(separator: "\n---\n")
    }

    #expect(try runSequence() == runSequence())
}

@Test
func repositoryAdjacentCommitReuseExceedsEightyPercent() throws {
    let indexer = ProjectIndexer()
    let store = ProjectIndexStore()
    let head = try countingCopyOf(
        CommitSnapshot(repositoryURL: snapshotIndexerRepositoryRoot)
    )
    _ = try indexer.indexSnapshot(head, into: store)

    let startedAt = Date()
    let previous = try countingCopyOf(
        CommitSnapshot(
            repositoryURL: snapshotIndexerRepositoryRoot,
            revision: "HEAD~1"
        )
    )
    let session = try indexer.indexSnapshot(previous, into: store)
    let elapsed = Date().timeIntervalSince(startedAt) * 1_000
    let total = session.stats.reusedCount + session.stats.extractedCount
    let hitRate = total == 0 ? 0 : Double(session.stats.reusedCount) / Double(total)

    print(String(
        format: "S3 HEAD->HEAD~1 totalFiles=%d reusedCount=%d extractedCount=%d hitRate=%.1f%% switchMS=%.3f",
        total,
        session.stats.reusedCount,
        session.stats.extractedCount,
        hitRate * 100,
        elapsed
    ))
    #expect(hitRate > 0.8)
}

@Test
func snapshotIndexerCountsLFSPointerAndExcludesSymlinkFromRustSources() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }
    let pointer = Array("""
        version https://git-lfs.github.com/spec/v1
        oid sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
        size 123456

        """.utf8)
    try fixture.commitLFSPointer(pointer)

    let session = try ProjectIndexer().indexSnapshot(
        CommitSnapshot(repositoryURL: fixture.root),
        into: ProjectIndexStore()
    )
    let file = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "src/large.rs"
    })

    let link = try #require(session.manifest.files.first { $0.fileMode == .symlink })
    #expect(link.detectedLanguage == nil)
    #expect(!session.activePathIDs.contains(link.pathID))
    #expect(session.content(at: link.pathID) == nil)
    #expect(file.fileMode == .lfsPointer)
    #expect(file.detectedLanguage == .rust)
    #expect(session.stats.fileCount == 3)
    #expect(session.stats.extractedCount == 2)
    #expect(try session.sourceBytes(for: file.contentID) == pointer)
    #expect(!session.contentIndexes.keys.contains { $0.contentID == file.contentID })
}

@Test
func persistentDraftRoundTripMatchesDirectExtractionFieldForField() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }

    let direct = try ProjectIndexer(parallelism: 1).index(root: fixture.root)
    let cache = try IndexCache(fileURL: cacheURL)
    let writer = ProjectIndexer(
        parallelism: 2,
        cache: cache
    )
    let first = try writer.index(root: fixture.root)
    writer.flushPersistentWrites()
    let storedKey = try #require(first.contentIndexes.keys.first)
    let reloaded = try ProjectIndexer(
        parallelism: 2,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: fixture.root)

    #expect(first.stats.extractedCount == 2)
    // Draft format 7 is the binary row.
    #expect(cache.payload(for: cacheKey(for: storedKey))?
        .starts(with: Data([0x43, 0x49, 0x44, 0x42, 0x07])) == true)
    #expect(reloaded.stats.extractedCount == 0)
    #expect(reloaded.stats.reusedCount == 2)
    try expectEquivalentContent(direct, reloaded)
}

@Test
func persistentCacheRemapsAndPersistsCallNamesAcrossFiles() throws {
    let fixture = snapshotIndexerRepositoryRoot.appendingPathComponent(
        "Tests/RustExtractorTests/Fixtures/receiver_type",
        isDirectory: true
    )
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }

    let cache = try IndexCache(fileURL: cacheURL)
    let writer = ProjectIndexer(parallelism: 2, cache: cache)
    let first = try writer.index(root: fixture)
    writer.flushPersistentWrites()
    let reloaded = try ProjectIndexer(
        parallelism: 2,
        cache: try IndexCache(fileURL: cacheURL)
    ).index(root: fixture)

    #expect(first.stats.extractedCount == 2)
    #expect(reloaded.stats.extractedCount == 0)
    #expect(reloaded.stats.reusedCount == 2)
    try expectEquivalentContent(first, reloaded)

    let mainPath = try #require(reloaded.manifest.files.first {
        reloaded.paths.resolve($0.pathID) == "main.rs"
    }?.pathID)
    let mainIndex = try #require(reloaded.content(at: mainPath)?.1)
    let source = try #require(reloaded.sourceBytes(at: mainPath))
    let call = try #require(mainIndex.calls.first {
        reloaded.names.resolve($0.nameID) == "foo"
    })
    #expect(String(decoding: source[
        Int(call.nameRange.lowerBound)..<Int(call.nameRange.upperBound)
    ], as: UTF8.self) == "foo")
    #expect(String(decoding: source[
        Int(call.range.lowerBound)..<Int(call.range.upperBound)
    ], as: UTF8.self) == "receiver.foo()")

    let receiver = try #require(mainIndex.bindings.first {
        reloaded.names.resolve($0.localNameID) == "receiver"
            && $0.kind == .param
    })
    let targetHint = try #require(receiver.targetHint)
    #expect(reloaded.names.resolve(targetHint.nameID) == "T")
    #expect(targetHint.hintKind == .unqualified)

    let callOffset = try #require(mainIndex.lineTable.byteOffset(line: 5, column: 14))
    let candidate = try #require(try reloaded.resolve(
        file: mainPath,
        offset: callOffset,
        context: snapshotQueryContext(for: reloaded)
    ).first)
    #expect(candidate.certainty == .strong)
    #expect(reloaded.paths.resolve(candidate.target.pathID) == "a.rs")
    #expect(candidate.evidence.contains {
        if case let .receiverType(nameID) = $0 {
            return reloaded.names.resolve(nameID) == "T"
        }
        return false
    })
}

@Test
func corruptPersistentPayloadSilentlyFallsBackToExtraction() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let cache = try IndexCache(fileURL: cacheURL)
    let indexer = ProjectIndexer(parallelism: 1, cache: cache)
    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)
    let direct = try ProjectIndexer(parallelism: 1).indexSnapshot(
        snapshot,
        into: ProjectIndexStore()
    )
    _ = try indexer.indexSnapshot(snapshot, into: ProjectIndexStore())
    indexer.flushPersistentWrites()
    let firstRustContentID = try #require(direct.manifest.files.first {
        $0.detectedLanguage == .rust
    }?.contentID)
    let poisonedKey = try #require(direct.contentIndexes.keys.first {
        $0.contentID == firstRustContentID
    })
    cache.storeSynchronously([
        (cacheKey(for: poisonedKey), Data("not a draft".utf8), 1),
    ])

    let prepared = try indexer.prepareSnapshot(snapshot, into: ProjectIndexStore())
    #expect(prepared.pendingExtractionCount == 1)
    #expect(prepared.cachedSessions[0].stats.reusedCount == 0)
    let recovered = try indexer.completeSnapshot(prepared)[0]
    #expect(recovered.stats.extractedCount == 1)
    #expect(recovered.stats.reusedCount == 1)
    try expectEquivalentContent(direct, recovered)
}

@Test
func schemaMismatchRebuildsTheWholeDatabase() throws {
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    var cache: IndexCache? = try IndexCache(fileURL: cacheURL, schemaVersionOverride: 1)
    cache?.storeSynchronously([("old", Data([1, 2, 3]), 1)])
    #expect(cache?.payload(for: "old") == Data([1, 2, 3]))
    // payload(...) schedules an async LRU touch that retains the cache, so simply
    // dropping the reference would not close the old SQLite connection yet. Drain
    // the queue, then release, so the connection (and its -wal/-shm) is fully
    // closed before we reopen the same file. This models an app upgrade — a new
    // process opening the DB. Reopening while that connection is still live races
    // the rebuild's file removal against it and can surface SQLITE_IOERR under load.
    cache?.flush()
    cache = nil

    let bumped = try IndexCache(fileURL: cacheURL)
    #expect(bumped.payload(for: "old") == nil)
    #expect(bumped.metadata == IndexCache.Metadata(schemaVersion: 4))
}

@Test
func schemaTwoDatabaseIsClearedOnOpenAndRebuiltFromExtraction() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)
    let direct = try ProjectIndexer(parallelism: 1).indexSnapshot(snapshot, into: ProjectIndexStore())
    let contentCount = direct.contentIndexes.count

    // The database an upgrading user has: schema 2, JSON rows of codec
    // format 5 under today's keys.
    var old: IndexCache? = try IndexCache(fileURL: cacheURL, schemaVersionOverride: 2)
    old?.storeSynchronously(try direct.contentIndexes.values.map { index in
        (cacheKey(for: index.key), try formatFiveRow(index, names: direct.names.values, strings: direct.strings.values), 1)
    })
    old?.flush()
    old = nil
    #expect(try cacheDatabaseRows(cacheURL) == CacheDatabaseRows(schemaVersions: [2], contentCount: contentCount))

    let cache = try IndexCache(fileURL: cacheURL)
    #expect(try cacheDatabaseRows(cacheURL) == CacheDatabaseRows(schemaVersions: [4], contentCount: 0))
    let indexer = ProjectIndexer(parallelism: 1, cache: cache)
    let rebuilt = try indexer.indexSnapshot(snapshot, into: ProjectIndexStore())
    indexer.flushPersistentWrites()
    #expect(rebuilt.stats.reusedCount == 0)
    #expect(rebuilt.stats.extractedCount == contentCount)
    try expectEquivalentContent(direct, rebuilt)
    #expect(try cacheDatabaseRows(cacheURL) == CacheDatabaseRows(schemaVersions: [4], contentCount: contentCount))
}

@Test
func draftsReadBackThroughAFreshCacheEqualAnUncachedIndexInEveryLanguage() throws {
    func fixture(_ path: String) throws -> [UInt8] {
        try [UInt8](Data(contentsOf: snapshotIndexerRepositoryRoot.appendingPathComponent(path)))
    }
    let snapshot = CountingSnapshot(files: [
        "src/workload.rs": try fixture("fixtures/readonly/workload.rs"),
        "src/type_hop.rs": try fixture("goldset/fixtures/type-hop/main.rs"),
        "src/workload.py": try fixture("fixtures/readonly/workload.py"),
        "src/lib.py": try fixture("goldset/fixtures/type-hop-py/lib.py"),
        "src/workload.ts": try fixture("fixtures/readonly/workload.ts"),
        "src/index.ts": try fixture("goldset/fixtures/type-hop-ts/index.ts"),
        "src/workload.tsx": try fixture("fixtures/readonly/workload.tsx"),
        "Cargo.toml": Array("[package]\nname = \"x\"\n".utf8),
        "pyproject.toml": Array("[project]\nname = \"x\"\n".utf8),
        "tsconfig.json": Array("{}".utf8),
    ], configurationPaths: ["Cargo.toml", "pyproject.toml", "tsconfig.json"])
    let languages: [LanguageID] = [.rust, .python, .typescript]
    func index(_ indexer: ProjectIndexer) throws -> (pending: [Int], sessions: [EngineSession]) {
        let prepared = try indexer.prepareSnapshots(snapshot, into: ProjectIndexStore(), languages: languages)
        return (prepared.map(\.pendingExtractionCount), try prepared.map { try indexer.completeSnapshot($0)[0] })
    }
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }

    let direct = try index(ProjectIndexer(parallelism: 1)).sessions
    let writer = ProjectIndexer(parallelism: 1, cache: try IndexCache(fileURL: cacheURL))
    let cold = try index(writer).sessions
    writer.flushPersistentWrites()
    #expect(cold.map(\.stats.extractedCount) == [2, 2, 3])

    let hot = try index(ProjectIndexer(parallelism: 1, cache: try IndexCache(fileURL: cacheURL)))
    #expect(hot.pending == [0, 0, 0])
    #expect(hot.sessions.map(\.stats.reusedCount) == [2, 2, 3])
    #expect(hot.sessions.map(\.stats.extractedCount) == [0, 0, 0])
    for (uncached, cached) in zip(direct, hot.sessions) {
        try expectEquivalentContent(uncached, cached)
    }
}

@Test
func damagedCachedRowIsDroppedThenExtractedAgain() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let cache = try IndexCache(fileURL: cacheURL)
    let indexer = ProjectIndexer(parallelism: 1, cache: cache)
    let snapshot = try WorktreeSnapshot(repositoryURL: fixture.root)
    let direct = try ProjectIndexer(parallelism: 1).indexSnapshot(snapshot, into: ProjectIndexStore())
    _ = try indexer.indexSnapshot(snapshot, into: ProjectIndexStore())
    indexer.flushPersistentWrites()
    let key = cacheKey(for: try #require(direct.contentIndexes.keys.first))
    var damaged = try #require(cache.payload(for: key))
    damaged[damaged.count / 2] ^= 0x40
    cache.storeSynchronously([(key, damaged, 1)])

    let prepared = try indexer.prepareSnapshot(snapshot, into: ProjectIndexStore())
    #expect(prepared.pendingExtractionCount == 1)
    cache.flush()
    #expect(cache.payload(for: key) == nil, "the damaged row is dropped, not decoded again")
    let recovered = try indexer.completeSnapshot(prepared)[0]
    indexer.flushPersistentWrites()
    #expect(recovered.stats.extractedCount == 1)
    try expectEquivalentContent(direct, recovered)

    let hot = try ProjectIndexer(parallelism: 1, cache: try IndexCache(fileURL: cacheURL))
        .indexSnapshot(snapshot, into: ProjectIndexStore())
    #expect(hot.stats.extractedCount == 0)
    #expect(hot.stats.reusedCount == direct.contentIndexes.count)
    try expectEquivalentContent(direct, hot)
}

private struct CacheDatabaseRows: Equatable {
    let schemaVersions: [Int64]
    let contentCount: Int
}

/// Reads the cache database directly, past `IndexCache`.
private func cacheDatabaseRows(_ url: URL) throws -> CacheDatabaseRows {
    var database: OpaquePointer?
    guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
        throw CocoaError(.fileReadUnknown)
    }
    defer { sqlite3_close_v2(database) }
    func column(_ sql: String) throws -> [Int64] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_finalize(statement) }
        var values: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            values.append(sqlite3_column_int64(statement, 0))
        }
        return values
    }
    return CacheDatabaseRows(
        schemaVersions: try column("SELECT schemaVersion FROM meta"),
        contentCount: Int(try column("SELECT count(*) FROM contents").first ?? -1)
    )
}

/// A row as codec format 5 wrote it: `CIDX` 5, then LZFSE-compressed JSON.
private func formatFiveRow(_ index: ContentIndex, names: [String], strings: [String]) throws -> Data {
    struct Payload: Encodable {
        let formatVersion: UInt32
        let index: ContentIndex
        let names: [String]
        let strings: [String]
        let containsErrorNodes: Bool
    }
    let json = try JSONEncoder().encode(Payload(
        formatVersion: 5, index: index, names: names, strings: strings, containsErrorNodes: false
    ))
    return Data([0x43, 0x49, 0x44, 0x58, 0x05]) + (try (json as NSData).compressed(using: .lzfse) as Data)
}

@Test
func extractorVersionsCoexistInSchemaTwoCache() throws {
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let contentID = ContentID(algorithm: 1, bytes: [0x01])
    func key(extractorVersion: UInt32) -> String {
        cacheKey(for: ContentIndexKey(
            contentID: contentID,
            languageMode: LanguageMode(language: .rust),
            grammarVersion: 1,
            extractorVersion: extractorVersion
        ))
    }

    var cache: IndexCache? = try IndexCache(fileURL: cacheURL)
    // Recent rows: only ones unread for a week yield to another version.
    let now = Int64(Date().timeIntervalSince1970)
    cache?.storeSynchronously([
        (key(extractorVersion: 40), Data([40]), now),
        (key(extractorVersion: 41), Data([41]), now),
    ])
    cache?.flush()
    cache = nil

    let reopened = try IndexCache(fileURL: cacheURL)
    #expect(reopened.payload(for: key(extractorVersion: 40)) == Data([40]))
    #expect(reopened.payload(for: key(extractorVersion: 41)) == Data([41]))
}

@Test
func writeLockHeldByAnotherProcessKeepsTheCache() throws {
    // Another window or the CLI holding the write lock surfaces SQLITE_BUSY;
    // that once deleted the whole shared cache.
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let cache = try IndexCache(fileURL: cacheURL)
    cache.storeSynchronously([("kept", Data([1]), 1)])

    var other: OpaquePointer?
    #expect(sqlite3_open_v2(cacheURL.path, &other, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
    #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    cache.storeSynchronously([("blocked", Data([2]), 2)])
    sqlite3_exec(other, "ROLLBACK", nil, nil, nil)
    sqlite3_close_v2(other)

    #expect(cache.payload(for: "kept") == Data([1]))
    #expect(cache.payload(for: "blocked") == nil)
}

@Test
func testRunnersNeverResolveTheUsersIndexCache() {
    // Test targets without their own cache root once filled Application Support.
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let cacheURL = IndexCache.fileURL(for: FileManager.default.temporaryDirectory)
    #expect(!cacheURL.path.hasPrefix(support.path))
}

@Test
func persistentCacheEvictsLeastRecentlyUsedPayloads() throws {
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let cache = try IndexCache(fileURL: cacheURL, quotaBytes: 8)
    cache.storeSynchronously([
        ("a", Data(repeating: 1, count: 4), 1),
        ("b", Data(repeating: 2, count: 4), 2),
    ])
    #expect(cache.payload(for: "a") != nil)
    cache.storeSynchronously([("c", Data(repeating: 3, count: 4), 3)])

    #expect(cache.payload(for: "a") != nil)
    #expect(cache.payload(for: "b") == nil)
    #expect(cache.payload(for: "c") != nil)
}

@Test
func writingDropsOtherExtractorVersionsUnreadForAWeekAndShrinksTheFile() throws {
    // codex: 105 MB of extractor-13 rows stayed beside every later write.
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let key = versionedCacheKey
    let now = Int64(Date().timeIntervalSince1970)
    let cache = try IndexCache(fileURL: cacheURL)
    cache.storeSynchronously(
        (0..<32).map { (key($0, .rust, 13), Data(repeating: 7, count: 64 * 1024), 1) } + [
            (key(100, .rust, 13), Data([1]), now),
            (key(101, .python, 13), Data([2]), 1),
            ("opaque", Data([3]), 1),
        ]
    )
    #expect(cacheDiskBytes(cacheURL) > 2 * 1024 * 1024)

    cache.storeSynchronously([(key(200, .rust, 14), Data([4]), now)])

    #expect(cache.payload(for: key(0, .rust, 13)) == nil)
    #expect(cache.payload(for: key(100, .rust, 13)) == Data([1]))
    #expect(cache.payload(for: key(101, .python, 13)) == Data([2]))
    #expect(cache.payload(for: "opaque") == Data([3]))
    #expect(cache.payload(for: key(200, .rust, 14)) == Data([4]))
    #expect(cacheDiskBytes(cacheURL) < 256 * 1024)
}

@Test
func readingAlsoDropsOtherExtractorVersionsUnreadForAWeek() throws {
    // A project that never changes stores once after an upgrade, while the
    // old rows are still fresh, and then only reads.
    let cacheURL = temporaryCacheURL()
    defer { try? FileManager.default.removeItem(at: cacheURL.deletingLastPathComponent()) }
    let key = versionedCacheKey
    let now = Int64(Date().timeIntervalSince1970)
    let cache = try IndexCache(fileURL: cacheURL)
    cache.storeSynchronously([(key(200, .rust, 14), Data([4]), now - 2 * 86_400)])
    cache.storeSynchronously(
        (0..<32).map { (key($0, .rust, 13), Data(repeating: 7, count: 64 * 1024), now - 8 * 86_400) }
    )
    #expect(cacheDiskBytes(cacheURL) > 2 * 1024 * 1024)

    #expect(cache.payload(for: key(200, .rust, 14)) == Data([4]))
    cache.flush()

    #expect(cache.payload(for: key(0, .rust, 13)) == nil)
    #expect(cache.payload(for: key(200, .rust, 14)) == Data([4]))
    #expect(cacheDiskBytes(cacheURL) < 256 * 1024)
}

private func versionedCacheKey(
    _ byte: UInt8,
    _ language: LanguageID,
    _ extractorVersion: UInt32
) -> String {
    cacheKey(for: ContentIndexKey(
        contentID: ContentID(algorithm: 1, bytes: [byte]),
        languageMode: LanguageMode(language: language),
        grammarVersion: 1,
        extractorVersion: extractorVersion
    ))
}

private func cacheDiskBytes(_ cacheURL: URL) -> Int {
    ["", "-wal"].reduce(0) { total, suffix in
        let attributes = try? FileManager.default.attributesOfItem(atPath: cacheURL.path + suffix)
        return total + ((attributes?[.size] as? Int) ?? 0)
    }
}

@Test
func projectCacheWriteRemovesSiblingsUnwrittenForThirtyDays() throws {
    // A real cache directory held 80 files, 24 of them unwritten for 30 days.
    let files = FileManager.default
    let project = files.temporaryDirectory
        .appendingPathComponent("CodeInsightSweep-\(UUID().uuidString)")
    let root = IndexCache.fileURL(for: project).deletingLastPathComponent()
    let elsewhere = temporaryCacheURL()
    try files.createDirectory(at: root, withIntermediateDirectories: true)
    var planted: [String] = []
    defer {
        planted.forEach { try? files.removeItem(atPath: $0) }
        try? files.removeItem(at: IndexCache.fileURL(for: project))
        try? files.removeItem(at: elsewhere.deletingLastPathComponent())
    }
    func plant(_ name: String, in directory: URL = root, daysOld: Double) throws -> String {
        let path = directory.appendingPathComponent(name).path
        #expect(files.createFile(atPath: path, contents: Data([0])))
        try files.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-daysOld * 86_400)],
            ofItemAtPath: path
        )
        planted.append(path)
        return path
    }
    func hashName() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
            .lowercased() + ".sqlite3"
    }
    let gone = hashName(), walFresh = hashName()
    let removed = try [
        plant(gone, daysOld: 31), plant(gone + "-wal", daysOld: 31), plant(gone + "-shm", daysOld: 0),
    ]
    let kept = try [
        plant(hashName(), daysOld: 29),
        plant(walFresh, daysOld: 31), plant(walFresh + "-wal", daysOld: 0),
        plant("notes" + hashName().dropFirst(5), daysOld: 31),
    ]
    let unswept = try IndexCache(fileURL: elsewhere)
    let outside = try plant(hashName(), in: elsewhere.deletingLastPathComponent(), daysOld: 31)
    unswept.storeSynchronously([("k", Data([1]), 1)])

    try IndexCache(projectURL: project).storeSynchronously([("k", Data([1]), 1)])

    #expect(removed.filter(files.fileExists(atPath:)) == [])
    #expect(kept.filter(files.fileExists(atPath:)) == kept)
    #expect(files.fileExists(atPath: outside))
}

@Test
func batchInsertMatchesSequentialInsert() throws {
    let fixture = try SnapshotGitFixture()
    defer { fixture.remove() }
    let session = try ProjectIndexer(parallelism: 1).index(root: fixture.root)
    let entries = try session.contentIndexes.values.sorted {
        cacheKey(for: $0.key) < cacheKey(for: $1.key)
    }.map { index in
        (
            index,
            try session.sourceBytes(for: index.key.contentID)!,
            false
        )
    }
    let sequential = ProjectIndexStore()
    for entry in entries {
        sequential.insert(
            entry.0,
            bytes: entry.1,
            containsErrorNodes: entry.2
        )
    }
    let batch = ProjectIndexStore()
    batch.insert(entries)

    let sequentialState = sequential.snapshot()
    let batchState = batch.snapshot()
    #expect(Set(sequentialState.contentIndexes.keys) == Set(batchState.contentIndexes.keys))
    #expect(sequential.retainedContentIDs() == batch.retainedContentIDs())
    #expect(sequential.retainedContentByteCount() == batch.retainedContentByteCount())
    #expect(sequentialState.containsErrorNodes == batchState.containsErrorNodes)
    for key in sequentialState.contentIndexes.keys {
        #expect(try encodedIndex(sequentialState.contentIndexes[key]!)
            == encodedIndex(batchState.contentIndexes[key]!))
    }
}

private func expectEquivalentContent(
    _ direct: EngineSession,
    _ cached: EngineSession
) throws {
    #expect(Set(direct.contentIndexes.keys) == Set(cached.contentIndexes.keys))
    #expect(try allSourceBytes(of: direct) == allSourceBytes(of: cached))
    for key in direct.contentIndexes.keys {
        let directIndex = direct.contentIndexes[key]!
        let cachedIndex = cached.contentIndexes[key]!
        #expect(try encodedIndex(directIndex) == encodedIndex(cachedIndex))
        #expect(CanonicalDump.render(
            directIndex,
            names: direct.names,
            strings: direct.strings
        ) == CanonicalDump.render(
            cachedIndex,
            names: cached.names,
            strings: cached.strings
        ))
    }
}

private func encodedIndex(_ index: ContentIndex) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(index)
}

private func temporaryCacheURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("CodeInsightIndexCacheTests-\(UUID().uuidString)")
        .appendingPathComponent("cache.sqlite3")
}

private func resolvedName(_ name: String, in session: EngineSession) throws -> String {
    let source = "fn \(name)() {}\nfn call() { \(name)(); }\n"
    let path = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "src/main.rs"
    }?.pathID)
    let callOffset = UInt32(source.utf8.distance(
        from: source.utf8.startIndex,
        to: source.range(of: "\(name)();")!.lowerBound.samePosition(in: source.utf8)!
    ))
    let candidate = try #require(session.resolve(
        file: path,
        offset: callOffset,
        context: snapshotQueryContext(for: session)
    ).first)
    let (_, index) = try #require(session.content(at: candidate.target.pathID))
    let facet = try #require(index.symbols.indices.contains(Int(candidate.target.localIndex))
        ? index.symbols[Int(candidate.target.localIndex)] : nil)
    return session.names.resolve(facet.nameID)
}

private func snapshotQueryDump(_ session: EngineSession) throws -> String {
    let context = snapshotQueryContext(for: session)
    var lines: [String] = []
    var seen: Set<ContentIndexKey> = []
    for file in session.manifest.files {
        lines.append("path #\(file.pathID.rawValue) \(session.paths.resolve(file.pathID))")
        guard let (key, index) = session.content(at: file.pathID),
              seen.insert(key).inserted
        else { continue }
        lines.append(CanonicalDump.render(
            index,
            names: session.names,
            strings: session.strings
        ))
        lines.append("bindingNames \(index.bindings.map { $0.localNameID.rawValue })")
        lines.append("symbolNames \(index.symbols.map { $0.nameID.rawValue })")
        lines.append("callNames \(index.calls.map { $0.nameID.rawValue })")
        lines.append("importStrings \(index.imports.map { $0.moduleSpecifier.rawValue })")
    }
    lines += try ["a", "b", "shared"].map { name in
        let definitions = try session.definitions(of: name, context: context).map {
            occurrence, facet, pathID in
            "\(session.paths.resolve(pathID)):\(occurrence.localIndex):\(facet.nameID.rawValue)"
        }
        return "\(name)=\(definitions.joined(separator: ","))"
    }
    return lines.joined(separator: "\n")
}

private func manifestDump(_ session: EngineSession) -> [String] {
    session.manifest.files.map { file in
        let language = file.detectedLanguage.map { String($0.rawValue) } ?? "-"
        return "\(session.paths.resolve(file.pathID)):\(file.contentID.algorithm):"
            + "\(file.contentID.bytes):\(language):\(file.fileMode):\(file.size)"
    }
}

private func snapshotQueryContext(for session: EngineSession) -> QueryContext {
    QueryContext(
        snapshotID: session.snapshotID,
        analysisProfileID: session.analysisProfile.id,
        generation: 1
    )
}

private final class SnapshotGitFixture {
    let root: URL

    init(typescript: Bool = false) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "CodeInsightSnapshotIndexerTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try git("init", "-q")
        if typescript {
            try write("src/main.ts", "export function main() {}\n")
            try write("src/component.tsx", "export function View() { return null }\n")
            try write("tsconfig.json", "{}")
            try write("package.json", "{\"name\":\"sample\"}")
            try git("add", ".")
            try commit("typescript")
        } else {
            try write("Package.swift", "// non-Rust manifest entry\n")
            try write("src/main.rs", "fn a() {}\nfn call() { a(); }\n")
            try write("src/shared.rs", "pub fn shared() {}\n")
            try git("add", ".")
            try commit("older")
            try write("src/main.rs", "fn b() {}\nfn call() { b(); }\n")
            try git("add", "src/main.rs")
            try commit("newer")
        }
    }

    func commitLFSPointer(_ bytes: [UInt8]) throws {
        let file = root.appendingPathComponent("src/large.rs")
        try Data(bytes).write(to: file)
        try FileManager.default.createSymbolicLink(
            atPath: root.appendingPathComponent("src/alias.rs").path,
            withDestinationPath: "main.rs"
        )
        try git("add", "src/large.rs", "src/alias.rs")
        try commit("lfs pointer and symlink")
    }

    private func write(_ path: String, _ contents: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func commit(_ message: String) throws {
        try git(
            "-c", "user.name=CodeInsight",
            "-c", "user.email=codeinsight@example.com",
            "commit", "-q", "-m", message
        )
    }

    @discardableResult
    private func git(_ arguments: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.environment = hermeticGitEnvironment
        process.arguments = arguments
        process.currentDirectoryURL = root
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(
                data: errorPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? "git failed"
            throw SnapshotFixtureError.git(message)
        }
        return String(
            data: outputPipe.fileHandleForReading.readDataToEndOfFile(),
            encoding: .utf8
        ) ?? ""
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class CountingSnapshot: Snapshot, @unchecked Sendable {
    let snapshotID = SnapshotID(rawValue: UUID())
    let objectFormat = GitObjectFormat.sha1
    let sourceKind = SourceKind.tracked
    let configurationPaths: [String]

    private let files: [String: [UInt8]]
    private let lock = NSLock()
    private var listCount = 0
    private var readCount = 0
    private var readsByPath: [String: Int] = [:]

    init(files: [String: [UInt8]] = [
        "never.rs": Array("never".utf8),
    ], configurationPaths: [String] = []) {
        self.files = files
        self.configurationPaths = configurationPaths
    }

    var counts: (list: Int, read: Int) {
        lock.withLock { (listCount, readCount) }
    }

    func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] {
        lock.withLock { listCount += 1 }
        return files.compactMap { path, bytes in
            guard !configurationPaths.contains(path) else { return nil }
            return (path, ContentID.sha256(of: bytes), .regular)
        }.sorted { $0.path < $1.path }
    }

    func reads(of path: String) -> Int {
        lock.withLock { readsByPath[path, default: 0] }
    }

    func readBytes(path: String) throws -> [UInt8] {
        lock.withLock {
            readCount += 1
            readsByPath[path, default: 0] += 1
        }
        guard let bytes = files[path] else { throw GitError.missingPath(path) }
        return bytes
    }
}

private func countingCopyOf(_ snapshot: any Snapshot) throws -> CountingSnapshot {
    var bytes: [String: [UInt8]] = [:]
    for file in snapshot.listFiles() {
        bytes[file.path] = try snapshot.readBytes(path: file.path)
    }
    return CountingSnapshot(files: bytes)
}

private func utf8Offset(of needle: String, in source: String) -> UInt32? {
    guard let range = source.range(of: needle) else { return nil }
    return UInt32(source[..<range.lowerBound].utf8.count)
}

private struct ContractExtractor: LanguageExtractor {
    let language: LanguageID
    let returnsForeignKey: Bool
    let grammarVersion: UInt32 = 1
    let extractorVersion: UInt32 = 1

    func extractWithDiagnostics(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner _: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
        let resultKey = returnsForeignKey
            ? ContentIndexKey(
                contentID: key.contentID,
                languageMode: LanguageMode(language: .python),
                grammarVersion: key.grammarVersion,
                extractorVersion: key.extractorVersion
            )
            : key
        return (ContentIndex(
            key: resultKey,
            scopes: [],
            bindings: [],
            executableRegions: [],
            symbols: [],
            calls: [],
            imports: [],
            exports: [],
            lineTable: LineTable(bytes: bytes)
        ), false)
    }

    func identifierRanges(
        named _: String,
        in _: [UInt8],
        mode _: LanguageMode
    ) throws -> [ByteRange] {
        []
    }
}

private struct VersionedPythonExtractor: LanguageExtractor {
    let version: UInt32

    var language: LanguageID { .python }
    var grammarVersion: UInt32 { PythonExtractor.grammarVersion }
    var extractorVersion: UInt32 { version }

    func extractWithDiagnostics(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
        try PythonExtractor().extractWithDiagnostics(
            bytes: bytes,
            key: key,
            interner: interner
        )
    }

    func identifierRanges(
        named name: String,
        in bytes: [UInt8],
        mode: LanguageMode
    ) throws -> [ByteRange] {
        try PythonExtractor().identifierRanges(
            named: name,
            in: bytes,
            mode: mode
        )
    }
}

private struct VersionedTypeScriptExtractor: LanguageExtractor {
    let version: UInt32

    var language: LanguageID { .typescript }
    var grammarVersion: UInt32 { TypeScriptExtractor.grammarVersion }
    var extractorVersion: UInt32 { version }

    func extractWithDiagnostics(
        bytes: [UInt8],
        key: ContentIndexKey,
        interner: ExtractionInterners
    ) throws -> (index: ContentIndex, containsErrorNodes: Bool) {
        try TypeScriptExtractor().extractWithDiagnostics(
            bytes: bytes,
            key: key,
            interner: interner
        )
    }

    func identifierRanges(
        named name: String,
        in bytes: [UInt8],
        mode: LanguageMode
    ) throws -> [ByteRange] {
        try TypeScriptExtractor().identifierRanges(
            named: name,
            in: bytes,
            mode: mode
        )
    }
}

private enum SnapshotFixtureError: Error {
    case git(String)
}

// MARK: - S4a retention measurement matrix

private struct RetentionMeasurementSnapshot: Snapshot {
    let files: [String: [UInt8]]
    var configurations: [String] = []
    let snapshotID = SnapshotID(rawValue: UUID())
    let objectFormat = GitObjectFormat.sha1
    let sourceKind = SourceKind.untracked
    let projectRootName = "measure"
    var configurationPaths: [String] { configurations }

    func listFiles() -> [(
        path: String, contentID: ContentID, fileMode: FileMode
    )] {
        files.sorted { $0.key < $1.key }.map {
            ($0.key, ContentID.sha256(of: $0.value), .regular)
        }
    }

    func readBytes(path: String) throws -> [UInt8] {
        guard let bytes = files[path] else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return bytes
    }
}

/// Measurement entry for the S4a retention matrix. Prints the numbers and
/// asserts only that the run completes; the frozen S4b thresholds live in
/// the S4b regressions, not here.
@Test
func s4aRetentionMeasurementMatrix() throws {
    var lines: [String] = []
    let sourceFiles: [String: [UInt8]] = Dictionary(
        uniqueKeysWithValues: (0..<20).map { index in
            (
                "src/file\(index).rs",
                Array("pub fn f\(index)() -> i32 { \(index) }\n".utf8)
            )
        }
    )
    func nonSourcePayload(totalMiB: Int) -> [String: [UInt8]] {
        guard totalMiB > 0 else { return [:] }
        return Dictionary(
            uniqueKeysWithValues: (0..<(totalMiB / 4)).map { index in
                var chunk = [UInt8](repeating: 0x25, count: 4 << 20)
                chunk[0] = UInt8(index & 0xFF)
                chunk[1] = UInt8((index >> 8) & 0xFF)
                return ("assets/payload\(index).pdf", chunk)
            }
        )
    }
    func retainedBytes(_ store: ProjectIndexStore) -> Int {
        store.retainedContentByteCount()
    }

    // Scenario A: same sources plus a non-source payload, fresh store per
    // run. Retention should track the sources, not the payload.
    for payloadMiB in [0, 64, 256] {
        let snapshot = RetentionMeasurementSnapshot(
            files: sourceFiles.merging(
                nonSourcePayload(totalMiB: payloadMiB)
            ) { current, _ in current }
        )
        let store = ProjectIndexStore()
        let started = Date()
        _ = try ProjectIndexer().prepareSnapshot(
            snapshot,
            into: store,
            language: .rust
        )
        let elapsed = Date().timeIntervalSince(started)
        lines.append(
            "A payloadMiB=\(payloadMiB) prepareMs=\(Int(elapsed * 1000))"
                + " retainedKiB=\(retainedBytes(store) / 1024)"
                + " entries=\(store.retainedContentIDs().count)"
        )
    }

    // Scenario B: a fixed A/B set alternated 20 times over one store. The
    // tail rounds must not grow (project-boundary retention target).
    let sharedStore = ProjectIndexStore()
    let projectA = RetentionMeasurementSnapshot(files: sourceFiles)
    let projectB = RetentionMeasurementSnapshot(
        files: sourceFiles.mapKeys { "b/\($0)" }
    )
    var seriesB: [String] = []
    for round in 0..<20 {
        _ = try ProjectIndexer().prepareSnapshot(
            round.isMultiple(of: 2) ? projectA : projectB,
            into: sharedStore,
            language: .rust
        )
        seriesB.append(String(retainedBytes(sharedStore) / 1024))
    }
    lines.append("B fixedAB20rounds retainedKiB=" + seriesB.joined(separator: ","))

    // Scenario C: one file evolving across 10 captures over one store —
    // documents same-store growth for distinct contents.
    let evolvingStore = ProjectIndexStore()
    var seriesC: [String] = []
    for revision in 0..<10 {
        var files = sourceFiles
        files["src/lib.rs"] = Array("// revision \(revision)\n".utf8)
        _ = try ProjectIndexer().prepareSnapshot(
            RetentionMeasurementSnapshot(files: files),
            into: evolvingStore,
            language: .rust
        )
        seriesC.append(String(retainedBytes(evolvingStore)))
    }
    lines.append("C evolving10 retainedBytes=" + seriesC.joined(separator: ","))

    print("S4A-MEASURE " + lines.joined(separator: " | "))
    #expect(lines.count == 5)
}

private extension Dictionary {
    func mapKeys(_ transform: (Key) -> Key) -> [Key: Value] {
        Dictionary(uniqueKeysWithValues: map { (transform($0.key), $0.value) })
    }
}

@Test
func s4b2NonSourceBytesDoNotEnterTheSemanticStore() throws {
    let sourceFiles: [String: [UInt8]] = Dictionary(
        uniqueKeysWithValues: (0..<20).map { index in
            (
                "src/file\(index).rs",
                Array("pub fn f\(index)() -> i32 { \(index) }\n".utf8)
            )
        }
    )
    var payload: [String: [UInt8]] = [:]
    for index in 0..<64 {
        var chunk = [UInt8](repeating: 0x25, count: 4 << 20)
        chunk[0] = UInt8(index & 0xFF)
        chunk[1] = UInt8((index >> 8) & 0xFF)
        payload["assets/payload\(index).pdf"] = chunk
    }
    let manifestOnlyBytes = Array("[package]\nname='measure'\n".utf8)

    // Configuration files stay available to profiling and materialization;
    // non-source payloads never reach the semantic store.
    let snapshot = RetentionMeasurementSnapshot(
        files: sourceFiles
            .merging(payload) { current, _ in current }
            .merging(["Cargo.toml": manifestOnlyBytes]) { _, new in new },
        configurations: ["Cargo.toml"]
    )

    let store = ProjectIndexStore()
    let prepared = try ProjectIndexer().prepareSnapshot(
        snapshot,
        into: store,
        language: .rust
    )

    let retained = store.retainedContentIDs()
    #expect(retained.count == 21, "only sources plus configuration")
    for file in sourceFiles {
        #expect(retained.contains(ContentID.sha256(of: file.value)))
    }
    #expect(retained.contains(ContentID.sha256(of: manifestOnlyBytes)))
    for (path, bytes) in payload {
        #expect(
            !retained.contains(ContentID.sha256(of: bytes)),
            "\(path) must not be retained in the semantic store"
        )
    }
    #expect(
        store.retainedContentByteCount()
            == sourceFiles.values.reduce(0) { $0 + $1.count } + manifestOnlyBytes.count
    )

    // File-tree membership and sizes survive: the manifest still lists the
    // non-source payload with its captured size.
    #expect(prepared.cachedSessions[0].manifest.files.count == 20 + 64 + 1)
    let payloadEntry = prepared.cachedSessions[0].manifest.files.first {
        prepared.cachedSessions[0].paths.resolve($0.pathID) == "assets/payload0.pdf"
    }
    #expect(payloadEntry?.size == UInt64(4 << 20))
}

/// A 3000-term `+` chain nests the syntax tree 3000 levels deep. Every
/// extractor walks the tree recursively, so extraction must run on threads
/// whose stack survives that; the 512 KB Dispatch worker stack died near
/// 80 (Python) and 200 (TypeScript) levels in debug builds.
@Test
func deeplyNestedExpressionsIndexWithoutOverflowingTheExtractionStack() throws {
    let depth = 3000
    let terms = Array(repeating: "'kw'", count: depth).joined(separator: " +\n  ")
    let files: [(String, [UInt8], LanguageID)] = [
        ("deep.py", Array("s = \(terms)\n".utf8), .python),
        ("deep.ts", Array("const s = \(terms);\n".utf8), .typescript),
        ("deep.rs", Array(("fn f() -> String { String::new() "
            + String(repeating: "+ \"kw\" ", count: depth) + "}\n").utf8), .rust),
    ]
    for (name, bytes, language) in files {
        let session = try ProjectIndexer(parallelism: 2).indexSnapshot(
            CountingSnapshot(files: [name: bytes]),
            into: ProjectIndexStore(),
            language: language
        )
        #expect(session.stats.extractedCount == 1, "\(name)")
        #expect(session.stats.filesWithErrorNodes == 0, "\(name)")
    }
}

/// The TypeScript extractor rejects invalid UTF-8; that one file stays listed
/// with its bytes but no index, and the rest of the project still indexes.
@Test
func snapshotIndexerKeepsIndexingWhenTheExtractorRejectsOneFile() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("RejectedFile-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let invalid = Array("export const a = \"".utf8) + [0xFF] + Array("\";\n".utf8)
    try Data(invalid).write(to: root.appendingPathComponent("invalid.ts"))
    try Data("export function good() {}\n".utf8).write(to: root.appendingPathComponent("good.ts"))

    let session = try ProjectIndexer().indexSnapshot(
        WorktreeSnapshot(repositoryURL: root),
        into: ProjectIndexStore(),
        language: .typescript
    )
    let rejected = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "invalid.ts"
    })
    #expect(try session.sourceBytes(for: rejected.contentID) == invalid)
    #expect(!session.contentIndexes.keys.contains { $0.contentID == rejected.contentID })
    #expect(session.contentIndexes.values.contains { index in
        index.symbols.contains { session.names.resolve($0.nameID) == "good" }
    })
}

/// Child environment for test git processes: no user or system config (the
/// user's ~/.gitconfig can sit behind a macOS privacy prompt) and a fixed
/// identity for fixture commits.
let hermeticGitEnvironment = ProcessInfo.processInfo.environment.merging([
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "CodeInsight Tests",
    "GIT_AUTHOR_EMAIL": "codeinsight@example.com",
    "GIT_COMMITTER_NAME": "CodeInsight Tests",
    "GIT_COMMITTER_EMAIL": "codeinsight@example.com",
]) { $1 }

/// Every source content of the session's snapshot, read through the session.
func allSourceBytes(of session: EngineSession) throws -> [ContentID: [UInt8]] {
    var result: [ContentID: [UInt8]] = [:]
    for file in session.manifest.files where result[file.contentID] == nil {
        if let bytes = try session.sourceBytes(for: file.contentID) { result[file.contentID] = bytes }
    }
    return result
}
