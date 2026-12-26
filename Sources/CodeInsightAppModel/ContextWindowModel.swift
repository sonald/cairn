import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightReaderCore
import Foundation
import Observation

@MainActor
@Observable
public final class ContextWindowModel {
    /// R6.1: what the lens tracks (T1=B) — orthogonal to `isPinned`.
    public enum Tracking: String, Codable, Sendable {
        case symbol
        case enclosing
    }

    public enum Mode: Sendable {
        case follow
        case pinned
    }

    public struct Candidate: Sendable {
        /// The structured facts a candidate stands on. Every label and badge
        /// is derived from them; nothing reads a presented string back.
        public enum Basis: Sendable {
            case resolved(
                certainty: Certainty,
                dispatch: DispatchKind,
                provenance: ResolutionProvenance
            )
            /// `dependency` names the package an external answer lies in.
            case exact(ExactAttribution, origin: ExactOrigin, language: LanguageID, dependency: String? = nil)
        }

        public let symbol: SymbolOccurrenceID?
        public let path: String
        public let line: UInt32
        public let column: UInt32
        public let excerpt: String
        public var bindingKind: String?
        public let targetByteOffset: UInt32
        public fileprivate(set) var basis: Basis
        /// The local answer is an import binding: the index did not resolve
        /// past the import to a declaration.
        public var isImportBinding = false

        func with(_ basis: Basis) -> Candidate {
            var copy = self
            copy.basis = basis
            return copy
        }

        public var certainty: Certainty {
            if case let .resolved(certainty, _, _) = basis { return certainty }
            return .exact
        }

        public var provenance: ResolutionProvenance {
            if case let .resolved(_, _, provenance) = basis { return provenance }
            return .lsp
        }

        public var exactAttribution: ExactAttribution? {
            if case let .exact(attribution, _, _, _) = basis { return attribution }
            return nil
        }

        public var exactOrigin: ExactOrigin? {
            if case let .exact(_, origin, _, _) = basis { return origin }
            return nil
        }

        public var label: String {
            switch basis {
            case let .resolved(certainty, dispatch, _):
                "\(resolutionCertaintyLabel(certainty))·\(resolutionDispatchLabel(dispatch))"
            case .exact(_, _, _, nil):
                localized("model.context.exactDirect")
            case .exact:
                localized("model.context.external")
            }
        }

        public var provenanceBadge: String {
            guard case let .exact(attribution, origin, language, dependency) = basis else { return label }
            let badge = exactProvenanceBadge(attribution: attribution, origin: origin, language: language)
            return dependency.map { "\(label) · \($0) · \(badge)" } ?? badge
        }
    }

    public enum Stage: Sendable {
        case idle
        case indexBuilding
        case candidates([Candidate], selected: Int)
        /// The lens shows the type a value binding or field points to (P1).
        case typeHop(TypeHop, selected: Int)
        /// R5: the lens shows the declaration enclosing the caret.
        case enclosing(EnclosingScope)
    }

    /// R5.2: the declaration enclosing the caret — document comment start
    /// through the signature end, plus the first body line, and its size.
    public struct EnclosingScope: Sendable, Equatable {
        public let path: String
        public let kind: OutlineKind
        public let name: String
        public let nameLine: UInt32
        /// Where "open" lands: on the name, so the caret stays inside the
        /// scope (the display range starts at the doc comment above it).
        public let nameOffset: UInt32
        public let displayRange: CodeInsightCore.ByteRange
        public let signatureEndLine: UInt32
        public let bodyFirstLine: UInt32
        public let bodyLineCount: Int
        public let methodCount: Int?
    }

    /// Everything the model needs from the syntactic type hop (P1.4).
    package struct TypeHopAnswer: Sendable {
        let result: TypeHopResult
        let viaText: String?
        let viaKind: TypeHopViaKind?
        let boundNote: String?
    }

    /// One type-hop presentation: the binding the user pointed at (`via`)
    /// plus the type candidates the window may display (R1/R7).
    public struct TypeHop: Sendable {
        public enum Showing: Sendable { case type, declaration }

        public let via: Candidate
        public let viaText: String
        public let viaKind: String
        public var targets: [Candidate]
        public var showing: Showing = .type
        public var boundNote: String?
        /// Set while a `typeDefinition` request is in flight (P2).
        public var pendingExact = false
        /// Exact answered the type query but nothing was presentable (P2).
        public var exactFoundNoType = false

        /// Target text while `targets` is empty (P2): resolving, nothing
        /// found, or the exact layer is not ready.
        public var unresolvedText: String {
            localized(
                pendingExact ? "model.typehop.resolving"
                    : exactFoundNoType ? "model.typehop.noTypeFound"
                    : "model.typehop.pendingExact"
            )
        }
    }

    private struct Token: Sendable {
        let file: String
        let offset: UInt32
    }

    private struct LocatedToken: Equatable, Sendable {
        let file: String
        let range: ByteRange

        func covers(_ token: Token) -> Bool {
            file == token.file && range.contains(token.offset)
        }
    }

    /// One question, and what an answer to it must still match.
    private struct Query: Sendable {
        let token: Token
        var session: EngineSession
        var context: QueryContext
        /// The lens request it belongs to; nil for a jump, which never
        /// touches what the lens shows.
        var request: UInt64?
        /// Ask for the type definition along with the definition.
        var typeDefinition = false
        /// The user's choice when the question was sent.
        var selectionEpoch: UInt64?
    }

    typealias Resolver = @MainActor (
        EngineSession,
        PathID,
        UInt32,
        QueryContext
    ) async throws -> [ResolutionCandidate]
    /// The syntactic type hop plus the first hop's spelled binding text.
    typealias TypeHopResolver = @MainActor (
        EngineSession,
        PathID,
        UInt32,
        QueryContext
    ) async throws -> TypeHopAnswer
    typealias ExactQuery<Reply> = @MainActor (String, UInt32, UInt64, ExactRequestBatch) async -> Reply?
    typealias TypeDefinitionResolver = ExactQuery<ExactCoordinator.TypeDefinitionResult>
    typealias ExactResolver = ExactQuery<ExactCoordinator.DefinitionResult>
    typealias Loader = @Sendable (URL, LanguageMode) async -> ReaderDocument?
    /// Reads the current content identity of a project file for Exact
    /// verification; nil when the file cannot be read.
    typealias ContentIdentityReader = @Sendable (URL) async -> ContentID?

    public var mode: Mode { isPinned ? .pinned : .follow }
    public private(set) var tracking: Tracking = .symbol
    public private(set) var isPinned = false
    /// R4.3: the caret sits on no symbol; the lens keeps the last content.
    public private(set) var isShowingPreviousToken = false
    public private(set) var stage: Stage = .idle
    public private(set) var requestID: UInt64 = 0
    /// Reports a project path whose content no longer matches the indexed
    /// bytes an Exact reply was computed against, so the owner can surface a
    /// stale-index notice instead of silently mixing contents.
    package var onStaleIndexContent: (@MainActor (String) -> Void)?
    /// How dependency files are read at the moment; nil reads this Mac's
    /// disk (a remote project reads them on its host).
    package var dependencySource: (@MainActor () -> DocumentLoader.ContentSource?)?

