import Foundation

/// The digest of a file's name and bytes; nil without the file.
private func digest(of name: String, _ readBytes: (String) -> [UInt8]?) -> String? {
    readBytes(name).map { ContentID.sha256(of: Array(name.utf8) + [0] + $0).bytes.hex }
}

/// The digest of those of `names` that exist, each framed by its sizes.
private func digest(framing names: [String], _ readBytes: (String) -> [UInt8]?) -> String? {
    let present = names.compactMap { name in readBytes(name).map { (name, $0) } }
    guard !present.isEmpty else { return nil }
    return ContentID.sha256(of: present.flatMap { name, bytes in
        Array("\(name.utf8.count):\(name)\(bytes.count):".utf8) + bytes
    }).bytes.hex
}

package func pythonConfigIdentity(
    readBytes: (String) -> [UInt8]?
) -> (config: String, environment: String) {
    (
        digest(of: "pyrightconfig.json", readBytes) ?? digest(of: "pyproject.toml", readBytes)
            ?? "ad63780a0cbd089b3305c2cf137e6b6bf21da9bd79e5c110172db574a847be12",
        digest(of: "uv.lock", readBytes) ?? ""
    )
}

package func typescriptConfigIdentity(
    readBytes: (String) -> [UInt8]?
) -> (config: String, environment: String) {
    (
        digest(framing: ["tsconfig.json", "package.json"], readBytes)
            ?? ContentID.sha256(of: Array("typescript-config\0none".utf8)).bytes.hex,
        digest(of: "bun.lockb", readBytes) ?? ""
    )
}

/// Go's configuration is the workspace file when there is one, else the
/// module file; its environment is the checksum files. gopls reloads both
/// itself, so neither forces a cold start.
package func goConfigIdentity(
    readBytes: (String) -> [UInt8]?
) -> (config: String, environment: String) {
    (
        digest(framing: ["go.work"], readBytes) ?? digest(framing: ["go.mod"], readBytes)
            ?? ContentID.sha256(of: Array("go-config\0none".utf8)).bytes.hex,
        digest(framing: ["go.sum", "go.work.sum"], readBytes) ?? ""
    )
}

public struct AnalysisProfileID: Hashable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public static func derived(
        language: LanguageID,
        projectUnitName: String,
        configFingerprint: String,
        environmentFingerprint: String,
        featureSelection: FeatureSelection
    ) -> AnalysisProfileID {
        // Cross-language contract: TS/Python must copy this exact v1 framing.
        // Changing it changes profile identity for every supported language.
        let fields = [
            "codeinsight.analysis-profile.v1",
            language.displayName.lowercased(),
            projectUnitName,
            configFingerprint.lowercased(),
            environmentFingerprint.lowercased(),
            featureSelection.rawValue,
        ]
        var canonical: [UInt8] = []
        for field in fields {
            let value = Array(
                field.precomposedStringWithCanonicalMapping.utf8
            )
            canonical += Array(String(value.count).utf8)
            canonical.append(UInt8(ascii: ":"))
            canonical += value
            canonical.append(UInt8(ascii: "\n"))
        }
        let bytes = ContentID.sha256(of: canonical).bytes
        return AnalysisProfileID(rawValue: UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )))
    }
}

public enum TrustMode: Sendable {
    case safe
    case trusted
}

public enum FeatureSelection: String, CaseIterable, Hashable, Sendable {
    case defaultFeatures
    case allFeatures
    case noDefaultFeatures
}

public struct AnalysisProfile: Sendable {
    public let id: AnalysisProfileID
    public let language: LanguageID
    public let projectRoot: PathID
    /// Rust package/workspace name; TS uses a tsconfig path and Python a venv ID.
    public let projectUnitName: String
    public let configFingerprint: String
    public let environmentFingerprint: String
    public let featureSelection: FeatureSelection
    public let featureNames: [String]
    public let edition: String?
    public let trustMode: TrustMode

    public init(
        language: LanguageID,
        projectRoot: PathID,
        projectUnitName: String,
        configFingerprint: String = "",
        environmentFingerprint: String = "",
        featureSelection: FeatureSelection = .defaultFeatures,
        featureNames: [String] = [],
        edition: String? = nil,
        trustMode: TrustMode = .safe
    ) {
        self.language = language
        self.projectRoot = projectRoot
        self.projectUnitName = projectUnitName
            .precomposedStringWithCanonicalMapping
        self.configFingerprint = configFingerprint.lowercased()
        self.environmentFingerprint = environmentFingerprint.lowercased()
        self.featureSelection = featureSelection
        self.featureNames = Array(Set(featureNames.map {
            $0.precomposedStringWithCanonicalMapping
        })).sorted()
        self.edition = edition
        self.trustMode = trustMode
        id = AnalysisProfileID.derived(
            language: language,
            projectUnitName: self.projectUnitName,
            configFingerprint: self.configFingerprint,
            environmentFingerprint: self.environmentFingerprint,
            featureSelection: featureSelection
        )
    }

    public static func placeholder(
        language: LanguageID,
        root: PathID
    ) -> AnalysisProfile {
        AnalysisProfile(language: language, projectRoot: root, projectUnitName: ".")
    }
}

public struct QueryContext: Sendable {
    public let snapshotID: SnapshotID
    public let analysisProfileID: AnalysisProfileID
    public let generation: UInt64

    public init(
        snapshotID: SnapshotID,
        analysisProfileID: AnalysisProfileID,
        generation: UInt64
    ) {
        self.snapshotID = snapshotID
        self.analysisProfileID = analysisProfileID
        self.generation = generation
    }
}
