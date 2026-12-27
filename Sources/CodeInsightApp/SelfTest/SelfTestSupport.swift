import AppKit
import CodeInsightAppModel
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightGit
import CodeInsightReaderCore
import CodeInsightReaderUI
import CoreText
import Darwin
import os
import PDFKit
import SwiftUI
import WebKit

/// The checks one self-test makes, by the name it reports them under.
@MainActor
final class SelfTestChecks {
    private(set) var results: [String: Bool] = [:]

    @discardableResult
    func callAsFunction(_ name: String, _ passed: Bool) -> Bool {
        results[name] = passed
        return passed
    }

    func add(_ other: SelfTestChecks) {
        results.merge(other.results) { _, new in new }
    }
}

/// How fast one relation showed a row to act on, then everything.
struct RelationTiming {
    var firstActionableMS = 0.0
    var allResultsMS = 0.0
    var firstActionableKind = ""
    var firstActionableTitle = ""
    var candidateEdgeCount = 0

    var isValid: Bool {
        firstActionableMS > 0 && allResultsMS >= firstActionableMS && !firstActionableKind.isEmpty
    }

    var json: [String: Any] {
        [
            "relationFirstActionableMS": firstActionableMS,
            "relationAllResultsMS": allResultsMS,
            "relationFirstActionableKind": firstActionableKind,
            "relationFirstActionableTitle": firstActionableTitle,
            "relationCandidateEdgeCount": candidateEdgeCount,
        ]
    }

    @MainActor
    func selectsFirstRow(in relations: RelationWindowController) -> Bool {
        !firstActionableTitle.isEmpty
            && relations.selfTestSelectEdge(titled: firstActionableTitle)
            && relations.selfTestSelectedEdgeTitle == firstActionableTitle
    }
}

extension RelationTreeModel.Node {
    /// The edges directly under this node and inside its groups.
    var selfTestEdges: [RelationTreeModel.Node] {
        (children ?? []).flatMap { child in
            child.kind == .edge ? [child] : (child.children ?? []).filter { $0.kind == .edge }
        }
    }
}

extension RelationTreeModel {
    var selfTestIsLoaded: Bool {
        root?.children?.contains { $0.kind == .loading } == false
    }

    var selfTestEdges: [Node] { root?.selfTestEdges ?? [] }

    var selfTestVerifiedEdges: [Node] {
        selfTestEdges.filter { $0.badge == "Verified" }
    }
}

extension MainWindowController {
    /// Opens `root` and waits for its index; false when it failed.
    func selfTestOpenProject(_ root: URL, timeout: TimeInterval = 30) -> Bool {
        openProject(root: root)
        _ = waitUntil(timeout: timeout) {
            switch model.projectState {
            case .failed, .ready: true
            default: false
            }
        }
        if case .ready = model.projectState { return true }
        return false
    }

    func selfTestShows(_ file: URL) -> Bool {
        readerController.displayedFile?.standardizedFileURL == file.standardizedFileURL
    }

    /// Selects `file` in the sidebar once it is listed and waits for its text.
    @discardableResult
    func selfTestOpen(_ file: URL, timeout: TimeInterval = 5) -> Bool {
        waitUntil(timeout: timeout) { sidebarController.selectFile(file) }
            && waitUntil(timeout: timeout) { selfTestShows(file) }
    }

    var selfTestContentFrame: NSRect {
        window?.contentView.map { $0.convert($0.bounds, to: nil) } ?? .zero
    }

    func selfTestUseLargeWindow() {
        let size = NSSize(width: 1_600, height: 1_000)
        window?.setContentSize(size)
        window?.contentView?.setFrameSize(size)
    }

    func selfTestShowsExactStatus(_ text: String) -> Bool {
        selfTestExactStatusVisible && exactLabel.stringValue.contains(text)
    }

    func selfTestShowsProfile(_ title: String) -> Bool {
        selfTestShowsToolbarItem(.profile) && profileButton.title == title
    }
}

/// The main-menu item at `path`, such as "View ▸ Folding ▸ Full".
@MainActor
func selfTestMenuItem(_ path: String) -> NSMenuItem? {
    var item: NSMenuItem?
    var menu = NSApplication.shared.mainMenu
    for title in path.components(separatedBy: " ▸ ") {
        item = menu?.items.first { $0.title == title || $0.submenu?.title == title }
        menu = item?.submenu
    }
    return item
}

extension NSMenuItem {
    func selfTestHas(
        _ key: String, _ modifiers: NSEvent.ModifierFlags, _ command: CommandID? = nil
    ) -> Bool {
        keyEquivalent == key && keyEquivalentModifierMask == modifiers
            && (command == nil || representedObject as? String == command?.rawValue)
    }