    private let resolver: Resolver
    private var typeHopResolver: TypeHopResolver?
    private var typeDefinitionResolver: TypeDefinitionResolver?
    private var typeDefinitionReadiness: (() -> String?)?
    private let loader: Loader?
    private var exactResolver: ExactResolver?
    private var hoverResolver: ExactQuery<ExactCoordinator.HoverResult>?
    private var projectState: ProjectState = .empty
    /// Shown instead of the click hint when nothing can be looked up.
    public var unavailableReason: String? {
        if case .browsing = projectState { ProjectState.browseOnlyReason } else { nil }
    }
    private var root: URL?
    private var contentSource: DocumentLoader.ContentSource?
    private var pendingToken: Token?
    /// The last lookup that showed nothing. The workspace publishes a
    /// cached session before the full one; a click the partial index could
    /// not answer is looked up again when the fuller session arrives.
    private var unansweredToken: (token: Token, trigger: Trigger)?
    private var locatedToken: LocatedToken?
    private var displayedToken: Token?
    /// The last eight documents read for excerpts, the latest used last.
    private var recentDocuments: [(path: String, document: ReaderDocument)] = []
    private var exactBatch: ExactRequestBatch?
    private var cancelExactBatch: (@MainActor (ExactRequestBatch) -> Void)?
    private let contentIdentityOverride: ContentIdentityReader?
    /// Advances on every explicit user selection change. An Exact reply
    /// arriving after the user chose a candidate upgrades in place and never
    /// moves that choice.
    private var selectionEpoch: UInt64 = 0

    public convenience init() {
        self.init(
            { session, file, offset, context in
                try session.resolve(file: file, offset: offset, context: context)
            },
            typeHopResolver: { session, file, offset, context in
                let result = try session.typeHop(file: file, offset: offset, context: context)
                let spelling = try? session.bindingSpelling(file: file, offset: offset, context: context)
                return TypeHopAnswer(
                    result: result,
                    viaText: spelling?.text,
                    viaKind: spelling?.kind,
                    boundNote: spelling?.boundNote
                )
            }
        )
    }

    init(
        _ resolver: @escaping Resolver,
        loader: Loader? = nil,
        exactResolver: ExactResolver? = nil,
        contentIdentity: ContentIdentityReader? = nil,
        typeHopResolver: TypeHopResolver? = nil,
        typeDefinitionResolver: TypeDefinitionResolver? = nil,
        typeDefinitionReadiness: (() -> String?)? = nil
    ) {
        self.resolver = resolver
        self.loader = loader
        self.exactResolver = exactResolver
        self.typeHopResolver = typeHopResolver
        self.typeDefinitionResolver = typeDefinitionResolver
        self.typeDefinitionReadiness = typeDefinitionReadiness
        contentIdentityOverride = contentIdentity
    }

    func attachExactCoordinator(_ coordinator: ExactCoordinator) {
        exactResolver = { [weak coordinator] in
            await coordinator?.definition(file: $0, byteOffset: $1, generation: $2, batch: $3)
        }
        hoverResolver = { [weak coordinator] in
            await coordinator?.hover(file: $0, byteOffset: $1, generation: $2, batch: $3)
        }
        typeDefinitionResolver = { [weak coordinator] in
            await coordinator?.typeDefinition(file: $0, byteOffset: $1, generation: $2, batch: $3)
        }
        cancelExactBatch = { [weak coordinator] batch in
            coordinator?.cancel(batch: batch)
        }
        typeDefinitionReadiness = { [weak coordinator] in
            guard let coordinator, !coordinator.acceptsRequests else { return nil }
            return switch coordinator.readiness {
            case .ready: nil
            case .preparing: localized("model.typehop.pendingExact")
            case let .unavailable(reason), let .off(reason): reason
            }
        }
    }

    /// Syntactic fallback for the hover card. A declaration name is read
    /// straight from the displayed document; any other identifier resolves
    /// like a click, without touching the panel's stage, and only when the
    /// displayed bytes are the indexed ones.
    package func hoverFallback(
        file: String,
        offset: UInt32,
        contentID: ContentID,
        document: ReaderDocument?
    ) async -> SymbolDoc? {
        // `impl Oid`'s name is a reference to `Oid`, not a declaration.
        if let document,
           let facet = document.outlineFacets.first(where: {
               $0.kind != .impl && $0.nameRange.contains(offset)
           })
        {
            let line = document.lineTable.lineColumn(at: facet.nameRange.lowerBound)?.line
            return syntacticSymbolDoc(
                forDeclarationAt: facet.range,
                in: document,
                location: line.map { "\(file):\($0)" } ?? file
            )
        }
        guard case let .ready(session, context) = projectState,
              let indexed = indexedFile(file, in: session),
              indexed.contentID == contentID,
              let resolved = try? await resolver(session, indexed.pathID, offset, context),
              sessionIsCurrent(session, context)
        else { return nil }
        for resolution in resolved where resolution.certainty != .unresolved {
            guard let (key, index) = session.content(at: resolution.target.pathID),
                  let facet = index.facet(for: resolution.target)
            else { continue }
            let path = session.paths.resolve(resolution.target.pathID)
            guard let targetDocument = await self.document(path: path, key: key) else { continue }
            let location = index.lineTable.lineColumn(at: facet.nameRange.lowerBound)
                .map { "\(path):\($0.line)" } ?? path
            return syntacticSymbolDoc(
                forDeclarationAt: facet.range,
                in: targetDocument,
                location: location
            )
        }
        return nil
    }

    /// The project definition an intra-doc link names, preferring an exact
    /// name match; used by links in the hover card.
    package func definition(named name: String) -> (path: String, byteOffset: UInt32)? {
        guard case let .ready(session, context) = projectState,
              let hits = try? session.searchSymbols(
                  query: name,
                  limit: 50,
                  boost: SearchBoost(),
                  context: context
              ),
              let hit = hits.first(where: { session.names.resolve($0.nameID) == name })
        else { return nil }
        return (hit.path, hit.facet.nameRange.lowerBound)
    }

    /// Exact hover for the card, against the generation the panel queries.
    /// Content the index never saw (another revision) is refused.
    package func exactHover(
        file: String,
        offset: UInt32,
        contentID: ContentID,
        batch: ExactRequestBatch
    ) async -> ExactCoordinator.HoverResult? {
        guard let hoverResolver,
              case let .ready(session, context) = projectState
        else { return nil }
        let indexed = indexedFile(file, in: session)
        guard indexed?.contentID == contentID
            || indexed == nil && exactLocationIsInDependency(file)
        else { return .unavailable(localized("model.hover.revisionNotIndexed")) }
        return await hoverResolver(file, offset, context.generation, batch)
    }

    /// 用户指向的符号（R2.2）：⌘+单击、查看引用/调用方/实现、悬停文档等
    /// "对符号做事"的入口只读它；类型直达（P1）下它仍是那个绑定。
    public var symbolCandidate: Candidate? {
        activeTypeHop?.via ?? chosenCandidate
    }

    /// 窗口显示的内容（R2.3）：正文、路径、徽章、双击打开读它。
    /// 类型直达下按 `showing` 返回类型目标或绑定本身（R7）。
    public var displayedCandidate: Candidate? {
        if let hop = activeTypeHop, hop.showing == .declaration { return hop.via }
        return chosenCandidate ?? activeTypeHop?.via
    }

    /// What the user may cycle through. The enclosing scope renders through
    /// its own header and mini reader and points at no symbol (R5.4).
    private var choices: (candidates: [Candidate], selected: Int) {
        switch stage {
        case let .candidates(candidates, selected): (candidates, selected)
        case let .typeHop(hop, selected): (hop.targets, selected)
        case .idle, .indexBuilding, .enclosing: ([], 0)
        }
    }

    private var chosenCandidate: Candidate? {
        selectedIndex.map { choices.candidates[$0] }
    }

