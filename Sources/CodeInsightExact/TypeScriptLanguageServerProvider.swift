import CodeInsightCore
import CodeInsightGit
import Foundation

public final class TypeScriptLanguageServerProvider: @unchecked Sendable {
    public static let supportedCapabilities: ExactCapabilities = [
        .definition,
        .implementations,
        .callHierarchy,
        .references,
        .hover,
        .typeDefinition,
    ]

    #if os(macOS)
    public let language: LanguageID = .typescript
    public let capabilities: ExactCapabilities =
        TypeScriptLanguageServerProvider.supportedCapabilities
    public let toolVersion: String

    private let server: LocalLanguageServer
    private let nodeURL: URL
    private let languageServerURL: URL
    private let tsserverURL: URL
    private let typescriptPackageURL: URL
    private let borrowedFromWorkspace: Bool

    /// `borrowedFromWorkspace` marks a commit checkout whose `node_modules`
    /// are links into the user's workspace.
    public init(
        projectURL: URL,
        nodeURL: URL,
        languageServerURL: URL,
        tsserverURL: URL,
        typescriptPackageURL: URL? = nil,
        cacheURL: URL? = nil,
        requestTimeout: TimeInterval = 30,
        closeGrace: TimeInterval = 1,
        borrowedFromWorkspace: Bool = false
    ) throws {
        func resolved(_ url: URL) -> URL { url.resolvingSymlinksInPath().standardizedFileURL }
        self.borrowedFromWorkspace = borrowedFromWorkspace
        self.nodeURL = resolved(nodeURL)
        self.languageServerURL = resolved(languageServerURL)
        let tsserver = resolved(tsserverURL)
        self.tsserverURL = tsserver
        self.typescriptPackageURL = resolved(
            typescriptPackageURL ?? tsserver.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("package.json")
        )
        server = LocalLanguageServer(
            projectURL: projectURL, cacheURL: cacheURL, requestTimeout: requestTimeout, closeGrace: closeGrace
        )
        let files = [
            ("typescript-language-server", self.languageServerURL),
            ("tsserver", self.tsserverURL),
            ("typescript package", self.typescriptPackageURL),
        ]
        for url in [self.nodeURL] + files.map(\.1) {
            try Self.requireOutsideProject(url, projectURL: server.projectURL)
        }
        guard FileManager.default.isExecutableFile(atPath: self.nodeURL.path) else {
            throw ExactError.unavailable("node is missing or not executable: \(self.nodeURL.path)")
        }
        for (name, url) in files where !FileManager.default.isReadableFile(atPath: url.path) {
            throw ExactError.unavailable("\(name) is missing or unreadable: \(url.path)")
        }

        let nodeVersion = try server.version(of: self.nodeURL, name: "node")
        let serverPackage = self.languageServerURL.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("package.json")
        let serverVersion = (try? Self.packageVersion(serverPackage)) ?? "unknown"
        let tsVersion = try Self.packageVersion(self.typescriptPackageURL) ?? "unknown"
        toolVersion = "language-server \(serverVersion) | typescript \(tsVersion) | node \(nodeVersion)"
            + " | node=\(self.nodeURL.path) | server=\(self.languageServerURL.path)"
            + " | tsserver=\(self.tsserverURL.path)"
    }

    private static func packageVersion(_ url: URL) throws -> String? {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["version"] as? String
    }

    public static func findExecutable(
        named name: String,
        projectURL: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        findOutsideProject(name, projectURL: projectURL, environment: environment)
    }

    /// TypeScript's own declarations (`lib.dom.d.ts` and the like); a
    /// project's packages are in its `node_modules`.
    public var dependencyRoots: [URL] {
        [typescriptPackageURL.deletingLastPathComponent().appendingPathComponent("lib")]
    }

    @usableFromInline
    package static func tsserverURL(
        fromLanguageServer languageServerURL: URL
    ) -> URL? {
        let resolved = languageServerURL.resolvingSymlinksInPath()
            .standardizedFileURL
        let nodeModulesRoot = resolved
            .deletingLastPathComponent()  // lib
            .deletingLastPathComponent()  // typescript-language-server
            .deletingLastPathComponent()  // node_modules
        guard nodeModulesRoot.lastPathComponent == "node_modules" else {
            return nil
        }
        let candidate = nodeModulesRoot
            .appendingPathComponent("typescript/lib/tsserver.js")
        guard FileManager.default.isReadableFile(atPath: candidate.path) else {
            return nil
        }
        return candidate
    }

    #endif
    static func initializationOptions(
        tsserverPath: URL
    ) -> [String: Any] {
        [
            "disableAutomaticTypingAcquisition": true,
            "plugins": [],
            "tsserver": [
                "path": tsserverPath.path,
                "logVerbosity": "off",
                "trace": "off",
                "useSyntaxServer": "never",
            ],
        ]
    }

    #if os(macOS)
    /// A commit's borrowed `node_modules` is labelled as borrowed; otherwise
    /// packages count as missing unless `node_modules` sits in the unit
    /// root or one of its ancestors, as Node resolves them.
    static func baseEnvironment(
        trustMode: TrustMode,
        projectURL: URL,
        borrowedFromWorkspace: Bool
    ) -> ExactAnalysisEnvironment {
        let installed = nodeModulesIsVisible(from: projectURL)
        return ExactAnalysisEnvironment(
            trustMode: trustMode,
            limitations: borrowedFromWorkspace
                ? [.dependenciesBorrowedFromWorkspace]
                : installed ? [] : [.dependenciesUnavailableOffline]
        )
    }

    public func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        try requireLanguage(of: profile)
        return try server.startSession(
            nodeURL, [languageServerURL.path, "--stdio"],
            language: .typeScript(initializationOptions: Self.initializationOptions(tsserverPath: tsserverURL)),
            snapshot: snapshot,
            profile: profile,
            toolVersion: toolVersion,
            analysis: Self.baseEnvironment(
                trustMode: trustMode, projectURL: server.projectURL, borrowedFromWorkspace: borrowedFromWorkspace
            )
        )
    }
    #endif
}

extension LSPLanguageSpec {
    static func typeScript(
        initializationOptions: [String: Any]
    ) -> LSPLanguageSpec {
        LSPLanguageSpec(
            serverName: "typescript",
            initializationOptions: initializationOptions,
            switchReadiness: .typeScript,
            capabilities: {
                advertisedCapabilities($0, [
                    "definitionProvider": .definition,
                    "implementationProvider": .implementations,
                    "callHierarchyProvider": .callHierarchy,
                    "referencesProvider": .references,
                    "hoverProvider": .hover,
                    "typeDefinitionProvider": .typeDefinition,
                ]).intersection(
                    TypeScriptLanguageServerProvider.supportedCapabilities
                )
            },
            startupCheck: { negotiated in
                guard negotiated.contains(.definition),
                      negotiated.contains(.references)
                else {
                    throw ExactError.unavailable(
                        "typescript-language-server must advertise definition and references"
                    )
                }
            },
            acceptsPath: {
                LanguageMode.classify(path: $0, language: .typescript) != nil
            },
            languageID: {
                $0.hasSuffix(".tsx") ? "typescriptreact" : "typescript"
            }
        )
    }
}

#if os(macOS)
extension TypeScriptLanguageServerProvider: LocalExactProvider {}
#endif
