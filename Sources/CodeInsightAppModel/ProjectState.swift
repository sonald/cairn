import CodeInsightCore
import CodeInsightEngine
import Foundation

public enum ProjectState: Sendable {
    case empty
    case indexing(root: URL, startedAt: ContinuousClock.Instant)
    case ready(EngineSession, QueryContext)
    /// The worktree has no analyzed language: the file tree and previews
    /// work, analysis panels say why they are empty.
    case browsing(root: URL)
    case failed
}

public extension ProjectState {
    /// A finished open, analyzed or browse-only.
    var isOpen: Bool {
        switch self {
        case .ready, .browsing: true
        case .empty, .indexing, .failed: false
        }
    }

    /// Why analysis panels are empty in `.browsing`.
    static var browseOnlyReason: String { localized("model.app.noSupportedSources") }
}