    /// The active type-hop presentation, for the one-hop label (P1.5).
    public var activeTypeHop: TypeHop? {
        if case let .typeHop(hop, _) = stage { return hop }
        return nil
    }

    /// The enclosing-scope presentation (R5).
    public var activeEnclosingScope: EnclosingScope? {
        if case let .enclosing(scope) = stage { return scope }
        return nil
    }

    /// R7.2: switch what the window displays for this hop.
    public func showTypeHop(_ showing: TypeHop.Showing) {
        guard case .typeHop(var hop, let selected) = stage else { return }
        hop.showing = showing
        stage = .typeHop(hop, selected: selected)
    }

    package var selectedLanguageMode: LanguageMode? {
        guard let candidate = symbolCandidate,
              case let .ready(session, _) = projectState
        else { return nil }
        if exactLocationIsInDependency(candidate.path) {
            return dependencyLanguageMode(path: candidate.path)
        }
        return indexedFile(candidate.path, in: session)
            .flatMap { session.content(at: $0.pathID) }?.0.languageMode
    }

    public var candidateCount: Int { choices.candidates.count }

    public var selectedIndex: Int? {
        choices.candidates.indices.contains(choices.selected) ? choices.selected : nil
    }

    public var isIndexBuilding: Bool {
        if case .indexBuilding = stage { return true }
        return false
    }

    public func setMode(_ mode: Mode) {
        setPinned(mode == .pinned)
    }

    /// R6.1: switch what the lens tracks. Switching away from the enclosing
    /// mode replays the current token so the lens shows the symbol again.
    public func setTracking(_ tracking: Tracking) {
        guard tracking != self.tracking else { return }
        self.tracking = tracking
        if tracking == .enclosing {
            switch stage {
            case .candidates, .typeHop:
                symbolStageBeforeEnclosing = (
                    stage, locatedToken, exactBatch != nil ? exactUpgrade : nil
                )
            case .idle, .indexBuilding, .enclosing:
                symbolStageBeforeEnclosing = nil
            }
        }
        // Drop in-flight symbol lookups and Exact work: their results belong
        // to the other mode. Forget the located token so the replay below
        // is not swallowed by the same-token dedup.
        interrupt()
        cancelDwell()
        locatedToken = nil
        isShowingPreviousToken = false
        guard tracking == .symbol else { return }
        let saved = symbolStageBeforeEnclosing
        symbolStageBeforeEnclosing = nil
        // R4.3 holds across the switch: the symbol shown before the
        // enclosing mode comes back at once, with the user's candidate
        // choice, instead of an empty lens until a lookup answers. An
        // interrupted Exact upgrade restarts with the selection epoch it
        // first captured, so a choice made after it was sent still wins.
        if let saved, displayedToken != nil {
            stage = saved.stage
            locatedToken = saved.located
            guard var upgrade = saved.upgrade else { return }
            if saved.located != nil, case let .ready(session, context) = projectState {
                (upgrade.session, upgrade.context, upgrade.request) = (session, context, requestID)
                startExactUpgrade(upgrade)
                return
            }
            // The generation moved on while away: look the token up afresh.
            locatedToken = nil
        } else if case .enclosing = stage {
            stage = .idle
        }
        if mode == .follow, let displayedToken {
            tokenClicked(file: displayedToken.file, offset: displayedToken.offset)
        }
    }

    /// What the symbol mode showed when the enclosing mode took over.
    private var symbolStageBeforeEnclosing: (
        stage: Stage, located: LocatedToken?, upgrade: Query?
    )?

    /// The running Exact upgrade, to restart where it left off. Valid while
    /// `exactBatch` is non-nil.
    private var exactUpgrade: Query?

    /// Drops the lookup and the Exact work in flight.
    private func interrupt() {
        requestID &+= 1
        cancelExactUpgrade()
    }

    private func cancelDwell() {
        pendingDwellTask?.cancel()
        pendingDwellTask = nil
        dwellArmedToken = nil
    }

    /// Drops everything known about the current token.
    private func forgetToken() {
        interrupt()
        locatedToken = nil
        displayedToken = nil
        unansweredToken = nil
    }

    /// R6.1/R6.2: the pin is orthogonal to tracking. Entering the pin keeps
    /// the exact-upgrade semantics of the old `setMode(.pinned)`.
    public func setPinned(_ pinned: Bool) {
        let enteringPin = pinned && !isPinned
        if enteringPin {
            interrupt()
            pendingToken = nil
            if !displaysLocatedToken { locatedToken = nil }
        }
        isPinned = pinned
        if enteringPin,
           let displayedToken,
           case let .ready(session, context) = projectState,
           symbolCandidate != nil
        {
            startExactUpgrade(Query(
                token: displayedToken, session: session, context: context, request: requestID
            ))
        }
    }

    /// The stage shows the located token's answer. While its lookup is in
    /// flight (or found nothing) the stage still holds the previous token's.
    private var displaysLocatedToken: Bool {
        displayedToken.map { locatedToken?.covers($0) == true } ?? false
    }

    public func updateProjectState(
        _ state: ProjectState,
        root: URL?,
        contentSource: DocumentLoader.ContentSource? = nil
    ) {
        let previous = if case let .ready(session, context) = projectState {
            (session, context)
        } else {
            nil as (session: EngineSession, context: QueryContext)?
        }
        let normalizedRoot = root?.standardizedFileURL
        if self.root != normalizedRoot {
            interrupt()
            pendingToken = nil
            displayedToken = nil
            locatedToken = nil
        }
        self.root = normalizedRoot
        self.contentSource = contentSource
        projectState = state

        switch state {
        case .indexing:
            forgetToken()
            stage = .indexBuilding
        case let .ready(session, context):
            if let previous {
                if previous.context.snapshotID != context.snapshotID
                    || previous.context.analysisProfileID != context.analysisProfileID
                {
                    forgetToken()
                    stage = .idle
                } else if previous.context.generation != context.generation {
                    interrupt()
                    locatedToken = nil
                    symbolStageBeforeEnclosing?.located = nil
                    unansweredToken = nil
                } else if previous.session !== session,
                          let unanswered = unansweredToken,
                          mode == .follow, tracking == .symbol
                {
                    // Same snapshot and profile, more of the index (cached →
                    // full): ask again instead of keeping the empty answer.
                    unansweredToken = nil
                    locatedToken = nil
                    look(up: unanswered.token, trigger: unanswered.trigger)
                }
            }
            if let pendingToken {
                self.pendingToken = nil
                look(up: pendingToken)
            } else if case .indexBuilding = stage {
                stage = .idle
            }
        case .empty, .failed, .browsing:
            forgetToken()
            pendingToken = nil
            stage = .idle
        }
    }

    /// R4.2: `.click` fires exact requests immediately; `.caret` delays them
    /// until the caret has dwelled on the same token for `exactDwell`.
    public enum Trigger: Sendable {
        case click
        case caret
    }

    /// Test seam for the caret dwell (R4.2); production uses 400 ms.
    public var exactDwell: Duration = .milliseconds(400)
    private var pendingDwellTask: Task<Void, Never>?
    private var dwellArmedToken: LocatedToken?

    public func tokenClicked(
        file: String,
        offset: UInt32,
        trigger: Trigger = .click
    ) {
        // R5.3: the enclosing mode follows the caret's scope, not symbols.
        guard mode == .follow, tracking == .symbol else { return }
        look(up: Token(file: file, offset: offset), trigger: trigger)
    }

    private func look(up token: Token, trigger: Trigger = .click) {
        Task { [weak self] in
            _ = await self?.lookup(token, trigger: trigger)
        }
    }

