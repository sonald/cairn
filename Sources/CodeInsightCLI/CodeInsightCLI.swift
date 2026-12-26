import ArgumentParser
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import CTreeSitterRust
import Foundation
import TreeSitterKit

@main
struct CodeInsight: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Inspect Rust, Python, TypeScript and Go source with CodeInsight.",
        subcommands: [
            Parse.self, Overview.self, Index.self, Dump.self, Defs.self, Callers.self,
            Calls.self, Impls.self, Overrides.self, Resolve.self,
            Search.self, Symsearch.self, Symbols.self, SnapshotCommand.self, SwitchStats.self,
            Goldset.self, ExactDef.self, ExactTypeDef.self, ExactHover.self,
        ]
    )
}

struct GlobalOptions: ParsableArguments {
    @Flag(name: .long, help: "Emit Codable JSON output.")
    var json = false
}

struct ProjectOptions: ParsableArguments {
    @Option(name: .long, help: "Project root to index.")
    var project: String

    @Flag(name: .long, help: "Persist extracted content indexes.")
    var persist = false

    @Option(
        name: .long,
        help: "Project language: rust, python, typescript, go or swift (default: resolve infers it from the position's file; otherwise the language with the most source files)."
    )
    var language: String?

    @OptionGroup var global: GlobalOptions

    /// The language to index as: the explicit option, else the one the
    /// given source file implies, else the project's most common language.
    func languageID(inferringFrom file: String? = nil) throws -> LanguageID {
        // Only a file the index reads implies its language.
        if language == nil, let file, let mode = LanguageMode.classify(path: file) {
            return mode.language
        }
        return try resolvedLanguage(language, project: project)
    }

    func indexed(inferringFrom file: String? = nil) throws -> EngineSession {
        try indexProject(project, persist: persist, language: languageID(inferringFrom: file))
    }

    /// The rows as one JSON array under `--json`, else a line for each.
    func show<Row: Encodable>(_ rows: [Row], line: (Row) -> String) throws {
        if global.json { try printJSON(rows) } else { for row in rows { print(line(row)) } }
    }
}

/// The snapshot of `commit`, or of the worktree without one.
private func gitSnapshot(_ project: URL, commit: String?) throws -> any CodeInsightGit.Snapshot {
    try commit.map { try CommitSnapshot(repositoryURL: project, revision: $0) }
        ?? WorktreeSnapshot(repositoryURL: project)
}

private func printError(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }

/// A number with one digit after the point, or `digits`.
private func decimal(_ value: Double, digits: Int = 1) -> String { String(format: "%.\(digits)f", value) }

/// A `--language` value: a full name or its file extension, any case.
private func parsedLanguage(_ option: String) -> LanguageID? {
    switch option.lowercased() {
    case "rust", "rs": .rust
    case "python", "py": .python
    case "typescript", "ts": .typescript
    case "go", "golang": .go
    case "swift": .swift
    default: nil
    }
}

/// The explicit `--language`, else the supported language with the most
/// source files in the selected snapshot or directory. Ties follow the
/// supported language order. The CLI analyzes one language at a time.
private func resolvedLanguage(
    _ option: String?, project: String, snapshot: (any CodeInsightGit.Snapshot)? = nil
) throws -> LanguageID {
    if let option {
        guard let language = parsedLanguage(option) else {
            throw ValidationError("Unknown --language \(option); use rust, python, typescript, go or swift.")
        }
        return language
    }
    let paths: [String]
    if let snapshot {
        paths = snapshot.listFiles().compactMap { $0.fileMode.isRegularFile ? $0.path : nil }
    } else {
        let root = URL(fileURLWithPath: project, isDirectory: true).standardizedFileURL
        paths = try ProjectTreeWalk.regularFiles(under: root, rules: ProjectPathRules()).files.map(\.path)
    }
    let counts = Dictionary(grouping: paths.compactMap { LanguageMode.classify(path: $0)?.language }) { $0 }
        .mapValues(\.count)
    guard let language = LanguageMode.supported.max(by: { counts[$0, default: 0] < counts[$1, default: 0] }),
          let count = counts[language]
    else {
        throw ValidationError("No supported source files found (Rust, Python, TypeScript, Go) in \(project).")
    }
    printError("language: \(language) (\(count) source files; pass --language to choose another)")
    return language
}

/// The shared part of `exact-def` and `exact-typedef`.
struct ExactPositionQuery: ParsableArguments {
    @Option(name: .long, help: "Git worktree root.")
    var project: String

    @Option(name: .long, help: "Project-relative Rust file.")
    var file: String

    @Option(name: .long, help: "One-based source line.")
    var line: Int

    @Option(name: .long, help: "One-based UTF-8 byte column.")
    var column: Int

    func validate() throws {
        guard line > 0, column > 0 else {
            throw ValidationError("--line and --column must be positive.")
        }
    }

    /// `method` and `subject` name the query in errors.
    func printTargets(
        method: String, subject: String,
        _ query: (any ExactSession, _ file: String, _ byteOffset: Int) throws -> ExactDefinitionQueryResult
    ) throws {
        guard let executableURL = RustAnalyzerProvider.findExecutable()
        else { throw ValidationError("rust-analyzer not found") }

        let root = URL(fileURLWithPath: project, isDirectory: true).standardizedFileURL
        let relative = file.hasPrefix("./") ? String(file.dropFirst(2)) : file
        guard !relative.hasPrefix("/") else {
            throw ValidationError("--file must be project-relative.")
        }
        let snapshot = try WorktreeSnapshot(repositoryURL: root)
        let byteOffset = try exactByteOffset(snapshot, file: relative, line: line, column: column)
        let session = try RustAnalyzerProvider(projectURL: root, executableURL: executableURL)
            .prepare(snapshot: snapshot, profile: ExactProfileKey(projectURL: root), trustMode: .safe)
        defer { session.close() }
        let targets: [ExactTarget] = switch try query(session, relative, byteOffset) {
        case .completed(let targets): targets
        case .cancelled: throw ValidationError("\(method) query cancelled")
        case .unavailable(let reason): throw ValidationError(reason)
        }
        guard !targets.isEmpty else {
            throw ValidationError("\(subject) not found")
        }

        for target in targets { print(position(target)) }
        let attribution = session.attribution
        print(
            "attribution provider=\(attribution.provider) "
                + "toolVersion=\(attribution.toolVersion) "
                + "configFingerprint=\(attribution.configFingerprint) "
                + "environmentFingerprint=\(attribution.environmentFingerprint) "
                + "trustMode=\(attribution.environment.trustMode) "
                + "generatedAt=\(ISO8601DateFormatter().string(from: attribution.generatedAt)) "
                + "limitations=\(limitationsText(attribution))"
        )
    }
}

