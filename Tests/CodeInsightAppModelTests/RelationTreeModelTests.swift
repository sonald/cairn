import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import Foundation
import Testing
@testable import CodeInsightAppModel

@MainActor
@Test
func relationTreeLocalReferencesSeparateNestedShadowing() throws {
    let source = """
        fn f() {
            let x = 0;
            x;
            {
                let x = x + 1;
                x;
            }
            x;
        }
        """
    let outer = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 0
    )
    let inner = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 2
    )

    #expect(outer.offsets == [1, 3, 5].map {
        outer.tokenRanges[$0].lowerBound
    })
    #expect(inner.offsets == [inner.tokenRanges[4].lowerBound])
}

@MainActor
@Test
func relationTreeLocalReferencesSeparateSiblingScopes() throws {
    let source = """
        fn first() {
            let x = 0;
            x;
        }
        fn second() {
            let x = 1;
            x;
        }
        """
    let first = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 0
    )
    let second = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 2
    )

    #expect(first.offsets == [first.tokenRanges[1].lowerBound])
    #expect(second.offsets == [second.tokenRanges[3].lowerBound])
}

@MainActor
@Test
func relationTreeLocalReferencesExcludeTokensBeforeTheDeclaration() throws {
    let source = """
        fn f() {
            x();
            let x = || {};
            x();
        }
        """
    let result = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 1
    )

    #expect(result.offsets == [result.tokenRanges[2].lowerBound])
    #expect(!result.offsets.contains(result.tokenRanges[0].lowerBound))
    #expect(!result.offsets.contains(result.declarationOffset))
}

@MainActor
@Test
func relationTreeLocalReferencesDistinguishParameterFromShadowingLocal() throws {
    let source = """
        fn f(x: i32) {
            x;
            let x = x + 1;
            x;
        }
        """
    let parameter = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 0
    )
    let local = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 2
    )

    #expect(parameter.subtitle == "Parameter")
    #expect(parameter.offsets == [1, 3].map {
        parameter.tokenRanges[$0].lowerBound
    })
    #expect(local.subtitle == "Local")
    #expect(local.offsets == [local.tokenRanges[4].lowerBound])
}

@MainActor
@Test
func relationTreeEngineReferencesFindCrossFileTypeUses() async throws {
    let root = try relationTemporaryProject([
        "Cargo.toml": """
            [package]
            name = "reference-safe-offline"
            version = "0.1.0"

            [dependencies]
            codeinsight-definitely-missing-offline-dependency = "99.99.99"
            """,
        "a.rs": "pub struct Foo { value: i32 }\n",
        "b.rs": """
            use crate::a::Foo;
            struct Holder<T>(T);
            fn make() -> Foo {
                let typed: Foo = Foo { value: 1 };
                let generic: Holder<Foo> = Holder(typed);
                generic.0
            }
            """,
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = relationQueryContext(for: session)
    let symbol = try #require(
        session.definitions(of: "Foo", context: context).first?.0
    )
    let model = RelationTreeModel()
    model.updateProjectState(.ready(session, context))

    let task = model.setRoot(target: .engine(symbol), direction: .references)
    await task?.value

    if case .safe = session.analysisProfile.trustMode {} else {
        Issue.record("Fuzzy references fixture must stay in Safe/offline mode")
    }
    let references = try relationPossibleRows(in: model.root)
    #expect(references.count == 5)
    #expect(Set(references.compactMap { $0.target?.path }) == ["b.rs"])
    #expect(model.root?.children?.contains {
        $0.title == "Verified unavailable: no exact provider session"
    } == true)
}

@MainActor
@Test
func relationTreeReferenceMergeKeepsAllThreeEvidenceCases() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let overlap = relationExactLocation(file: "main.rs", offset: 10)
    let exactOnly = relationExactLocation(file: "exact-only.rs", offset: 30)
    let fuzzyOnly = RelationTreeModel.LoadedEdge(
        title: "fuzzy-only",
        certainty: .possible,
        dispatch: .direct,
        symbol: nil,
        path: "fuzzy-only.rs",
        byteOffset: 20,
        line: 1,
        evidence: [],
        candidate: CandidateObservation(
            target: .occurrence(fixture.b),
            certainty: .possible,
            dispatch: .direct,
            provenance: .fuzzyResolver,
            completeness: .complete,
            evidence: []
        )
    )
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: [
                .init(
                    title: "overlap",
                    certainty: .possible,
                    dispatch: .direct,
                    symbol: nil,
                    path: overlap.file,
                    byteOffset: UInt32(overlap.byteOffset),
                    line: 1,
                    evidence: [],
                    candidate: CandidateObservation(
                        target: .occurrence(fixture.b),
                        certainty: .possible,
                        dispatch: .direct,
                        provenance: .fuzzyResolver,
                        completeness: .complete,
                        evidence: []
                    )
                ),
                fuzzyOnly,
            ], isTruncated: false)
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            .relations([
                .init(
                    name: nil,
                    location: overlap,
                    item: nil,
                    callSites: []
                ),
                .init(
                    name: nil,
                    location: exactOnly,
                    item: nil,
                    callSites: []
                ),
            ], origin: .worktree, attribution: relationExactAttribution())
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    await model.setRoot(
        target: .engine(fixture.a),
        direction: .references
    )?.value

    let rows = relationVisibleEdgeRows(model.root)
    #expect(rows.count == 3)
    #expect(rows.filter {
        $0.target?.path == overlap.file
            && $0.target?.byteOffset == UInt32(overlap.byteOffset)
            && $0.subtitle == "direct · heuristic also matched"
    }.count == 1)
    #expect(rows.contains {
        $0.target?.path == exactOnly.file
            && $0.target?.byteOffset == UInt32(exactOnly.byteOffset)
            && $0.badge == "Verified"
    } == true)
    #expect(rows.contains {
        $0.target?.path == fuzzyOnly.path
            && $0.target?.byteOffset == fuzzyOnly.byteOffset
            && $0.badge == "Inferred"
    } == true)
    let overlapRow = try #require(rows.first {
        $0.target?.path == overlap.file
            && $0.target?.byteOffset == UInt32(overlap.byteOffset)
    })
    let exactOnlyRow = try #require(rows.first {
        $0.target?.path == exactOnly.file
    })
    let fuzzyOnlyRow = try #require(rows.first {
        $0.target?.path == fuzzyOnly.path
    })
    guard case .corroborated(let candidate, let verification) =
        overlapRow.explanation?.primaryTrace
    else {
        Issue.record("overlap must preserve both observations")
        return
    }
    #expect(candidate.certainty == .possible)
    #expect(verification.target.location == overlap)
    guard case .verificationOnly(let exactObservation) =
        exactOnlyRow.explanation?.primaryTrace
    else {
        Issue.record("exact-only row must retain its verification observation")
        return
    }
    #expect(exactObservation.target.location == exactOnly)
    guard case .candidateOnly(let fuzzyObservation) =
        fuzzyOnlyRow.explanation?.primaryTrace
    else {
        Issue.record("fuzzy-only row must retain its candidate observation")
        return
    }
    #expect(fuzzyObservation.certainty == .possible)
    let queryContext = try #require(model.relationQueryContexts.values.first)
    guard case .completed(let candidateSet) = queryContext.candidateQuery,
          case .completed(.completed(_, .worktree, .bestEffort)) =
            queryContext.exactQuery
    else {
        Issue.record("relation query states must record both completed sources")
        return
    }
    #expect(candidateSet.returnedCount == 2)
}

@MainActor
@Test
func relationTreeFuzzyReferencesExcludeOnlyTheDeclarationRange() async throws {
    let source = "pub struct Foo;\nfn use_it(_: Foo) {}\n"
    let root = try relationTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = relationQueryContext(for: session)
    let symbol = try #require(
        session.definitions(of: "Foo", context: context).first?.0
    )
    let ranges = relationTokenRanges(of: "Foo", in: source)
    let model = RelationTreeModel()
    model.updateProjectState(.ready(session, context))

    await model.setRoot(
        target: .engine(symbol),
        direction: .references
    )?.value

    let fuzzy = try relationPossibleRows(in: model.root)
    #expect(fuzzy.map { $0.target?.byteOffset }
        == [ranges[1].lowerBound])
    #expect(fuzzy.contains {
        $0.target?.byteOffset == ranges[0].lowerBound
    } == false)
}

@MainActor
@Test
func relationTreeLocalReferencesDoNotMixSameNamedBindingsAcrossFiles() throws {
    let source = "fn a() { let local = 1; local; }\n"
    let root = try relationTemporaryProject([
        "a.rs": source,
        "b.rs": "fn b() { let local = 2; local; }\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = relationQueryContext(for: session)
    let document = try DocumentLoader().load(
        file: root.appendingPathComponent("a.rs")
    ).document
    let ranges = relationTokenRanges(of: "local", in: source)
    let binding = try #require(document.localBinding(at: ranges[0].lowerBound))
    let file = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "a.rs"
    })
    let model = RelationTreeModel()
    model.updateProjectState(.ready(session, context))

    model.setRoot(
        target: .localBinding(
            pathID: file.pathID,
            bindingIndex: UInt32(binding.bindingIndex)
        ),
        direction: .references,
        document: document
    )

    let references = model.root?.children?.filter { $0.kind == .edge }
    #expect(references?.map { $0.target?.path } == ["a.rs"])
    #expect(references?.map { $0.target?.byteOffset }
        == [ranges[1].lowerBound])
}

@MainActor
@Test
func relationTreeLocalReferencesSeparateDisplayCapFromTrueTotal() throws {
    let source =
        "fn f(x: i32) {\n"
        + String(repeating: "    x;\n", count: 501)
        + "}\n"
    let result = try relationReferenceResult(
        source: source,
        token: "x",
        declarationIndex: 0
    )

    #expect(result.offsets.count == 500)
    #expect(result.footerTitle == "Showing first 500 of 501 references")
}

@MainActor
@Test
func relationTreeCompleteReferenceCountsStayWithinEachSource() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }

    let fuzzyOnly = try await relationProjectReferenceStatus(
        fixture: fixture,
        edgeCount: 2,
        isTruncated: false
    )
    let exactOnly = try await relationProjectReferenceStatus(
        fixture: fixture,
        edgeCount: 0,
        isTruncated: false,
        exactCount: 2
    )
    let mixed = try await relationProjectReferenceStatus(
        fixture: fixture,
        edgeCount: 1,
        isTruncated: false,
        exactCount: 2
    )

    #expect(fuzzyOnly.verifiedStatus == "No verified references")
    #expect(fuzzyOnly.verifiedRowCount == 0)
    #expect(fuzzyOnly.possibleTitle == "Show 2 possible matches")
    #expect(fuzzyOnly.possibleRowCount == 2)

    #expect(exactOnly.verifiedStatus == nil)
    #expect(exactOnly.verifiedRowCount == 2)
    #expect(exactOnly.possibleTitle == nil)
    #expect(exactOnly.possibleRowCount == 0)

    #expect(mixed.verifiedStatus == nil)
    #expect(mixed.verifiedRowCount == 2)
    #expect(mixed.possibleTitle == "Show 1 possible match")
    #expect(mixed.possibleRowCount == 1)
}

@MainActor
@Test
func relationTreeProjectReferencesReadHistoricalCommitSnapshot() async throws {
    let root = try relationTemporaryProject([
        "a.rs": "pub struct Historical;\n",
        "b.rs": "use crate::a::Historical;\nfn use_it(_: Historical) {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    try relationGit(root, "init", "-q")
    try relationGit(root, "add", ".")
    try relationGit(
        root,
        "-c", "user.name=CodeInsight",
        "-c", "user.email=codeinsight@example.com",
        "commit", "-q", "-m", "historical references"
    )
    let snapshot = try CommitSnapshot(repositoryURL: root)
    let session = try ProjectIndexer().indexSnapshot(
        snapshot,
        into: ProjectIndexStore()
    )
    let context = relationQueryContext(for: session)
    let symbol = try #require(
        session.definitions(of: "Historical", context: context).first?.0
    )
    let model = RelationTreeModel()
    model.updateProjectState(.ready(session, context))

    await model.setRoot(target: .engine(symbol), direction: .references)?.value

    #expect(session.manifest.files.filter {
        $0.detectedLanguage == .rust
    }.allSatisfy {
        if case .tracked = $0.sourceKind { return true }
        return false
    })
    let references = try relationPossibleRows(in: model.root)
    #expect(references.count == 2)
    #expect(Set(references.compactMap { $0.target?.path }) == ["b.rs"])
}

@MainActor
@Test
func exactCoordinatorRequestsReferencesWithoutTheDeclaration() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    try "[package]\nname='relation-test'\nversion='0.1.0'\n".write(
        to: fixture.root.appendingPathComponent("Cargo.toml"),
        atomically: true,
        encoding: .utf8
    )
    let location = relationExactLocation(file: "main.rs", offset: 12)
    let session = RelationHierarchyExactSession(
        referenceLocations: [location]
    )
    let coordinator = ExactCoordinator(
        providerFactory: { _ in RelationHierarchyExactProvider(session: session) },
        snapshotFactory: { _, _ in
            RelationExactSnapshot(files: [
                "Cargo.toml": "[package]\nname='relation-test'\nversion='0.1.0'\n",
                "main.rs": "fn a() {}\nfn b() {}\n",
            ])
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: fixture.root.appendingPathComponent("trust.json")
        )
    )
    coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        generation: fixture.context.generation
    )
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })

    let result = await coordinator.relations(
        file: "main.rs",
        byteOffset: 3,
        item: nil,
        direction: .references,
        generation: fixture.context.generation
    )

    guard case let .relations(relations, _, attribution) = result else {
        Issue.record("expected exact references")
        return
    }
    #expect(relations.map(\.location) == [location])
    #expect(attribution.environment.limitations.isEmpty)
    #expect(session.referenceIncludeDeclarations == [false])
}