    /// R5: the enclosing-function mode. Purely syntactic — no index and no
    /// exact requests; the same outline facet does not refresh the stage.
    public func caretMoved(file: String, offset: UInt32, document: ReaderDocument) {
        guard tracking == .enclosing, !isPinned else { return }
        let facets = ReadingPlan.enclosingAssociatedFacets(at: offset, in: document)
        // Innermost function or method first (closures are not outline
        // facets, so they cannot win); then the innermost type; else idle.
        // `enclosingAssociatedFacets` orders outermost first, so the
        // innermost match is the last one.
        let functions: Set<OutlineKind> = [.fn, .method]
        let types: Set<OutlineKind> = [.impl, .struct, .enum, .trait, .class]
        let chosen = facets.last { functions.contains($0.kind) }
            ?? facets.last { types.contains($0.kind) }
        // R5.1: no function and no type — the placeholder (idle) state.
        guard let facet = chosen,
              let scope = Self.enclosingScope(facet, in: document, path: file)
        else {
            stage = .idle
            isShowingPreviousToken = false
            return
        }
        // The same outline facet does not refresh (R5.3).
        guard activeEnclosingScope != scope else { return }
        enclosingRefreshCount += 1
        stage = .enclosing(scope)
        isShowingPreviousToken = false
    }

    /// Test observable for the same-facet dedup (R5.3): how many enclosing
    /// stages were written.
    package private(set) var enclosingRefreshCount = 0

    /// Builds the display facts for an enclosing facet (R5.2).
    private static func enclosingScope(
        _ facet: OutlineFacet,
        in document: ReaderDocument,
        path: String
    ) -> EnclosingScope? {
        let table = document.lineTable
        func line(at offset: UInt32) -> UInt32? { table.lineColumn(at: offset)?.line }
        guard let nameLine = line(at: facet.nameRange.lowerBound) else { return nil }
        // The first fold region inside the facet that starts after the name:
        // its body start (`{` line) is the signature's last line.
        let braceLine = document.foldRegions.lazy.map(\.bodyRange.lowerBound)
            .filter { $0 >= facet.nameRange.upperBound && $0 < facet.range.upperBound }
            .compactMap(line(at:)).first
        let bodyFirstLine = braceLine.map { $0 + 1 } ?? nameLine
        let docStart = docCommentRange(above: facet.range, in: document)
            .flatMap { line(at: $0.lowerBound) } ?? nameLine
        let displayStart = min(docStart, line(at: facet.range.lowerBound) ?? docStart, nameLine)
        guard let lower = table.byteOffset(line: displayStart, column: 1) else { return nil }
        return EnclosingScope(
            path: path,
            kind: facet.kind,
            name: facet.name,
            nameLine: nameLine,
            nameOffset: facet.nameRange.lowerBound,
            displayRange: ByteRange(lowerBound: lower, upperBound: facet.range.upperBound),
            signatureEndLine: max(nameLine, braceLine ?? nameLine),
            bodyFirstLine: bodyFirstLine,
            bodyLineCount: max(0, Int(line(at: facet.range.upperBound) ?? bodyFirstLine) - Int(bodyFirstLine)),
            methodCount: facet.kind != .impl ? nil : document.outlineFacets.count {
                $0.kind == .method && facet.range.contains($0.range.lowerBound)
            }
        )
    }

    public func explicitJump(file: String, offset: UInt32) async -> Candidate? {
        let token = Token(file: file, offset: offset)
        // Pinned or tracking the enclosing scope: answer the jump without
        // replacing what the lens shows (R6.2, R5.3).
        let local = if mode == .pinned || tracking == .enclosing {
            await resolvedCandidate(file: file, offset: offset)
        } else {
            await lookup(token)
        }
        // On a symbol the index cannot carry to a declaration (no candidate,
        // an import it could not resolve past, or the clicked `let` itself):
        // the language server's definition (often a dependency) is the jump.
        // A not-ready Exact layer is not waited for.
        guard case let .ready(session, context) = projectState,
              let pathID = indexedFile(file, in: session)?.pathID
        else { return local }
        if let range = try? session.tokenRange(file: pathID, offset: offset, context: context) {
            guard local.map({ stopsShortOfADeclaration($0, at: token, range: range) }) ?? true
            else { return local }
        } else {
            // The index records no name here (`TcpListener` in a type,
            // `torch` in `torch.cuda`), yet the server may know the
            // identifier; on anything else it answers nothing.
            guard local == nil,
                  let bytes = session.sourceBytes(at: pathID),
                  bytes.indices.contains(Int(offset)),
                  isIdentifierByte(bytes[Int(offset)])
            else { return local }
        }
        // Held to the lens's readiness, generation and content-drift checks,
        // in its own batch: it never cancels the lens's in-flight upgrade.
        guard let exactResolver, typeDefinitionReadiness?() == nil,
              case let .completed(entries) = await exactResolver(
                  file, offset, context.generation, ExactRequestBatch()
              )
        else { return local }
        let query = Query(token: token, session: session, context: context)
        return await exactCandidate(from: entries, for: query) ?? local
    }

    /// Whether the local answer for the clicked token (whose name spans
    /// `range`) stops short of a declaration: an import binding, from the
    /// import line or any use of the imported name, or the clicked binding
    /// itself. A declaration never does.
    private func stopsShortOfADeclaration(
        _ candidate: Candidate,
        at token: Token,
        range: ByteRange
    ) -> Bool {
        if candidate.isImportBinding { return true }
        return candidate.path == token.file
            && candidate.bindingKind != nil
            && range.contains(candidate.targetByteOffset)
    }

    public func resolvedCandidate(file: String, offset: UInt32) async -> Candidate? {
        guard case let .ready(session, context) = projectState else { return nil }
        if locatedToken?.covers(Token(file: file, offset: offset)) == true,
           displaysLocatedToken,
           let current = symbolCandidate
        {
            return current
        }
        guard let pathID = indexedFile(file, in: session)?.pathID,
              let candidates = try? await resolveCandidates(
                  session: session,
                  pathID: pathID,
                  offset: offset,
                  context: context
              ),
              sessionIsCurrent(session, context)
        else { return nil }
        return candidates.first
    }

    public func selectNext() { step(by: 1) }
    public func selectPrevious() { step(by: -1) }

    private func step(by offset: Int) {
        let (candidates, selected) = choices
        guard !candidates.isEmpty else { return }
        choose((selected + offset + candidates.count) % candidates.count)
    }

    public func select(at index: Int) {
        guard choices.candidates.indices.contains(index), index != choices.selected else { return }
        choose(index)
    }

    private func choose(_ index: Int) {
        selectionEpoch &+= 1
        switch stage {
        case let .candidates(candidates, _): stage = .candidates(candidates, selected: index)
        case let .typeHop(hop, _): stage = .typeHop(hop, selected: index)
        case .idle, .indexBuilding, .enclosing: break
        }
    }

