import CodeInsightCore
import CodeInsightExact
import Foundation
@testable import CodeInsightAppModel

extension ExactCoordinator {
    /// Prepares a Rust project that brings no analysis profile of its own.
    func prepare(
        projectURL: URL,
        revision: String?,
        featureSelection: FeatureSelection = .defaultFeatures,
        generation: UInt64
    ) {
        try! prepare(
            projectURL: projectURL,
            revision: revision,
            analysisProfile: AnalysisProfile(
                language: .rust,
                projectRoot: PathID(rawValue: 0),
                projectUnitName: ".",
                configFingerprint: "",
                environmentFingerprint: "",
                featureSelection: featureSelection,
                featureNames: [],
                edition: nil,
                trustMode: .safe
            ),
            generation: generation
        )
    }
}