private func exactByteOffset(
    _ snapshot: any CodeInsightGit.Snapshot, file: String, line: Int, column: Int
) throws -> Int {
    guard let line = UInt32(exactly: line), let column = UInt32(exactly: column),
          let offset = LineTable(bytes: try snapshot.readBytes(path: file)).byteOffset(line: line, column: column)
    else { throw ValidationError("Position is outside \(file).") }
    return Int(offset)
}

private func position(_ target: ExactTarget) -> String {
    "\(target.location.file):\(target.location.line):\(target.location.column)"
}

private func limitationsText(_ attribution: ExactAttribution) -> String {
    let limitations = attribution.environment.limitations.map(\.rawValue).sorted()
    return limitations.isEmpty ? "none" : limitations.joined(separator: ",")
}

extension CodeInsight {
    struct ExactDef: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "exact-def",
            abstract: "Resolve a definition with rust-analyzer."
        )

        @OptionGroup var position: ExactPositionQuery

        func run() throws {
            try position.printTargets(method: "definition", subject: "definition") {
                try $0.definition(file: $1, byteOffset: $2)
            }
        }
    }

    struct ExactTypeDef: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "exact-typedef",
            abstract: "Resolve the type definition with rust-analyzer (R8.2)."
        )

        @OptionGroup var position: ExactPositionQuery

        func run() throws {
            try position.printTargets(method: "typeDefinition", subject: "type definition") {
                try $0.typeDefinition(file: $1, byteOffset: $2)
            }
        }
    }

    struct ExactHover: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "exact-hover",
            abstract: "Print language-server hover Markdown for a position."
        )

        @Option(name: .long, help: "Git worktree root.")
        var project: String

        @Option(name: .long, help: "Language: rust, python, typescript or go.")
        var language: String = "rust"

        @Option(name: .long, help: "Project-relative source file.")
        var file: String

        @Option(name: .long, help: "One-based source line.")
        var line: Int

        @Option(name: .long, help: "One-based UTF-8 byte column.")
        var column: Int

        @Option(name: .long, help: "Commit to analyse in a temporary checkout that borrows the workspace's dependencies; defaults to the worktree.")
        var revision: String?

        @Option(name: .long, help: "Project-relative root of the analysis unit (default: the project root).")
        var unit: String = ""

        @Flag(name: .long, help: "Also print definition targets.")
        var definition = false

        func run() throws {
            let root = URL(fileURLWithPath: project, isDirectory: true).standardizedFileURL
            guard let languageID = parsedLanguage(language) else {
                throw ValidationError("--language must be rust, python, typescript or go.")
            }
            let prefix = unit.split(separator: "/").joined(separator: "/")
            let unitFile = prefix.isEmpty ? file : String(file.dropFirst(prefix.count + 1))
            guard prefix.isEmpty || file.hasPrefix(prefix + "/") else {
                throw ValidationError("--file must lie inside --unit.")
            }
            let snapshot = try gitSnapshot(root, commit: revision)
            let byteOffset = try exactByteOffset(snapshot, file: file, line: line, column: column)

            func under(_ base: URL) -> URL {
                prefix.split(separator: "/").reduce(base) { $0.appendingPathComponent(String($1)) }
            }
            // The same dependency rules the app's Exact coordinator applies.
            let pythonPath = languageID == .python
                ? DependencyBorrowing.pythonInterpreter(unitRoot: under(root)) : nil
            var analysisRoot = root
            var borrowed = false
            let store = CheckoutStore(
                parentURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("codeinsight-cli-checkouts", isDirectory: true)
            )
            let owner = UUID()
            defer { try? store.release(owner: owner) }
            if let commit = snapshot as? CommitSnapshot {
                let checkout = try store.root(owner: owner, source: root)
                try checkout.checkout(
                    commit: commit.commitOID,
                    links: DependencyBorrowing.links(
                        language: languageID,
                        snapshot: commit,
                        workspaceRoot: root,
                        unitPrefix: prefix
                    )
                )
                for (path, target) in checkout.borrowedLinks.sorted(by: { $0.key < $1.key }) {
                    print("borrowed \(path) -> \(target.path)")
                }
                borrowed = !checkout.borrowedLinks.isEmpty || pythonPath != nil
                analysisRoot = checkout.url
            }
            if let pythonPath { print("pythonPath \(pythonPath.path)") }
            let unitSnapshot = ProfileSnapshot(snapshot, prefix: prefix) ?? snapshot
            let session = try prepareSession(
                root: under(analysisRoot),
                language: languageID,
                snapshot: unitSnapshot,
                profile: ExactProfileKey(snapshot: snapshot, language: languageID, pathPrefix: prefix),
                pythonPath: pythonPath,
                borrowed: borrowed
            )
            defer { session.close() }
            switch try session.hover(file: unitFile, byteOffset: byteOffset, batch: ExactRequestBatch()) {
            case nil: print("hover unsupported")
            case .cancelled: print("hover cancelled")
            case .completed(nil): print("hover empty")
            case .completed(let markdown?): print(markdown)
            }
            if definition {
                switch try session.definition(file: unitFile, byteOffset: byteOffset) {
                case .completed(let targets):
                    if targets.isEmpty { print("definition none") }
                    for target in targets { print("definition \(position(target))") }
                case .cancelled: print("definition cancelled")
                case .unavailable(let reason): print("definition unavailable: \(reason)")
                }
            }
            print("toolVersion=\(session.attribution.toolVersion)")
            print("limitations=\(limitationsText(session.attribution))")
        }

        private func prepareSession(
            root: URL,
            language: LanguageID,
            snapshot: any Snapshot,
            profile: ExactProfileKey,
            pythonPath: URL?,
            borrowed: Bool
        ) throws -> any ExactSession {
            guard language != .javascript, language != .swift else {
                throw ValidationError("--language must be rust, python, typescript or go.")
            }
            do {
                return try localExactProvider(
                    for: language, projectURL: root, pythonPath: pythonPath, borrowedFromWorkspace: borrowed
                )
                .prepare(snapshot: snapshot, profile: profile, trustMode: .safe)
            } catch let missing as ExactServerMissing {
                throw ValidationError("\(missing.tools) not found")
            }
        }
    }

    struct SnapshotCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "snapshot",
            abstract: "List files in a worktree or commit snapshot."
        )

        @Option(name: .long, help: "Git repository root.")
        var project: String

        @Option(name: .long, help: "Commit revision; defaults to the worktree.")
        var commit: String?

        @OptionGroup var global: GlobalOptions

        func run() throws {
            let snapshot = try gitSnapshot(URL(fileURLWithPath: project, isDirectory: true), commit: commit)
            let files = snapshot.listFiles().map(SnapshotFileJSON.init)
            if global.json {
                try printJSON(files)
            } else {
                for file in files { print("\(file.path)\t\(file.contentID)\t\(file.fileMode)") }
            }
        }
    }

    struct SwitchStats: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "switch-stats",
            abstract: "Measure content reuse and memory across commit switches."
        )

        @Option(name: .long, help: "Git repository root.")
        var project: String

        @Option(name: .long, help: "Commit indexed first; `worktree` captures the working tree as the app does.")
        var from: String

        @Option(name: .long, help: "Commit switched to next; repeat to switch several times in one store.")
        var to: [String] = []

        @Flag(name: .long, help: "Read and write the project's persistent index cache.")
        var persist = false

        @Option(
            name: .long,
            help: "Language: rust, python, typescript, or go (default: the one with the most source files in the worktree)."
        )
        var language: String?

        func run() throws {
            let root = URL(fileURLWithPath: project, isDirectory: true)
            let language = try resolvedLanguage(language, project: project)
            let indexer = persist ? ProjectIndexer(persistingProjectAt: root) : ProjectIndexer()
            defer { if persist { indexer.flushPersistentWrites() } }
            let store = ProjectIndexStore()
            var session = try indexer.indexSnapshot(
                gitSnapshot(root, commit: from == "worktree" ? nil : from), into: store, language: language
            )
            printMemory("from", store: store)
            var elapsed = 0.0
            // The previous session stays alive while the next one is built,
            // as a window keeps its commit until the switch lands.
            for revision in to {
                let startedAt = Date()
                session = try indexer.indexSnapshot(
                    gitSnapshot(root, commit: revision), into: store, language: language
                )
                elapsed = Date().timeIntervalSince(startedAt) * 1_000
                printMemory(revision, store: store, milliseconds: elapsed)
            }
            printError("unit: \(session.paths.resolve(session.analysisProfile.projectRoot))")
            let total = session.stats.reusedCount + session.stats.extractedCount
            let hitRate = total == 0 ? 0 : Double(session.stats.reusedCount) * 100 / Double(total)

            print("totalFiles: \(total)")
            print("reusedCount: \(session.stats.reusedCount)")
            print("extractedCount: \(session.stats.extractedCount)")
            print("hitRate: \(decimal(hitRate))%")
            print("switchMilliseconds: \(decimal(elapsed, digits: 3))")
        }
    }

    struct Parse: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Parse a Rust source file."
        )

        @Argument(help: "Path to a Rust source file.")
        var file: String

        @OptionGroup var global: GlobalOptions

        func run() throws {
            let data = try Data(contentsOf: URL(fileURLWithPath: file))
            guard let grammar = tree_sitter_rust(), let parser = Parser(language: grammar),
                  let root = parser.parse(Array(data))?.rootNode
            else { throw ValidationError("Unable to initialize or run tree-sitter.") }
            if global.json {
                try printJSON(ParseJSON(sExpression: root.sExpression, hasError: root.hasError))
            } else {
                print("\(root.sExpression)\nhasError: \(root.hasError)")
            }
        }
    }

    struct Overview: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the distilled skeleton of a Rust, Python, TypeScript, JavaScript or Go file, each line after its first source line."
        )

        @Argument(help: "Path to a Rust, Python, TypeScript, JavaScript or Go source file.")
        var file: String

        func run() throws {
            let bytes = Array(try Data(contentsOf: URL(fileURLWithPath: file)))
            let javaScript = ["js", "jsx", "mjs", "cjs"].contains((file as NSString).pathExtension)
            guard let mode = javaScript ? LanguageMode(language: .javascript) : LanguageMode.classify(path: file),
                  let lines = distillSkeleton(bytes: bytes, language: mode.language, variant: mode.variant)
            else {
                throw ValidationError(
                    "No skeleton for \(file): only Rust (.rs), Python (.py), TypeScript (.ts, .tsx), "
                        + "JavaScript (.js, .jsx, .mjs, .cjs) and Go (.go) files are distilled."
                )
            }
            let width = max(4, String(lines.compactMap { $0.sourceLines?.lowerBound }.max() ?? 0).count)
            for line in lines {
                let number = line.sourceLines.map { String($0.lowerBound) }
                print(number.map { String(repeating: " ", count: width - $0.count) + $0 + " " + line.text } ?? "")
            }
        }
    }

    struct Index: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Index one language of a project in memory."
        )

        @Argument(help: "Project root to index.")
        var path: String

        @Flag(name: .long, help: "Print detailed index statistics.")
        var stats = false

        @Flag(name: .long, help: "Persist extracted content indexes.")
        var persist = false

        @Option(
            name: .long,
            help: "Language: rust, python, typescript, or go (default: the one with the most source files)."
        )
        var language: String?

        @OptionGroup var global: GlobalOptions

        func run() throws {
            let language = try resolvedLanguage(language, project: path)
            let session = try indexProject(path, persist: persist, language: language)
            if global.json {
                try printJSON(IndexStatsJSON(session.stats))
            } else if stats {
                printStats(session.stats)
            } else {
                print("indexed \(session.stats.fileCount) \(language) files (\(session.stats.uniqueContentCount) unique contents)")
            }
        }
    }

    struct Dump: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print a canonical ContentIndex dump."
        )

        @Argument(help: "Project-relative Rust file.")
        var file: String

        @OptionGroup var options: ProjectOptions

        func run() throws {
            let session = try options.indexed()
            let pathID = try session.path(file, project: options.project)
            let dump = CanonicalDump.render(
                try session.contents(at: pathID), names: session.names, strings: session.strings
            )
            if options.global.json {
                try printJSON(DumpJSON(file: session.paths.resolve(pathID), dump: dump))
            } else {
                print(dump, terminator: "")
            }
        }
    }

    struct Defs: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List definition candidates by name."
        )

        @Argument(help: "Definition name.")
        var name: String

        @OptionGroup var options: ProjectOptions

        func run() throws {
            let session = try options.indexed()
            let definitions = try session.definitions(of: name, context: session.context)
            let certainty: Certainty = definitions.count == 1 ? .probable : .possible
            try options.show(definitions.map { _, facet, pathID in
                DefinitionJSON(
                    kind: "\(facet.kind)",
                    name: session.names.resolve(facet.nameID),
                    certainty: "\(certainty)",
                    location: try session.location(pathID, facet.nameRange),
                    byteRange: ByteRangeJSON(facet.nameRange)
                )
            }) { "\($0.kind) \($0.name) \($0.location.text) \($0.certainty)" }
        }
    }

    struct Callers: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List callers grouped by certainty."
        )

        @Argument(help: "Definition name.")
        var name: String

        @OptionGroup var options: ProjectOptions

        func run() throws {
            let session = try options.indexed()
            let output = try session.callers(of: name, context: session.context).map { caller in
                let calls = try session.contents(at: caller.callSite.pathID).calls
                guard caller.callSite.localKind == .callSite, calls.indices.contains(Int(caller.callSite.localIndex))
                else { throw ValidationError("Caller location is unavailable.") }
                let call = calls[Int(caller.callSite.localIndex)]
                return CallerJSON(
                    certainty: "\(caller.certainty)",
                    dispatch: "\(caller.dispatch)",
                    location: try session.location(caller.callSite.pathID, call.nameRange),
                    byteRange: ByteRangeJSON(call.range),
                    regionKind: "\(caller.region.kind)",
                    function: caller.associatedFacet.map { session.names.resolve($0.nameID) }
                )
            }
            if options.global.json { return try printJSON(output) }
            for certainty in [Certainty.strong, .probable, .possible, .unresolved] {
                let group = output.filter { $0.certainty == "\(certainty)" }
                guard !group.isEmpty else { continue }
                print("\(certainty):")
                for caller in group {
                    print("  \(caller.location.text) region=\(caller.regionKind) function=\(caller.function ?? "-")")
                }
            }
        }
    }

    struct Calls: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List calls made by the function at a source line."
        )

        @OptionGroup var options: ProjectOptions

        @Option(name: .long, help: "Project-relative source file.")
        var file: String

        @Option(name: .long, help: "One-based source line in the function.")
        var line: UInt32

        func validate() throws {
            guard line > 0 else {
                throw ValidationError("--line must be greater than zero.")
            }
        }

        func run() throws {
            let session = try options.indexed()
            let pathID = try session.path(file, project: options.project)
            let index = try session.contents(at: pathID)
            guard let lineStart = index.lineTable.byteOffset(line: line, column: 1)
            else { throw ValidationError("Line is outside \(file): \(line)") }
            // The innermost function; of two alike, the later one.
            let match = index.symbols.enumerated().filter { _, facet in
                facet.kind.shape == .function && (facet.range.contains(lineStart)
                    || index.lineTable.lineColumn(at: facet.range.lowerBound)?.line == line)
            }.min {
                let (a, b) = ($0.element.range, $1.element.range)
                return (a.length, b.lowerBound) < (b.length, a.lowerBound)
            }
            guard let match else { throw ValidationError("No function facet at or starting on \(file):\(line).") }

            let result = try session.outgoingCalls(
                from: session.declaration(match.offset, in: pathID), context: session.context
            )
            let output = try result.calls.map { outgoing in
                OutgoingCallJSON(
                    calleeName: outgoing.calleeName,
                    kind: "\(outgoing.call.syntacticKind)",
                    location: try session.location(outgoing.callSite.pathID, outgoing.call.range, in: index),
                    byteRange: ByteRangeJSON(outgoing.call.range),
                    topCandidate: try outgoing.candidates.first.map(session.resolution)
                )
            }
            if options.global.json {
                return try printJSON(OutgoingCallsJSON(completeness: "\(result.completeness)", calls: output))
            }
            if output.isEmpty { print("No outgoing calls (\(result.completeness)).") }
            for call in output {
                let top = call.topCandidate.map { "\($0.certainty)·\($0.dispatch) -> \($0.target.text)" }
                    ?? "unresolved·- -> -"
                print("\(call.calleeName) \(call.kind) \(call.location.text) \(top)")
            }
            if !output.isEmpty, result.completeness == .truncated { print("truncated after \(output.count) calls") }
        }
    }

    struct Impls: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List implementations of a Rust trait."
        )

        @Argument(help: "Trait name.")
        var traitName: String

        @OptionGroup var options: ProjectOptions

        func run() throws {
            let session = try options.indexed()
            try options.show(session.implementations(ofTrait: traitName, context: session.context).map {
                let facet = try session.facet($0.implementation, or: "Implementation location is unavailable.").facet
                return ImplementationJSON(
                    typeName: $0.typeName,
                    certainty: "\($0.certainty)",
                    location: try session.location($0.implementation.pathID, facet.nameRange),
                    traitDefinitions: try $0.traitDefinitions.map(session.targetLocation)
                )
            }) { "\($0.typeName) \($0.location.text) \($0.certainty)" }
        }
    }

    struct Overrides: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List overrides of a Rust trait method."
        )

        @Argument(help: "Trait and method as Trait.method.")
        var traitMethod: String

        @OptionGroup var options: ProjectOptions

        func run() throws {
            guard let separator = traitMethod.lastIndex(of: "."),
                  separator != traitMethod.startIndex,
                  traitMethod.index(after: separator) != traitMethod.endIndex
            else {
                throw ValidationError("Expected Trait.method.")
            }
            let traitName = String(traitMethod[..<separator])
            let methodName = String(traitMethod[traitMethod.index(after: separator)...])
            let session = try options.indexed()
            let method = try session.definitions(of: traitName, context: session.context).lazy
                .filter { $0.1.kind == .rustTrait }
                .compactMap { occurrence, _, pathID in
                    try session.contents(at: pathID).symbols.firstIndex {
                        $0.kind == .rustMethod && $0.parentFacetIndex == occurrence.localIndex
                            && session.names.resolve($0.nameID) == methodName
                    }.map { session.declaration($0, in: pathID) }
                }.first
            guard let method else { throw ValidationError("Trait method is not indexed: \(traitName).\(methodName)") }

            try options.show(session.overrides(ofTraitMethod: method, context: session.context).map { candidate in
                let (index, method) = try session.facet(candidate.target, or: "Override location is unavailable.")
                guard let parent = method.parentFacetIndex, index.symbols.indices.contains(Int(parent))
                else { throw ValidationError("Override type is unavailable.") }
                return OverrideJSON(
                    typeName: session.names.resolve(index.symbols[Int(parent)].nameID),
                    methodName: session.names.resolve(method.nameID),
                    certainty: "\(candidate.certainty)",
                    dispatch: "\(candidate.dispatch)",
                    location: try session.location(candidate.target.pathID, method.nameRange)
                )
            }) { "\($0.typeName)::\($0.methodName) \($0.location.text) \($0.certainty) \($0.dispatch)" }
        }
    }

    struct Resolve: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Resolve a project source position."
        )

        @Argument(help: "Position as file:line:column (UTF-8 byte column).")
        var position: String

        /// R8.1: append the type hop line for value bindings and fields.
        @Flag(name: .long, help: "Follow the spelled type to its definition.")
        var typeHop = false

        @OptionGroup var options: ProjectOptions

        func run() throws {
            let parsed = try parsePosition(position)
            let session = try options.indexed(inferringFrom: parsed.file)
            let pathID = try session.path(parsed.file, project: options.project)
            guard let offset = try session.contents(at: pathID).lineTable
                .byteOffset(line: parsed.line, column: parsed.column)
            else { throw ValidationError("Position is outside \(parsed.file).") }
            let candidates = try session.resolve(file: pathID, offset: offset, context: session.context)
            try options.show(candidates.map(session.resolution)) {
                "\($0.certainty) \($0.dispatch) [\($0.evidence.joined(separator: ", "))] -> \($0.target.text)"
            }
            if typeHop {
                let hop = try session.typeHop(file: pathID, offset: offset, context: session.context)
                print(CodeInsight.codeinsightTypeHopLine(hop, session: session))
            }
        }
    }

    static func codeinsightTypeHopLine(_ hop: TypeHopResult, session: EngineSession) -> String {
        switch hop {
        case let .targets(candidates, certainty):
            let targets = candidates.compactMap { candidate -> String? in
                guard let facet = try? session.facet(candidate.target, or: "").facet,
                      let location = try? session.location(candidate.target.pathID, facet.nameRange), location.line > 0
                else { return nil }
                return location.text
            }
            return targets.isEmpty ? "type -> none" : "type -> \(targets.joined(separator: ", ")) (\(certainty))"
        case let .primitive(name): return "type -> primitive \(name)"
        case let .genericUnbounded(name): return "type -> generic \(name)"
        case .none: return "type -> none"
        }
    }

    struct Symsearch: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "symsearch",
            abstract: "Fuzzily search project symbols."
        )

        @Argument(help: "Symbol query.")
        var query: String

        @OptionGroup var options: ProjectOptions

        @Option(name: .long, help: "Maximum number of results.")
        var limit = 20

        func validate() throws {
            guard limit > 0 else {
                throw ValidationError("--limit must be greater than zero.")
            }
        }

        func run() throws {
            let session = try options.indexed()
            let hits = try session.searchSymbols(
                query: query, limit: limit, boost: SearchBoost(), context: session.context
            )
            if hits.isEmpty, !options.global.json { return print("No symbols matched \"\(query)\".") }
            try options.show(hits.enumerated().map { offset, hit in
                SymbolSearchJSON(
                    rank: offset + 1,
                    score: hit.score,
                    kind: "\(hit.facet.kind)",
                    name: session.names.resolve(hit.nameID),
                    file: hit.path,
                    line: hit.line,
                    column: hit.column,
                    byteRange: ByteRangeJSON(hit.facet.nameRange),
                    matchRanges: hit.matchRanges.map {
                        MatchRangeJSON(lowerBound: $0.lowerBound, upperBound: $0.upperBound)
                    }
                )
            }) {
                "\($0.rank)  \(decimal($0.score, digits: 2))  \($0.kind)  \($0.name)  \($0.file):\($0.line):\($0.column)"
            }
        }
    }

    struct Symbols: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List every indexed declaration of the project (one row per declaration)."
        )

        @OptionGroup var options: ProjectOptions

        @Option(name: .long, help: "Comma-separated shapes: function, struct, enum, class, typeAlias, trait, impl, module, macro, value.")
        var kind: String?

        @Flag(name: .long, help: "Only declarations written as public (pub, export, no leading _).")
        var `public` = false

        @Option(name: .long, help: "Only files under this project-relative path.")
        var path: String?

        func run() throws {
            let session = try options.indexed()
            let listing = try session.projectSymbols(context: session.context)
            let shapes = kind.map { Set($0.split(separator: ",").map(String.init)) }
            let rows = listing.symbols.filter { symbol in
                let file = listing.files[symbol.fileIndex].path
                return (shapes?.contains("\(symbol.kind.shape)") ?? true)
                    && (!self.public || symbol.visibility == .public)
                    && (path.map { isWithin(root: $0, path: file) } ?? true)
            }.map { symbol in
                ProjectSymbolJSON(
                    name: symbol.name,
                    kind: "\(symbol.kind)",
                    visibility: symbol.visibility.map { "\($0)" },
                    file: listing.files[symbol.fileIndex].path,
                    line: symbol.line,
                    module: listing.files[symbol.fileIndex].modulePath,
                    implTrait: symbol.implTraitName,
                    receiver: symbol.receiverTypeName
                )
            }
            try options.show(rows) { "\($0.file):\($0.line)  \($0.kind)  \($0.visibility ?? "-")  \($0.name)" }
            if !options.global.json { print("\(rows.count) symbols in \(Set(rows.map(\.file)).count) files") }
        }
    }

    struct Search: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Search project source contents."
        )

        @Argument(parsing: .allUnrecognized, help: "One quoted query: words, OR, exclusions, path:, in:, near:, same:fn. Use -- before a query that matches an option name.")
        var patterns: [String] = []

        @OptionGroup var options: ProjectOptions

        @Flag(name: .long, help: "Interpret the pattern as a regular expression.")
        var regex = false

        @Flag(name: .long, help: "Match case sensitively.")
        var caseSensitive = false

        @Flag(name: .long, help: "Match whole words for unquoted terms.")
        var wholeWord = false

        @Option(name: .customLong("repeat"), help: "Run the search N times after indexing once; report timings to stderr.")
        var repeatCount: Int?

        @Option(name: .long, help: "Search this commit's snapshot instead of the working tree's files.")
        var commit: String?

        @Flag(name: .long, help: "Search a captured snapshot of the working tree, as the app does, instead of indexing the directory.")
        var worktreeSnapshot = false

        func validate() throws {
            guard patterns.count == 1 else {
                throw ValidationError("Supply exactly one quoted query; check for unrecognized options. Use -- before a query that matches an option name.")
            }
            if let repeatCount, repeatCount < 1 {
                throw ValidationError("--repeat must be a positive integer.")
            }
        }

        func run() async throws {
            let query: ProjectSearchQuery
            do {
                query = try ProjectSearchQuery.parse(patterns[0], isRegex: regex)
            } catch let error as ProjectSearchQuery.ParseError {
                throw ValidationError("Invalid query at UTF-16 offset \(error.range.lowerBound): \(error.localizedDescription)")
            }
            let indexStarted = ContinuousClock.now
            let projectURL = URL(fileURLWithPath: options.project, isDirectory: true)
            let snapshot = commit != nil || worktreeSnapshot ? try gitSnapshot(projectURL, commit: commit) : nil
            let sessions: [EngineSession]
            if let snapshot {
                let indexer = options.persist ? ProjectIndexer(persistingProjectAt: projectURL) : ProjectIndexer()
                defer { if options.persist { indexer.flushPersistentWrites() } }
                let prepared = try indexer.prepareSnapshot(
                    snapshot,
                    into: ProjectIndexStore(),
                    language: resolvedLanguage(options.language, project: options.project, snapshot: snapshot)
                )
                sessions = try indexer.completeSnapshot(prepared)
            } else {
                sessions = [try options.indexed()]
            }
            // All units share the snapshot's path interner and indexing statistics.
            guard let firstSession = sessions.first else { throw ValidationError("No analysis unit found.") }
            if repeatCount != nil {
                printError("index ready_ms=\(milliseconds(since: indexStarted)) files=\(firstSession.stats.fileCount) extracted=\(firstSession.stats.extractedCount) reused=\(firstSession.stats.reusedCount)")
            }
            var matchesByPath: [PathID: [SearchMatch]] = [:]
            var finalBatches: [SearchBatch] = []
            var completeness = Completeness.complete
            var truncatedPathIDs: Set<PathID> = []
            var firstResultTimes: [Double] = []
            var completeTimes: [Double] = []
            for iteration in 1...(repeatCount ?? 1) {
                matchesByPath.removeAll(keepingCapacity: true)
                truncatedPathIDs.removeAll(keepingCapacity: true)
                completeness = .complete
                let started = ContinuousClock.now
                finalBatches.removeAll(keepingCapacity: true)
                var firstResult: Double?
                for session in sessions {
                    let stream = try session.search(
                        query, caseSensitive: caseSensitive, wholeWord: wholeWord,
                        isRegex: regex, context: session.context
                    )
                    for try await batch in stream {
                        if firstResult == nil, batch.matchesByPath.values.contains(where: { !$0.isEmpty }) {
                            firstResult = milliseconds(since: started)
                        }
                        for (pathID, matches) in batch.matchesByPath {
                            matchesByPath[pathID, default: []].append(contentsOf: matches)
                        }
                        if batch.isFinal { finalBatches.append(batch) }
                        if batch.completeness != .complete { completeness = batch.completeness }
                        truncatedPathIDs.formUnion(batch.truncatedPathIDs)
                    }
                    try Task.checkCancellation()
                }
                let complete = milliseconds(since: started)
                if repeatCount != nil {
                    if let firstResult { firstResultTimes.append(firstResult) }
                    completeTimes.append(complete)
                    printError("search run=\(iteration) first_result_ms=\(firstResult.map { String($0) } ?? "none") complete_ms=\(complete) matches=\(matchesByPath.values.reduce(0) { $0 + $1.count }) completeness=\(completeness)")
                }
            }
            if repeatCount != nil {
                printError("search median first_result_ms=\(median(firstResultTimes).map { String($0) } ?? "none") complete_ms=\(median(completeTimes)!) runs=\(completeTimes.count)")
            }

            let files = matchesByPath.map { pathID, matches in
                ContentSearchFileJSON(
                    file: firstSession.paths.resolve(pathID),
                    matches: matches.sorted {
                        $0.byteRange.lowerBound < $1.byteRange.lowerBound
                    }.map(ContentSearchMatchJSON.init),
                    isTruncated: truncatedPathIDs.contains(pathID)
                )
            }.sorted { $0.file < $1.file }
            let totalMatches = files.reduce(0) { $0 + $1.matches.count }
            let truncatedFiles = truncatedPathIDs.map(firstSession.paths.resolve).sorted()
            let coverage = ContentSearchCoverageJSON(finalBatches)

            if options.global.json {
                try printJSON(ContentSearchJSON(
                    completeness: "\(completeness)",
                    totalMatches: totalMatches,
                    fileCount: files.count,
                    files: files,
                    truncatedFiles: truncatedFiles,
                    coverage: coverage
                ))
            } else {
                for file in files {
                    for match in file.matches {
                        print("\(file.file):\(match.line):\(match.column): [\(match.conditionIndices.map { String($0 + 1) }.joined(separator: ","))] \(match.symbolName.map { $0 + ": " } ?? "")\(match.lineText)")
                    }
                }
                print("\(totalMatches) matches in \(files.count) files")
                if !finalBatches.isEmpty {
                    print("Searched \(coverage.searchedPathCount) source files (\(coverage.searchedLanguages.joined(separator: ", "))). Path excluded: \(coverage.excludedPathCount); non-source: \(coverage.nonSourcePathCount); project rules: \(coverage.projectExcludedPathCount.map(String.init) ?? "unknown"); regex skipped: \(coverage.regexSkippedPathCount).")
                    if !coverage.truncatedConditionIndices.isEmpty {
                        print("Incomplete conditions: \(coverage.truncatedConditionIndices.sorted().map { String($0 + 1) }.joined(separator: ", "))")
                    }
                }
                if completeness == .truncated {
                    print("Results truncated.")
                }
            }
        }

        private func milliseconds(since start: ContinuousClock.Instant) -> Double {
            let parts = start.duration(to: .now).components
            return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
        }

        private func median(_ samples: [Double]) -> Double? {
            guard !samples.isEmpty else { return nil }
            let sorted = samples.sorted()
            return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        }
    }

    struct Goldset: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Evaluate resolution assertions against a corpus."
        )

        @Argument(help: "Gold-set assertion file.")
        var goldFile: String

        @Option(name: .long, help: "Corpus root to index.")
        var corpus: String

        @Flag(name: .long, help: "Persist extracted content indexes.")
        var persist = false

        @Option(name: .long, help: "Language to evaluate (default: rust).")
        var language: String = "rust"

        @OptionGroup var global: GlobalOptions

        func run() throws {
            let corpusURL = URL(fileURLWithPath: corpus, isDirectory: true)
            guard let languageID = parsedLanguage(language) else {
                throw ValidationError("unsupported language: \(language)")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: corpusURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                throw ValidationError("corpus not found or not a directory: \(corpusURL.path)")
            }
            let report = try evaluateGoldSet(
                at: URL(fileURLWithPath: goldFile),
                corpus: corpusURL,
                persist: persist,
                language: languageID
            )
            if global.json { try printJSON(report) } else { printGoldSet(report) }
            if report.unexpectedFailures > 0 { throw ExitCode.failure }
        }
    }
}