    private func lookup(_ token: Token, trigger: Trigger = .click) async -> Candidate? {
        guard case let .ready(session, context) = projectState else {
            pendingToken = token
            if case .indexing = projectState { stage = .indexBuilding }
            return nil
        }
        // Back on the located symbol: the "kept previous" note is stale.
        // An echo never restarts the in-flight lookup; its answer, until
        // the stage shows it, is resolved without touching the stage.
        func echo() async -> Candidate? {
            isShowingPreviousToken = false
            return displaysLocatedToken
                ? symbolCandidate
                : await resolvedCandidate(file: token.file, offset: token.offset)
        }
        if locatedToken?.covers(token) == true { return await echo() }
        // Only a new token supersedes the displayed one. A miss (blank,
        // keyword) or a caret echo inside the same token keeps the displayed
        // content — and its in-flight Exact work, which it still needs.
        guard let pathID = indexedFile(token.file, in: session)?.pathID else {
            interrupt()
            cancelDwell()
            unansweredToken = nil
            locatedToken = nil
            stage = .idle
            isShowingPreviousToken = false
            return nil
        }
        guard let range = try? session.tokenRange(file: pathID, offset: token.offset, context: context) else {
            // R4.3: the caret/click sits on no symbol — keep the previous
            // content and flag it (T4). Only a not-yet-sent dwell request
            // is dropped (R4.2).
            cancelDwell()
            isShowingPreviousToken = true
            unansweredToken = (token, trigger)
            return nil
        }
        let located = LocatedToken(file: token.file, range: range)
        if locatedToken == located { return await echo() }
        interrupt()
        cancelDwell()
        locatedToken = located
        var query = Query(token: token, session: session, context: context, request: requestID)
        let resolved = try? await resolveCandidates(
            session: session,
            pathID: pathID,
            offset: token.offset,
            context: context
        )
        guard requestID == query.request else { return nil }
        isShowingPreviousToken = false
        guard let candidates = resolved else {
            locatedToken = nil
            stage = .idle
            unansweredToken = (token, trigger)
            return nil
        }
        if let first = candidates.first {
            stage = .candidates(candidates, selected: 0)
            displayedToken = token
            unansweredToken = nil
            query.typeDefinition = await applyTypeHop(firstCandidate: first, file: pathID, query)
            // A newer lookup took over during the type hop: its dwell
            // and Exact batch must not be replaced by this stale one.
            guard requestID == query.request else { return nil }
        } else {
            // No local candidate: the Exact layer may still name one (a
            // dependency); `applyExact` shows it as the only candidate.
            stage = .idle
            unansweredToken = (token, trigger)
        }
        switch trigger {
        case .click:
            startExactUpgrade(query)
        case .caret:
            // R4.2: delay exact requests until the caret dwells on this
            // token; leaving the token cancels the pending request.
            dwellArmedToken = located
            pendingDwellTask = Task { [weak self, query, exactDwell] in
                try? await Task.sleep(for: exactDwell)
                guard !Task.isCancelled, let self, !isPinned, dwellArmedToken == located else { return }
                dwellArmedToken = nil
                var query = query
                query.request = requestID
                startExactUpgrade(query)
            }
        }
        return candidates.first.map { symbolCandidate ?? $0 }
    }

    private func resolveCandidates(
        session: EngineSession,
        pathID: PathID,
        offset: UInt32,
        context: QueryContext
    ) async throws -> [Candidate] {
        await present(
            try await resolver(session, pathID, offset, context),
            session: session
        )
    }

    private func present(
        _ resolved: [ResolutionCandidate],
        certainty: Certainty? = nil,
        session: EngineSession
    ) async -> [Candidate] {
        var candidates: [Candidate] = []
        for resolution in resolved {
            let target = resolution.target
            guard let (key, index) = session.content(at: target.pathID) else { continue }
            let ordinal = Int(target.localIndex)
            let targetRange: ByteRange
            let targetOffset: UInt32
            var bindingKind: String?
            var usesBindingContext = false
            // TypeScript binds an imported name lexically; Rust and Python
            // resolve to the import binding itself.
            var isImportBinding = target.localKind == .importBinding
            // A class attribute reached through its receiver (Python): a
            // field, with no engine facet behind it.
            let isMember = resolution.evidence.contains {
                if case .memberBinding = $0 { return true }
                return false
            }
            switch target.localKind {
            case .binding:
                guard index.bindings.indices.contains(ordinal) else { continue }
                let binding = index.bindings[ordinal]
                let declaration = binding.kind != .assignment ? nil : index.symbols.first {
                    $0.kind == .pythonVariable && $0.nameRange == binding.declarationRange
                }
                targetRange = declaration?.range ?? binding.declarationRange
                targetOffset = binding.declarationRange.lowerBound
                usesBindingContext = declaration == nil
                isImportBinding = !isMember && binding.kind == .importBinding
                bindingKind = isMember ? localized("model.typehop.field") : bindingLabel(binding.kind)
            case .declarationFacet:
                guard let facet = index.facet(for: target) else { continue }
                targetRange = facet.range
                targetOffset = facet.nameRange.lowerBound
            case .importBinding:
                guard let range = index.range(of: target) else { continue }
                targetRange = range
                targetOffset = range.lowerBound
            case .callSite:
                guard index.calls.indices.contains(ordinal) else { continue }
                targetRange = index.calls[ordinal].nameRange
                targetOffset = targetRange.lowerBound
            }

            guard let coordinate = index.lineTable.lineColumn(at: targetOffset) else { continue }
            let path = session.paths.resolve(target.pathID)
            let text = if resolution.certainty == .unresolved, target.localKind == .importBinding {
                localized("model.context.importError")
            } else if let document = await document(path: path, key: key) {
                excerpt(for: targetRange, in: document, binding: usesBindingContext)
            } else {
                ""
            }
            candidates.append(Candidate(
                // The member's localIndex is a binding index, not a facet:
                // relations must not read it as a symbol.
                symbol: isMember ? nil : resolution.target,
                path: path,
                line: coordinate.line,
                column: coordinate.column,
                excerpt: text,
                bindingKind: bindingKind,
                targetByteOffset: targetOffset,
                basis: .resolved(
                    certainty: certainty ?? resolution.certainty,
                    dispatch: resolution.dispatch,
                    provenance: resolution.provenance
                ),
                isImportBinding: isImportBinding
            ))
        }
        return candidates
    }

    /// P1.4: when the pointed-at candidate is a value binding or a field
    /// with a spelled type, the lens switches to `.typeHop` and shows the
    /// type. Primitives and unconstrained generics stay on the declaration
    /// as a plain candidate; `.none` keeps the plain candidate list
    /// (P2 may still promote it once the Exact layer answers).
    /// Returns true when the Exact `typeDefinition` should ride the same
    /// batch as the definition upgrade (value bindings and fields whose type
    /// is not a primitive or an unconstrained generic).
    private func applyTypeHop(firstCandidate: Candidate, file: PathID, _ query: Query) async -> Bool {
        guard let answer = try? await typeHopResolver?(
                  query.session, file, query.token.offset, query.context
              ),
              requestID == query.request
        else { return false }
        var targets: [Candidate] = []
        switch answer.result {
        case let .targets(resolutions, certainty) where !resolutions.isEmpty:
            targets = await present(resolutions, certainty: certainty, session: query.session)
            guard requestID == query.request, !targets.isEmpty else { return false }
        case .primitive, .genericUnbounded:
            stage = .candidates([firstCandidate], selected: 0)
            return false
        case .targets, .none:
            // R1.2 item 4 / R1.5: only value bindings and fields park in a
            // pending type hop for the Exact layer; targets that are already
            // types, functions, or modules keep the existing presentation.
            guard answer.viaKind != nil,
                  typeDefinitionResolver != nil,
                  exactResolver != nil
            else { return false }
        }
        stage = .typeHop(TypeHop(
            via: firstCandidate,
            viaText: answer.viaText ?? firstCandidate.excerpt,
            viaKind: viaKindLabel(answer.viaKind ?? .parameter),
            targets: targets,
            boundNote: targets.isEmpty ? nil : answer.boundNote,
            pendingExact: targets.isEmpty
        ), selected: 0)
        return true
    }

