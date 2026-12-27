#if os(macOS)
import CodeInsightCore
import CodeInsightGit
import Foundation

/// What the providers whose server runs on this Mac share: the sandboxed
/// launch, the version probe and the session start.
struct LocalLanguageServer: Sendable {
    let projectURL: URL
    let cacheURL: URL
    let requestTimeout: TimeInterval
    let closeGrace: TimeInterval
    /// Turns the sandbox's environment into the server's.
    let environment: @Sendable (_ launch: [String: String]) -> [String: String]

    init(
        projectURL: URL,
        cacheURL: URL?,
        requestTimeout: TimeInterval,
        closeGrace: TimeInterval,
        environment: (@Sendable (_ launch: [String: String]) -> [String: String])? = nil
    ) {
        let project = projectURL.standardizedFileURL
        self.projectURL = project
        self.cacheURL = Self.cacheURL(cacheURL)
        self.requestTimeout = requestTimeout
        self.closeGrace = closeGrace
        self.environment = environment ?? { sanitizedChildEnvironment($0, projectRoot: project) }
    }

    /// `explicit`, else the app's own cache directory.
    static func cacheURL(_ explicit: URL?) -> URL {
        explicit ?? (
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Caches", isDirectory: true)
        ).appendingPathComponent("CodeInsight/Exact", isDirectory: true)
    }

    /// What `tool` answers to `arguments` in the sandbox; `name` is what errors call it.
    func version(of tool: URL, _ arguments: [String] = ["--version"], name: String) throws -> String {
        let launch = try Sandbox(
            projectURL: projectURL, cacheURL: cacheURL, trustMode: .safe,
            helperURL: tool, helperArguments: arguments
        )
        let result = try runTool(
            launch.executableURL, launch.arguments,
            in: launch.workingDirectoryURL, environment: environment(launch.environment)
        )
        guard result.status == 0 else {
            throw ExactError.unavailable("\(name) \(arguments.joined(separator: " ")) exited \(result.status)")
        }
        return result.output
    }

    func startSession(
        _ executable: URL,
        _ arguments: [String],
        configuration: @escaping @Sendable () -> [String: Any] = { [:] },
        sandboxTrust: TrustMode = .safe,
        language: LSPLanguageSpec,
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        toolVersion: String,
        analysis: ExactAnalysisEnvironment
    ) throws -> any ExactSession {
        try LSPLanguageSession.start(
            makeClient: {
                let launch = try Sandbox(
                    projectURL: projectURL, cacheURL: cacheURL, trustMode: sandboxTrust,
                    helperURL: executable, helperArguments: arguments
                )
                return try LSPClient(
                    executableURL: launch.executableURL,
                    arguments: launch.arguments,
                    workingDirectory: launch.workingDirectoryURL,
                    environment: environment(launch.environment),
                    configuration: configuration()
                )
            },
            projectURL: projectURL,
            snapshot: snapshot,
            language: language,
            requestTimeout: requestTimeout,
            closeGrace: closeGrace,
            profile: profile,
            toolVersion: toolVersion,
            analysis: analysis
        )
    }
}

/// Runs a tool to its end; `output` is both its streams, trimmed.
func runTool(
    _ executable: URL,
    _ arguments: [String],
    in directory: URL,
    environment: [String: String]
) throws -> (output: String, status: Int32) {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = executable
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.environment = environment
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (text ?? "", process.terminationStatus)
}

/// A provider whose server, and what runs it, must live outside the project.
protocol LocalExactProvider: ExactProvider {}

extension LocalExactProvider {
    static func requireOutsideProject(_ candidateURL: URL, projectURL: URL) throws {
        // The directory resolves even when the file is missing; the file
        // itself then resolves too, since an outside link into the project
        // would still run project code.
        let candidate = candidateURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(candidateURL.lastPathComponent)
            .resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let project = projectURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard project.count > 1, !candidate.starts(with: project) else {
            throw ExactError.unavailable("\(candidateURL.lastPathComponent) is inside the project root")
        }
    }

    /// The first `name` on the search path, unless it leads into the project.
    static func findOutsideProject(_ name: String, projectURL: URL, environment: [String: String]) -> URL? {
        guard let found = CodeInsightExact.findExecutable(
            named: name, environment: environment, projectRoot: projectURL
        ), (try? requireOutsideProject(found, projectURL: projectURL)) != nil
        else { return nil }
        return found
    }
}

/// A server, or a tool it needs, that is not installed.
public struct ExactServerMissing: Error {
    /// As in "`tools` not found".
    public let tools: String
}

/// The provider for `language` with the servers installed on this Mac.
/// `pythonPath` and `borrowedFromWorkspace` are as in `PyrightProvider`.
public func localExactProvider(
    for language: LanguageID,
    projectURL: URL,
    pythonPath: URL?,
    borrowedFromWorkspace: Bool
) throws -> any ExactProvider {
    switch language {
    case .rust:
        guard let executable = RustAnalyzerProvider.findExecutable()
        else { throw ExactServerMissing(tools: "rust-analyzer") }
        return try RustAnalyzerProvider(projectURL: projectURL, executableURL: executable)
    case .python:
        guard let executable = PyrightProvider.findExecutable(projectURL: projectURL)
        else { throw ExactServerMissing(tools: "pyright-langserver") }
        return try PyrightProvider(
            projectURL: projectURL,
            executableURL: executable,
            pythonPath: pythonPath,
            borrowedFromWorkspace: borrowedFromWorkspace
        )
    case .typescript:
        typealias Provider = TypeScriptLanguageServerProvider
        guard let node = Provider.findExecutable(named: "node", projectURL: projectURL),
              let languageServer = Provider.findExecutable(named: "typescript-language-server", projectURL: projectURL)
        else { throw ExactServerMissing(tools: "typescript-language-server") }
        let tsserver = Provider.findExecutable(named: "tsserver.js", projectURL: projectURL)
            ?? Provider.tsserverURL(fromLanguageServer: languageServer)
            ?? [
                "/opt/homebrew/lib/node_modules/typescript/lib/tsserver.js",
                "/usr/local/lib/node_modules/typescript/lib/tsserver.js",
            ].first { FileManager.default.isReadableFile(atPath: $0) }
            .map(URL.init(fileURLWithPath:))
        guard let tsserver else { throw ExactServerMissing(tools: "tsserver.js") }
        return try Provider(
            projectURL: projectURL,
            nodeURL: node,
            languageServerURL: languageServer,
            tsserverURL: tsserver,
            borrowedFromWorkspace: borrowedFromWorkspace
        )
    case .go:
        guard let gopls = GoplsProvider.findExecutable(named: "gopls", projectURL: projectURL),
              let go = GoplsProvider.findExecutable(named: "go", projectURL: projectURL)
        else { throw ExactServerMissing(tools: "gopls or go") }
        return try GoplsProvider(projectURL: projectURL, executableURL: gopls, goURL: go)
    case .javascript, .swift:
        throw ExactError.unavailable("no exact analysis for \(language)")
    }
}
#endif