private struct ParseJSON: Encodable {
    let sExpression: String
    let hasError: Bool
}

private struct SnapshotFileJSON: Encodable {
    let path: String
    let contentID: String
    let fileMode: String

    init(_ file: (path: String, contentID: ContentID, fileMode: FileMode)) {
        path = file.path
        contentID = String(file.contentID.bytes.hex.prefix(12))
        fileMode = "\(file.fileMode)"
    }
}

private struct IndexStatsJSON: Encodable {
    let files: Int
    let uniqueContents: Int
    let scopes: Int
    let bindings: Int
    let symbols: Int
    let calls: Int
    let imports: Int
    let elapsedMilliseconds: UInt64
    let reusedContents: Int
    let extractedContents: Int
    let filesWithErrorNodes: Int

    init(_ stats: IndexStats) {
        files = stats.fileCount
        uniqueContents = stats.uniqueContentCount
        scopes = stats.scopeCount
        bindings = stats.bindingCount
        symbols = stats.symbolCount
        calls = stats.callCount
        imports = stats.importCount
        elapsedMilliseconds = stats.elapsedMilliseconds
        reusedContents = stats.reusedCount
        extractedContents = stats.extractedCount
        filesWithErrorNodes = stats.filesWithErrorNodes
    }
}

private struct DumpJSON: Encodable {
    let file: String
    let dump: String
}

