@testable import CodeInsightCLI
import CodeInsightCore
import CodeInsightEngine
import CodeInsightRustExtractor
import Foundation
import Testing

private let repositoryRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func makeSession(
    _ files: [String: String],
    language: LanguageID = .rust
) throws -> EngineSession {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("TypeHopTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for (path, contents) in files {
        let fileURL = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try contents.write(to: fileURL, atomically: true, encoding: .utf8)
    }
    return try ProjectIndexer().index(root: root, language: language)
}

private func pathID(
    _ relative: String, in session: EngineSession
) throws -> PathID {
    try #require(session.manifest.files.first {
        session.paths.resolve($0.pathID) == relative
    }?.pathID)
}

private func offset(
    line: UInt32, column: UInt32, in session: EngineSession, path relative: String
) throws -> UInt32 {
    let id = try pathID(relative, in: session)
    return try #require(session.content(at: id)?.1.lineTable.byteOffset(
        line: line, column: column
    ))
}

private func queryContext(for session: EngineSession) -> QueryContext {
    QueryContext(
        snapshotID: session.snapshotID,
        analysisProfileID: session.analysisProfile.id,
        generation: 1
    )
}

private func binding(
    named name: String, in session: EngineSession, path relative: String
) -> BindingRecord? {
    guard let id = session.manifest.files.first(where: {
        session.paths.resolve($0.pathID) == relative
    })?.pathID,
       let index = session.content(at: id)?.1
    else { return nil }
    return index.bindings.first {
        session.names.resolve($0.localNameID) == name
    }
}

private func facet(
    named name: String, at candidate: ResolutionCandidate, in session: EngineSession
) -> DeclarationFacet? {
    guard candidate.target.localKind == .declarationFacet,
          let index = session.content(at: candidate.target.pathID)?.1,
          index.symbols.indices.contains(Int(candidate.target.localIndex))
    else { return nil }
    let facet = index.symbols[Int(candidate.target.localIndex)]
    return session.names.resolve(facet.nameID) == name ? facet : nil
}

// MARK: P1 — typeRef survives indexing and the draft codec

@Test
func projectIndexerPreservesBindingTypeRef() throws {
    let session = try makeSession([
        "src/main.rs": """
        struct S;
        fn f(ps: &S) {}
        """,
    ])
    let ps = try #require(binding(named: "ps", in: session, path: "src/main.rs"))
    let head = try #require(ps.typeRef?.ranges.first)
    let bytes = Array("struct S;\nfn f(ps: &S) {}\n".utf8)
    #expect(String(decoding: bytes[Int(head.lowerBound)..<Int(head.upperBound)], as: UTF8.self) == "S")
}

@Test
func draftCodecRejectsOutOfRangeTypeRef() throws {
    let source = "struct S;\nfn f(ps: &S) {}\n"
    let bytes = Array(source.utf8)
    let names = Interner<NameID>()
    let strings = Interner<StringID>()
    let key = ContentIndexKey(
        contentID: ContentID.sha256(of: bytes),
        languageMode: LanguageMode(language: .rust),
        grammarVersion: RustExtractorInfo.grammarVersion,
        extractorVersion: RustExtractorInfo.extractorVersion
    )
    let index = try RustExtractor().extract(
        bytes: bytes, key: key, interner: ExtractionInterners(names: names, strings: strings)
    )
    let draft = ExtractionDraft(
        order: 0,
        bytes: bytes,
        index: index,
        names: names,
        strings: strings,
        containsErrorNodes: false
    )
    _ = try ContentIndexDraftCodec.decode(
        ContentIndexDraftCodec.encode(draft), order: 0, bytes: bytes, expectedKey: key
    )

    // Tamper: give a binding a typeRef whose range lies past the byte count.
    var bindings = index.bindings
    let psIndex = try #require(bindings.firstIndex {
        names.resolve($0.localNameID) == "ps"
    })
    bindings[psIndex] = BindingRecord(
        scopeID: bindings[psIndex].scopeID,
        localNameID: bindings[psIndex].localNameID,
        space: bindings[psIndex].space,
        kind: bindings[psIndex].kind,
        declarationRange: bindings[psIndex].declarationRange,
        targetHint: bindings[psIndex].targetHint,
        typeRef: .named(ByteRange(lowerBound: 1, upperBound: UInt32(bytes.count) + 5))
    )
    let tampered = ExtractionDraft(
        order: 0,
        bytes: bytes,
        index: ContentIndex(
            key: index.key,
            scopes: index.scopes,
            bindings: bindings,
            executableRegions: index.executableRegions,
            symbols: index.symbols,
            implRelations: index.implRelations,
            calls: index.calls,
            imports: index.imports,
            exports: index.exports,
            lineTable: index.lineTable,
            regions: index.regions
        ),
        names: names,
        strings: strings,
        containsErrorNodes: false
    )
    let data = ContentIndexDraftCodec.encode(tampered)

    #expect(throws: DraftCodecError.self) {
        _ = try ContentIndexDraftCodec.decode(
            data, order: 0, bytes: bytes, expectedKey: key
        )
    }
}

