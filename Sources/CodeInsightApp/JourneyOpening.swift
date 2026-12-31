import AppKit
import CodeInsightAI
import CodeInsightCore
import CodeInsightEngine
import CodeInsightGit
import CodeInsightReaderCore
import CodeInsightReaderUI

/// A shared journey whose code was found, on its way into that project's window.
struct JourneyArrival {
    let route: Journey
    var switched = false
}

/// Finds the code a shared journey quotes: a project already on this Mac, a
/// download the reader agrees to, or a folder the reader picks.
@MainActor
final class JourneyOpener {
    struct Place: Equatable, Sendable {
        let root: URL
        /// The commit to read; nil for the files as they are.
        let revision: String?
    }

    enum Choice {
        case download, folder(URL), cancel
    }

    /// `destination` is nil when there is nothing public to download;
    /// `problem` says why the last choice did not work.
    var ask: @MainActor (_ journey: SharedJourney, _ destination: URL?, _ problem: String?) -> Choice = JourneyOpener.ask
    var download: @Sendable (_ repository: String, _ commit: String, _ destination: URL) async throws -> Void = {
        try await CommitDownload.fetch($1, from: "https://github.com/\($0).git", to: $2)
    }
    var downloads = AIGuideModel.defaultDirectory.deletingLastPathComponent()
        .appendingPathComponent("downloads", isDirectory: true)

    /// nil when the reader cancelled.
    func locate(_ journey: SharedJourney, among projects: [URL], over window: NSWindow?) async -> Place? {
        let destination = journey.repository.flatMap { repository in
            journey.revision.map {
                downloads.appendingPathComponent(String($0.prefix(12)), isDirectory: true)
                    .appendingPathComponent((repository as NSString).lastPathComponent, isDirectory: true)
            }
        }
        if let place = await Self.find(journey, in: projects + [destination].compactMap { $0 },
                                       asIs: journey.revision == nil) { return place }
        var problem: String?
        while true {
            switch ask(journey, destination, problem) {
            case .cancel: return nil
            case .folder(let root):
                if let place = await Self.find(journey, in: [root], asIs: true) { return place }
                problem = localizedFormat("journey.open.mismatch", root.lastPathComponent)
            case .download:
                guard let destination, let repository = journey.repository, let commit = journey.revision else { return nil }
                do {
                    try await fetch(repository, commit, to: destination, over: window)
                    if let place = await Self.find(journey, in: [destination], asIs: false) { return place }
                    problem = localized("journey.open.altered")
                } catch is CancellationError {
                    return nil
                } catch {
                    problem = error.localizedDescription
                }
            }
        }
    }

    /// The first of `roots` with the journey's commit, or if `asIs`, with every
    /// quoted file as quoted.
    nonisolated static func find(_ journey: SharedJourney, in roots: [URL], asIs: Bool) async -> Place? {
        guard let files = journey.contentIDs else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> Place? in
            let roots = roots.filter { RemoteOrigin(placeholder: $0) == nil }
            if let revision = journey.revision {
                for root in roots {
                    if let source = PublishedSource.find(repositoryURL: root, revision: revision, files: files) {
                        return Place(root: root, revision: source.commit)
                    }
                }
            }
            guard asIs, let root = roots.first(where: { holds(files, in: $0) }) else { return nil }
            return Place(root: root, revision: nil)
        }.value
    }

    nonisolated private static func holds(_ files: [String: ContentID], in root: URL) -> Bool {
        files.allSatisfy { path, id in
            let file = root.appendingPathComponent(path)
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  let bytes = try? Data(contentsOf: file) else { return false }
            return ContentID.sha256(of: Array(bytes)) == id
        }
    }

    private func fetch(_ repository: String, _ commit: String, to destination: URL, over window: NSWindow?) async throws {
        let work = Task { [download] in try await download(repository, commit, destination) }
        let progress = NSAlert(localizedFormat("journey.open.downloading", repository), buttons: localized("main.cancel"))
        let spinner = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 240, height: 16))
        spinner.style = .bar
        spinner.startAnimation(nil)
        progress.accessoryView = spinner
        // Also called when the sheet ends below; by then the work is over.
        if let window { progress.beginSheetModal(for: window) { _ in work.cancel() } }
        defer { progress.window.sheetParent?.endSheet(progress.window) }
        try await work.value
    }

    private static func ask(_ journey: SharedJourney, _ destination: URL?, _ problem: String?) -> Choice {
        var detail = [problem].compactMap { $0 }
        var buttons = [localized("journey.open.choose"), localized("main.cancel")]
        if let destination, let repository = journey.repository, let revision = journey.revision {
            detail.append(localizedFormat("journey.open.offer", repository, String(revision.prefix(12)),
                                          (destination.path as NSString).abbreviatingWithTildeInPath))
            buttons.insert(localized("journey.open.download"), at: 0)
        } else {
            detail.append(localized("journey.open.private"))
        }
        let alert = NSAlert(localized("journey.open.missing"), detail: detail.joined(separator: "\n\n"))
        buttons.forEach { alert.addButton(withTitle: $0) }
        var picked = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if destination == nil { picked += 1 }
        switch picked {
        case 0: return .download
        case 1:
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.message = localized("journey.open.chooseMessage")
            guard panel.runModal() == .OK, let root = panel.url else { return ask(journey, destination, problem) }
            return .folder(root)
        default: return .cancel
        }
    }
}

extension MainWindowController: NSDraggingDestination {
    /// A saved page dropped anywhere in the window. The start screen takes its
    /// own drops, folders included.
    func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = droppedPage(sender) != nil
        setDropHighlighted(accepted)
        return accepted ? .copy : []
    }

    func draggingExited(_ sender: (any NSDraggingInfo)?) { setDropHighlighted(false) }

    func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        setDropHighlighted(false)
        guard let page = droppedPage(sender) else { return false }
        openDropped(page)
        return true
    }

    /// The start screen's own sign that it takes the drop.
    private func setDropHighlighted(_ highlighted: Bool) {
        guard let view = window?.contentView else { return }
        view.wantsLayer = true
        view.layer?.borderWidth = highlighted ? 2 : 0
        view.layer?.borderColor = highlighted ? ReaderTheme(settings: currentReaderSettings).accentColor.cgColor : nil
    }

    private func droppedPage(_ sender: any NSDraggingInfo) -> URL? {
        let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.count == 1 && SharedJourney.isPage(urls[0]) ? urls[0] : nil
    }
}
