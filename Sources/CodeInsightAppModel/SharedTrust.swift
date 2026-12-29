// TLA+ spec: specs/tla/TrustRevocation.tla
import CodeInsightExact
import Foundation

/// A project window, as far as its trust goes. It keeps `projectURL` until it has closed.
@MainActor
package protocol TrustingWindow: AnyObject {
    var model: AppModel { get }
    var projectURL: URL? { get }
    var isClosing: Bool { get }
}

/// Repository trust of this process: carries out the user's changes, and stops the windows'
/// servers when this or another Cairn process takes trust away.
@MainActor
package final class SharedTrust {
    package let registry: TrustRegistry
    private let windows: @MainActor () -> [any TrustingWindow]
    /// Shows the list of trusted repositories anew.
    private let refreshList: @MainActor () async -> Void
    private var follower: Task<Void, Never>?
    /// The latest revoke or trust file change; each waits for the one before,
    /// so the change this app's own revoke made finds its servers stopped.
    private var latestWork: Task<Void, any Error>?

    package init(
        registry: TrustRegistry,
        windows: @escaping @MainActor () -> [any TrustingWindow],
        refreshList: @escaping @MainActor () async -> Void
    ) {
        self.registry = registry
        self.windows = windows
        self.refreshList = refreshList
    }

    deinit { follower?.cancel() }

    /// Applies what other Cairn processes write to the shared trust file. A watch
    /// that could not start is tried again with the next call.
    package func followFile() {
        guard follower == nil else { return }
        let changes = registry.changes()
        follower = Task { @MainActor [weak self] in
            // The file may have changed before this watch started.
            await self?.fileChanged()
            for await _ in changes { await self?.fileChanged() }
            self?.follower = nil
        }
    }

    /// Application-level trust revoke (§8.2): writes the registry, stops
    /// every window whose project matches, waits for the providers to exit
    /// and refreshes all surfaces. The registry goes first: a window that
    /// opens the project after the loop below then reads it as untrusted.
    /// It is written once: another process may grant the trust again meanwhile.
    package func revoke(_ repositoryURL: URL) async throws {
        try await enqueue { [self] in
            do {
                try await registry.revoke(repositoryURL)
            } catch {
                await refreshList()
                throw error
            }
            let canonical = repositoryURL.resolvingSymlinksInPath().standardizedFileURL.path
            for window in windows() where window.projectURL?.path == canonical {
                await window.model.stopAfterRevoke(of: repositoryURL)
            }
            await refreshEverywhere()
        }.value
    }

    package func grantCurrentRepository(of model: AppModel) async throws {
        try await model.grantCurrentRepositoryTrust()
        await refreshEverywhere()
    }

    private func enqueue(_ work: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        let previous = latestWork
        let task = Task { @MainActor in
            _ = await previous?.result
            try await work()
        }
        latestWork = task
        return task
    }

    private func fileChanged() async {
        _ = await enqueue { [weak self] in await self?.applyFile() }.result
    }

    /// Restarts in Safe mode what still runs with trust the file no longer
    /// grants, and refreshes every trust list.
    private func applyFile() async {
        for window in windows() where !window.isClosing {
            if await window.model.exactCoordinator.stopRevokedWork(), !window.isClosing {
                window.model.restartExactAnalysis()
            }
        }
        await refreshList()
    }

    private func refreshEverywhere() async {
        for window in windows() { await window.model.exactCoordinator.refreshTrust() }
        await refreshList()
    }
}