// MARK: P1 — engine type hop

@Test
func typeHopResolvesAnnotatedParameterToStruct() throws {
    let session = try makeSession([
        "src/main.rs": """
        pub struct S { pub n: u32 }

        fn use_it(ps: &S) -> u32 {
            let local: Box<S> = Box::new(S { n: 1 });
            ps.n + local.n
        }
        """,
    ])
    let context = queryContext(for: session)
    let file = try pathID("src/main.rs", in: session)
    // The §2.1 probe: `ps` in `ps.n + local.n` lands on the struct `S`.
    let psOffset = try offset(line: 5, column: 5, in: session, path: "src/main.rs")
    guard case let .targets(psTargets, psCertainty) = try session.typeHop(
        file: file, offset: psOffset, context: context
    ) else {
        Issue.record("ps hop returned no targets")
        return
    }
    #expect(!psTargets.isEmpty)
    #expect(psCertainty == .probable)
    #expect(psTargets.contains { candidate in
        guard let facet = facet(named: "S", at: candidate, in: session) else { return false }
        return facet.kind == .rustStruct
            && session.names.resolve(facet.nameID) == "S"
    })

    // `local` follows `Box<S>` through the strip list to the same struct.
    let localOffset = try offset(line: 5, column: 12, in: session, path: "src/main.rs")
    guard case let .targets(localTargets, _) = try session.typeHop(
        file: file, offset: localOffset, context: context
    ) else {
        Issue.record("local hop returned no targets")
        return
    }
    #expect(localTargets.contains { candidate in
        guard let facet = facet(named: "S", at: candidate, in: session) else { return false }
        return facet.kind == .rustStruct
    })
}

@Test
func typeHopFollowsFieldAccessToFieldType() throws {
    let session = try makeSession([
        "src/main.rs": """
        struct Inner { x: u32 }
        struct Outer { inner: Inner }
        fn f(o: &Outer) -> u32 {
            o.inner.x
        }
        """,
    ])
    let context = queryContext(for: session)
    // The field access `inner` resolves through the field's typeRef.
    let innerOffset = try offset(line: 4, column: 7, in: session, path: "src/main.rs")
    guard case let .targets(targets, _) = try session.typeHop(
        file: pathID("src/main.rs", in: session), offset: innerOffset, context: context
    ) else {
        Issue.record("field hop returned no targets")
        return
    }
    #expect(targets.contains { candidate in
        guard let facet = facet(named: "Inner", at: candidate, in: session) else { return false }
        return facet.kind == .rustStruct
    })
}