    private func viaKindLabel(_ kind: TypeHopViaKind) -> String {
        switch kind {
        case .parameter: localized("model.typehop.parameter")
        case .letBinding: localized("model.typehop.letBinding")
        case .receiver: localized("model.typehop.receiver")
        case .field: localized("model.typehop.field")
        }
    }

    /// R3: the "跳到类型定义" target for the binding under `offset` without
    /// touching the stage. Fails with a localized reason when there is
    /// nothing to jump to.
    public func typeDefinitionTarget(file: String, offset: UInt32) async -> TypeTargetResult {
        let noType = TypeTargetResult.failed(localized("model.typehop.noType"))
        let needsExact = TypeTargetResult.failed(localized("model.typehop.needsExact"))
        guard case let .ready(session, context) = projectState,
              let pathID = indexedFile(file, in: session)?.pathID
        else { return noType }
        guard let typeHopResolver else { return needsExact }
        guard let answer = try? await typeHopResolver(session, pathID, offset, context) else { return noType }
        switch answer.result {
        case let .targets(resolutions, certainty) where !resolutions.isEmpty:
            return await present(resolutions, certainty: certainty, session: session)
                .first.map { .target($0) } ?? noType
        case let .primitive(name):
            return .failed(localizedFormat("model.typehop.primitiveNote", name))
        case let .genericUnbounded(name):
            return .failed(localizedFormat("model.typehop.genericNote", name))
        case .targets, .none:
            // R3.1 / R1.6: the syntax spells no type here (an inferred
            // binding, a dependency type); the Exact layer may still know.
            // Its own batch never cancels the lens's in-flight requests.
            guard let typeDefinitionResolver else { return needsExact }
            if let notReady = typeDefinitionReadiness?() { return .failed(notReady) }
            let reply = await typeDefinitionResolver(file, offset, context.generation, ExactRequestBatch())
            let query = Query(token: Token(file: file, offset: offset), session: session, context: context)
            guard isCurrent(query) else { return noType }
            guard case let .completed(entries) = reply else { return needsExact }
            return await exactCandidate(from: entries, for: query).map { .target($0) } ?? noType
        }
    }

    /// The first Exact answer to a question asked outside the lens.
    private func exactCandidate(from entries: [ExactOverlay.Entry], for query: Query) async -> Candidate? {
        guard isCurrent(query),
              let exact = entries.first,
              let target = await verifiedTarget(of: exact, for: query)
        else { return nil }
        return await exactCandidate(exact, at: target, session: query.session)
    }

    private func startExactUpgrade(_ query: Query) {
        Task { [weak self] in
            await self?.upgradeExact(query)
        }
    }

    private func upgradeExact(_ asked: Query) async {
        guard let exactResolver else { return }
        cancelExactUpgrade()
        let batch = ExactRequestBatch()
        exactBatch = batch
        defer { if exactBatch === batch { exactBatch = nil } }
        var query = asked
        query.selectionEpoch = asked.selectionEpoch ?? selectionEpoch
        exactUpgrade = query
        let (token, generation) = (query.token, query.context.generation)
        // The batch cancelled from outside under this request's own stage: a
        // pending type hop must not spin forever.
        func isAwaited() -> Bool {
            if isCurrent(query), batch.isCurrent { return true }
            if requestID == query.request { markTypeHopExactUnavailable() }
            return false
        }
        let reply = await exactResolver(token.file, token.offset, generation, batch)
        guard isAwaited() else { return }
        let definitions = if case let .completed(entries) = reply { entries } else { [ExactOverlay.Entry]() }
        for exact in definitions { await applyExact(exact, for: query) }
        // P2: the typeDefinition request rides the same batch as the
        // definition upgrade.
        guard query.typeDefinition, let typeDefinitionResolver else { return }
        let types = await typeDefinitionResolver(token.file, token.offset, generation, batch)
        guard isAwaited() else { return }
        switch types {
        case .completed(let entries):
            for exact in entries { await applyTypeDefinition(exact, for: query) }
            // No entry (or none presentable) promoted the hop: stop
            // resolving instead of spinning forever.
            if requestID == query.request { markTypeHopExactUnavailable(foundNoType: true) }
        case .unsupported:
            // The server never answers typeDefinition: that is not
            // "not ready". Leave the pending hop
            // for the candidates and show the definition it refused.
            guard case let .typeHop(hop, _) = stage, hop.pendingExact, hop.targets.isEmpty else { return }
            stage = .candidates([hop.via], selected: 0)
            for exact in definitions { await applyExact(exact, for: query) }
        case nil, .cancelled, .unavailable:
            // A cancelled batch normally means a newer click already
            // replaced the stage; when it was the final reply, stop the
            // resolving state instead of spinning forever.
            markTypeHopExactUnavailable()
        }
    }

    /// P2: the exact layer cannot answer the type hop, or answered with no
    /// presentable type — surface that instead of an endless resolving state.
    private func markTypeHopExactUnavailable(foundNoType: Bool = false) {
        guard case .typeHop(var hop, let selected) = stage, hop.pendingExact else { return }
        hop.pendingExact = false
        hop.exactFoundNoType = foundNoType
        stage = .typeHop(hop, selected: selected)
    }

    package func cancelExactUpgrade() {
        guard let exactBatch else { return }
        exactBatch.cancel()
        cancelExactBatch?(exactBatch)
        self.exactBatch = nil
    }

    /// Where `exact` points. The provider answered against the captured
    /// bytes; matching profile and snapshot alone does not prove the query
    /// source and target still hold those bytes. Drift suspends the upgrade
    /// instead of presenting changed content as Exact.
    private func verifiedTarget(
        of exact: ExactOverlay.Entry,
        for query: Query
    ) async -> (path: String, offset: UInt32)? {
        guard isCurrent(query), let offset = UInt32(exactly: exact.location.byteOffset) else { return nil }
        let path = projectPath(exact.location.file, in: query.session)
        let sourceIsCurrent = await indexContentIsCurrent(query.token.file, session: query.session)
        let targetIsCurrent = await indexContentIsCurrent(path, session: query.session)
        guard isCurrent(query) else { return nil }
        guard sourceIsCurrent, targetIsCurrent else {
            onStaleIndexContent?(sourceIsCurrent ? path : query.token.file)
            return nil
        }
        return (path, offset)
    }

    /// The selection once a candidate goes in front: the user's own choice
    /// stays, otherwise the new one is shown.
    private func selection(_ selected: Int, in candidates: [Candidate], afterInsertFor query: Query) -> Int {
        selectionEpoch != query.selectionEpoch && candidates.indices.contains(selected) ? selected + 1 : 0
    }

    private func applyExact(_ exact: ExactOverlay.Entry, for query: Query) async {
        // Candidates are identified by (path, targetByteOffset), never by a
        // captured index: every await below may interleave with user
        // selection, so the stage is re-read after each one. An idle stage
        // under this request means it found no local candidate.
        guard stageAcceptsExact,
              let target = await verifiedTarget(of: exact, for: query),
              stageAcceptsExact
        else { return }
        if case .candidates(var candidates, let selected) = stage,
           let index = candidates.firstIndex(where: { $0.path == target.path && $0.targetByteOffset == target.offset })
        {
            guard !isPinned || index == selected else { return }
            candidates[index] = upgraded(candidates[index], by: exact, in: query.session)
            if index == selected || selectionEpoch != query.selectionEpoch {
                stage = .candidates(candidates, selected: selected)
            } else {
                candidates.insert(candidates.remove(at: index), at: 0)
                stage = .candidates(candidates, selected: 0)
            }
            return
        }

        guard !isPinned,
              let candidate = await exactCandidate(exact, at: target, session: query.session),
              isCurrent(query)
        else { return }
        switch stage {
        case let .candidates(latest, selected):
            stage = .candidates(
                [candidate] + latest,
                selected: selection(selected, in: latest, afterInsertFor: query)
            )
        case .idle where tracking == .symbol:
            stage = .candidates([candidate], selected: 0)
            displayedToken = query.token
            unansweredToken = nil
        default:
            return
        }
    }