@MainActor
@Test
func exactCoordinatorDoesNotCallReferencesWithoutCapability() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let session = RelationHierarchyExactSession()
    let coordinator = try relationExactCoordinator(
        fixture: fixture,
        provider: RelationHierarchyExactProvider(session: session)
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })

    let result = await coordinator.relations(
        file: "main.rs",
        byteOffset: 3,
        item: nil,
        direction: .references,
        generation: 1
    )

    let unsupported = if case .unsupported = result { true } else { false }
    #expect(unsupported)
    #expect(session.referenceIncludeDeclarations.isEmpty)
}

@MainActor
@Test
func exactCoordinatorDiscardsAStaleCallHierarchyResult() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    try "[package]\nname='relation-test'\nversion='0.1.0'\n".write(
        to: fixture.root.appendingPathComponent("Cargo.toml"),
        atomically: true,
        encoding: .utf8
    )
    let session = RelationHierarchyExactSession(blockIncoming: true)
    let coordinator = ExactCoordinator(
        providerFactory: { _ in RelationHierarchyExactProvider(session: session) },
        snapshotFactory: { _, _ in
            RelationExactSnapshot(files: [
                "Cargo.toml": "[package]\nname='relation-test'\nversion='0.1.0'\n",
                "main.rs": "fn a() {}\nfn b() {}\n",
            ])
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: fixture.root.appendingPathComponent("trust.json")
        )
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })

    let request = Task {
        await coordinator.relations(
            file: "main.rs",
            byteOffset: 3,
            item: nil,
            direction: .callers,
            generation: 1
        )
    }
    #expect(await testWaitUntil("session.incomingStarted") { session.incomingStarted })
    coordinator.invalidate(generation: 2)
    session.releaseIncoming()

    #expect(await request.value == nil)
    #expect(coordinator.readiness == .preparing)
}

@MainActor
@Test
func exactCoordinatorDiscardsCallHierarchyAfterSameGenerationTrustReprepare()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    try "[package]\nname='relation-test'\nversion='0.1.0'\n".write(
        to: fixture.root.appendingPathComponent("Cargo.toml"),
        atomically: true,
        encoding: .utf8
    )
    let blocked = RelationHierarchyExactSession(blockIncoming: true)
    let replacement = RelationHierarchyExactSession()
    let provider = RelationRotatingExactProvider(
        sessions: [blocked, replacement]
    )
    let coordinator = ExactCoordinator(
        providerFactory: { _ in provider },
        snapshotFactory: { _, _ in
            RelationExactSnapshot(files: [
                "Cargo.toml": "[package]\nname='relation-test'\nversion='0.1.0'\n",
                "main.rs": "fn a() {}\nfn b() {}\n",
            ])
        },
        sandboxAvailable: { true },
        trustRegistry: TrustRegistry(
            fileURL: fixture.root.appendingPathComponent("trust.json")
        )
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready && provider.prepareCount == 1") {
        coordinator.readiness == .ready && provider.prepareCount == 1
    })
    let request = Task {
        await coordinator.relations(
            file: "main.rs",
            byteOffset: 3,
            item: nil,
            direction: .callers,
            generation: 1
        )
    }
    #expect(await testWaitUntil("blocked.incomingStarted") { blocked.incomingStarted })

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready && provider.prepareCount == 2") {
        coordinator.readiness == .ready && provider.prepareCount == 2
    })
    blocked.releaseIncoming()

    #expect(await request.value == nil)
    #expect(coordinator.readiness == .ready)
}

@MainActor
@Test
func exactCoordinatorDiscardsReferencesAfterProfileSwitch() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let blocked = RelationHierarchyExactSession(
        blockReferences: true,
        referenceLocations: [relationExactLocation(file: "stale.rs", offset: 1)]
    )
    let replacement = RelationHierarchyExactSession(
        referenceLocations: [relationExactLocation(file: "fresh.rs", offset: 2)]
    )
    let provider = RelationRotatingExactProvider(sessions: [blocked, replacement])
    let coordinator = try relationExactCoordinator(
        fixture: fixture,
        provider: provider
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    let request = Task {
        await coordinator.relations(
            file: "main.rs",
            byteOffset: 3,
            item: nil,
            direction: .references,
            generation: 1
        )
    }
    #expect(await testWaitUntil("blocked.referencesStarted") { blocked.referencesStarted })

    coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        featureSelection: .allFeatures,
        generation: 1
    )
    #expect(await testWaitUntil("coordinator.readiness == .ready && provider.prepareCount == 2") {
        coordinator.readiness == .ready && provider.prepareCount == 2
    })
    blocked.releaseReferences()

    #expect(await request.value == nil)
}

@MainActor
@Test
func exactCoordinatorDiscardsReferencesAfterSessionReplacement() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let blocked = RelationHierarchyExactSession(
        blockReferences: true,
        referenceLocations: [relationExactLocation(file: "stale.rs", offset: 1)]
    )
    let provider = RelationRotatingExactProvider(sessions: [
        blocked,
        RelationHierarchyExactSession(referenceLocations: []),
    ])
    let coordinator = try relationExactCoordinator(
        fixture: fixture,
        provider: provider
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    let request = Task {
        await coordinator.relations(
            file: "main.rs",
            byteOffset: 3,
            item: nil,
            direction: .references,
            generation: 1
        )
    }
    #expect(await testWaitUntil("blocked.referencesStarted") { blocked.referencesStarted })

    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready && provider.prepareCount == 2") {
        coordinator.readiness == .ready && provider.prepareCount == 2
    })
    blocked.releaseReferences()

    #expect(await request.value == nil)
}

@MainActor
@Test
func exactCoordinatorDiscardsReferencesAfterSnapshotSwitch() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let blocked = RelationHierarchyExactSession(
        blockReferences: true,
        referenceLocations: [relationExactLocation(file: "stale.rs", offset: 1)]
    )
    let provider = RelationRotatingExactProvider(sessions: [
        blocked,
        RelationHierarchyExactSession(referenceLocations: []),
    ])
    let coordinator = try relationExactCoordinator(
        fixture: fixture,
        provider: provider
    )
    coordinator.prepare(projectURL: fixture.root, revision: "old", generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    let request = Task {
        await coordinator.relations(
            file: "main.rs",
            byteOffset: 3,
            item: nil,
            direction: .references,
            generation: 1
        )
    }
    #expect(await testWaitUntil("blocked.referencesStarted") { blocked.referencesStarted })

    coordinator.prepare(projectURL: fixture.root, revision: "new", generation: 2)
    #expect(await testWaitUntil("coordinator.readiness == .ready && provider.prepareCount == 2") {
        coordinator.readiness == .ready && provider.prepareCount == 2
    })
    blocked.releaseReferences()

    #expect(await request.value == nil)
}

@MainActor
@Test
func exactCoordinatorDiscardsReferencesAfterTrustSwitch() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let blocked = RelationHierarchyExactSession(
        blockReferences: true,
        referenceLocations: [relationExactLocation(file: "stale.rs", offset: 1)]
    )
    let provider = RelationRotatingExactProvider(sessions: [
        blocked,
        RelationHierarchyExactSession(referenceLocations: []),
    ])
    let trustRegistry = TrustRegistry(
        fileURL: fixture.root.appendingPathComponent("trust.json")
    )
    let coordinator = try relationExactCoordinator(
        fixture: fixture,
        provider: provider,
        trustRegistry: trustRegistry
    )
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready && coordinator.trustMode == .safe") {
        coordinator.readiness == .ready && coordinator.trustMode == .safe
    })
    let request = Task {
        await coordinator.relations(
            file: "main.rs",
            byteOffset: 3,
            item: nil,
            direction: .references,
            generation: 1
        )
    }
    #expect(await testWaitUntil("blocked.referencesStarted") { blocked.referencesStarted })

    try await coordinator.grantTrust(fixture.root)
    coordinator.prepare(projectURL: fixture.root, revision: nil, generation: 1)
    #expect(await testWaitUntil("coordinator.readiness == .ready && coordinator.trustMode == .trusted && provider.prepareCount == 2") {
        coordinator.readiness == .ready
            && coordinator.trustMode == .trusted
            && provider.prepareCount == 2
    })
    blocked.releaseReferences()

    #expect(await request.value == nil)
}

@MainActor
@Test
func relationTreeDeduplicatesExactAndHeuristicAndCyclesCallSites() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let index = try #require(relationContentIndex(at: fixture.b.pathID, in: fixture.session))
    let bFacet = index.symbols[Int(fixture.b.localIndex)]
    let targetOffset = bFacet.nameRange.lowerBound
    let item = relationCallItem(name: "b", file: "main.rs", offset: Int(targetOffset))
    let callSites = [
        relationExactLocation(file: "main.rs", offset: 4),
        relationExactLocation(file: "main.rs", offset: 8),
    ]
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: [
                .init(
                    title: "b",
                    certainty: .strong,
                    dispatch: .direct,
                    symbol: fixture.b,
                    path: "main.rs",
                    byteOffset: targetOffset,
                    line: 1,
                    evidence: [],
                    identityTarget: ("main.rs", targetOffset)
                ),
            ], isTruncated: false)
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            .relations([
                .init(
                    name: "b",
                    location: item.selectionRange,
                    item: item,
                    callSites: callSites
                ),
            ], origin: .worktree, attribution: relationExactAttribution())
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(await testWaitUntil("relationTreeFinishedLoading(model.root)") { relationTreeFinishedLoading(model.root) })
    let matchingRows = relationVisibleEdgeRows(model.root).filter {
        $0.target?.path == "main.rs"
            && $0.target?.byteOffset == targetOffset
    }
    let edge = try #require(matchingRows.first)

    #expect(matchingRows.count == 1)
    #expect(edge.badge == "Verified")
    #expect(edge.subtitle == "direct · heuristic also matched · 2 call sites")
    #expect(edge.dispatchLabel == "direct")
    #expect(edge.modifiers == ["heuristic also matched", "2 call sites"])
    var selectedOffsets: [UInt32] = []
    model.onSelect = { selectedOffsets.append($0.target?.byteOffset ?? .max) }
    model.select(edge)
    model.select(edge)
    model.select(edge)
    #expect(selectedOffsets == [4, 8, 4])
}

@MainActor
@Test
func relationTreeDuplicateRelationKeysKeepOneExactRowAndDistinctReusedNodes() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let index = try #require(relationContentIndex(at: fixture.b.pathID, in: fixture.session))
    let targetOffset = index.symbols[Int(fixture.b.localIndex)].nameRange.lowerBound
    // Two call sites to the same callee: two heuristic rows, one exact edge.
    let exact = RelationAsyncGate()
    let heuristic = RelationTreeModel.LoadedEdge(
        title: "b", certainty: .strong, dispatch: .direct, symbol: fixture.b,
        path: "main.rs", byteOffset: targetOffset, line: 1, evidence: [],
        identityTarget: ("main.rs", targetOffset)
    )
    let merged = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: [heuristic, heuristic], isTruncated: false) },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .relations([
                .init(
                    name: "b",
                    location: relationExactLocation(file: "main.rs", offset: Int(targetOffset)),
                    item: nil,
                    callSites: []
                ),
            ], origin: .worktree, attribution: relationExactAttribution())
        }
    )
    merged.updateProjectState(.ready(fixture.session, fixture.context))
    let load = merged.setRoot(target: .engine(fixture.a), direction: .calls)
    try #require(await testWaitUntil("both heuristic rows publish before exact") {
        exact.isPending && relationVisibleEdgeRows(merged.root).count == 2
    })
    exact.release()
    await load?.value
    let exactRows = relationVisibleEdgeRows(merged.root)
    #expect(exactRows.count == 1)
    #expect(exactRows.allSatisfy { $0.badge == "Verified" })

    // Two Possible rows sharing a key must stay two distinct nodes after
    // validation republishes them.
    let possibleRows = [UInt32(4), 8].map { callSite in
        RelationTreeModel.LoadedEdge(
            title: "b", certainty: .possible, dispatch: .direct, symbol: fixture.b,
            path: "main.rs", byteOffset: 20, line: 1, evidence: [],
            exactQuery: ("main.rs", callSite, 1), fuzzyTarget: ("main.rs", 20)
        )
    }
    let validated = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: possibleRows, isTruncated: false) },
        exactResolver: { _, _, _, _ in .completed([]) }
    )
    validated.updateProjectState(.ready(fixture.session, fixture.context))
    validated.setRoot(target: .engine(fixture.a), direction: .calls)
    try #require(await testWaitUntil("possible rows publish") {
        relationTreeFinishedLoading(validated.root)
    })
    var published = false
    validated.onNodeChange = { _ in published = true }
    validated.validatePossible(try relationPossibleRows(in: validated.root))
    try #require(await testWaitUntil("validation published") { published })
    let rows = try relationPossibleRows(in: validated.root)
    #expect(rows.count == 2)
    #expect(Set(rows.map(ObjectIdentifier.init)).count == 2)

    // The same node passed twice must not trap.
    validated.cancelPossibleValidation()
    published = false
    validated.validatePossible([rows[0], rows[0]])
    #expect(await testWaitUntil("repeated-node validation published") { published })
}