@Test
func typeHopStopsAtTypeAlias() throws {
    let session = try makeSession([
        "src/main.rs": """
        struct Inner;
        type Handle = Inner;
        fn f(h: Handle) {}
        """,
    ])
    let context = queryContext(for: session)
    // The parameter `h` in `fn f(h: Handle)`.
    let hOffset = try offset(line: 3, column: 6, in: session, path: "src/main.rs")
    guard case let .targets(targets, _) = try session.typeHop(
        file: pathID("src/main.rs", in: session), offset: hOffset, context: context
    ) else {
        Issue.record("alias hop returned no targets")
        return
    }
    #expect(targets.contains { candidate in
        guard let facet = facet(named: "Handle", at: candidate, in: session) else { return false }
        return facet.kind == .rustTypeAlias
    })
    // The alias is not pierced (Q10).
    #expect(!targets.contains { candidate in
        facet(named: "Inner", at: candidate, in: session) != nil
    })
}

@Test
func typeHopCertaintyIsTheWeakerHop() throws {
    let session = try makeSession([
        "src/main.rs": """
        pub struct S { pub n: u32 }

        fn use_it(ps: &S) -> u32 {
            let made = S { n: 1 };
            ps.n + made.n
        }
        """,
    ])
    let context = queryContext(for: session)
    let file = try pathID("src/main.rs", in: session)
    // `ps` resolves strongly to its declaration; the second hop to `S` is
    // name-only (probable) — the combined certainty is the weaker hop.
    let psOffset = try offset(line: 5, column: 5, in: session, path: "src/main.rs")
    guard case let .targets(_, psCertainty) = try session.typeHop(
        file: file, offset: psOffset, context: context
    ) else {
        Issue.record("ps hop returned no targets")
        return
    }
    #expect(psCertainty == .probable)

    // A constructed head (`S { .. }`) caps at `.probable` (R1.2).
    let madeOffset = try offset(line: 5, column: 12, in: session, path: "src/main.rs")
    guard case let .targets(_, madeCertainty) = try session.typeHop(
        file: file, offset: madeOffset, context: context
    ) else {
        Issue.record("made hop returned no targets")
        return
    }
    #expect(madeCertainty <= .probable)
}

@Test
func resolveTypeHopCLIPrintsTypeLine() throws {
    let session = try makeSession([
        "src/main.rs": """
        pub struct S { pub n: u32 }

        fn use_it(ps: &S) -> u32 {
            let local: Box<S> = Box::new(S { n: 1 });
            ps.n + local.n
        }
        """,
    ])
    let psOffset = try offset(line: 5, column: 5, in: session, path: "src/main.rs")
    let hop = try session.typeHop(
        file: pathID("src/main.rs", in: session),
        offset: psOffset,
        context: queryContext(for: session)
    )
    let line = CodeInsight.codeinsightTypeHopLine(hop, session: session)
    #expect(line.contains("type -> src/main.rs:1:12"))
}


/// R8.1: the §2.1 probe set as a goldset run — ps, local, self, n, inner,
/// h, and the singly-bounded generic `r: T`.
@Test
func typeHopProbesResolveThroughGoldSet() throws {
    let fixture = repositoryRoot.appendingPathComponent("goldset/fixtures/type-hop")
    let report = try evaluateGoldSet(
        at: fixture.appendingPathComponent("type-hop.gold"),
        corpus: fixture
    )
    #expect(report.total == 7)
    #expect(report.failures.isEmpty)
}