private struct ByteRangeJSON: Encodable {
    let lowerBound: UInt32
    let upperBound: UInt32

    init(_ range: CodeInsightCore.ByteRange) {
        lowerBound = range.lowerBound
        upperBound = range.upperBound
    }
}

private struct LocationJSON: Encodable {
    let file: String
    let line: UInt32
    let column: UInt32
    let byteOffset: UInt32

    var text: String { "\(file):\(line):\(column)" }
}

private struct DefinitionJSON: Encodable {
    let kind: String
    let name: String
    let certainty: String
    let location: LocationJSON
    let byteRange: ByteRangeJSON
}

private struct CallerJSON: Encodable {
    let certainty: String
    let dispatch: String
    let location: LocationJSON
    let byteRange: ByteRangeJSON
    let regionKind: String
    let function: String?
}

private struct OutgoingCallJSON: Encodable {
    let calleeName: String
    let kind: String
    let location: LocationJSON
    let byteRange: ByteRangeJSON
    let topCandidate: ResolutionJSON?
}

private struct OutgoingCallsJSON: Encodable {
    let completeness: String
    let calls: [OutgoingCallJSON]
}

private struct ImplementationJSON: Encodable {
    let typeName: String
    let certainty: String
    let location: LocationJSON
    let traitDefinitions: [LocationJSON]
}