@MainActor
@Test
func relationTreeExactMergePreservesPublishedRowOrderAndIdentity() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let exact = RelationAsyncGate()
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(
                edges: [
                    .init(
                        title: "A",
                        certainty: .strong,
                        dispatch: .direct,
                        symbol: fixture.a,
                        path: "main.rs",
                        byteOffset: 10,
                        line: 1,
                        evidence: []
                    ),
                    .init(
                        title: "B",
                        certainty: .possible,
                        dispatch: .dynamicDispatch,
                        symbol: fixture.b,
                        path: "main.rs",
                        byteOffset: 20,
                        line: 1,
                        evidence: []
                    ),
                ],
                isTruncated: false
            )
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .relations(
                [
                    .init(
                        name: "B",
                        location: relationExactLocation(
                            file: "./main.rs",
                            offset: 20
                        ),
                        item: nil,
                        callSites: []
                    ),
                    .init(
                        name: "A",
                        location: relationExactLocation(
                            file: "./main.rs",
                            offset: 10
                        ),
                        item: nil,
                        callSites: []
                    ),
                    .init(
                        name: "C",
                        location: relationExactLocation(
                            file: "./main.rs",
                            offset: 30
                        ),
                        item: nil,
                        callSites: []
                    ),
                ],
                origin: .worktree,
                attribution: relationExactAttribution()
            )
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    let load = model.setRoot(target: .engine(fixture.a), direction: .callers)
    try #require(await testWaitUntil(
        "exact is pending and heuristic rows A, B are published"
    ) {
        exact.isPending
            && relationVisibleEdgeRows(model.root).map(\.title) == ["A", "B"]
    })
    let firstBatch = relationVisibleEdgeRows(model.root)
    let firstA = try #require(firstBatch.first)
    let firstB = try #require(firstBatch.last)

    exact.release()
    await load?.value
    let finalRows = relationVisibleEdgeRows(model.root)

    #expect(finalRows.map(\.title) == ["A", "B", "C"])
    #expect(finalRows[0] === firstA && finalRows[1] === firstB)
    #expect(
        finalRows[0].badge == "Verified"
            && finalRows[0].subtitle?.contains("heuristic also matched") == true
            && finalRows[1].badge == "Verified"
            && finalRows[1].subtitle?.contains("heuristic also matched") == true
    )
    #expect(finalRows.last?.title == "C")
    #expect(
        relationDirectRows(in: model.root).contains { $0 === firstB }
    )
    #expect(model.root?.children?.contains {
        $0.kind == .group
            && $0.children?.contains { $0 === firstB } == true
    } == false)
}

@MainActor
@Test
func relationTreeExactMoveFromPossibleGroupToTopLevelDoesNotRetainStaleGroupRow()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let exact = RelationAsyncGate()
    let possible = RelationTreeModel.LoadedEdge(
        title: "B",
        certainty: .possible,
        dispatch: .direct,
        symbol: fixture.b,
        path: "main.rs",
        byteOffset: 9,
        line: 1,
        evidence: []
    )
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: [possible], isTruncated: false)
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .relations(
                [
                    .init(
                        name: "B",
                        location: relationExactLocation(
                            file: "main.rs",
                            offset: 9
                        ),
                        item: nil,
                        callSites: []
                    ),
                ],
                origin: .worktree,
                attribution: relationExactAttribution()
            )
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    let load = model.setRoot(target: .engine(fixture.a), direction: .references)
    try #require(await testWaitUntil(
        "possible candidate row is published under possible group"
    ) {
        exact.isPending
            && model.root?.children?.contains {
                $0.candidateGroup == .possible
                    && $0.children?.contains { $0.title == "B" } == true
            } == true
    })
    let publishedB = try #require(
        model.root?.children?.compactMap { $0.children ?? [] }
            .flatMap { $0 }.first { $0.title == "B" }
    )

    exact.release()
    await load?.value

    #expect(relationDirectRows(in: model.root).contains {
        $0.title == "B" && $0.badge == "Verified"
    })
    #expect(relationDirectRows(in: model.root).first { $0.title == "B" }
        === publishedB)
    #expect(model.root?.children?.contains {
        $0.kind == .group
            && $0.children?.contains { $0.title == "B" } == true
    } == false)
}

@MainActor
@Test
func relationTreePreservesCorrectedGroupChildIdentityAfterGroupMigration()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let exact = RelationAsyncGate()
    let candidateOffset: UInt32 = 30
    var definitionCalls = 0
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(
                edges: [
                    .init(
                        title: "B",
                        certainty: .possible,
                        dispatch: .direct,
                        symbol: nil,
                        path: "main.rs",
                        byteOffset: candidateOffset,
                        line: 1,
                        evidence: [],
                        candidate: CandidateObservation(
                            target: .occurrence(fixture.b),
                            certainty: .possible,
                            dispatch: .direct,
                            provenance: .fuzzyResolver,
                            completeness: .complete,
                            evidence: []
                        ),
                        exactQuery: ("main.rs", candidateOffset, 1),
                        fuzzyTarget: ("main.rs", candidateOffset)
                    ),
                ],
                isTruncated: false
            )
        },
        exactResolver: { _, offset, _, _ in
            definitionCalls += 1
            return .completed([
                relationExactEntry(file: "main.rs", byteOffset: 3),
            ])
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .unsupported
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    let load = model.setRoot(target: .engine(fixture.a), direction: .references)
    try #require(await testWaitUntil("possible group publishes before exact") {
        exact.isPending
            && relationVisibleEdgeRows(model.root).map(\.title) == ["B"]
    })
    let publishedB = try #require(relationVisibleEdgeRows(model.root).first)

    var validationPublished = false
    model.onNodeChange = { _ in validationPublished = true }
    model.validatePossible(try relationPossibleRows(in: model.root))
    #expect(await testWaitUntil("validation published") { validationPublished })
    #expect(definitionCalls == 1)
    #expect(model.root?.children?.contains { parent in
        parent.kind == .group
            && parent.candidateGroup == .corrected
            && parent.children?.contains { $0 === publishedB } == true
    } == true)
    #expect(publishedB.badge == "Inferred")

    validationPublished = false
    exact.release()
    await load?.value
    #expect(await testWaitUntil("validation published after exact root") { validationPublished })

    let stillInGroup = model.root?.children?.contains { parent in
        parent.kind == .group
            && parent.children?.contains { $0 === publishedB } == true
    } == true
    #expect(stillInGroup)
    #expect(publishedB.badge == "Inferred")
}

@MainActor
@Test
func relationTreeUpgradesRowsInPlaceWithoutCertaintyGroupsInAllDirections()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let traitRoot = try relationTemporaryProject([
        "main.rs": "trait Render { fn render(&self); }",
    ])
    defer { try? FileManager.default.removeItem(at: traitRoot) }
    let traitSession = try ProjectIndexer().index(root: traitRoot)
    let traitContext = relationQueryContext(for: traitSession)
    let trait = try #require(
        traitSession.definitions(of: "Render", context: traitContext).first?.0
    )
    let cases: [
        (
            label: String,
            direction: RelationTreeModel.Direction,
            session: EngineSession,
            context: QueryContext,
            symbol: SymbolOccurrenceID,
            expectedTitle: String
        )
    ] = [
        (
            "callers",
            .callers,
            fixture.session,
            fixture.context,
            fixture.a,
            "No verified callers"
        ),
        (
            "calls",
            .calls,
            fixture.session,
            fixture.context,
            fixture.a,
            "No verified calls"
        ),
        (
            "implementations",
            .implementations,
            traitSession,
            traitContext,
            trait,
            "No verified implementations"
        ),
        (
            "references",
            .references,
            fixture.session,
            fixture.context,
            fixture.a,
            "No verified references"
        ),
    ]

    for testCase in cases {
        let exact = RelationAsyncGate()
        let model = RelationTreeModel(
            loader: { _, _, _, _ in
                .init(edges: [
                    .init(
                        title: "heuristic-first",
                        certainty: .strong,
                        dispatch: .direct,
                        symbol: nil,
                        path: "main.rs",
                        byteOffset: 20,
                        line: 1,
                        evidence: []
                    ),
                ], isTruncated: false)
            },
            exactRelationsResolver: { _, _, _, _, _, _ in
                await exact.wait()
                return .relations([
                    .init(
                        name: "heuristic-first",
                        location: relationExactLocation(
                            file: "main.rs",
                            offset: 20
                        ),
                        item: nil,
                        callSites: []
                    ),
                ], origin: .worktree, attribution: relationExactAttribution())
            }
        )
        model.updateProjectState(.ready(testCase.session, testCase.context))

        let load = model.setRoot(
            target: .engine(testCase.symbol),
            direction: testCase.direction
        )
        try #require(await testWaitUntil(
            "\(testCase.label) publishes heuristic rows while Exact is pending"
        ) {
            exact.isPending
                && relationVisibleEdgeRows(model.root).map(\.title)
                    == ["heuristic-first"]
        })
        let firstTitles = model.root?.children?.map(\.title) ?? []
        let firstRow = try #require(relationVisibleEdgeRows(model.root).first)
        #expect(!firstTitles.contains { $0.hasPrefix("Exact") })

        exact.release()
        await load?.value
        #expect(relationVisibleEdgeRows(model.root).first === firstRow)
        #expect(firstRow.badge == "Verified")
        #expect(model.root?.children?.contains {
            $0.kind == .group
                && ["Strong", "Probable", "Possible"].contains($0.title)
        } == false)
        #expect(!relationSurfaceText(model.root).contains(testCase.expectedTitle))
    }
}

/// Pyright has no implementation query: the server's references to the base
/// confirm the static subclasses whose base name (or the import aliasing it)
/// they land on; the rest stay inferred.
@MainActor
@Test
func relationTreeConfirmsSubclassesByReferencesToTheBase() async throws {
    let files = [
        "base.py": "class Base:\n    pass\n",
        "sub.py": "from base import Base\n\nclass Child(Base):\n    pass\n",
        "alias.py": "from base import Base as B\n\nclass Aliased(B):\n    pass\n",
        "late.py": "from base import Base\n\nclass Unseen(Base):\n    pass\n",
    ]
    let root = try relationTemporaryProject(files)
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root, language: .python)
    let context = relationQueryContext(for: session)
    let base = try #require(session.definitions(of: "Base", context: context).first?.0)
    func offset(_ needle: String, in path: String) throws -> Int {
        let source = try #require(files[path])
        let range = try #require(source.range(of: needle))
        return source.utf8.distance(from: source.startIndex, to: range.lowerBound)
    }
    // Pyright's references to `Base`: the base in `Child(Base)` and the
    // name in `import Base as B`, not `late.py`.
    let references = [
        relationExactLocation(file: "sub.py", offset: try offset("Base):", in: "sub.py")),
        relationExactLocation(file: "alias.py", offset: try offset("Base as", in: "alias.py")),
    ]
    let model = RelationTreeModel(
        loader: { session, context, symbol, _ in
            .init(edges: try session.subtypes(of: symbol, context: context).map { candidate in
                let index = try #require(session.contentForCLI(at: candidate.target.pathID))
                let facet = index.symbols[Int(candidate.target.localIndex)]
                return .init(
                    title: session.names.resolve(facet.nameID),
                    certainty: candidate.certainty,
                    dispatch: candidate.dispatch,
                    symbol: candidate.target,
                    path: session.paths.resolve(candidate.target.pathID),
                    byteOffset: facet.nameRange.lowerBound,
                    line: index.lineTable.lineColumn(at: facet.nameRange.lowerBound)?.line ?? 1,
                    evidence: candidate.evidence
                )
            }, isTruncated: false)
        },
        exactRelationsResolver: { _, _, _, direction, _, _ in
            // tsserver's `implementation` also names the import specifier.
            let found = direction == .references ? references : [references[1]]
            return .relations(found.map {
                .init(name: nil, location: $0, item: nil, callSites: [])
            }, origin: .worktree, attribution: relationExactAttribution())
        }
    )
    model.updateProjectState(.ready(session, context))
    await model.setRoot(target: .engine(base), direction: .implementations)?.value

    let rows = relationVisibleEdgeRows(model.root)
    #expect(rows.map(\.title).sorted() == ["Aliased", "Child", "Unseen"])
    let badges = Dictionary(uniqueKeysWithValues: rows.map { ($0.title, $0.badge ?? "-") })
    #expect(badges["Child"] == "Verified")
    #expect(badges["Aliased"] == "Verified")
    #expect(badges["Unseen"] != nil && badges["Unseen"] != "Verified")
    #expect(!relationSurfaceText(model.root).contains("does not support implementations"))
}

@MainActor
@Test
func relationTreeKeepsFuzzyReferencesWhenExactIsUnsupported() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let exactSession = RelationHierarchyExactSession()
    let coordinator = try relationExactCoordinator(
        fixture: fixture,
        provider: RelationHierarchyExactProvider(session: exactSession)
    )
    coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        generation: fixture.context.generation
    )
    #expect(await testWaitUntil("coordinator.readiness == .ready") { coordinator.readiness == .ready })
    let model = RelationTreeModel()
    model.attachExactCoordinator(coordinator)
    model.updateProjectState(.ready(fixture.session, fixture.context))

    await model.setRoot(
        target: .engine(fixture.b),
        direction: .references
    )?.value

    let references = try relationPossibleRows(in: model.root)
    #expect(try relationVerifiedStatus(in: model.root)
        == "Verified unavailable: server does not support references")
    #expect(!model.hasTruncatedResults)
    #expect(references.count == 1)
    #expect(references.first?.target?.path == "main.rs")
    #expect(exactSession.referenceIncludeDeclarations.isEmpty)
}

@MainActor
@Test
func relationVerifiedBadgeOnlyMarksExactRows() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let model = RelationTreeModel(loader: { _, _, _, _ in
        .init(edges: [
            .init(
                title: "strong",
                certainty: .strong,
                dispatch: .direct,
                symbol: fixture.a,
                path: "main.rs",
                byteOffset: 10,
                line: 1,
                evidence: []
            ),
            .init(
                title: "probable",
                certainty: .probable,
                dispatch: .direct,
                symbol: fixture.a,
                path: "main.rs",
                byteOffset: 11,
                line: 1,
                evidence: []
            ),
            .init(
                title: "possible",
                certainty: .possible,
                dispatch: .direct,
                symbol: fixture.a,
                path: "main.rs",
                byteOffset: 12,
                line: 1,
                evidence: []
            ),
            .init(
                title: "unresolved",
                certainty: .unresolved,
                dispatch: .direct,
                symbol: nil,
                path: "main.rs",
                byteOffset: 13,
                line: 1,
                evidence: []
            ),
            .init(
                title: "exact",
                certainty: .exact,
                dispatch: .direct,
                symbol: fixture.b,
                path: "main.rs",
                byteOffset: 14,
                line: 1,
                evidence: []
            ),
        ], isTruncated: false)
    })
    model.updateProjectState(.ready(fixture.session, fixture.context))

    await model.setRoot(target: .engine(fixture.a), direction: .calls)?.value
    let rows = relationVisibleEdgeRows(model.root)

    #expect(rows.filter { $0.badge == "Verified" }.map(\.title) == ["exact"])
    #expect(rows.filter { $0.title != "exact" }.allSatisfy {
        $0.badge != "Verified"
    })
}