    private var stageAcceptsExact: Bool {
        switch stage {
        case let .candidates(candidates, selected):
            candidates.indices.contains(selected)
        case .idle:
            tracking == .symbol
        case .indexBuilding, .typeHop, .enclosing:
            false
        }
    }

    /// P2: applies a `typeDefinition` reply. In a `.typeHop` stage the
    /// matching target upgrades to Exact in place (never moving the user's
    /// selection) and non-matching targets are inserted at the front; a
    /// pending stage (no syntactic type) is promoted in place (R1.7).
    private func applyTypeDefinition(_ exact: ExactOverlay.Entry, for query: Query) async {
        guard let target = await verifiedTarget(of: exact, for: query) else {
            if isCurrent(query) { markTypeHopExactUnavailable() }
            return
        }
        // Re-read the stage after every await; replies may interleave with
        // user selection or newer clicks.
        if case .typeHop(var hop, let selected) = stage,
           let index = hop.targets.firstIndex(where: { $0.path == target.path && $0.targetByteOffset == target.offset })
        {
            hop.pendingExact = false
            hop.targets[index] = upgraded(hop.targets[index], by: exact, in: query.session)
            stage = .typeHop(hop, selected: selected)
            return
        }
        guard !isPinned,
              let candidate = await exactCandidate(exact, at: target, session: query.session),
              isCurrent(query)
        else { return }
        switch stage {
        case .typeHop(var hop, let selected):
            hop.pendingExact = false
            let kept = selection(selected, in: hop.targets, afterInsertFor: query)
            hop.targets.insert(candidate, at: 0)
            stage = .typeHop(hop, selected: kept)
        case let .candidates(candidates, selected) where candidates.indices.contains(selected):
            // R1.7: the syntax spelled no type; the Exact answer promotes the
            // lens to the type in place.
            let via = candidates[selected]
            stage = .typeHop(TypeHop(
                via: via,
                viaText: via.excerpt,
                viaKind: via.bindingKind ?? viaKindLabel(.parameter),
                targets: [candidate]
            ), selected: 0)
        case .candidates, .idle, .indexBuilding, .enclosing:
            return
        }
    }

    private func upgraded(
        _ candidate: Candidate,
        by exact: ExactOverlay.Entry,
        in session: EngineSession
    ) -> Candidate {
        candidate.with(.exact(
            exact.attribution, origin: exact.origin, language: session.analysisProfile.language
        ))
    }

    /// The declaration named at `target`; a project path needs one, a
    /// dependency is read wherever the server points.
    private func exactCandidate(
        _ exact: ExactOverlay.Entry,
        at target: (path: String, offset: UInt32),
        session: EngineSession
    ) async -> Candidate? {
        let (path, offset) = target
        func isNamed(_ name: ByteRange) -> Bool { name.contains(offset) || name.lowerBound == offset }
        let source: ReaderDocument
        let range: ByteRange
        var symbol: SymbolOccurrenceID?
        var dependency: String?
        if exactLocationIsInDependency(path) {
            guard let languageMode = dependencyLanguageMode(path: path),
                  let document = await dependencyDocument(path: path, languageMode: languageMode),
                  Int(offset) <= document.bytes.count
            else { return nil }
            source = document
            range = document.outlineFacets.first { isNamed($0.nameRange) }?.range
                ?? ByteRange(lowerBound: offset, upperBound: offset)
            dependency = dependencyCrateName(path) ?? path
        } else {
            guard let pathID = indexedFile(path, in: session)?.pathID,
                  let (key, index) = session.content(at: pathID),
                  let ordinal = index.symbols.firstIndex(where: { isNamed($0.nameRange) }),
                  let document = await document(path: path, key: key)
            else { return nil }
            source = document
            range = index.symbols[ordinal].range
            symbol = SymbolOccurrenceID(
                snapshotID: session.snapshotID,
                pathID: pathID,
                localKind: .declarationFacet,
                localIndex: UInt32(ordinal)
            )
        }
        guard let coordinate = source.lineTable.lineColumn(at: offset) else { return nil }
        return Candidate(
            symbol: symbol,
            path: path,
            line: coordinate.line,
            column: coordinate.column,
            excerpt: excerpt(for: range, in: source),
            targetByteOffset: offset,
            basis: .exact(
                exact.attribution,
                origin: exact.origin,
                language: session.analysisProfile.language,
                dependency: dependency
            )
        )
    }

    /// An absolute Exact location under the root is a project path only
    /// when the session indexes that file; anything else there (a borrowed
    /// `node_modules`, the venv) stays an absolute dependency path.
    private func projectPath(_ path: String, in session: EngineSession) -> String {
        guard path.hasPrefix("/"), let root else { return path }
        let file = URL(fileURLWithPath: path).standardizedFileURL
        guard file.pathComponents.starts(with: root.pathComponents) else {
            return path
        }
        let relative = file.pathComponents.dropFirst(root.pathComponents.count)
            .joined(separator: "/")
        return indexedFile(relative, in: session) == nil ? path : relative
    }

    /// Whether a result computed against `session`/`context` may still be
    /// published: the same generation, snapshot and analysis profile.
    private func sessionIsCurrent(_ session: EngineSession, _ context: QueryContext) -> Bool {
        guard case let .ready(currentSession, currentContext) = projectState else {
            return false
        }
        return currentContext.generation == context.generation
            && currentSession.snapshotID == session.snapshotID
            && currentSession.analysisProfile.id == session.analysisProfile.id
    }

    private func isCurrent(_ query: Query) -> Bool {
        (query.request == nil || query.request == requestID) && sessionIsCurrent(query.session, query.context)
    }

    private func indexedFile(_ path: String, in session: EngineSession) -> FileOccurrence? {
        session.manifest.files.first { session.paths.resolve($0.pathID) == path }
    }

    private func document(path: String, key: ContentIndexKey) async -> ReaderDocument? {
        if let cached = recentDocument(path: path, languageMode: key.languageMode, contentID: key.contentID) {
            return cached
        }
        guard let root,
              let loaded = await load(root.appendingPathComponent(path), key.languageMode, from: contentSource),
              // A worktree file may have drifted since indexing; never hand
              // back different bytes under the requested identity.
              loaded.contentID == key.contentID
        else { return nil }
        return remember(loaded, path: path)
    }

    private func load(
        _ file: URL,
        _ languageMode: LanguageMode,
        from source: DocumentLoader.ContentSource?
    ) async -> ReaderDocument? {
        if source == nil, let loader { return await loader(file, languageMode) }
        return await Task.detached(priority: .userInitiated) {
            try? (source.map { DocumentLoader(source: $0) } ?? DocumentLoader())
                .load(file: file, languageMode: languageMode).document
        }.value
    }