@Test
func typeHopReadsFieldTypeFromTheFieldsOwnFile() throws {
    let session = try makeSession([
        "src/types.rs": """
        pub struct Inner { pub id: u64 }

        pub struct Outer {
            pub count: u32,
            pub inner: Inner,
        }
        """,
        "src/main.rs": """
        mod types;
        use types::{Inner, Outer};

        fn f(o: Outer) -> u64 {
            o.inner.id + o.count as u64
        }
        """,
    ])
    let context = queryContext(for: session)
    let main = try pathID("src/main.rs", in: session)
    // `o.inner` — the field lives in types.rs; its type must come from there.
    let innerOffset = try offset(line: 5, column: 7, in: session, path: "src/main.rs")
    guard case let .targets(targets, _) = try session.typeHop(
        file: main, offset: innerOffset, context: context
    ) else {
        Issue.record("cross-file field hop returned no targets")
        return
    }
    #expect(targets.contains { facet(named: "Inner", at: $0, in: session) != nil })
    // `o.count` — a primitive spelled in types.rs, named from types.rs bytes.
    let countOffset = try offset(line: 5, column: 20, in: session, path: "src/main.rs")
    guard case let .primitive(name) = try session.typeHop(
        file: main, offset: countOffset, context: context
    ) else {
        Issue.record("cross-file primitive field did not report a primitive")
        return
    }
    #expect(name == "u32")
}

// MARK: P4 — Python / TypeScript type hops

@Test
func pythonTypeHopResolvesAnnotatedParameterToClass() throws {
    let session = try makeSession([
        "src/lib.py": """
        class Repository:
            pass

        def f(repo: Optional["Repository"]):
            return repo
        """,
    ], language: .python)
    // The `repo` usage on line 5, column 12.
    let hop = try session.typeHop(
        file: try pathID("src/lib.py", in: session),
        offset: try offset(line: 5, column: 12, in: session, path: "src/lib.py"),
        context: queryContext(for: session)
    )
    guard case let .targets(targets, _) = hop else {
        Issue.record("python hop returned \\(hop)")
        return
    }
    #expect(targets.contains { candidate in
        facet(named: "Repository", at: candidate, in: session)?.kind == .pythonClass
    })
}

@Test
func typescriptTypeHopResolvesAnnotatedParameterToClass() throws {
    let session = try makeSession([
        "src/index.ts": """
        class Snapshot {}

        export function f(s: Snapshot): void {
            const _ = s;
        }
        """,
    ], language: .typescript)
    let hop = try session.typeHop(
        file: try pathID("src/index.ts", in: session),
        offset: try offset(line: 4, column: 15, in: session, path: "src/index.ts"),
        context: queryContext(for: session)
    )
    guard case let .targets(targets, _) = hop else {
        Issue.record("typescript hop returned \(hop)")
        return
    }
    #expect(targets.contains { candidate in
        facet(named: "Snapshot", at: candidate, in: session)?.kind == .typescriptClass
    })
}

/// A union hops to every named member; interfaces, type aliases and enums
/// are syntactic targets too.
@Test
func typescriptTypeHopReachesUnionMembersInterfacesAliasesAndEnums() throws {
    let session = try makeSession([
        "src/index.ts": """
        interface Shape {}
        class Square {}
        type Id = Square;
        enum Color { Red }

        export function f(a: Shape | Square | null, b: Id, c: Color, d: Shape): void {
            a; b; c; d;
        }
        """,
    ], language: .typescript)
    func targets(column: UInt32) throws -> [String] {
        let hop = try session.typeHop(
            file: try pathID("src/index.ts", in: session),
            offset: try offset(line: 7, column: column, in: session, path: "src/index.ts"),
            context: queryContext(for: session)
        )
        guard case let .targets(found, _) = hop else { return [] }
        return found.compactMap { candidate in
            session.content(at: candidate.target.pathID).map {
                session.names.resolve($0.1.symbols[Int(candidate.target.localIndex)].nameID)
            }
        }
    }
    #expect(try targets(column: 5) == ["Shape", "Square"])
    #expect(try targets(column: 8) == ["Id"])
    #expect(try targets(column: 11) == ["Color"])
    #expect(try targets(column: 14) == ["Shape"])
}

@Test
func typeHopPythonProbesResolveThroughGoldSet() throws {
    let fixture = repositoryRoot.appendingPathComponent("goldset/fixtures/type-hop-py")
    let report = try evaluateGoldSet(
        at: fixture.appendingPathComponent("type-hop-py.gold"),
        corpus: fixture,
        language: .python
    )
    #expect(report.total == 3)
    #expect(report.failures.isEmpty)
}

