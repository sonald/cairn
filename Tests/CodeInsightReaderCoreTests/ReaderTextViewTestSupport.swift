import AppKit
import CodeInsightReaderCore
@testable import CodeInsightReaderUI

extension ReaderTextView {
    func foldOverrideMembershipForTesting(_ id: FoldID) -> (forcedFolded: Bool, forcedUnfolded: Bool) {
        (foldOverrides.forcedFolded.contains(id), foldOverrides.forcedUnfolded.contains(id))
    }

    var foldOverridesAreDisjointForTesting: Bool {
        foldOverridesByScope.values.allSatisfy {
            $0.forcedFolded.isDisjoint(with: $0.forcedUnfolded)
        }
    }

    /// Exercises the missing-state policy independently of TextKit eagerly creating a viewport.
    func configureWrappingForTesting(previousViewportStart: (any NSTextLocation)?) {
        guard let scrollView = view.enclosingScrollView else { return }
        configureWrapping(in: scrollView, previousViewportStart: previousViewportStart)
    }
}