@MainActor
@Test
func relationTreeValidatesLargePossibleResultsInBoundedStableBatches()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let possibleCount = 215
    let edges = (0..<possibleCount).map { index in
        RelationTreeModel.LoadedEdge(
            title: "possible-\(index)",
            certainty: .possible,
            dispatch: .direct,
            symbol: fixture.b,
            path: "main.rs",
            byteOffset: UInt32(index),
            line: 1,
            evidence: [],
            exactQuery: ("main.rs", UInt32(index), 1),
            fuzzyTarget: ("main.rs", UInt32(index))
        )
    }
    var definitionRequests = 0
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: edges, isTruncated: false)
        },
        exactResolver: { file, offset, _, _ in
            definitionRequests += 1
            return .completed([
                relationExactEntry(file: file, byteOffset: offset),
            ])
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(await testWaitUntil("the large Possible result is published") {
        relationTreeFinishedLoading(model.root)
    })
    let rows = try relationPossibleRows(in: model.root)
    let originalIDs = rows.map(ObjectIdentifier.init)
    let originalTitles = rows.map(\.title)
    let batchSize = RelationTreeModel.possibleValidationBatchSize
    let firstBatchStart = ContinuousClock.now

    #expect((20...50).contains(batchSize))
    #expect(definitionRequests == 0)
    model.validatePossible(rows)
    for _ in 0..<100 {
        if definitionRequests >= batchSize { break }
        try? await Task.sleep(for: .milliseconds(10))
    }
    try #require(definitionRequests == batchSize)
    for _ in 0..<100 {
        if rows.filter({ $0.badge == "Verified" }).count >= batchSize {
            break
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
    try #require(rows.filter { $0.badge == "Verified" }.count == batchSize)
    let firstBatchDuration = firstBatchStart.duration(to: .now)
    let firstBatchMilliseconds =
        Double(firstBatchDuration.components.seconds) * 1_000
        + Double(firstBatchDuration.components.attoseconds)
            / 1_000_000_000_000_000

    #expect(definitionRequests < possibleCount)
    var batches = 1
    for lowerBound in stride(
        from: batchSize,
        to: possibleCount,
        by: batchSize
    ) {
        let upperBound = min(lowerBound + batchSize, possibleCount)
        model.validatePossible(Array(rows[lowerBound..<upperBound]))
        batches += 1
        #expect(await testWaitUntil(
            "Possible batch \(batches) is upgraded"
        ) {
            definitionRequests == upperBound
                && rows.prefix(upperBound).allSatisfy {
                    $0.badge == "Verified"
                }
        })
    }

    print(
        "large possible validation requests=\(definitionRequests)"
            + " batches=\(batches)"
            + " batchSize=\(batchSize)"
            + " firstBatchMs=\(firstBatchMilliseconds)"
    )
    #expect(definitionRequests == possibleCount)
    #expect(batches == 7)
    #expect(rows.map(ObjectIdentifier.init) == originalIDs)
    #expect(rows.map(\.title) == originalTitles)
    #expect(rows.allSatisfy { $0.badge == "Verified" })
}

@MainActor
@Test
func relationTreeReconcilesOneDefinitionPerCallSiteWithThreeWayRoles()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let queryOffset: UInt32 = 10
    let unresolved = UnresolvedSymbolRef(
        nameID: fixture.session.names.intern("unknown"),
        hintKind: .member
    )
    func edge(
        _ title: String,
        target: CandidateEndpoint,
        fuzzyOffset: UInt32
    ) -> RelationTreeModel.LoadedEdge {
        let candidate = CandidateObservation(
            target: target,
            certainty: .possible,
            dispatch: .dynamicDispatch,
            provenance: .fuzzyResolver,
            completeness: .complete,
            evidence: []
        )
        return RelationTreeModel.LoadedEdge(
            title: title,
            certainty: .possible,
            dispatch: .dynamicDispatch,
            symbol: nil,
            path: "main.rs",
            byteOffset: fuzzyOffset,
            line: 1,
            evidence: [],
            candidate: candidate,
            exactQuery: ("main.rs", queryOffset, 1),
            fuzzyTarget: ("main.rs", fuzzyOffset)
        )
    }
    var definitionRequests = 0
    let loadedEdges = [
        edge("same", target: .occurrence(fixture.a), fuzzyOffset: 3),
        edge("different", target: .occurrence(fixture.b), fuzzyOffset: 19),
        edge("inconclusive", target: .unresolved(unresolved), fuzzyOffset: 30),
    ]
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: loadedEdges, isTruncated: false)
        },
        exactResolver: { _, _, _, _ in
            definitionRequests += 1
            return .completed([
                relationExactEntry(file: "main.rs", byteOffset: 3),
            ])
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(await testWaitUntil("candidate rows published") {
        relationTreeFinishedLoading(model.root)
    })
    let candidates = try relationPossibleRows(in: model.root)
    let translatedGroup = try #require(model.root?.children?.first { $0.candidateGroup == .possible })
    translatedGroup.title = "可能的匹配（任意译文）"
    model.validatePossible(candidates)
    #expect(await testWaitUntil("three-way reconciliation published") {
        relationDirectRows(in: model.root).contains { $0.title == "same" }
            && model.root?.children?.contains {
                $0.kind == .group
                    && $0.title == "Show corrected candidate (1)"
            } == true
    })

    let direct = relationDirectRows(in: model.root)
    let possible = try relationPossibleRows(in: model.root)
    let corrected = try #require(model.root?.children?.first {
        $0.kind == .group && $0.title == "Show corrected candidate (1)"
    }?.children)
    let reconciliation = try #require(
        relationFirstReconciliation(in: model)
    )
    #expect(definitionRequests == 1)
    #expect(model.root?.children?.first { $0.candidateGroup == .possible } === translatedGroup)
    #expect(translatedGroup.children?.count == 1)
    #expect(direct.map(\.title) == ["same"])
    #expect(direct.first?.badge == "Verified")
    #expect(direct.first?.explanation?.reconciliationRefs.count == 3)
    #expect(possible.map(\.title) == ["inconclusive"])
    #expect(possible.first?.badge == "Inferred")
    #expect(corrected.map(\.title) == ["different"])
    #expect(corrected.first?.modifiers.contains("Conflict/Corrected") == true)
    #expect(corrected.first?.correctedModifier == localized("model.relation.corrected"))
    #expect(reconciliation.roles.count == 3)
    #expect(reconciliation.roles.contains {
        if case .corroborated(candidateIndex: 0, targetIndex: 0) = $0 {
            return true
        }
        return false
    })
    #expect(reconciliation.roles.contains {
        if case .correctedCandidate(candidateIndex: 1) = $0 { return true }
        return false
    })
    #expect(reconciliation.roles.contains {
        if case .inconclusiveCandidate(candidateIndex: 2) = $0 { return true }
        return false
    })
}

@Test
func relationTargetComparisonIsConservative() throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    #expect(RelationTreeModel.compare(
        candidate: .candidate(.occurrence(fixture.a)),
        exact: ExactTarget(location: relationExactLocation(
            file: "main.rs",
            offset: 3
        )),
        in: fixture.session
    ) == .same)
    #expect(RelationTreeModel.compare(
        candidate: .candidate(.occurrence(fixture.a)),
        exact: ExactTarget(location: relationExactLocation(
            file: "main.rs",
            offset: 19
        )),
        in: fixture.session
    ) == .different)
    #expect(RelationTreeModel.compare(
        candidate: .candidate(.occurrence(fixture.a)),
        exact: ExactTarget(location: relationExactLocation(
            file: "/dependency/src/lib.rs",
            offset: 3
        )),
        in: fixture.session
    ) == .notComparable)
}

@MainActor
@Test
func relationTreeEmptyDefinitionIsNeutralForEveryCandidate() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    var definitionRequests = 0
    let edges = [fixture.a, fixture.b].enumerated().map { index, symbol in
        RelationTreeModel.LoadedEdge(
            title: "candidate-\(index)",
            certainty: .possible,
            dispatch: .direct,
            symbol: symbol,
            path: "main.rs",
            byteOffset: UInt32(index + 3),
            line: 1,
            evidence: [],
            candidate: CandidateObservation(
                target: .occurrence(symbol),
                certainty: .possible,
                dispatch: .direct,
                provenance: .fuzzyResolver,
                completeness: .complete,
                evidence: []
            ),
            exactQuery: ("main.rs", 10, 1),
            fuzzyTarget: ("main.rs", UInt32(index + 3))
        )
    }
    let model = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: edges, isTruncated: false) },
        exactResolver: { _, _, _, _ in
            definitionRequests += 1
            return .completed([])
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(await testWaitUntil("candidate rows published") {
        relationTreeFinishedLoading(model.root)
    })
    model.validatePossible(try relationPossibleRows(in: model.root))
    #expect(await testWaitUntil("empty definition reconciliation published") {
        relationFirstReconciliation(in: model) != nil
    })

    let possible = try relationPossibleRows(in: model.root)
    let roles = try #require(
        relationFirstReconciliation(in: model)
    ).roles
    #expect(definitionRequests == 1)
    #expect(possible.map(\.badge) == ["Inferred", "Inferred"])
    #expect(model.root?.children?.contains {
        $0.candidateGroup == .corrected
    } == false)
    #expect(roles.count == 2)
    #expect(roles.allSatisfy {
        if case .notCorroboratedCandidate = $0 { return true }
        return false
    })
}

@MainActor
@Test
func relationTreeShowsEveryDistinctProviderTargetForAConflict() async throws {
    let root = try relationTemporaryProject([
        "main.rs": "fn a() {}\nfn b() {}\nfn c() {}\n",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = relationQueryContext(for: session)
    let a = try #require(session.definitions(of: "a", context: context).first?.0)
    let c = try #require(session.definitions(of: "c", context: context).first?.0)
    let candidate = CandidateObservation(
        target: .occurrence(c),
        certainty: .possible,
        dispatch: .direct,
        provenance: .fuzzyResolver,
        completeness: .complete,
        evidence: []
    )
    let edge = RelationTreeModel.LoadedEdge(
        title: "c",
        certainty: .possible,
        dispatch: .direct,
        symbol: c,
        path: "main.rs",
        byteOffset: 23,
        line: 3,
        evidence: [],
        candidate: candidate,
        exactQuery: ("main.rs", 30, 3),
        fuzzyTarget: ("main.rs", 23)
    )
    var definitionRequests = 0
    let model = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: [edge], isTruncated: false) },
        exactResolver: { _, _, _, _ in
            definitionRequests += 1
            return .completed([
                relationExactEntry(file: "main.rs", byteOffset: 3),
                relationExactEntry(file: "main.rs", byteOffset: 3),
                relationExactEntry(file: "main.rs", byteOffset: 13),
            ])
        }
    )
    model.updateProjectState(.ready(session, context))
    model.setRoot(target: .engine(a), direction: .calls)
    #expect(await testWaitUntil("candidate row published") {
        relationTreeFinishedLoading(model.root)
    })
    model.validatePossible(try relationPossibleRows(in: model.root))
    #expect(await testWaitUntil("provider targets and corrected group published") {
        relationDirectRows(in: model.root).count == 2
            && model.root?.children?.contains {
                $0.title == "Show corrected candidate (1)"
            } == true
    })

    #expect(definitionRequests == 1)
    #expect(Set(relationDirectRows(in: model.root).map(\.title)) == ["a", "b"])
    #expect(model.root?.children?.first {
        $0.title == "Show corrected candidate (1)"
    }?.children?.map(\.title) == ["c"])
    let roles = try #require(
        relationFirstReconciliation(in: model)
    ).roles
    #expect(roles.contains {
        if case .correctedCandidate(candidateIndex: 0) = $0 { return true }
        return false
    })
    #expect(roles.filter {
        if case .providerOnly = $0 { return true }
        return false
    }.count == 3)
}

@MainActor
@Test
func relationTreeSwitchStopsQueuedPossibleValidationBeforeProviderEntry()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let edges = (0..<64).map { index in
        RelationTreeModel.LoadedEdge(
            title: "possible-\(index)",
            certainty: .possible,
            dispatch: .direct,
            symbol: fixture.b,
            path: "main.rs",
            byteOffset: UInt32(index),
            line: 1,
            evidence: [],
            exactQuery: ("main.rs", UInt32(index), 1),
            fuzzyTarget: ("main.rs", UInt32(index))
        )
    }
    let receiver = QueuedPossibleDefinitionReceiver()
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: edges, isTruncated: false)
        },
        exactResolver: { file, offset, _, batch in
            await receiver.definition(
                file: file,
                byteOffset: offset,
                batch: batch
            )
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(await testWaitUntil("Possible rows are published before validation") {
        relationTreeFinishedLoading(model.root)
    })
    let rows = try relationPossibleRows(in: model.root)

    model.validatePossible(rows)
    #expect(await testWaitUntil("one Possible request enters the fake provider") {
        await receiver.actualRequestCount == 1
    })
    model.setRoot(target: .engine(fixture.b), direction: .callers)
    await receiver.release()
    #expect(await testWaitUntil("the stale Possible batch drains") {
        await receiver.completedCount
            == RelationTreeModel.possibleValidationBatchSize
    })
    let countAfterSwitch = await receiver.actualRequestCount
    try? await Task.sleep(for: .milliseconds(50))

    print(
        "cancelled possible batch attempts=\(await receiver.attemptCount)"
            + " actualAtSwitch=\(countAfterSwitch)"
            + " actualAfterDrain=\(await receiver.actualRequestCount)"
    )
    #expect(await receiver.attemptCount
        == RelationTreeModel.possibleValidationBatchSize)
    #expect(countAfterSwitch == 1)
    #expect(await receiver.actualRequestCount == countAfterSwitch)
}

