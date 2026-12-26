import CodeInsightCore
import CodeInsightGit
import Foundation

public final class RustAnalyzerProvider: @unchecked Sendable {
    #if os(macOS)
    public let language: LanguageID = .rust
    public let capabilities: ExactCapabilities = [
        .definition, .implementations, .callHierarchy, .references, .hover,
    ]
    public let toolVersion: String

    private let server: LocalLanguageServer
    private let executableURL: URL
    private let diagnosticObserver: (@Sendable (String) -> Void)?

    public init(
        projectURL: URL,
        executableURL: URL,
        cacheURL: URL? = nil,
        requestTimeout: TimeInterval = 30,
        closeGrace: TimeInterval = 1,
        diagnosticObserver: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.executableURL = executableURL.standardizedFileURL
        self.diagnosticObserver = diagnosticObserver
        server = LocalLanguageServer(
            projectURL: projectURL, cacheURL: cacheURL, requestTimeout: requestTimeout, closeGrace: closeGrace
        ) { $0 }
        let version = try server.version(of: self.executableURL, name: "rust-analyzer")
        toolVersion = version.isEmpty ? "unknown" : version
    }

    public static func findExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        CodeInsightExact.findExecutable(
            named: "rust-analyzer",
            environment: environment,
            projectRoot: nil
        )
    }

    public var dependencyRoots: [URL] { Self.dependencyRoots(environment: ProcessInfo.processInfo.environment) }

    /// Registry and Git crates, and the toolchains' own `library`.
    static func dependencyRoots(environment: [String: String]) -> [URL] {
        let cargo = toolDirectory("CARGO_HOME", in: environment, default: ".cargo")
        let rustup = toolDirectory("RUSTUP_HOME", in: environment, default: ".rustup")
        return [cargo.appendingPathComponent("registry/src"), cargo.appendingPathComponent("git/checkouts"),
                rustup.appendingPathComponent("toolchains")]
    }

    public func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        try requireLanguage(of: profile)
        return try server.startSession(
            executableURL, [],
            sandboxTrust: trustMode,
            language: .rustAnalyzer(
                initializationOptions: Self.initializationOptions(
                    trustMode: trustMode, featureSelection: profile.featureSelection
                ),
                diagnosticObserver: diagnosticObserver
            ),
            snapshot: snapshot,
            profile: profile,
            toolVersion: toolVersion,
            analysis: ExactAnalysisEnvironment(
                trustMode: trustMode,
                limitations: trustMode == .safe ? [.buildScriptsDisabled, .procMacrosDisabled] : []
            )
        )
    }
    #endif

    static func initializationOptions(
        trustMode: TrustMode,
        featureSelection: FeatureSelection
    ) -> [String: Any] {
        var options: [String: Any]
        var cargo: [String: Any]
        switch trustMode {
        case .safe:
            cargo = ["buildScripts": ["enable": false]]
            options = [
                "procMacro": ["enable": false],
                "checkOnSave": false,
            ]
        case .trusted:
            cargo = [:]
            options = [:]
        }
        switch featureSelection {
        case .defaultFeatures:
            break
        case .allFeatures:
            cargo["features"] = "all"
        case .noDefaultFeatures:
            cargo["noDefaultFeatures"] = true
        }
        if !cargo.isEmpty { options["cargo"] = cargo }
        return options
    }
}

#if os(macOS)
/// The directory an environment variable names, else `name` in the home directory.
func toolDirectory(_ variable: String, in environment: [String: String], default name: String) -> URL {
    if let path = environment[variable], path.hasPrefix("/") { return URL(fileURLWithPath: path) }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(name)
}

func findExecutable(
    named name: String,
    environment: [String: String] = ProcessInfo.processInfo.environment,
    projectRoot: URL? = nil
) -> URL? {
    for directory in executableSearchDirectories(
        environment: environment,
        projectRoot: projectRoot
    ) {
        let candidate = directory.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate.standardizedFileURL
        }
    }
    return nil
}