    /// Freshly verifies that an indexed project file still holds the bytes
    /// the session captured. Deliberately bypasses the excerpt cache so a
    /// drifted worktree file is detected even when older consistent bytes are
    /// still cached. Snapshot-backed and dependency paths are consistent by
    /// construction.
    private func indexContentIsCurrent(
        _ path: String,
        session: EngineSession
    ) async -> Bool {
        guard !exactLocationIsInDependency(path),
              let indexed = indexedFile(path, in: session),
              session.content(at: indexed.pathID) != nil,
              let root
        else { return true }
        let expected = indexed.contentID
        let file = root.appendingPathComponent(path)
        if let contentIdentityOverride {
            return await contentIdentityOverride(file) == expected
        }
        // Identity only needs the bytes; building a reader document here
        // would run the full syntax pass for every verification.
        return await Task.detached(priority: .userInitiated) { [contentSource] in
            do {
                let bytes = try contentSource?(file) ?? [UInt8](Data(contentsOf: file, options: .mappedIfSafe))
                return ContentID.sha256(of: bytes) == expected
            } catch let failure as SSHTransport.Failure where failure.isConnectionLoss {
                // A lost remote link cannot say the file changed; the
                // index's captured bytes stand and the window shows the
                // disconnect.
                return true
            } catch {
                return false
            }
        }.value
    }

    private func dependencyDocument(
        path: String,
        languageMode: LanguageMode
    ) async -> ReaderDocument? {
        if let cached = recentDocument(path: path, languageMode: languageMode) { return cached }
        return await load(URL(fileURLWithPath: path), languageMode, from: dependencySource?())
            .map { remember($0, path: path) }
    }

    private func recentDocument(
        path: String,
        languageMode: LanguageMode,
        contentID: ContentID? = nil
    ) -> ReaderDocument? {
        recentDocuments.last {
            $0.path == path && $0.document.languageMode == languageMode
                && (contentID == nil || $0.document.contentID == contentID)
        }.map { remember($0.document, path: path) }
    }

    private func remember(_ document: ReaderDocument, path: String) -> ReaderDocument {
        recentDocuments.removeAll {
            $0.path == path && $0.document.languageMode == document.languageMode
                && $0.document.contentID == document.contentID
        }
        recentDocuments.append((path, document))
        if recentDocuments.count > 8 { recentDocuments.removeFirst() }
        return document
    }

    private func dependencyLanguageMode(path: String) -> LanguageMode? {
        guard case let .ready(session, _) = projectState else { return nil }
        let language = session.analysisProfile.language
        return dependencyFileLanguageMode(path: path, languages: [language])
            ?? (URL(fileURLWithPath: path).pathExtension.isEmpty
                ? LanguageMode(language: language)
                : nil)
    }

    private func bindingLabel(_ kind: BindingKind) -> String {
        switch kind {
        case .param: localized("model.binding.param")
        case .letBinding: localized("model.binding.letBinding")
        case .importBinding: localized("model.binding.importBinding")
        case .assignment: localized("model.binding.assignment")
        case .patternBinding: localized("model.binding.patternBinding")
        case .globalDecl: localized("model.binding.globalDecl")
        case .nonlocalDecl: localized("model.binding.nonlocalDecl")
        }
    }
}

/// Letters, digits, `_`, and any non-ASCII byte (a UTF-8 letter's).
private func isIdentifierByte(_ byte: UInt8) -> Bool {
    byte >= 0x80 || byte == UInt8(ascii: "_")
        || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
        || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
}

private func dependencyCrateName(_ path: String) -> String? {
    let ancestors = Array(
        URL(fileURLWithPath: path).pathComponents.dropLast()
    )
    if let module = goModuleCachePath(ancestors) { return module }
    let isCargoRegistry = ancestors.indices.contains { index in
        index + 1 < ancestors.count
            && ancestors[index] == "registry"
            && ancestors[index + 1] == "src"
    }
    // A semver-looking directory alone is not evidence of a crate name.
    guard isCargoRegistry || ancestors.contains("materialized") else {
        return nil
    }
    for component in ancestors.reversed() {
        guard let version = component.range(
            of: #"-\d+\.\d+\.\d+(?:[-+].*)?$"#,
            options: .regularExpression
        ), version.lowerBound != component.startIndex
        else { continue }
        return String(component[..<version.lowerBound])
    }
    return nil
}

/// `…/pkg/mod/github.com/spf13/pflag@v1.0.9/…` → `github.com/spf13/pflag`.
/// The cache spells an upper-case letter as `!` plus its lower case.
func goModuleCachePath(_ ancestors: [String]) -> String? {
    guard let versioned = ancestors.lastIndex(where: { $0.contains("@v") }),
          let mod = ancestors[..<versioned].lastIndex(of: "mod"),
          mod > 0, ancestors[mod - 1] == "pkg"
    else { return nil }
    let last = ancestors[versioned]
    let name = last[..<last.range(of: "@v")!.lowerBound]
    let escaped = (ancestors[(mod + 1)..<versioned] + [String(name)]).joined(separator: "/")
    var module = ""
    var upper = false
    for character in escaped {
        if character == "!" { upper = true; continue }
        module.append(upper ? Character(character.uppercased()) : character)
        upper = false
    }
    return module
}

private func exactProvenanceBadge(
    attribution: ExactAttribution,
    origin: ExactOrigin,
    language: LanguageID
) -> String {
    let trust = switch attribution.environment.trustMode {
    case .safe: localized("model.context.safe")
    case .trusted: localized("model.context.trusted")
    }
    let source = switch origin {
    case .worktree:
        ""
    case .materialized(let commitOID):
        localizedFormat("model.context.materialized", String(commitOID.prefix(7)))
    }
    let featureDetail: String? = if language == .python || language == .go {
        nil
    } else {
        switch attribution.featureSelection {
        case .defaultFeatures: localized("model.context.default")
        case .allFeatures: localized("model.context.all")
        case .noDefaultFeatures: localized("model.context.noDefault")
        }
    }
    let featureSuffix = featureDetail.map {
        localizedFormat("model.context.features", $0)
    } ?? ""
    let limitations = attribution.environment.limitations
        .sorted { $0.rawValue < $1.rawValue }
        .map(localizedLimitation)
        .joined(separator: "; ")
    let environment = limitations.isEmpty
        ? localized("model.context.unlimited")
        : localizedFormat("model.context.limitations", limitations)
    return "\(localized("model.context.exactDirect")) · \(attribution.provider) \(attribution.toolVersion) · \(trust) · \(environment)\(source)\(featureSuffix)"
}

package func resolutionCertaintyLabel(_ certainty: Certainty) -> String {
    switch certainty {
    case .unresolved: localized("model.context.unresolved")
    case .possible: localized("model.context.possible")
    case .probable: localized("model.context.probable")
    case .strong: localized("model.context.strong")
    case .exact: localized("model.context.exact")
    }
}

func resolutionDispatchLabel(_ dispatch: DispatchKind) -> String {
    switch dispatch {
    case .direct: localized("model.context.direct")
    case .virtualDispatch: localized("model.context.virtual")
    case .traitDispatch: localized("model.context.trait")
    case .interfaceDispatch: localized("model.context.interface")
    case .callback: localized("model.context.callback")
    case .dynamicDispatch: localized("model.context.dynamic")
    case .macroGenerated: localized("model.context.macro")
    }
}

package func localizedLimitation(_ limitation: ExactAnalysisLimitation) -> String {
    switch limitation {
    case .buildScriptsDisabled: localized("model.limitation.buildScripts")
    case .procMacrosDisabled: localized("model.limitation.procMacros")
    case .dependenciesUnavailableOffline: localized("model.limitation.offline")
    case .dependenciesBorrowedFromWorkspace: localized("model.limitation.borrowed")
    }
}

/// R3: the outcome of "跳到类型定义" for the symbol under a position.
public enum TypeTargetResult: Sendable {
    case target(ContextWindowModel.Candidate)
    case failed(String)
}