@Test
func typeHopTypeScriptProbesResolveThroughGoldSet() throws {
    let fixture = repositoryRoot.appendingPathComponent("goldset/fixtures/type-hop-ts")
    let report = try evaluateGoldSet(
        at: fixture.appendingPathComponent("type-hop-ts.gold"),
        corpus: fixture,
        language: .typescript
    )
    #expect(report.total == 3)
    #expect(report.failures.isEmpty)
}

/// Python attribute access: `self.repo` / `h.repo` resolves to the class-body
/// declaration `repo: Repository` through the receiver's type, and the type
/// hop continues to `Repository` — also from another file.
@Test
func pythonAttributeAccessHopsThroughTheReceiversClass() throws {
    let session = try makeSession([
        "pkg/models.py": """
        class Repository:
            pass


        class Holder:
            repo: Repository

            def show(self):
                print(self.repo)
        """,
        "pkg/use.py": """
        from pkg.models import Holder


        def go(h: Holder):
            keep = h.repo
        """,
    ], language: .python)
    let context = queryContext(for: session)
    let models = try pathID("pkg/models.py", in: session)
    let repoDeclaration = try offset(line: 6, column: 5, in: session, path: "pkg/models.py")
    for (path, line, column) in [("pkg/models.py", 9, 20), ("pkg/use.py", 5, 14)] {
        let file = try pathID(path, in: session)
        let at = try offset(line: UInt32(line), column: UInt32(column), in: session, path: path)
        let first = try #require(
            try session.resolve(file: file, offset: at, context: context).first,
            "\(path):\(line):\(column) resolved nothing"
        )
        #expect(first.target.pathID == models)
        let bindingIndex = first.evidence.compactMap {
            if case let .memberBinding(bindingIndex) = $0 { return bindingIndex }
            return nil
        }.first
        let declared = try #require(bindingIndex.flatMap {
            session.content(at: models)?.1.bindings[Int($0)].declarationRange.lowerBound
        })
        #expect(declared == repoDeclaration)
        guard case let .targets(targets, _) = try session.typeHop(
            file: file, offset: at, context: context
        ) else {
            Issue.record("\(path):\(line):\(column) attribute hop returned no targets")
            continue
        }
        #expect(targets.contains { facet(named: "Repository", at: $0, in: session) != nil })
    }
}

/// R8.1: the CLI indexes one language at a time — `--language` wins, else
/// the position's file extension decides, else the language with the most
/// source files in the project.
@Test
func cliProjectLanguageComesFromOptionPositionFileOrMostSources() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CLILanguage-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for name in ["a.py", "b.py", "main.rs", "notes.js"] {
        try Data("x\n".utf8).write(to: root.appendingPathComponent(name))
    }
    let inferred = try ProjectOptions.parse(["--project", root.path])
    #expect(try inferred.languageID(inferringFrom: "pkg/models.py") == .python)
    #expect(try inferred.languageID(inferringFrom: "src/index.tsx") == .typescript)
    #expect(try inferred.languageID(inferringFrom: "src/main.rs") == .rust)
    #expect(try inferred.languageID() == .python)
    let explicit = try ProjectOptions.parse(["--project", root.path, "--language", "rust"])
    #expect(try explicit.languageID(inferringFrom: "pkg/models.py") == .rust)
    #expect(try explicit.languageID() == .rust)
    let wrong = try ProjectOptions.parse(["--project", root.path, "--language", "cobol"])
    #expect(throws: (any Error).self) { try wrong.languageID() }

    let empty = root.appendingPathComponent("docs", isDirectory: true)
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
    let none = try ProjectOptions.parse(["--project", empty.path])
    #expect(throws: (any Error).self) { try none.languageID() }
}