    @MainActor func selfTestSend() -> Bool {
        action.map { NSApplication.shared.sendAction($0, to: target, from: self) } ?? false
    }
}

extension AppDelegate {
    func measureRelationTiming(
        controller: MainWindowController,
        offset: UInt32,
        direction: RelationTreeModel.Direction,
        timeout: TimeInterval
    ) -> RelationTiming {
        let tree = controller.model.relationTree
        let previousGeneration = tree.generation
        let startedAt = ContinuousClock.now
        controller.handleReaderRelation(offset: offset, direction: direction)
        var timing = RelationTiming()
        _ = waitUntil(timeout: timeout) {
            guard tree.generation > previousGeneration else { return false }
            if timing.firstActionableMS == 0, let first = firstActionableRelation(controller) {
                timing.firstActionableMS = milliseconds(since: startedAt)
                timing.firstActionableKind = first.badge == "Verified" ? "exact" : "heuristic"
                timing.firstActionableTitle = first.title
            }
            guard timing.firstActionableMS > 0, tree.selfTestIsLoaded else { return false }
            timing.allResultsMS = milliseconds(since: startedAt)
            return true
        }
        timing.candidateEdgeCount = tree.heuristicCandidateCount
        return timing
    }

    private func firstActionableRelation(
        _ controller: MainWindowController
    ) -> RelationTreeModel.Node? {
        let relations = controller.relationController
        guard relations.scrollView.selfTestIsVisibleInWindow else { return nil }
        let visibleRect = relations.selfTestVisibleRect
        let edges = controller.model.relationTree.selfTestEdges
        for (title, frame) in zip(
            relations.selfTestVisibleEdgeTitles(inGroup: ""),
            relations.selfTestVisibleEdgeFrames(inGroup: "")
        ) where !visibleRect.intersection(frame).isEmpty {
            if let edge = edges.first(where: { $0.title == title && $0.target != nil }) {
                return edge
            }
        }
        return nil
    }

    static func writeJSON(_ object: [String: Any]) {
        do {
            let data = try JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys]
            )
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
        }
    }

    static func failSelfTest(
        _ channel: String,
        _ error: String,
        _ extra: [String: Any] = [:]
    ) -> Never {
        writeJSON(extra.merging([
            "channel": channel, "passed": false, "error": error,
        ]) { _, new in new })
        exitSelfTest(channel: channel, status: 1)
    }

    /// Reports the checks and exits; an error, or no checks at all, is a failure.
    static func summarizeSelfTest(
        _ channel: String,
        _ check: SelfTestChecks,
        _ extra: [String: Any] = [:],
        error: String? = nil
    ) -> Never {
        let passed = error == nil
            && !check.results.isEmpty && !check.results.values.contains(false)
        var summary = (check.results as [String: Any]).merging(extra) { _, new in new }
        summary["step"] = "summary"
        summary["passed"] = passed
        if let error { summary["error"] = error }
        writeJSON(summary)
        exitSelfTest(channel: channel, status: passed ? 0 : 1)
    }

    static func exitSelfTest(
        channel: String,
        status: Int32
    ) -> Never {
        let marker = "SELF_TEST_FINISH"
            + " timestamp=\(Date().timeIntervalSince1970)"
            + " pid=\(getpid()) channel=\(channel) exit=\(status)\n"
        FileHandle.standardError.write(Data(marker.utf8))
        Darwin.exit(status)
    }
}

enum SelfTestBudgets {
    static let idleFootprintMB = 100.0
    // Current F0 control measured 48.7 MiB process-wide delta. 56 keeps
    // the old ~13% headroom and the historical 64 MiB injection is rejected.
    static let largeReferenceDeltaFootprintMB = 56.0
    static let regularFirstVisibleMS = 100.0
    static let hugeFirstVisibleMS = 2_500.0
    static let hugeStyledFragments = 500
    static let projectTreeVisibleMS = 1_000.0
    static let projectIndexReadyMS = 2_500.0
    static let snapshotFirstPaintMS = 1_000.0
}

/// Runs Git in `root` and returns what it printed.
@discardableResult
func selfTestGit(_ root: URL, _ arguments: String...) throws -> String {
    let process = Process()
    let output = Pipe()
    let errors = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = arguments
    process.currentDirectoryURL = root
    process.standardOutput = output
    process.standardError = errors
    try process.run()
    func text(_ pipe: Pipe) -> String {
        String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let printed = text(output)
    let failure = text(errors)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw SelfTestGitError(errorDescription: "git \(arguments.joined(separator: " ")): \(failure)")
    }
    return printed
}

struct SelfTestGitError: LocalizedError {
    let errorDescription: String?
}

func selfTestTemporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
        "\(name)-\(UUID().uuidString)",
        isDirectory: true
    )
}