@MainActor
@Test
func relationRootResetsContextExactUpgradeBatchBeforeExactResolverEnters()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let contextGate = ContextExactUpgradeGate()
    let resolverCandidate = ResolutionCandidate(
        target: fixture.b,
        certainty: .strong,
        dispatch: .direct,
        provenance: .fuzzyResolver,
        completeness: .complete,
        evidence: []
    )
    let context = ContextWindowModel(
        { _, _, _, _ in
            [resolverCandidate]
        },
        exactResolver: { _, _, _, batch in
            await contextGate.wait(file: "main.rs", offset: 0, batch: batch)
        }
    )
    context.updateProjectState(
        ProjectState.ready(fixture.session, fixture.context),
        root: fixture.root
    )
    context.tokenClicked(file: "main.rs", offset: 9)
    #expect(await testWaitUntil("context exact batch reaches fake") { await contextGate.entered })

    let exactBatches = BatchProbe()
    let model = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: [], isTruncated: false) },
        exactRelationsResolver: { _, _, _, _, _, batch in
            exactBatches.record(batch)
            return .relations([], origin: .worktree, attribution: relationExactAttribution())
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    model.onContextsReset = {
        context.cancelExactUpgrade()
    }
    model.setRoot(target: .engine(fixture.a), direction: .references)
    #expect(await testWaitUntil("relation exact resolver entered") { exactBatches.completed })
    #expect(await testWaitUntil("context exact upgrade batch cancelled") { await contextGate.isCancelled })
}

@MainActor
@Test
func relationTreeStartsHeuristicAndRootExactQueriesConcurrently() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let loader = FakeRelationLoader(
        responses: [
            fixture.a: .init(edges: [], isTruncated: false),
        ],
        gated: [fixture.a]
    )
    let exact = RelationAsyncGate()
    let model = RelationTreeModel(
        loader: loader.load,
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .unsupported
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    let load = model.setRoot(target: .engine(fixture.a), direction: .calls)
    let overlapped = await testWaitUntil(
        "heuristic and root Exact queries are both pending"
    ) {
        await loader.isPending(fixture.a) && exact.isPending
    }
    await loader.release(fixture.a)
    if !exact.isPending {
        _ = await testWaitUntil("root Exact query is pending") { exact.isPending }
    }
    exact.release()
    await load?.value

    #expect(overlapped)
}

@MainActor
@Test
func relationAsyncGateLatchesReleaseBeforeWait() async {
    let gate = RelationAsyncGate()

    gate.release()
    await gate.wait()

    #expect(!gate.isPending)
}

@MainActor
@Test
func relationTreeLoadReturnsWhenGenerationChangesWithBothQueriesPending()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let loader = FakeRelationLoader(
        responses: [
            fixture.a: .init(edges: [], isTruncated: false),
        ],
        gated: [fixture.a]
    )
    let exact = RelationAsyncGate()
    let model = RelationTreeModel(
        loader: loader.load,
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .unsupported
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    let load = try #require(
        model.setRoot(target: .engine(fixture.a), direction: .calls)
    )
    try #require(await testWaitUntil(
        "both relation queries are pending before generation changes"
    ) {
        await loader.isPending(fixture.a) && exact.isPending
    })
    model.updateProjectState(.ready(fixture.session, fixture.context))
    await load.value
    await loader.release(fixture.a)
    exact.release()
}

@MainActor
@Test
func relationTreeKeepsFastRowsAndReturnsAtTheQueryDeadline() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let exact = RelationAsyncGate()
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: [
                .init(
                    title: "heuristic-first",
                    certainty: .strong,
                    dispatch: .direct,
                    symbol: fixture.b,
                    path: "main.rs",
                    byteOffset: 20,
                    line: 1,
                    evidence: []
                ),
            ], isTruncated: false)
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .unsupported
        },
        queryTimeout: .milliseconds(50)
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    let load = try #require(
        model.setRoot(target: .engine(fixture.a), direction: .calls)
    )
    try #require(await testWaitUntil(
        "fast heuristic rows publish while root Exact is pending"
    ) {
        exact.isPending
            && relationVisibleEdgeRows(model.root).map(\.title)
                == ["heuristic-first"]
    })
    await load.value
    exact.release()

    #expect(relationVisibleEdgeRows(model.root).map(\.title) == ["heuristic-first"])
    #expect(model.root?.children?.contains { $0.kind == .loading } == false)
}

@MainActor
@Test
func relationTreePublishesHeuristicRowsBeforeRootExactFinishes() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let exact = RelationAsyncGate()
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: [
                .init(
                    title: "heuristic-first",
                    certainty: .strong,
                    dispatch: .direct,
                    symbol: fixture.b,
                    path: "main.rs",
                    byteOffset: 20,
                    line: 1,
                    evidence: []
                ),
            ], isTruncated: false)
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .unsupported
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    let load = model.setRoot(target: .engine(fixture.a), direction: .calls)
    let publishedWhileExactWasPending = await testWaitUntil(
        "heuristic rows publish before root Exact finishes"
    ) {
        exact.isPending
            && relationDirectRows(in: model.root).map(\.title)
                == ["heuristic-first"]
    }
    exact.release()
    await load?.value

    #expect(publishedWhileExactWasPending)
}

@MainActor
@Test
func relationTreeFreezesExactFirstRowOrderWhenHeuristicArrives() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let loader = FakeRelationLoader(
        responses: [
            fixture.a: .init(
                edges: [
                    .init(
                        title: "A",
                        certainty: .strong,
                        dispatch: .direct,
                        symbol: fixture.a,
                        path: "main.rs",
                        byteOffset: 10,
                        line: 1,
                        evidence: []
                    ),
                    .init(
                        title: "B",
                        certainty: .strong,
                        dispatch: .direct,
                        symbol: fixture.b,
                        path: "main.rs",
                        byteOffset: 20,
                        line: 1,
                        evidence: []
                    ),
                    .init(
                        title: "D",
                        certainty: .strong,
                        dispatch: .direct,
                        symbol: nil,
                        path: "main.rs",
                        byteOffset: 40,
                        line: 1,
                        evidence: [],
                        candidate: CandidateObservation(
                            target: .occurrence(fixture.b),
                            certainty: .strong,
                            dispatch: .direct,
                            provenance: .fuzzyResolver,
                            completeness: .complete,
                            evidence: []
                        )
                    ),
                ],
                isTruncated: false
            ),
        ],
        gated: [fixture.a]
    )
    let model = RelationTreeModel(
        loader: loader.load,
        exactRelationsResolver: { _, _, _, _, _, _ in
            .relations([
                .init(
                    name: "B",
                    location: relationExactLocation(file: "main.rs", offset: 20),
                    item: nil,
                    callSites: []
                ),
                .init(
                    name: "A",
                    location: relationExactLocation(file: "main.rs", offset: 10),
                    item: nil,
                    callSites: []
                ),
            ], origin: .worktree, attribution: relationExactAttribution())
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    let load = model.setRoot(target: .engine(fixture.a), direction: .callers)
    #expect(await testWaitUntil(
        "exact-first rows preserve returned order while heuristic is pending"
    ) {
        await loader.isPending(fixture.a)
            && relationRows(withBadge: "Verified", in: model.root)
                .map { $0.target?.byteOffset } == [20, 10]
    })
    let exactFirstContext = try #require(
        model.relationQueryContexts.values.first
    )
    guard case .pending = exactFirstContext.candidateQuery,
          case .completed(.completed(_, .worktree, .bestEffort)) =
            exactFirstContext.exactQuery
    else {
        Issue.record("Exact-first publication must retain pending candidate state")
        return
    }
    #expect(relationRows(withBadge: "Verified", in: model.root).allSatisfy {
        if case .verificationOnly = $0.explanation?.primaryTrace { return true }
        return false
    })
    await loader.release(fixture.a)
    await load?.value

    #expect(relationRows(withBadge: "Verified", in: model.root)
        .map { $0.target?.byteOffset } == [20, 10])
    #expect(relationDirectRows(in: model.root).last?.title == "D")
    #expect(relationRows(withBadge: "Verified", in: model.root).allSatisfy {
        if case .corroborated = $0.explanation?.primaryTrace { return true }
        return false
    })
    #expect({
        if case .candidateOnly = relationDirectRows(in: model.root).last?
            .explanation?.primaryTrace
        {
            return true
        }
        return false
    }())
}

@MainActor
@Test
func relationTreeExpandIsIdempotentWhileLoading() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let fake = FakeRelationLoader(
        responses: [fixture.a: .init(edges: [], isTruncated: false)],
        gated: [fixture.a]
    )
    let model = RelationTreeModel(loader: fake.load)
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(model.root?.children?.first?.kind == .loading)
    #expect(await testWaitUntil("await fake.isPending(fixture.a)") { await fake.isPending(fixture.a) })
    let root = try #require(model.root)
    await model.expand(root)
    await model.expand(root)

    #expect(await fake.count(for: fixture.a) == 1)
    await fake.release(fixture.a)
    #expect(await testWaitUntil("relationTreeFinishedLoading(model.root)") { relationTreeFinishedLoading(model.root) })
}

@MainActor
@Test
func relationTreeDiscardsLateResultAfterChangingRoot() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let oldEdge = RelationTreeModel.LoadedEdge(
        title: "stale",
        certainty: .strong,
        dispatch: .direct,
        symbol: fixture.b,
        path: "main.rs",
        byteOffset: 0,
        line: 1,
        evidence: []
    )
    let newEdge = RelationTreeModel.LoadedEdge(
        title: "fresh",
        certainty: .strong,
        dispatch: .direct,
        symbol: fixture.a,
        path: "main.rs",
        byteOffset: 0,
        line: 1,
        evidence: []
    )
    let fake = FakeRelationLoader(
        responses: [
            fixture.a: .init(edges: [oldEdge], isTruncated: false),
            fixture.b: .init(edges: [newEdge], isTruncated: false),
        ],
        gated: [fixture.a]
    )
    let model = RelationTreeModel(loader: fake.load)
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(await testWaitUntil("await fake.isPending(fixture.a)") { await fake.isPending(fixture.a) })
    model.setRoot(target: .engine(fixture.b), direction: .calls)
    #expect(await testWaitUntil("relationDirectRows(in: model.root).first?.title == \"fresh\"") {
        relationDirectRows(in: model.root).first?.title == "fresh"
    })
    await fake.release(fixture.a)
    for _ in 0..<10 { await Task.yield() }

    #expect(model.root?.title == "b")
    #expect(relationDirectRows(in: model.root).first?.title == "fresh")
}

@MainActor
@Test
func relationTreeSwitchingRootsStopsStaleExactRequestsBeforeProviderEntry()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let session = QueuedRelationExactSession()
    defer { session.releaseFirstRequest() }
    let coordinator = try relationExactCoordinator(
        fixture: fixture,
        provider: QueuedRelationExactProvider(session: session)
    )
    coordinator.prepare(
        projectURL: fixture.root,
        revision: nil,
        generation: fixture.context.generation
    )
    #expect(await testWaitUntil("coordinator.readiness == .ready") {
        coordinator.readiness == .ready
    })
    let model = RelationTreeModel(loader: { _, _, _, _ in
        .init(edges: [], isTruncated: false)
    })
    model.attachExactCoordinator(coordinator)
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .callers)
    #expect(await testWaitUntil("first Exact request entered the provider") {
        session.actualRequestCount == 1
    })
    model.setRoot(target: .engine(fixture.b), direction: .callers)
    #expect(await testWaitUntil("second Exact batch reached the provider boundary") {
        session.attemptCount == 2
    })
    model.setRoot(target: .engine(fixture.a), direction: .callers)
    #expect(await testWaitUntil("third Exact batch reached the provider boundary") {
        session.attemptCount == 3
    })
    let finalLoad = model.setRoot(
        target: .engine(fixture.b),
        direction: .callers
    )
    #expect(await testWaitUntil("fourth Exact batch reached the provider boundary") {
        session.attemptCount == 4
    })

    session.releaseFirstRequest()
    await finalLoad?.value
    #expect(await testWaitUntil("only the current Exact batch enters the provider") {
        session.activeAttemptCount == 0
    })

    print(
        "relation batch requests switches=3"
            + " attempts=\(session.attemptCount)"
            + " actual=\(session.actualRequestCount)"
            + " maxConcurrent=\(session.maximumActiveAttemptCount)"
    )
    #expect(session.actualRequestCount == 2)
    #expect(
        session.maximumActiveAttemptCount
            <= ExactRequestBatch.maximumConcurrentRequests
    )
}

@MainActor
@Test
func relationTreeDiscardsStaleProjectReferencesAfterGenerationChange() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let stale = RelationTreeModel.LoadedEdge(
        title: "stale-reference",
        certainty: .possible,
        dispatch: .direct,
        symbol: nil,
        path: "main.rs",
        byteOffset: 0,
        line: 1,
        evidence: []
    )
    let fake = FakeRelationLoader(
        responses: [
            fixture.a: .init(edges: [stale], isTruncated: false),
        ],
        gated: [fixture.a]
    )
    let model = RelationTreeModel(loader: fake.load)
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .references)
    #expect(await testWaitUntil("await fake.isPending(fixture.a)") {
        await fake.isPending(fixture.a)
    })
    model.updateProjectState(.ready(fixture.session, fixture.context))
    await fake.release(fixture.a)
    for _ in 0..<10 { await Task.yield() }

    #expect(model.root == nil)
}

@MainActor
@Test
func relationTreeDiscardsStaleProjectReferencesAfterProfileChangeAtSameGeneration()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let stale = RelationTreeModel.LoadedEdge(
        title: "stale-reference",
        certainty: .possible,
        dispatch: .direct,
        symbol: nil,
        path: "main.rs",
        byteOffset: 0,
        line: 1,
        evidence: []
    )
    let fake = FakeRelationLoader(
        responses: [
            fixture.a: .init(edges: [stale], isTruncated: false),
        ],
        gated: [fixture.a]
    )
    let model = RelationTreeModel(loader: fake.load)
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .references)
    #expect(await testWaitUntil("await fake.isPending(fixture.a)") { await fake.isPending(fixture.a) })
    let secondSession = fixture.session.reprofiled(featureSelection: .allFeatures)
    let nextContext = QueryContext(
        snapshotID: fixture.context.snapshotID,
        analysisProfileID: secondSession.analysisProfile.id,
        generation: fixture.context.generation
    )
    model.updateProjectState(.ready(secondSession, nextContext))
    await fake.release(fixture.a)
    #expect(await testWaitUntil("fake completed stale project reference load") {
        await fake.hasCompleted(fixture.a)
    })

    #expect(model.root == nil)
}