private struct OverrideJSON: Encodable {
    let typeName: String
    let methodName: String
    let certainty: String
    let dispatch: String
    let location: LocationJSON
}

private struct ResolutionJSON: Encodable {
    let certainty: String
    let dispatch: String
    let provenance: String
    let completeness: String
    let evidence: [String]
    let target: LocationJSON
    let byteRange: ByteRangeJSON
}

private struct MatchRangeJSON: Encodable {
    let lowerBound: Int
    let upperBound: Int
}

private struct ProjectSymbolJSON: Encodable {
    let name: String
    let kind: String
    let visibility: String?
    let file: String
    let line: UInt32
    let module: [String]?
    let implTrait: String?
    let receiver: String?
}

private struct SymbolSearchJSON: Encodable {
    let rank: Int
    let score: Double
    let kind: String
    let name: String
    let file: String
    let line: UInt32
    let column: UInt32
    let byteRange: ByteRangeJSON
    let matchRanges: [MatchRangeJSON]
}

private struct ContentSearchJSON: Encodable {
    let completeness: String
    let totalMatches: Int
    let fileCount: Int
    let files: [ContentSearchFileJSON]
    let truncatedFiles: [String]
    let coverage: ContentSearchCoverageJSON
}

private struct ContentSearchCoverageJSON: Encodable {
    let searchedPathCount: Int
    let excludedPathCount: Int
    let searchedLanguages: [String]
    let nonSourcePathCount: Int
    let projectExcludedPathCount: Int?
    let regexSkippedPathCount: Int
    let truncatedConditionIndices: [Int]

