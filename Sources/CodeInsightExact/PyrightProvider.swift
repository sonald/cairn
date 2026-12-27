import CodeInsightCore
import CodeInsightGit
import Foundation

public final class PyrightProvider: @unchecked Sendable {
    public static let supportedCapabilities: ExactCapabilities = [
        .definition,
        .references,
        .callHierarchy,
        .hover,
        .typeDefinition,
    ]

    #if os(macOS)
    public let language: LanguageID = .python
    public let capabilities: ExactCapabilities = PyrightProvider.supportedCapabilities
    public let toolVersion: String

    private let server: LocalLanguageServer
    private let executableURL: URL
    private let pythonPath: URL?
    private let borrowedFromWorkspace: Bool

    /// `pythonPath` is answered to the server's `python` configuration
    /// section and is the interpreter `toolVersion` names; nil leaves the
    /// server to find one on PATH. `borrowedFromWorkspace` marks a commit
    /// whose dependencies come from the user's workspace.
    public init(
        projectURL: URL,
        executableURL: URL,
        cacheURL: URL? = nil,
        requestTimeout: TimeInterval = 30,
        closeGrace: TimeInterval = 1,
        pythonPath: URL? = nil,
        borrowedFromWorkspace: Bool = false
    ) throws {
        self.pythonPath = pythonPath?.standardizedFileURL
        self.borrowedFromWorkspace = borrowedFromWorkspace
        self.executableURL = executableURL.standardizedFileURL
        server = LocalLanguageServer(
            projectURL: projectURL, cacheURL: cacheURL, requestTimeout: requestTimeout, closeGrace: closeGrace
        )
        let companion = self.executableURL.deletingLastPathComponent().appendingPathComponent("pyright")
        for tool in [self.executableURL, companion] {
            try Self.requireOutsideProject(tool, projectURL: server.projectURL)
        }
        guard FileManager.default.isExecutableFile(atPath: companion.path) else {
            throw ExactError.unavailable(
                "pyright companion CLI is missing next to pyright-langserver"
            )
        }
        let version = try server.version(of: companion, name: "pyright")
        let interpreter = Self.interpreterIdentity(projectURL: server.projectURL, pythonPath: self.pythonPath)
        toolVersion = "\(version.isEmpty ? "pyright unknown" : version) | \(interpreter)"
    }

    public static func findExecutable(
        projectURL: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL? {
        findOutsideProject("pyright-langserver", projectURL: projectURL, environment: environment)
    }

    public var dependencyRoots: [URL] {
        let interpreter = pythonPath
            ?? CodeInsightExact.findExecutable(named: "python3", projectRoot: server.projectURL)
        return Self.dependencyRoots(executableURL: executableURL, interpreter: interpreter)
    }

    /// Pyright's own stubs (typeshed), and the interpreter's `lib/python3.x`
    /// with its standard library and site packages.
    static func dependencyRoots(executableURL: URL, interpreter: URL?) -> [URL] {
        let stubs = executableURL.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("dist")
        guard let interpreter else { return [stubs] }
        let library = interpreter.resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib")
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []
        return [stubs] + versions.filter { $0.hasPrefix("python3") }.map { library.appendingPathComponent($0) }
    }

    /// Names the interpreter the server analyses with. An answered
    /// `pythonPath` lives in the user's project, so it is identified by its
    /// path, link target and `pyvenv.cfg` version without being run outside
    /// the sandbox; a PATH interpreter reports `--version`.
    static func interpreterIdentity(
        projectURL: URL,
        cacheURL _: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pythonPath: URL? = nil
    ) -> String {
        if let pythonPath {
            let configuration = pythonPath.deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("pyvenv.cfg")
            let version = (try? String(contentsOf: configuration, encoding: .utf8))?
                .split(whereSeparator: \.isNewline)
                .first { $0.hasPrefix("version") }
                .map { $0.trimmingCharacters(in: .whitespaces) }
            return "interpreter=\(pythonPath.path)"
                + " -> \(pythonPath.resolvingSymlinksInPath().path)"
                + (version.map { " \($0)" } ?? "")
        }
        let directories = executableSearchDirectories(
            environment: environment,
            projectRoot: projectURL
        )
        let candidates = ["python3", "python"].flatMap { name in
            directories.map { $0.appendingPathComponent(name).standardizedFileURL }
        }
        guard let candidate = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }),
              case let interpreter = candidate.resolvingSymlinksInPath(),
              let result = try? runTool(
                  interpreter, ["--version"], in: projectURL,
                  environment: sanitizedChildEnvironment(environment, projectRoot: projectURL)
              ), result.status == 0
        else { return "interpreter=unavailable" }
        return "interpreter=\(interpreter.path)" + (result.output.isEmpty ? "" : " \(result.output)")
    }
    #endif

    /// Without an interpreter or a borrowed environment the server sees
    /// no installed packages.
    static func baseEnvironment(
        trustMode: TrustMode,
        pythonPath: URL? = nil,
        borrowedFromWorkspace: Bool = false
    ) -> ExactAnalysisEnvironment {
        ExactAnalysisEnvironment(
            trustMode: trustMode,
            limitations: borrowedFromWorkspace
                ? [.dependenciesBorrowedFromWorkspace]
                : pythonPath == nil ? [.dependenciesUnavailableOffline] : []
        )
    }

    #if os(macOS)
    public func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        try requireLanguage(of: profile)
        return try server.startSession(
            executableURL, ["--stdio"],
            configuration: { [pythonPath] in pythonPath.map { ["python": ["pythonPath": $0.path]] } ?? [:] },
            language: .pyright,
            snapshot: snapshot,
            profile: profile,
            toolVersion: toolVersion,
            analysis: Self.baseEnvironment(
                trustMode: trustMode, pythonPath: pythonPath, borrowedFromWorkspace: borrowedFromWorkspace
            )
        )
    }
    #endif
}

extension LSPLanguageSpec {
    static var pyright: LSPLanguageSpec {
        LSPLanguageSpec(
            serverName: "pyright",
            switchReadiness: .pyright,
            capabilities: {
                advertisedCapabilities($0, [
                    "definitionProvider": .definition,
                    "callHierarchyProvider": .callHierarchy,
                    "referencesProvider": .references,
                    "hoverProvider": .hover,
                    "typeDefinitionProvider": .typeDefinition,
                ]).intersection(PyrightProvider.supportedCapabilities)
            },
            languageID: { _ in "python" }
        )
    }
}

#if os(macOS)
extension PyrightProvider: LocalExactProvider {}
#endif