@MainActor
@Test
func relationTreeCapsEachExpansionAtFiveHundredEdges() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let edges = (0...500).map {
        RelationTreeModel.LoadedEdge(
            title: "edge-\($0)",
            certainty: .strong,
            dispatch: .direct,
            symbol: nil,
            path: "main.rs",
            byteOffset: UInt32($0),
            line: 1,
            evidence: []
        )
    }
    let fake = FakeRelationLoader(
        responses: [fixture.a: .init(edges: edges, isTruncated: false)]
    )
    let model = RelationTreeModel(loader: fake.load)
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .callers)
    #expect(await testWaitUntil("relationTreeFinishedLoading(model.root)") { relationTreeFinishedLoading(model.root) })

    #expect(relationDirectRows(in: model.root).count == 500)
    #expect(model.root?.children?.last?.kind == .truncated)
    #expect(model.root?.children?.last?.title
        == "Showing first 500 of 501 relations")
    #expect(model.hasTruncatedResults)
    #expect(model.heuristicCandidateCount == 501)
}

@MainActor
@Test
func m10AmbiguityTrapKeepsNameOnlyTruncatedCandidateInferred() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let methodName = fixture.session.names.intern("poll")
    let model = RelationTreeModel(loader: { _, _, _, _ in
        .init(
            edges: [RelationTreeModel.LoadedEdge(
                title: "poll",
                certainty: .possible,
                dispatch: .dynamicDispatch,
                symbol: nil,
                path: "src/task.rs",
                byteOffset: 7,
                line: 1,
                evidence: [.methodNameOnly(nameID: methodName)]
            )],
            isTruncated: true
        )
    })
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .calls)
    #expect(await testWaitUntil("relationTreeFinishedLoading(model.root)") {
        relationTreeFinishedLoading(model.root)
    })
    let candidate = try #require(relationVisibleEdgeRows(model.root).first)
    let surface = relationSurfaceText(model.root)

    #expect(candidate.badge == "Inferred")
    #expect(candidate.subtitle == "dynamic · name match only")
    #expect(surface.contains("Results truncated upstream"))
    #expect(relationVisibleEdgeRows(model.root).allSatisfy { $0.badge != "Verified" })
    #expect(!surface.localizedCaseInsensitiveContains("unique target"))
}

@Test
func m10NarrativeKeepsBothCompletenessLevelsIndependent() throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let contextID = RelationQueryContextID()
    func clauses(_ completeness: Completeness) -> [NarrativeClause] {
        let candidate = CandidateObservation(
            target: .occurrence(fixture.a),
            certainty: .probable,
            dispatch: .direct,
            provenance: .fuzzyResolver,
            completeness: completeness,
            evidence: [.receiverType(nameID: fixture.session.names.intern("Self"))]
        )
        return narrativeClauses(
            for: RelationRowExplanation(
                primaryTrace: .candidateOnly(candidate),
                contextID: contextID
            ),
            context: RelationQueryContext(
                candidateQuery: .completed(RelationSetObservation(
                    completeness: .complete,
                    returnedCount: 1
                )),
                exactQuery: .pending
            )
        )
    }

    let partial = clauses(.partial)
    let complete = clauses(.complete)
    #expect(partial.count == 4)
    #expect(complete.count == 4)
    #expect(partial.contains {
        if case .candidateCompleteness(.partial) = $0 { return true }
        return false
    })
    #expect(complete.contains {
        if case .candidateCompleteness(.complete) = $0 { return true }
        return false
    })
    #expect(partial.contains {
        if case .candidateRelationSet(let observation) = $0,
           case .complete = observation.completeness
        {
            return true
        }
        return false
    })
    #expect(partial.map(renderLocalized) != complete.map(renderLocalized))
}

@Test
func m10NarrativeDistinguishesConflictNonCorroborationAndInconclusive()
    throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let contextID = RelationQueryContextID()
    let reconciliationID = ReconciliationID()
    let candidate = CandidateObservation(
        target: .occurrence(fixture.a),
        certainty: .possible,
        dispatch: .dynamicDispatch,
        provenance: .fuzzyResolver,
        completeness: .complete,
        evidence: []
    )
    let context = RelationQueryContext(
        candidateQuery: .completed(RelationSetObservation(
            completeness: .complete,
            returnedCount: 1
        )),
        exactQuery: .completed(.completed(
            attribution: relationExactAttribution(),
            origin: .worktree,
            exhaustiveness: .bestEffort
        ))
    )
    func reference(_ role: ReconciliationRole) -> ReconciliationRef {
        ReconciliationRef(
            contextID: contextID,
            reconciliationID: reconciliationID,
            role: role
        )
    }
    let conflictRef = reference(.correctedCandidate(candidateIndex: 0))
    let conflict = narrativeClauses(
        for: RelationRowExplanation(
            primaryTrace: .conflict(
                candidate: candidate,
                reconciliation: conflictRef
            ),
            contextID: contextID,
            reconciliationRefs: [conflictRef]
        ),
        context: context
    )
    let notCorroborated = narrativeClauses(
        for: RelationRowExplanation(
            primaryTrace: .candidateOnly(candidate),
            contextID: contextID
        ),
        context: context
    )
    let inconclusiveRef = reference(.inconclusiveCandidate(candidateIndex: 0))
    let inconclusive = narrativeClauses(
        for: RelationRowExplanation(
            primaryTrace: .candidateOnly(candidate),
            contextID: contextID,
            reconciliationRefs: [inconclusiveRef]
        ),
        context: context
    )

    #expect(conflict.contains { if case .conflict = $0 { true } else { false } })
    #expect(notCorroborated.contains {
        if case .notCorroborated = $0 { true } else { false }
    })
    #expect(inconclusive.contains {
        if case .inconclusive = $0 { true } else { false }
    })
    #expect(Set([
        conflict.map(renderLocalized).last,
        notCorroborated.map(renderLocalized).last,
        inconclusive.map(renderLocalized).last,
    ].compactMap { $0 }).count == 3)
}

@MainActor
@Test
func relationTreeCapsExactRelationsAndReportsTheirTrueTotal() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let relations = (0...500).map {
        ExactCoordinator.Relation(
            name: "exact-\($0)",
            location: relationExactLocation(file: "dependency.rs", offset: $0),
            item: nil,
            callSites: []
        )
    }
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: [], isTruncated: false)
        },
        exactRelationsResolver: { _, _, _, _, _, _ in
            .relations(relations, origin: .worktree, attribution: relationExactAttribution())
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))

    model.setRoot(target: .engine(fixture.a), direction: .callers)
    #expect(await testWaitUntil("relationTreeFinishedLoading(model.root)") { relationTreeFinishedLoading(model.root) })

    #expect(relationRows(withBadge: "Verified", in: model.root).count == 500)
    #expect(model.root?.children?.last?.kind == .truncated)
    #expect(model.root?.children?.last?.title
        == "Showing first 500 of 501 relations")
}

private enum RelationTestError: Error {
    case expected
}

private final class RelationHierarchyExactProvider: ExactProvider, @unchecked Sendable {
    let language: LanguageID = .rust
    let capabilities: ExactCapabilities = [.callHierarchy, .references]
    let toolVersion = "relation-hierarchy-fake-1"
    private let session: RelationHierarchyExactSession
    private let environment: ExactAnalysisEnvironment

    init(
        session: RelationHierarchyExactSession,
        environment: ExactAnalysisEnvironment = exactTestEnvironment()
    ) {
        self.session = session
        self.environment = environment
    }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        session.attribution = ExactAttribution(
            provider: "relation-hierarchy-fake",
            toolVersion: toolVersion,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint,
            featureSelection: profile.featureSelection,
            environment: ExactAnalysisEnvironment(
                trustMode: trustMode,
                limitations: environment.limitations
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        return session
    }
}

private final class RelationRotatingExactProvider: ExactProvider, @unchecked Sendable {
    let language: LanguageID = .rust
    let capabilities: ExactCapabilities = [.callHierarchy, .references]
    let toolVersion = "relation-rotating-fake-1"
    private let lock = NSLock()
    private let sessions: [RelationHierarchyExactSession]
    private var nextSession = 0

    init(sessions: [RelationHierarchyExactSession]) {
        self.sessions = sessions
    }

    var prepareCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return nextSession
    }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        lock.lock()
        let index = min(nextSession, sessions.count - 1)
        nextSession += 1
        let session = sessions[index]
        lock.unlock()
        session.attribution = ExactAttribution(
            provider: "relation-rotating-fake",
            toolVersion: toolVersion,
            configFingerprint: profile.configFingerprint,
            environmentFingerprint: profile.environmentFingerprint,
            featureSelection: profile.featureSelection,
            environment: ExactAnalysisEnvironment(
                trustMode: trustMode,
                limitations: []
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        )
        return session
    }
}

private final class RelationHierarchyExactSession: ExactSession, @unchecked Sendable {
    let negotiatedCapabilities: ExactCapabilities
    let readiness: ExactReadiness = .ready
    var attribution = relationExactAttribution()
    private let condition = NSCondition()
    private var blockIncoming: Bool
    private var blockReferences: Bool
    private var didStartIncoming = false
    private var didStartReferences = false
    private let referenceLocations: [ExactLocation]?
    private var storedReferenceIncludeDeclarations: [Bool] = []

    private let root = relationCallItem(name: "a", file: "main.rs", offset: 3)
    private let dependency = relationCallItem(
        name: "dependency_caller",
        file: "/dependency/src/lib.rs",
        offset: 10
    )
    private let top = relationCallItem(
        name: "top_level_caller",
        file: "/dependency/src/top.rs",
        offset: 20
    )

    init(
        blockIncoming: Bool = false,
        blockReferences: Bool = false,
        referenceLocations: [ExactLocation]? = nil
    ) {
        self.blockIncoming = blockIncoming
        self.blockReferences = blockReferences
        self.referenceLocations = referenceLocations
        negotiatedCapabilities = referenceLocations == nil
            ? [.callHierarchy]
            : [.callHierarchy, .references]
    }

    var incomingStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return didStartIncoming
    }

    var referencesStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return didStartReferences
    }

    func definition(
        file: String,
        byteOffset: Int
    ) throws -> ExactDefinitionQueryResult { .completed([]) }

    func implementations(
        file: String,
        byteOffset: Int
    ) throws -> [ExactLocation]? {
        nil
    }

    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool
    ) throws -> [ExactLocation]? {
        condition.lock()
        storedReferenceIncludeDeclarations.append(includeDeclaration)
        if blockReferences {
            didStartReferences = true
            condition.broadcast()
            let deadline = Date().addingTimeInterval(120)
            while blockReferences, condition.wait(until: deadline) {}
            if blockReferences { Issue.record("Hang fuse expired waiting for blockReferences release") }
        }
        condition.unlock()
        return referenceLocations
    }

    var referenceIncludeDeclarations: [Bool] {
        condition.lock()
        defer { condition.unlock() }
        return storedReferenceIncludeDeclarations
    }

    func prepareCallHierarchy(
        file: String,
        byteOffset: Int
    ) throws -> [ExactCallHierarchyItem]? {
        [root]
    }

    func incomingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? {
        condition.lock()
        if blockIncoming {
            didStartIncoming = true
            condition.broadcast()
            let deadline = Date().addingTimeInterval(120)
            while blockIncoming, condition.wait(until: deadline) {}
            if blockIncoming { Issue.record("Hang fuse expired waiting for blockIncoming release") }
        }
        condition.unlock()
        return switch item.name {
        case root.name:
            [ExactCallRelation(
                item: dependency,
                callSites: [relationExactLocation(file: "main.rs", offset: 5)]
            )]
        case dependency.name:
            [ExactCallRelation(
                item: top,
                callSites: [relationExactLocation(
                    file: "/dependency/src/lib.rs",
                    offset: 30
                )]
            )]
        default:
            []
        }
    }

    func outgoingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? {
        []
    }

    func cancel() {}
    func close() {}

    func releaseIncoming() {
        condition.lock()
        blockIncoming = false
        condition.broadcast()
        condition.unlock()
    }

    func releaseReferences() {
        condition.lock()
        blockReferences = false
        condition.broadcast()
        condition.unlock()
    }
}

private final class QueuedRelationExactSession: ExactSession, @unchecked Sendable {
    let negotiatedCapabilities: ExactCapabilities = [.callHierarchy]
    let readiness: ExactReadiness = .ready
    var attribution = relationExactAttribution()

    private let stateLock = NSLock()
    private let operationLock = NSLock()
    private let firstRequestCondition = NSCondition()
    private var firstRequestReleased = false
    private var attempts = 0
    private var actualRequests = 0
    private var activeAttempts = 0
    private var maximumActiveAttempts = 0

    var attemptCount: Int { locked { attempts } }
    var actualRequestCount: Int { locked { actualRequests } }
    var activeAttemptCount: Int { locked { activeAttempts } }
    var maximumActiveAttemptCount: Int { locked { maximumActiveAttempts } }