    init(_ batches: [SearchBatch]) {
        searchedPathCount = batches.reduce(0) { $0 + $1.searchedPathCount }
        excludedPathCount = batches.reduce(0) { $0 + $1.excludedPathCount }
        searchedLanguages = Set(batches.flatMap(\.searchedLanguages))
            .sorted { $0.rawValue < $1.rawValue }.map { "\($0)" }
        // These two counts describe the shared manifest, once for the whole project.
        nonSourcePathCount = batches.first?.nonSourcePathCount ?? 0
        projectExcludedPathCount = batches.first?.projectExcludedPathCount
        regexSkippedPathCount = batches.reduce(0) { $0 + $1.regexSkippedPathCount }
        truncatedConditionIndices = Set(batches.flatMap(\.truncatedConditionIndices)).sorted()
    }
}

private struct ContentSearchFileJSON: Encodable {
    let file: String
    let matches: [ContentSearchMatchJSON]
    let isTruncated: Bool
}

private struct ContentSearchMatchJSON: Encodable {
    let line: UInt32
    let column: UInt32
    let byteRange: ByteRangeJSON
    let lineText: String
    let conditionIndices: [Int]
    let conditionRanges: [Int: [ByteRangeJSON]]
    let symbolName: String?

    init(_ match: SearchMatch) {
        line = match.line
        column = match.column
        byteRange = ByteRangeJSON(match.byteRange)
        lineText = match.lineText
        conditionIndices = match.conditionIndices
        conditionRanges = match.conditionRanges.mapValues { $0.map(ByteRangeJSON.init) }
        symbolName = match.symbolName
    }
}