/// 2026-10-03 (superseding M7-S0A): clicking the receiver of a method call
/// resolves the receiver, so the lens hops it to its type in every language;
/// the method name still resolves the method.
@Test
func receiverClickHopsToTheReceiversTypeInEveryLanguage() throws {
    func hopsToType(
        _ files: [String: String],
        language: LanguageID,
        path: String,
        line: UInt32,
        column: UInt32,
        type: String
    ) throws {
        let session = try makeSession(files, language: language)
        let context = queryContext(for: session)
        let file = try pathID(path, in: session)
        let at = try offset(line: line, column: column, in: session, path: path)
        guard case let .targets(targets, _) = try session.typeHop(
            file: file, offset: at, context: context
        ) else {
            Issue.record("\(language) receiver at \(path):\(line):\(column) did not hop")
            return
        }
        #expect(targets.contains { facet(named: type, at: $0, in: session) != nil })
    }
    try hopsToType([
        "src/main.rs": """
        pub struct S { pub n: u32 }
        impl S { pub fn get(&self) -> u32 { self.n } }
        fn f(ps: &S) -> u32 {
            ps.get()
        }
        """,
    ], language: .rust, path: "src/main.rs", line: 4, column: 5, type: "S")
    try hopsToType([
        "pkg/models.py": """
        class Repository:
            def open(self):
                pass


        class Holder:
            repo: Repository

            def use(self, r: Repository):
                r.open()
                self.repo.open()
        """,
    ], language: .python, path: "pkg/models.py", line: 10, column: 9, type: "Repository")
    try hopsToType([
        "pkg/models.py": """
        class Repository:
            def open(self):
                pass


        class Holder:
            repo: Repository

            def use(self):
                self.repo.open()
        """,
    ], language: .python, path: "pkg/models.py", line: 10, column: 14, type: "Repository")
    try hopsToType([
        "src/index.ts": """
        class Snapshot { save(): void {} }
        export function f(s: Snapshot): void {
            s.save();
        }
        """,
    ], language: .typescript, path: "src/index.ts", line: 3, column: 5, type: "Snapshot")
}

/// "Click the token under the pointer": a click on a `let` binding's own
/// name resolves that binding (it is not yet in scope at its name), so the
/// lens hops a declaration to its type like any use.
@Test
func clickOnALetDeclarationNameResolvesTheBindingAndHopsToItsType() throws {
    let session = try makeSession([
        "src/main.rs": """
        pub struct S { pub n: u32 }
        fn f() -> u32 {
            let local: Box<S> = Box::new(S { n: 1 });
            local.n
        }
        """,
    ])
    let context = queryContext(for: session)
    let file = try pathID("src/main.rs", in: session)
    let declaration = try offset(line: 3, column: 9, in: session, path: "src/main.rs")
    let resolved = try session.resolve(file: file, offset: declaration, context: context)
    #expect(resolved.first?.evidence.contains {
        if case .lexicalBinding = $0 { return true }
        return false
    } == true)
    guard case let .targets(targets, _) = try session.typeHop(
        file: file, offset: declaration, context: context
    ) else {
        Issue.record("declaration did not hop")
        return
    }
    #expect(targets.contains { facet(named: "S", at: $0, in: session) != nil })
}

/// `config: config.Config` names the module `config` as the receiver of its
/// own annotation; the hop must stop instead of recursing forever.
@Test
func pythonAnnotationThroughSameNamedModuleTerminates() throws {
    let session = try makeSession([
        "app.py": """
        import config

        config: config.Config
        print(config)
        """,
        "config.py": """
        class Config:
            pass
        """,
    ], language: .python)
    let context = queryContext(for: session)
    let file = try pathID("app.py", in: session)
    for (line, column) in [(3, 16), (4, 7)] {
        let at = try offset(line: UInt32(line), column: UInt32(column), in: session, path: "app.py")
        _ = try session.resolve(file: file, offset: at, context: context)
        _ = try session.typeHop(file: file, offset: at, context: context)
    }
}
