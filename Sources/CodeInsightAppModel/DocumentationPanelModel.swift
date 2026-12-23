import CodeInsightCore
import CodeInsightReaderCore
import Foundation
import Observation

/// The documentation panel's search state. Each `show(query:)` starts a new
/// generation and cancels the previous search; a result arriving for an older
/// generation is dropped.
@MainActor
@Observable
public final class DocumentationPanelModel {
    /// Why the panel shows text instead of a page.
    public enum Notice: Equatable, Sendable {
        case notInstalled
        case notRunning
        case apiDisabled
        case trialExpired
        case noResults
        case failed(String)
    }

    public enum State: Equatable {
        case idle
        case unavailable(Notice)
        case searching(String)
        /// Several results and none to load on its own: the user picks.
        case candidates([DocumentationCandidate])
        case showing(DocumentationCandidate, [DocumentationCandidate])
    }

    public private(set) var state: State = .idle
    /// The text of the latest search.
    public private(set) var query = ""

    /// The symbol's own documentation (the hover card's), kept for the
    /// latest search.
    private var symbolDoc: SymbolDoc?
    /// What to show in place of a page: the symbol's own documentation,
    /// whenever the source has no page loaded for the query.
    public var fallbackDoc: SymbolDoc? {
        switch state {
        case .unavailable, .candidates: symbolDoc
        case .idle, .searching, .showing: nil
        }
    }

    @ObservationIgnored private let source: any DocumentationSource
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0

    public init(source: any DocumentationSource) {
        self.source = source
    }

    /// `language` is the reading file's; results for it rank first.
    /// `symbolDoc` is the hover card's documentation for the symbol, if known.
    /// `cited` is the entry an AI answer or guide found with `query`: it alone
    /// loads on its own, and without it the user picks.
    public func show(query: String, language: LanguageID? = nil, symbolDoc: SymbolDoc? = nil,
                     cited: (page: URL, docset: String)? = nil) {
        task?.cancel()
        generation &+= 1
        let current = generation
        self.query = query
        let symbolDoc = symbolDoc.flatMap { $0.isEmpty ? nil : $0 }
        self.symbolDoc = symbolDoc
        state = .searching(query)
        let source = source
        task = Task { [weak self] in
            let next = await Self.resolve(query, language: language, source: source, hasSymbolDoc: symbolDoc != nil,
                                          cited: cited)
            guard let self, generation == current, !Task.isCancelled else { return }
            state = next
            task = nil
        }
    }

    public func select(_ candidate: DocumentationCandidate) {
        switch state {
        case let .candidates(all), let .showing(_, all):
            guard all.contains(candidate) else { return }
            state = .showing(candidate, all)
        default:
            break
        }
    }

    private static func resolve(
        _ query: String,
        language: LanguageID?,
        source: any DocumentationSource,
        hasSymbolDoc: Bool,
        cited: (page: URL, docset: String)?
    ) async -> State {
        switch await source.availability() {
        case .notInstalled: return .unavailable(.notInstalled)
        case .notRunning: return .unavailable(.notRunning)
        case .apiDisabled: return .unavailable(.apiDisabled)
        case .available: break
        }
        do {
            let candidates = try await source.search(query, language: language)
            guard !candidates.isEmpty else { return .unavailable(.noResults) }
            if let cited {
                return candidates.first { $0.isEntry(at: cited.page, docset: cited.docset) }
                    .map { .showing($0, candidates) } ?? .candidates(candidates)
            }
            let index = autoLoadIndex(query: query, candidates: candidates) {
                source.isExactMatch($0, for: query)
            }
            // A lone fuzzy hit (a C++ `permissions` for `FilesystemPermission`)
            // is loaded for want of anything better; the symbol's own
            // documentation is better.
            if hasSymbolDoc, let index, !source.isExactMatch(candidates[index], for: query) {
                return .candidates(candidates)
            }
            return index.map { .showing(candidates[$0], candidates) } ?? .candidates(candidates)
        } catch DocumentationSourceError.trialExpired {
            return .unavailable(.trialExpired)
        } catch DocumentationSourceError.apiDisabled {
            return .unavailable(.apiDisabled)
        } catch {
            return .unavailable(.failed(error.localizedDescription))
        }
    }

    /// The result to load without asking:
    /// - the only result, or the only exact match;
    /// - for a qualified query (`a.b`, `a::b`) with several exact matches,
    ///   the one with the shortest URL path in the docset of the first
    ///   (std documents `Mutex` under `std/sync/` and again under
    ///   `std/sync/poison/`; the shorter path is the canonical re-export);
    /// - for a bare identifier with several exact matches, the only one in a
    ///   docset for the reading file's language.
    /// Anything else waits for the user.
    public nonisolated static func autoLoadIndex(
        query: String,
        candidates: [DocumentationCandidate],
        isExact: (DocumentationCandidate) -> Bool
    ) -> Int? {
        if candidates.count == 1 { return 0 }
        let exact = candidates.indices.filter { isExact(candidates[$0]) }
        if exact.count == 1 { return exact[0] }
        if query.contains("::") || query.contains("."), let first = exact.first {
            return exact.filter { candidates[$0].docset == candidates[first].docset }
                .min { candidates[$0].loadURL.pathComponents.count < candidates[$1].loadURL.pathComponents.count }
        }
        let inLanguage = exact.filter { candidates[$0].matchesLanguage }
        return inLanguage.count == 1 ? inLanguage[0] : nil
    }
}