/// One line per switch: process footprint, source bytes the store
/// keeps, and a rough size of its content indexes (array payloads only).
private func printMemory(_ label: String, store: ProjectIndexStore, milliseconds: Double = 0) {
    var info = rusage_info_v2()
    let footprint = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(getpid(), RUSAGE_INFO_V2, $0)
        }
    } == 0 ? info.ri_phys_footprint : 0
    let indexes = store.contentIndexes.values
    func size<T>(_ array: [T]) -> Int { array.count * MemoryLayout<T>.stride }
    let indexBytes = indexes.reduce(0) { total, index in
        total + size(index.scopes) + size(index.bindings) + size(index.executableRegions)
            + size(index.symbols) + size(index.implRelations) + size(index.supertypes)
            + size(index.calls) + size(index.imports) + size(index.exports)
            + size(index.lineTable.lineStarts) + size(index.regions)
    }
    let mib = { (bytes: Int) in decimal(Double(bytes) / 1_048_576) }
    print("switch \(label) ms=\(decimal(milliseconds, digits: 0)) footprintMiB=\(mib(Int(footprint)))"
        + " sourceBytesMiB=\(mib(store.retainedContentByteCount())) contentIndexes=\(indexes.count)"
        + " contentIndexMiB≈\(mib(indexBytes))")
}