/// `document` with its syntax; nil when that takes longer than `timeout`.
@MainActor
func selfTestSyntax(
    for document: ReaderDocument, loader: DocumentLoader, timeout: TimeInterval
) -> Result<ReaderDocument, ReaderSyntaxError>? {
    let loaded = OSAllocatedUnfairLock(
        initialState: Result<ReaderDocument, ReaderSyntaxError>?.none
    )
    loader.loadSyntax(for: document) { result in loaded.withLock { $0 = result } }
    _ = waitUntil(timeout: timeout) { loaded.withLock { $0 != nil } }
    return loaded.withLock { $0 }
}

/// Where `text` first appears in `file`.
func selfTestOffset(of text: String, in file: URL) -> UInt32? {
    (try? Data(contentsOf: file))?.range(of: Data(text.utf8)).flatMap {
        UInt32(exactly: $0.lowerBound)
    }
}

func writeSelfTestFiles(_ files: [String: String], to root: URL) throws {
    for (path, text) in files {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: file)
    }
}

/// A new temporary Git repository; each commit adds or replaces its files.
func makeSelfTestRepository(
    _ name: String,
    commits: [(message: String, files: [String: String])]
) throws -> URL {
    let root = selfTestTemporaryURL(name)
    do {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try selfTestGit(root, "init", "-q")
        try selfTestGit(root, "config", "user.name", "CodeInsight Tests")
        try selfTestGit(root, "config", "user.email", "tests@codeinsight.invalid")
        for commit in commits {
            try writeSelfTestFiles(commit.files, to: root)
            try selfTestGit(root, "add", "-A")
            try selfTestGit(root, "commit", "-q", "-m", commit.message)
        }
        return root
    } catch {
        try? FileManager.default.removeItem(at: root)
        throw error
    }
}

func physicalFootprintBytes() -> UInt64? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
    )
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : nil
}

/// The footprint in MiB, or -1 when the system does not report it.
func physicalFootprintMB() -> Double {
    physicalFootprintBytes().map { Double($0) / 1_048_576 } ?? -1
}

func milliseconds(since start: ContinuousClock.Instant) -> Double {
    let duration = start.duration(to: .now)
    return Double(duration.components.seconds) * 1_000
        + Double(duration.components.attoseconds) / 1_000_000_000_000_000
}

/// `value` for a JSON report, where a missing one is null.
func orNull(_ value: Any?) -> Any { value ?? NSNull() }

@MainActor
func waitUntil(
    timeout: TimeInterval = 5,
    condition: () -> Bool
) -> Bool {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    return condition()
}

@MainActor
func pumpRunLoop() {
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
}

func rustFiles(in nodes: [FileTreeNode]) -> [URL] {
    nodes.flatMap { node in
        if node.isDirectory { return rustFiles(in: node.children) }
        return LanguageMode.classify(path: node.url.path, language: .rust) != nil
            ? [node.url] : []
    }
}

@MainActor
func cachedBitmap(of view: NSView?) -> NSBitmapImageRep? {
    guard let view else { return nil }
    view.layoutSubtreeIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
    else { return nil }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    return bitmap
}

typealias SelfTestPNG = (path: String, width: Int, height: Int, visiblePixels: Bool)

@MainActor
func cachedPNG(of view: NSView?, path: String) -> SelfTestPNG? {
    writePNG(cachedBitmap(of: view), path: path)
}

func writePNG(_ bitmap: NSBitmapImageRep?, path: String) -> SelfTestPNG? {
    let file = URL(fileURLWithPath: path)
    try? FileManager.default.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    try? FileManager.default.removeItem(at: file)
    guard let bitmap,
          let data = bitmap.representation(using: .png, properties: [:]),
          (try? data.write(to: file)) != nil
    else { return nil }
    return (path, bitmap.pixelsWide, bitmap.pixelsHigh, bookmarkBitmapHasVisiblePixels(bitmap))
}

func bookmarkBitmapHasVisiblePixels(_ bitmap: NSBitmapImageRep) -> Bool {
    guard bitmap.pixelsWide > 0, bitmap.pixelsHigh > 0 else { return false }
    let stepX = max(1, bitmap.pixelsWide / 64)
    let stepY = max(1, bitmap.pixelsHigh / 64)
    var reference: [CGFloat]?
    for y in stride(from: 0, to: bitmap.pixelsHigh, by: stepY) {
        for x in stride(from: 0, to: bitmap.pixelsWide, by: stepX) {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
            else { continue }
            let sample = [
                color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent,
            ]
            if let reference {
                if zip(sample, reference).contains(where: { abs($0 - $1) >= 0.05 }) { return true }
            } else {
                reference = sample
            }
        }
    }
    return false
}