    func definition(
        file: String,
        byteOffset: Int
    ) throws -> ExactDefinitionQueryResult { .completed([]) }
    func implementations(
        file: String,
        byteOffset: Int
    ) throws -> [ExactLocation]? { nil }
    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool
    ) throws -> [ExactLocation]? { nil }

    func prepareCallHierarchy(
        file: String,
        byteOffset: Int
    ) throws -> [ExactCallHierarchyItem]? {
        prepareCallHierarchy(while: { !Task.isCancelled })
    }

    func prepareCallHierarchy(
        file: String,
        byteOffset: Int,
        batch: ExactRequestBatch
    ) throws -> [ExactCallHierarchyItem]? {
        prepareCallHierarchy(while: { batch.isCurrent })
    }

    private func prepareCallHierarchy(
        while isCurrent: () -> Bool
    ) -> [ExactCallHierarchyItem]? {
        locked {
            attempts += 1
            activeAttempts += 1
            maximumActiveAttempts = max(maximumActiveAttempts, activeAttempts)
        }
        defer { locked { activeAttempts -= 1 } }

        var acquired = false
        while isCurrent(), !acquired {
            acquired = operationLock.lock(
                before: Date().addingTimeInterval(0.01)
            )
        }
        guard acquired else { return nil }
        defer { operationLock.unlock() }
        guard isCurrent() else { return nil }

        let request = locked {
            actualRequests += 1
            return actualRequests
        }
        if request == 1 {
            firstRequestCondition.lock()
            let deadline = Date().addingTimeInterval(120)
            while !firstRequestReleased,
                  firstRequestCondition.wait(until: deadline)
            {}
            firstRequestCondition.unlock()
        }
        return []
    }

    func incomingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? { nil }
    func outgoingCalls(
        item: ExactCallHierarchyItem
    ) throws -> [ExactCallRelation]? { nil }

    func releaseFirstRequest() {
        firstRequestCondition.lock()
        firstRequestReleased = true
        firstRequestCondition.broadcast()
        firstRequestCondition.unlock()
    }

    func cancel() {}
    func close() { releaseFirstRequest() }

    private func locked<T>(_ operation: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return operation()
    }
}

private final class QueuedRelationExactProvider: ExactProvider, @unchecked Sendable {
    let language: LanguageID = .rust
    let capabilities: ExactCapabilities = [.callHierarchy]
    let toolVersion = "queued-relation-fake-1"
    private let session: QueuedRelationExactSession

    init(session: QueuedRelationExactSession) {
        self.session = session
    }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        session
    }
}

private actor ContextExactUpgradeGate {
    private var _entered = false
    private var _isCancelled = false

    var entered: Bool {
        _entered
    }

    var isCancelled: Bool {
        _isCancelled
    }

    func wait(
        file: String,
        offset: UInt32,
        batch: ExactRequestBatch
    ) async -> ExactCoordinator.DefinitionResult? {
        _entered = true
        let deadline = ContinuousClock.now + .seconds(5)
        while batch.isCurrent, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        _isCancelled = !batch.isCurrent
        return nil
    }
}

@MainActor
private final class BatchProbe: @unchecked Sendable {
    var completed = false

    func record(_ batch: ExactRequestBatch) {
        completed = true
    }
}

private actor QueuedPossibleDefinitionReceiver {
    private var operationActive = false
    private var released = false
    private var attempts = 0
    private var actualRequests = 0
    private var completed = 0

    var attemptCount: Int { attempts }
    var actualRequestCount: Int { actualRequests }
    var completedCount: Int { completed }

    func definition(
        file: String,
        byteOffset: UInt32,
        batch: ExactRequestBatch
    ) async -> ExactCoordinator.DefinitionResult? {
        attempts += 1
        let deadline = ContinuousClock.now + .seconds(120)
        while operationActive,
              batch.isCurrent,
              ContinuousClock.now < deadline
        {
            try? await Task.sleep(for: .milliseconds(1))
        }
        guard batch.isCurrent else {
            completed += 1
            return .cancelled
        }
        operationActive = true
        actualRequests += 1
        while batch.isCurrent, !released, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        operationActive = false
        completed += 1
        return batch.isCurrent ? .completed([]) : .cancelled
    }

    func release() {
        released = true
    }
}

private final class RelationExactSnapshot: Snapshot, @unchecked Sendable {
    let snapshotID = SnapshotID(rawValue: UUID())
    let objectFormat = GitObjectFormat.sha1
    let sourceKind = SourceKind.untracked
    private let files: [String: [UInt8]]

    init(files: [String: String]) {
        self.files = files.mapValues { Array($0.utf8) }
    }

    func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] {
        files.keys.sorted().map { path in
            (path, ContentID.sha256(of: files[path]!), .regular)
        }
    }

    func readBytes(path: String) throws -> [UInt8] {
        guard let bytes = files[path] else { throw RelationTestError.expected }
        return bytes
    }
}

private actor FakeRelationLoader {
    private let responses: [SymbolOccurrenceID: RelationTreeModel.LoadResult]
    private var gated: Set<SymbolOccurrenceID>
    private var waitingCounts: [SymbolOccurrenceID: Int] = [:]
    private var counts: [SymbolOccurrenceID: Int] = [:]
    private var completions: Set<SymbolOccurrenceID> = []

    init(
        responses: [SymbolOccurrenceID: RelationTreeModel.LoadResult],
        gated: Set<SymbolOccurrenceID> = []
    ) {
        self.responses = responses
        self.gated = gated
    }

    func load(
        session: EngineSession,
        context: QueryContext,
        symbol: SymbolOccurrenceID,
        direction: RelationTreeModel.Direction
    ) async throws -> RelationTreeModel.LoadResult {
        counts[symbol, default: 0] += 1
        let wasGated = gated.contains(symbol)
        if gated.contains(symbol) {
            waitingCounts[symbol, default: 0] += 1
            defer {
                waitingCounts[symbol, default: 1] -= 1
                if waitingCounts[symbol] == 0 {
                    waitingCounts.removeValue(forKey: symbol)
                }
            }
            let deadline = ContinuousClock.now + .seconds(120)
            while gated.contains(symbol),
                  !Task.isCancelled,
                  ContinuousClock.now < deadline
            {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if gated.contains(symbol), !Task.isCancelled {
                Issue.record(
                    "Timed out waiting for heuristic relation load release: \(symbol)"
                )
            }
        }
        let result = responses[symbol] ?? .init(edges: [], isTruncated: false)
        if wasGated {
            completions.insert(symbol)
        }
        return result
    }

    func count(for symbol: SymbolOccurrenceID) -> Int {
        counts[symbol, default: 0]
    }

    func isPending(_ symbol: SymbolOccurrenceID) -> Bool {
        waitingCounts[symbol, default: 0] > 0
    }

    func release(_ symbol: SymbolOccurrenceID) {
        gated.remove(symbol)
    }

    func hasCompleted(_ symbol: SymbolOccurrenceID) -> Bool {
        completions.contains(symbol)
    }
}

private func relationVisibleEdgeRows(
    _ root: RelationTreeModel.Node?
) -> [RelationTreeModel.Node] {
    root?.children?.flatMap { child in
        child.kind == .edge
            ? [child]
            : (child.children ?? []).filter { $0.kind == .edge }
    } ?? []
}

private func relationSurfaceText(_ root: RelationTreeModel.Node?) -> String {
    guard let root else { return "" }
    return ([root.title, root.subtitle, root.badge].compactMap { $0 }
        + (root.children ?? []).map(relationSurfaceText))
        .joined(separator: "\n")
}

@MainActor
private final class RelationAsyncGate {
    private var isReleased = false
    private var pendingCount = 0
    var isPending: Bool { pendingCount > 0 }

    func wait(_ waitingFor: String = "root Exact relation release") async {
        guard !isReleased else { return }
        pendingCount += 1
        defer { pendingCount -= 1 }
        let deadline = ContinuousClock.now + .seconds(120)
        while !isReleased,
              !Task.isCancelled,
              ContinuousClock.now < deadline
        {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if !isReleased, !Task.isCancelled {
            Issue.record("Timed out waiting for \(waitingFor)")
        }
    }

    func release() {
        isReleased = true
    }
}

private struct RelationFixture {
    let root: URL
    let session: EngineSession
    let context: QueryContext
    let a: SymbolOccurrenceID
    let b: SymbolOccurrenceID

    init() throws {
        root = try relationTemporaryProject([
            "main.rs": "fn a() { b(); }\nfn b() {}",
        ])
        session = try ProjectIndexer().index(root: root)
        context = relationQueryContext(for: session)
        a = try #require(session.definitions(of: "a", context: context).first?.0)
        b = try #require(session.definitions(of: "b", context: context).first?.0)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private func relationTreeFinishedLoading(_ root: RelationTreeModel.Node?) -> Bool {
    guard let children = root?.children else { return false }
    return !children.contains { $0.kind == .loading }
}

@MainActor
private func relationDirectRows(
    in parent: RelationTreeModel.Node?
) -> [RelationTreeModel.Node] {
    parent?.children?.filter { $0.kind == .edge } ?? []
}

@MainActor
private func relationPossibleRows(
    in parent: RelationTreeModel.Node?
) throws -> [RelationTreeModel.Node] {
    try #require(parent?.children?.first {
        $0.candidateGroup == .possible
    }?.children)
}

@MainActor
private func relationFirstReconciliation(
    in model: RelationTreeModel
) -> CallSiteReconciliation? {
    model.relationQueryContexts.values.lazy.compactMap {
        $0.reconciliations.values.first
    }.first
}

@MainActor
private func relationRows(
    withBadge badge: String,
    in parent: RelationTreeModel.Node?
) -> [RelationTreeModel.Node] {
    relationVisibleEdgeRows(parent).filter { $0.badge == badge }
}

@MainActor
private func relationVerifiedStatus(
    in parent: RelationTreeModel.Node?
) throws -> String {
    try #require(relationVerifiedStatusTitle(in: parent))
}

@MainActor
private func relationVerifiedStatusTitle(
    in parent: RelationTreeModel.Node?
) -> String? {
    parent?.children?.first {
        $0.isVerificationStatus
    }?.title
}

@MainActor
private func relationProjectReferenceStatus(
    fixture: RelationFixture,
    edgeCount: Int,
    isTruncated: Bool,
    exactCount: Int = 0
) async throws -> (
    verifiedStatus: String?,
    verifiedRowCount: Int,
    possibleTitle: String?,
    possibleRowCount: Int,
    footerTitle: String?
) {
    let edges = (0..<edgeCount).map {
        RelationTreeModel.LoadedEdge(
            title: "reference-\($0)",
            certainty: .possible,
            dispatch: .direct,
            symbol: nil,
            path: "main.rs",
            byteOffset: UInt32($0),
            line: 1,
            evidence: []
        )
    }
    let exact = (0..<exactCount).map {
        ExactCoordinator.Relation(
            name: nil,
            location: relationExactLocation(
                file: "exact-\($0).rs",
                offset: 10_000 + $0
            ),
            item: nil,
            callSites: []
        )
    }
    let exactResolver: RelationTreeModel.ExactRelationsResolver = {
        _, _, _, _, _, _ in
        .relations(exact, origin: .worktree, attribution: relationExactAttribution())
    }
    let model = RelationTreeModel(
        loader: { _, _, _, _ in
            .init(edges: edges, isTruncated: isTruncated)
        },
        exactRelationsResolver: exactResolver
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    await model.setRoot(
        target: .engine(fixture.a),
        direction: .references
    )?.value
    let possible = model.root?.children?.first {
        $0.candidateGroup == .possible
    }
    return (
        relationVerifiedStatusTitle(in: model.root),
        relationRows(withBadge: "Verified", in: model.root).count,
        possible?.title,
        possible?.children?.count ?? 0,
        model.root?.children?.first {
            $0.kind == .truncated && !$0.isVerificationStatus
        }?.title
    )
}

@MainActor
private func relationExactCoordinator(
    fixture: RelationFixture,
    provider: any ExactProvider,
    trustRegistry: TrustRegistry? = nil
) throws -> ExactCoordinator {
    let cargo = "[package]\nname='relation-test'\nversion='0.1.0'\n"
    try cargo.write(
        to: fixture.root.appendingPathComponent("Cargo.toml"),
        atomically: true,
        encoding: .utf8
    )
    return ExactCoordinator(
        providerFactory: { _ in provider },
        snapshotFactory: { _, _ in
            RelationExactSnapshot(files: [
                "Cargo.toml": cargo,
                "main.rs": "fn a() {}\nfn b() {}\n",
            ])
        },
        sandboxAvailable: { true },
        trustRegistry: trustRegistry ?? TrustRegistry(
            fileURL: fixture.root.appendingPathComponent("trust.json")
        )
    )
}

private func relationTemporaryProject(_ files: [String: String]) throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("RelationTreeModelTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for (path, contents) in files {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: file, atomically: true, encoding: .utf8)
    }
    return root
}

private func relationGit(_ root: URL, _ arguments: String...) throws {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.environment = hermeticGitEnvironment
    process.arguments = arguments
    process.currentDirectoryURL = root
    process.standardOutput = output
    process.standardError = output
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw RelationTestError.expected
    }
}

@MainActor
private func relationReferenceResult(
    source: String,
    token: String,
    declarationIndex: Int
) throws -> (
    offsets: [UInt32],
    subtitle: String?,
    tokenRanges: [ByteRange],
    declarationOffset: UInt32,
    footerTitle: String?
) {
    let root = try relationTemporaryProject(["main.rs": source])
    defer { try? FileManager.default.removeItem(at: root) }
    let session = try ProjectIndexer().index(root: root)
    let context = relationQueryContext(for: session)
    let document = try DocumentLoader().load(
        file: root.appendingPathComponent("main.rs")
    ).document
    let ranges = relationTokenRanges(of: token, in: source)
    let declaration = try #require(ranges.indices.contains(declarationIndex)
        ? ranges[declarationIndex]
        : nil)
    let binding = try #require(document.localBinding(at: declaration.lowerBound))
    let pathID = try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == "main.rs"
    }?.pathID)
    let bindingIndex = try #require(UInt32(exactly: binding.bindingIndex))
    let model = RelationTreeModel()
    model.updateProjectState(.ready(session, context))
    model.setRoot(
        target: .localBinding(
            pathID: pathID,
            bindingIndex: bindingIndex
        ),
        direction: .references,
        document: document
    )
    let rows = model.root?.children?.filter { $0.kind == .edge } ?? []
    return (
        rows.compactMap { $0.target?.byteOffset },
        model.root?.subtitle,
        ranges,
        binding.binding.declarationRange.lowerBound,
        model.root?.children?.first { $0.kind == .truncated }?.title
    )
}

private func relationTokenRanges(
    of token: String,
    in source: String
) -> [ByteRange] {
    var result: [ByteRange] = []
    var start = source.startIndex
    while let range = source.range(of: token, range: start..<source.endIndex) {
        let lower = UInt32(source[..<range.lowerBound].utf8.count)
        result.append(ByteRange(
            lowerBound: lower,
            upperBound: lower + UInt32(token.utf8.count)
        ))
        start = range.upperBound
    }
    return result
}