func executableSearchDirectories(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    projectRoot: URL? = nil
) -> [URL] {
    var raw = environment["PATH", default: ""]
        .split(separator: ":", omittingEmptySubsequences: false)
        .map(String.init)
    raw.append(contentsOf: ["/opt/homebrew/bin", "/usr/local/bin"])

    let canonicalProject = projectRoot?.resolvingSymlinksInPath()
        .standardizedFileURL.resolvingSymlinksInPath().path
    var seen = Set<String>()
    var result: [URL] = []
    for entry in raw {
        guard entry.hasPrefix("/"), !entry.isEmpty else { continue }
        let url = URL(fileURLWithPath: entry)
            .standardizedFileURL
        let canonicalPath = url.resolvingSymlinksInPath().path
        if let canonicalProject,
           canonicalPath == canonicalProject
               || (canonicalProject != "/"
                   && canonicalPath.hasPrefix(canonicalProject + "/"))
               || (canonicalProject == "/"
                   && canonicalPath.hasPrefix("/"))
        {
            continue
        }
        guard seen.insert(canonicalPath).inserted else { continue }
        result.append(url)
    }
    return result
}

func sanitizedChildEnvironment(
    _ environment: [String: String],
    projectRoot: URL
) -> [String: String] {
    var clean = environment
    clean["PATH"] = executableSearchDirectories(
        environment: environment,
        projectRoot: projectRoot
    )
    .map { $0.resolvingSymlinksInPath().path }
    .joined(separator: ":")
    for key in [
        "PYTHONPATH",
        "PYTHONHOME",
        "PYTHONSTARTUP",
        "VIRTUAL_ENV",
        "CONDA_PREFIX",
        "NODE_PATH",
        "NODE_OPTIONS",
    ] {
        clean.removeValue(forKey: key)
    }
    clean["PYTHONNOUSERSITE"] = "1"
    clean["PYTHONDONTWRITEBYTECODE"] = "1"
    clean["PYTHONSAFEPATH"] = "1"
    return clean
}
#endif


extension LSPLanguageSpec {
    static func rustAnalyzer(
        initializationOptions: [String: Any],
        diagnosticObserver: (@Sendable (String) -> Void)?
    ) -> LSPLanguageSpec {
        LSPLanguageSpec(
            serverName: "rust-analyzer",
            initializationOptions: initializationOptions,
            requestFlow: .awaitQuiescence,
            switchReadiness: .rustAnalyzer,
            capabilities: {
                // Definition is assumed; the advertised set is not narrowed.
                ExactCapabilities.definition.union(advertisedCapabilities($0, [
                    "implementationProvider": .implementations,
                    "typeDefinitionProvider": .typeDefinition,
                    "callHierarchyProvider": .callHierarchy,
                    "referencesProvider": .references,
                    "hoverProvider": .hover,
                ]))
            },
            languageID: { _ in "rust" },
            onDiagnostic: { base, diagnostic in
                diagnosticObserver?(diagnostic)
                return rustAnalyzerEnvironment(base: base, diagnostic: diagnostic)
            }
        )
    }
}

func rustAnalyzerEnvironment(
    base: ExactAnalysisEnvironment,
    diagnostic: String
) -> ExactAnalysisEnvironment {
    let diagnostic = diagnostic.lowercased()
    let offline = diagnostic.contains("--offline")
        || diagnostic.contains("offline mode")
        || diagnostic.contains("cargo_net_offline")
    let dependencyFailure = diagnostic.contains("failed to download")
        || diagnostic.contains("no matching package named")
        || diagnostic.contains("attempting to make an http request")
        || diagnostic.contains("can't check for updates in offline mode")
        || (diagnostic.contains("failed to get")
            && diagnostic.contains("as a dependency of package"))
    guard offline,
          dependencyFailure
    else { return base }
    var limitations = base.limitations
    limitations.insert(.dependenciesUnavailableOffline)
    return ExactAnalysisEnvironment(
        trustMode: base.trustMode,
        limitations: limitations
    )
}

#if os(macOS)
extension RustAnalyzerProvider: ExactProvider {}
#endif
