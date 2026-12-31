import CodeInsightExact
import Foundation

/// One commit of a public repository, without its history, fetched by the
/// Mac's own git. Nothing in the repository runs: no hooks, filters or
/// submodules, and no saved sign-in is used.
enum CommitDownload {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    /// `commit` is a full object name, so whatever answers can only send that
    /// commit. `destination` appears once the download is complete.
    static func fetch(_ commit: String, from address: String, to destination: URL, over transport: String = "https") async throws {
        let files = FileManager.default
        guard !files.fileExists(atPath: destination.path) else { return }
        guard let git = await tool() else { throw Failure(errorDescription: localized("journey.open.noGit")) }
        let parent = destination.deletingLastPathComponent()
        let partial = parent.appendingPathComponent(".partial-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: partial, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: partial) }

        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_ALLOW_PROTOCOL"] = transport
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_ASKPASS"] = "/usr/bin/false"
        // The user's own settings stay, since they may hold a proxy.
        let settings = [
            "core.hooksPath=/dev/null", "core.fsmonitor=false", "credential.helper=", "submodule.recurse=false",
            "gc.auto=0", "maintenance.auto=false", "advice.detachedHead=false",
        ].flatMap { ["-c", $0] }
        func run(_ arguments: String...) async throws {
            if let problem = try await runTool(git, settings + arguments, in: partial, environment: environment) {
                throw Failure(errorDescription: problem)
            }
        }
        try await run("init", "--quiet", "--template=")
        let info = partial.appendingPathComponent(".git/info", isDirectory: true)
        try files.createDirectory(at: info, withIntermediateDirectories: true)
        // Above the repository's own attributes: files land as committed.
        try Data("* -text -eol -ident -filter -working-tree-encoding\n".utf8)
            .write(to: info.appendingPathComponent("attributes"))
        try await run("remote", "add", "origin", address)
        try await run("fetch", "--quiet", "--depth=1", "--no-tags", "origin", commit)
        try await run("checkout", "--quiet", "--detach", commit)
        try files.moveItem(at: partial, to: destination)
    }

    /// Without the command line tools `/usr/bin/git` only offers to install them.
    private static func tool() async -> URL? {
        let files = FileManager.default
        for path in ["/opt/homebrew/bin/git", "/usr/local/bin/git"] where files.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        do {
            let problem = try await runTool(
                URL(fileURLWithPath: "/usr/bin/xcode-select"), ["-p"], in: files.temporaryDirectory,
                environment: ProcessInfo.processInfo.environment)
            return problem == nil ? URL(fileURLWithPath: "/usr/bin/git") : nil
        } catch {
            return nil
        }
    }
}