private func relationQueryContext(for session: EngineSession) -> QueryContext {
    QueryContext(
        snapshotID: session.snapshotID,
        analysisProfileID: session.analysisProfile.id,
        generation: 1
    )
}

private func relationContentIndex(
    at pathID: PathID,
    in session: EngineSession
) -> ContentIndex? {
    guard let file = session.manifest.files.first(where: { $0.pathID == pathID })
    else { return nil }
    return session.contentIndexes.first {
        $0.key.contentID == file.contentID
            && $0.key.languageMode.language == file.detectedLanguage
    }?.value
}

private func relationExactEntry(
    file: String,
    byteOffset: UInt32,
    origin: ExactOrigin = .worktree
) -> ExactOverlay.Entry {
    ExactOverlay.Entry(
        location: ExactLocation(
            file: file,
            byteOffset: Int(byteOffset),
            line: 1,
            column: Int(byteOffset) + 1
        ),
        attribution: ExactAttribution(
            provider: "fake-exact",
            toolVersion: "fake-1",
            configFingerprint: "config",
            environmentFingerprint: "environment",
            environment: exactTestEnvironment(
                limitations: [.buildScriptsDisabled, .procMacrosDisabled]
            ),
            generatedAt: Date(timeIntervalSince1970: 0)
        ),
        origin: origin
    )
}

private func relationCallItem(
    name: String,
    file: String,
    offset: Int
) -> ExactCallHierarchyItem {
    let location = relationExactLocation(file: file, offset: offset)
    return ExactCallHierarchyItem(
        name: name,
        kind: 12,
        uri: file.hasPrefix("/")
            ? URL(fileURLWithPath: file).absoluteString
            : URL(fileURLWithPath: "/project/\(file)").absoluteString,
        range: location,
        selectionRange: location,
        data: nil
    )
}

private func relationExactLocation(file: String, offset: Int) -> ExactLocation {
    ExactLocation(file: file, byteOffset: offset, line: 1, column: offset + 1)
}

private func relationExactAttribution() -> ExactAttribution {
    ExactAttribution(
        provider: "relation-hierarchy-fake",
        toolVersion: "relation-hierarchy-fake-1",
        configFingerprint: "config",
        environmentFingerprint: "environment",
        environment: exactTestEnvironment(),
        generatedAt: Date(timeIntervalSince1970: 0)
    )
}

private func exactTestEnvironment(
    trustMode: TrustMode = .safe,
    limitations: Set<ExactAnalysisLimitation> = []
) -> ExactAnalysisEnvironment {
    ExactAnalysisEnvironment(trustMode: trustMode, limitations: limitations)
}

@MainActor
@Test
func relationGroupsKeepIdentityWhenDisplayTitlesChange() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let exact = RelationAsyncGate()
    let edges = [UInt32(9), UInt32(20)].map { offset in
        RelationTreeModel.LoadedEdge(
            title: "candidate-\(offset)", certainty: .possible,
            dispatch: .direct, symbol: nil, path: "main.rs",
            byteOffset: offset, line: 1, evidence: []
        )
    }
    let model = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: edges, isTruncated: true) },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .relations([
                .init(name: "verified", location: relationExactLocation(
                    file: "main.rs", offset: 9
                ), item: nil, callSites: []),
            ], origin: .worktree, attribution: relationExactAttribution())
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    let load = model.setRoot(target: .engine(fixture.a), direction: .references)
    try #require(await testWaitUntil("candidate group published before exact result") {
        exact.isPending && model.root?.children?.contains {
            $0.candidateGroup == .possible
        } == true
    })
    let group = try #require(model.root?.children?.first { $0.candidateGroup == .possible })
    let remainingRow = try #require(group.children?.first { $0.target?.byteOffset == 20 })
    group.title = "显示两个候选（任意译文）"
    await model.expand(group)
    exact.release()
    await load?.value
    let finalGroups = model.root?.children?.filter { $0.candidateGroup == .possible } ?? []
    #expect(finalGroups.count == 1)
    #expect(finalGroups.first === group)
    #expect(group.children?.count == 1)
    #expect(group.children?.first === remainingRow)
    #expect(group.title == localizedFormat("model.relation.possible", 1))
    #expect(group.isExpandable)
    #expect(relationDirectRows(in: model.root).filter { $0.certainty == .exact }.count == 1)
    #expect(model.hasTruncatedResults)
    let verified = try #require(relationDirectRows(in: model.root).first { $0.certainty == .exact })
    let context = try #require(model.relationQueryContexts.values.first)
    let frozen = try #require(makeInspectorDisplay(
        node: verified, context: context, correctedTitles: [], readiness: .ready,
        sourceKind: .worktreeCaptured, revision: nil,
        contentID: .sha256(of: []), capturedAt: Date(timeIntervalSince1970: 1)
    ))
    #expect(frozen.localizedDisplays?.count == 2)
    #expect(frozen.display(language: "en").availabilityBody == "Exact provider was ready at capture.")
    #expect(frozen.display(language: "zh-Hans").availabilityBody == "捕获时精确分析服务已就绪。")
    #expect(frozen.display(language: "en").verificationBody != frozen.display(language: "zh-Hans").verificationBody)
    #expect(frozen.display(language: "en").nodeTitle == frozen.display(language: "zh-Hans").nodeTitle)
}

@MainActor
@Test
func relationTreePossibleValidationKeepsStatusTruncationAndLoadingRows()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let edges = (0..<501).map { index in
        RelationTreeModel.LoadedEdge(
            title: "possible-\(index)", certainty: .possible, dispatch: .direct,
            symbol: fixture.b, path: "main.rs", byteOffset: UInt32(index), line: 1,
            evidence: [], exactQuery: ("main.rs", UInt32(index), 1),
            fuzzyTarget: ("main.rs", UInt32(index))
        )
    }
    let model = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: edges, isTruncated: false) },
        exactResolver: { _, _, _, _ in .completed([]) },
        exactRelationsResolver: { _, _, _, _, _, _ in .unsupported }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    await model.setRoot(target: .engine(fixture.a), direction: .calls)?.value
    func statusTitles() -> [String] {
        model.root?.children?.filter { $0.kind == .truncated }.map(\.title) ?? []
    }
    let before = statusTitles()
    #expect(before == [
        localized("model.relation.unsupportedCalls"),
        localizedFormat("model.relation.relationsTruncated", 501),
    ])
    var published = false
    model.onNodeChange = { _ in published = true }
    model.validatePossible(try relationPossibleRows(in: model.root))
    try #require(await testWaitUntil("validation published") { published })
    #expect(statusTitles() == before)

    // Validation landing while the root exact query is pending keeps the
    // loading row.
    let exact = RelationAsyncGate()
    let pending = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: Array(edges.prefix(2)), isTruncated: false) },
        exactResolver: { _, _, _, _ in .completed([]) },
        exactRelationsResolver: { _, _, _, _, _, _ in
            await exact.wait()
            return .unsupported
        }
    )
    pending.updateProjectState(.ready(fixture.session, fixture.context))
    let load = pending.setRoot(target: .engine(fixture.a), direction: .calls)
    try #require(await testWaitUntil("heuristic rows publish before exact") {
        exact.isPending && pending.root?.children?.contains { $0.candidateGroup == .possible } == true
    })
    published = false
    pending.onNodeChange = { _ in published = true }
    pending.validatePossible(try relationPossibleRows(in: pending.root))
    try #require(await testWaitUntil("pending validation published") { published })
    #expect(pending.root?.children?.contains { $0.kind == .loading } == true)
    exact.release()
    await load?.value
}

@MainActor
@Test
func relationTreeVerifiedCallersKeepTheirOwnRowAndLocation() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let rootOffset: UInt32 = 19
    // Shaped like `load(.callers)`: the candidate and fuzzy target are the
    // root, the identity is the caller, the row sits at the call site.
    let callers = [
        (UInt32(9), UInt32(3)), (UInt32(11), UInt32(0)), (UInt32(13), UInt32(3)),
    ].map { callSite, caller in
        RelationTreeModel.LoadedEdge(
            title: "caller-\(caller)", certainty: .possible, dispatch: .direct,
            symbol: caller == 3 ? fixture.a : nil, path: "main.rs",
            byteOffset: callSite, line: 1, evidence: [],
            candidate: CandidateObservation(
                target: .occurrence(fixture.b), certainty: .possible,
                dispatch: .direct, provenance: .fuzzyResolver,
                completeness: .complete, evidence: []
            ),
            exactQuery: ("main.rs", callSite, 1),
            fuzzyTarget: ("main.rs", rootOffset),
            identityTarget: ("main.rs", caller)
        )
    }
    let model = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: callers, isTruncated: false) },
        exactResolver: { _, _, _, _ in
            .completed([relationExactEntry(file: "main.rs", byteOffset: rootOffset)])
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    await model.setRoot(target: .engine(fixture.b), direction: .callers)?.value
    var published = false
    model.onNodeChange = { _ in published = true }
    model.validatePossible(try relationPossibleRows(in: model.root))
    try #require(await testWaitUntil("validation published") { published })

    let verified = relationVisibleEdgeRows(model.root).filter { $0.certainty == .exact }
    #expect(verified.map(\.title) == ["caller-3", "caller-0"])
    #expect(verified.map { $0.target?.byteOffset } == [9, 11])
    #expect(verified.first?.symbol == fixture.a)
    // Two call sites in one caller fold into its row and keep both sites.
    #expect(verified.first?.modifiers.contains(
        localizedFormat("model.relation.callSites", 2)
    ) == true)
}

@MainActor
@Test
func relationTreeProviderOnlyDefinitionsAddRowsForCalleesButNotCallers()
    async throws
{
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    // The call site `b()` at 9 resolves to `b` (19) and, extra, to `a` (3),
    // which matches no fuzzy row.
    let edge = RelationTreeModel.LoadedEdge(
        title: "row", certainty: .possible, dispatch: .direct,
        symbol: fixture.b, path: "main.rs", byteOffset: 9, line: 1,
        evidence: [],
        candidate: CandidateObservation(
            target: .occurrence(fixture.b), certainty: .possible,
            dispatch: .direct, provenance: .fuzzyResolver,
            completeness: .complete, evidence: []
        ),
        exactQuery: ("main.rs", 9, 1),
        fuzzyTarget: ("main.rs", 19)
    )
    for (direction, expected) in [
        (RelationTreeModel.Direction.callers, [UInt32(9)]),
        (.calls, [19, 3]),
    ] {
        let model = RelationTreeModel(
            loader: { _, _, _, _ in .init(edges: [edge], isTruncated: false) },
            exactResolver: { _, _, _, _ in
                .completed([
                    relationExactEntry(file: "main.rs", byteOffset: 19),
                    relationExactEntry(file: "main.rs", byteOffset: 3),
                ])
            }
        )
        model.updateProjectState(.ready(fixture.session, fixture.context))
        await model.setRoot(target: .engine(fixture.a), direction: direction)?.value
        var published = false
        model.onNodeChange = { _ in published = true }
        model.validatePossible(try relationPossibleRows(in: model.root))
        try #require(await testWaitUntil("validation published") { published })
        let verified = relationVisibleEdgeRows(model.root)
            .filter { $0.certainty == .exact }
        #expect(
            verified.map { $0.target?.byteOffset } == expected,
            "\(direction)"
        )
    }
}

@MainActor
@Test
func relationTreeRetriesPossibleRowsWhoseDefinitionFailed() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let edge = RelationTreeModel.LoadedEdge(
        title: "b", certainty: .possible, dispatch: .direct, symbol: fixture.b,
        path: "main.rs", byteOffset: 19, line: 1, evidence: [],
        exactQuery: ("main.rs", 9, 1), fuzzyTarget: ("main.rs", 19)
    )
    let failures = 3
    var requests = 0
    var publishes = 0
    let model = RelationTreeModel(
        loader: { _, _, _, _ in .init(edges: [edge], isTruncated: false) },
        exactResolver: { _, _, _, _ in
            requests += 1
            return requests > failures
                ? .completed([relationExactEntry(file: "main.rs", byteOffset: 19)])
                : .unavailable("timeout")
        }
    )
    model.updateProjectState(.ready(fixture.session, fixture.context))
    await model.setRoot(target: .engine(fixture.a), direction: .calls)?.value
    model.onNodeChange = { _ in publishes += 1 }
    let row = try #require(try relationPossibleRows(in: model.root).first)

    // Each visibility pass asks at most once; failed answers republish
    // nothing, and a later pass asks again.
    var passes = 0
    while requests < failures, passes < 200 {
        model.validatePossible([row])
        passes += 1
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(requests == failures)
    #expect(requests <= passes)
    #expect(publishes == 0)
    #expect(row.badge == "Inferred")

    for _ in 0..<200 where row.badge != "Verified" {
        model.validatePossible([row])
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(row.badge == "Verified")
    #expect(requests == failures + 1)
    #expect(publishes == 1)
}

@MainActor
@Test
func relationTreeExpandsLocallyAndStopsAtAncestor() async throws {
    let fixture = try RelationFixture()
    defer { fixture.remove() }
    let a = fixture.a, b = fixture.b
    let model = RelationTreeModel(loader: { _, _, symbol, _ in
        let forward = symbol == a
        let edge = RelationTreeModel.LoadedEdge(
            title: forward ? "b" : "a", certainty: .strong, dispatch: .direct,
            symbol: forward ? b : a, path: "main.rs", byteOffset: forward ? 19 : 3,
            line: forward ? 2 : 1, evidence: []
        )
        return .init(edges: [edge], isTruncated: false)
    })
    model.updateProjectState(.ready(fixture.session, fixture.context))
    await model.setRoot(target: .engine(a), direction: .calls)?.value
    let root = try #require(model.root)
    let child = try #require(relationVisibleEdgeRows(root).first)
    #expect(child.isExpandable)
    await model.expand(child)
    let cycle = try #require(relationVisibleEdgeRows(child).first)
    #expect(!cycle.isExpandable)
    #expect(model.root === root)
}