private func indexProject(_ path: String, persist: Bool, language: LanguageID) throws -> EngineSession {
    let root = URL(fileURLWithPath: path, isDirectory: true)
    let indexer = persist ? ProjectIndexer(persistingProjectAt: root) : ProjectIndexer()
    let session = try indexer.index(root: root, language: language)
    if persist { indexer.flushPersistentWrites() }
    return session
}

extension EngineSession {
    fileprivate var context: QueryContext {
        QueryContext(snapshotID: snapshotID, analysisProfileID: analysisProfile.id, generation: 1)
    }

    fileprivate func path(_ input: String, project: String) throws -> PathID {
        let root = URL(fileURLWithPath: project, isDirectory: true).standardizedFileURL.pathComponents
        let components = URL(fileURLWithPath: input).standardizedFileURL.pathComponents
        let direct = input.hasPrefix("./") ? String(input.dropFirst(2)) : input
        let relative = components.starts(with: root) ? components.dropFirst(root.count).joined(separator: "/") : direct
        guard let file = manifest.files.first(where: { [direct, relative].contains(paths.resolve($0.pathID)) })
        else { throw ValidationError("File is not indexed: \(input)") }
        return file.pathID
    }

    fileprivate func contents(at pathID: PathID) throws -> ContentIndex {
        guard let index = contentForCLI(at: pathID) else { throw ValidationError("Indexed content is unavailable.") }
        return index
    }

    fileprivate func declaration(_ facetIndex: Int, in pathID: PathID) -> SymbolOccurrenceID {
        SymbolOccurrenceID(
            snapshotID: snapshotID, pathID: pathID, localKind: .declarationFacet, localIndex: UInt32(facetIndex)
        )
    }

    fileprivate func facet(
        _ occurrence: SymbolOccurrenceID, or problem: String
    ) throws -> (index: ContentIndex, facet: DeclarationFacet) {
        let index = try contents(at: occurrence.pathID)
        guard occurrence.localKind == .declarationFacet, index.symbols.indices.contains(Int(occurrence.localIndex))
        else { throw ValidationError(problem) }
        return (index, index.symbols[Int(occurrence.localIndex)])
    }

    /// Where `range` starts.
    fileprivate func location(
        _ pathID: PathID, _ range: CodeInsightCore.ByteRange, in index: ContentIndex? = nil
    ) throws -> LocationJSON {
        let offset = range.lowerBound
        let coordinate = try (index ?? contents(at: pathID)).lineTable.lineColumn(at: offset) ?? (0, 0)
        return LocationJSON(
            file: paths.resolve(pathID), line: coordinate.line, column: coordinate.column, byteOffset: offset
        )
    }

    private func targetRange(_ candidate: ResolutionCandidate) throws -> CodeInsightCore.ByteRange {
        guard let range = try contents(at: candidate.target.pathID).range(of: candidate.target)
        else { throw ValidationError("Resolution target is unavailable.") }
        return range
    }

    fileprivate func targetLocation(_ candidate: ResolutionCandidate) throws -> LocationJSON {
        try location(candidate.target.pathID, targetRange(candidate))
    }

    fileprivate func resolution(_ candidate: ResolutionCandidate) throws -> ResolutionJSON {
        ResolutionJSON(
            certainty: "\(candidate.certainty)",
            dispatch: "\(candidate.dispatch)",
            provenance: "\(candidate.provenance)",
            completeness: "\(candidate.completeness)",
            evidence: candidate.evidence.map(evidenceSummary),
            target: try targetLocation(candidate),
            byteRange: ByteRangeJSON(try targetRange(candidate))
        )
    }
}

private func parsePosition(
    _ value: String
) throws -> (file: String, line: UInt32, column: UInt32) {
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count >= 3,
          let line = UInt32(parts[parts.count - 2]), line > 0,
          let column = UInt32(parts[parts.count - 1]), column > 0
    else {
        throw ValidationError("Expected file:line:column.")
    }
    return (parts.dropLast(2).joined(separator: ":"), line, column)
}

private func evidenceSummary(_ evidence: ResolutionEvidence) -> String {
    switch evidence {
    case let .lexicalBinding(index): "lexicalBinding#\(index)"
    case let .uniqueImport(index): "uniqueImport#\(index)"
    case let .sameFile(pathID): "sameFile#\(pathID.rawValue)"
    case let .nameOnly(nameID): "nameOnly#\(nameID.rawValue)"
    case let .methodNameOnly(nameID): "methodNameOnly#\(nameID.rawValue)"
    case let .receiverType(nameID): "receiverType#\(nameID.rawValue)"
    case let .memberBinding(index): "memberBinding#\(index)"
    }
}

private func printStats(_ stats: IndexStats) {
    print("files: \(stats.fileCount)")
    print("uniqueContents: \(stats.uniqueContentCount)")
    print("scopes: \(stats.scopeCount)")
    print("bindings: \(stats.bindingCount)")
    print("symbols: \(stats.symbolCount)")
    print("calls: \(stats.callCount)")
    print("imports: \(stats.importCount)")
    print("elapsedMilliseconds: \(stats.elapsedMilliseconds)")
    print("filesWithErrorNodes: \(stats.filesWithErrorNodes)")
}

private func printGoldSet(_ report: GoldSetReport) {
    func ratio(_ passed: Int, _ total: Int) -> String {
        let percent = total == 0 ? 0 : Double(passed) * 100 / Double(total)
        return "\(passed)/\(total) (\(decimal(percent))%)"
    }
    print("metric\tvalue")
    print("total\t\(report.total)")
    print("def Top-1\t\(ratio(report.defTop1Passed, report.defTop1Total))")
    print("def5 Top-5\t\(ratio(report.def5Top5Passed, report.def5Top5Total))")
    print("nostrong violations\t\(report.noStrongViolations)")
    print("unresolved\t\(ratio(report.unresolvedPassed, report.unresolvedTotal))")
    print("no results\t\(report.noResults)")
    print("KNOWN-FAIL\t\(report.knownFailures)")
    print("unexpected failures\t\(report.unexpectedFailures)")
    for failure in report.failures { print("FAIL\t\(failure)") }
}

private func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    FileHandle.standardOutput.write(try encoder.encode(value) + [0x0A])
}
