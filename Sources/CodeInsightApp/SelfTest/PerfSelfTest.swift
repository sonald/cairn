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

extension AppDelegate {
    func runSwitchSelfTest(root: URL) -> Never {
        var firstPaintMS = -1.0
        var cachedReadyMS = -1.0
        var fullReadyMS = -1.0
        var stats: IndexStats?
        model.openProject(root: root)
        _ = waitUntil(timeout: 30) {
            switch model.projectState {
            case .ready, .failed: true
            default: false
            }
        }
        if case .ready = model.projectState {
            let startedAt = ContinuousClock.now
            model.switchToCommit("HEAD~1")
            _ = waitUntil(timeout: 30) {
                // Equal timestamps mark monotonic phases coalesced into one poll.
                let elapsed = milliseconds(since: startedAt)
                let phase = model.snapshotPhase
                if phase != nil, firstPaintMS < 0 { firstPaintMS = elapsed }
                if phase != nil, phase != .firstPaint, cachedReadyMS < 0 { cachedReadyMS = elapsed }
                if phase == .fullReady, fullReadyMS < 0 { fullReadyMS = elapsed }
                switch model.projectState {
                case .failed:
                    return true
                case let .ready(session, _) where phase == .fullReady:
                    stats = session.stats
                    return true
                default:
                    return false
                }
            }
        }
        Self.writeJSON([
            "firstPaintMS": firstPaintMS,
            "cachedReadyMS": cachedReadyMS,
            "fullReadyMS": fullReadyMS,
            "firstPaintWithinBudget":
                firstPaintMS >= 0 && firstPaintMS < SelfTestBudgets.snapshotFirstPaintMS,
            "reused": stats?.reusedCount ?? 0,
            "extracted": stats?.extractedCount ?? 0,
        ])
        Self.exitSelfTest(
            channel: "switch",
            status: stats != nil && firstPaintMS >= 0
                && cachedReadyMS >= firstPaintMS && fullReadyMS >= cachedReadyMS ? 0 : 1
        )
    }
}

struct FoldPerformanceRequest {
    let folds: Bool
    let fixture: URL
    let output: URL

    init?(arguments: [String]) {
        guard let mode = selfTestArgument("--fold-perf-mode", in: arguments),
              ["control", "fold"].contains(mode),
              let fixture = selfTestArgument("--fold-perf-fixture", in: arguments),
              let output = selfTestArgument("--fold-perf-out", in: arguments)
        else { return nil }
        folds = mode == "fold"
        self.fixture = URL(fileURLWithPath: fixture).standardizedFileURL
        self.output = URL(fileURLWithPath: output).standardizedFileURL
    }
}

/// Argument surface for the soft-wrap performance mode (§7.4.1):
/// `--self-test-wrap --fixture <path> --wrap <on|off>
///  --scenario <initial|toggle|resize|reading-set> --output <path>`
/// plus optional `--code-sha`, `--warmup`, and `--samples`.
struct WrapPerformanceRequest {
    enum Scenario: String {
        case initial, toggle, resize
        case readingSet = "reading-set"
    }

    let fixture: URL
    let wrapOn: Bool
    let scenario: Scenario
    let output: URL
    let codeSHA: String
    let warmupCount: Int
    let sampleCount: Int
    let fontPostScriptName: String?
    let ligatureMode: CodeLigatureMode

    init?(arguments: [String]) {
        func value(_ flag: String) -> String? { selfTestArgument(flag, in: arguments) }
        guard let fixture = value("--fixture"),
              let wrap = value("--wrap"), ["on", "off"].contains(wrap),
              let scenario = value("--scenario").flatMap(Scenario.init),
              let output = value("--output"),
              let ligatureMode = CodeLigatureMode(
                  rawValue: value("--ligature-mode") ?? "fontDefault"
              )
        else { return nil }
        warmupCount = value("--warmup").flatMap(Int.init) ?? 5
        sampleCount = value("--samples").flatMap(Int.init) ?? 30
        guard warmupCount >= 0, (1 ... 200).contains(sampleCount) else { return nil }
        self.fixture = URL(fileURLWithPath: fixture).standardizedFileURL
        wrapOn = wrap == "on"
        self.scenario = scenario
        self.output = URL(fileURLWithPath: output).standardizedFileURL
        codeSHA = value("--code-sha") ?? "unknown"
        fontPostScriptName = value("--font-postscript")
        self.ligatureMode = ligatureMode
    }
}

/// Samples the process footprint every 25 ms until it is stopped.
@MainActor
final class FootprintSampler {
    private let samples = OSAllocatedUnfairLock(initialState: [UInt64]())
    private let queue = DispatchQueue(label: "com.codeinsight.footprint-sampler")
    private let timer: any DispatchSourceTimer

    init() {
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(25), leeway: .milliseconds(2))
        let samples = samples
        // Explicit @Sendable typing keeps the handler nonisolated: it runs on the queue.
        let sample: @Sendable () -> Void = {
            if let bytes = physicalFootprintBytes() { samples.withLock { $0.append(bytes) } }
        }
        timer.setEventHandler(handler: sample)
        timer.resume()
    }

    func stop() -> [UInt64] {
        timer.cancel()
        queue.sync {}
        return samples.withLock { $0 }
    }
}

/// The reader in a borderless 1440 × 900 window with a 1200 × 760 viewport.
@MainActor
private final class PerformanceStage {
    let reader = ReaderTextView()
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    let host = NSView(frame: NSRect(x: 0, y: 0, width: 1440, height: 900))
    let scrollView = NSScrollView(frame: NSRect(x: 100, y: 60, width: 1220, height: 780))

    init() {
        window.contentView = host
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.documentView = reader.view
        host.addSubview(scrollView)
        reader.view.frame = scrollView.contentView.bounds
    }

    func fitViewport() {
        for _ in 0..<4 {
            scrollView.tile()
            let size = scrollView.contentView.bounds.size
            let delta = NSSize(width: 1200 - size.width, height: 760 - size.height)
            guard abs(delta.width) > 0.01 || abs(delta.height) > 0.01 else { break }
            scrollView.setFrameSize(NSSize(
                width: scrollView.frame.width + delta.width,
                height: scrollView.frame.height + delta.height
            ))
        }
        scrollView.tile()
    }

    func layOut() {
        reader.view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        window.displayIfNeeded()
    }

    var firstLineIsLaidOut: Bool {
        reader.view.textLayoutManager?.textLayoutFragment(for: .zero)?
            .textLineFragments.isEmpty == false
    }

    var font: NSFont? {
        guard let storage = reader.view.textStorage, storage.length > 0 else { return nil }
        return storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    }

    /// Whether a run measured the viewport, window, font and theme it is meant to.
    func matchesConfiguration(viewport: NSSize) -> Bool {
        abs(viewport.width - 1200) < 0.01 && abs(viewport.height - 760) < 0.01
            && abs(host.bounds.width - 1440) < 0.01 && abs(host.bounds.height - 900) < 0.01
            && font.map { abs($0.pointSize - 13) < 0.01 } == true
            && reader.foldPerformanceEffectiveSettings.lineNumbers
            && reader.foldPerformanceEffectiveSettings.theme == .siClassic
    }
}

private func writePerformanceReport(
    _ report: [String: Any], to output: URL, status: Int32
) -> Never {
    do {
        try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            .write(to: output, options: .atomic)
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        Darwin.exit(1)
    }
    Darwin.exit(status)
}

private func hex(_ id: ContentID) -> String {
    id.bytes.map { String(format: "%02x", $0) }.joined()
}

/// The middle, 95th percentile and largest of `values`; nil when there are none.
private func percentiles(_ values: [Double]) -> [String: Double]? {
    let sorted = values.sorted()
    guard let max = sorted.last else { return nil }
    func percentile(_ p: Double) -> Double { sorted[Int(ceil(p * Double(sorted.count))) - 1] }
    return ["p50": percentile(0.5), "p95": percentile(0.95), "max": max]
}

private func mappedBytes(of file: URL) throws -> [UInt8] {
    Array(try Data(contentsOf: file, options: .mappedIfSafe))
}

@MainActor
func runFoldPerformance(_ request: FoldPerformanceRequest) -> Never {
    let sampler = FootprintSampler()
    func write(_ report: [String: Any], passed: Bool) -> Never {
        writePerformanceReport(
            [
                "schemaVersion": 1,
                "mode": request.folds ? "fold" : "control",
                "samplePeriodMs": 25,
                "peakPhysBytes": sampler.stop().max() ?? 0,
            ].merging(report) { _, new in new },
            to: request.output, status: passed ? 0 : 1
        )
    }
    func fail(_ error: String, status: String = "error") -> Never {
        write(["status": status, "error": error], passed: false)
    }

    let resolutions = OSAllocatedUnfairLock(
        initialState: [(milliseconds: Double, candidates: Int, accepted: Int)]()
    )
    let loader = DocumentLoader(source: mappedBytes) { milliseconds, candidates, accepted in
        resolutions.withLock { $0.append((milliseconds, candidates, accepted)) }
    }
    let initial: ReaderDocument
    do {
        initial = try loader.load(file: request.fixture).document
    } catch {
        fail("fixture load failed: \(error)")
    }
    let stage = PerformanceStage()
    let reader = stage.reader
    var settings = ReaderSettings()
    settings.fontSize = 13
    settings.wrapLines = false
    settings.lineNumbers = true
    settings.theme = .siClassic
    reader.apply(settings: settings)
    reader.display(document: initial, fileURL: request.fixture)
    stage.fitViewport()
    stage.window.displayIfNeeded()

    let document: ReaderDocument
    switch selfTestSyntax(for: initial, loader: loader, timeout: 10) {
    case let .success(loaded): document = loaded
    case let .failure(error): fail("syntax load failed: \(error)")
    case nil: fail("syntax load timed out", status: "timeout")
    }
    reader.updateSyntax(document: document)
    stage.fitViewport()
    stage.layOut()
    pumpRunLoop()

    var report: [String: Any] = [:]
    let folds: (logical: Int, rendered: Int)
    if request.folds {
        let started = ContinuousClock.now
        guard let counts = reader.applyFoldPerformanceOverview() else {
            fail("overview projection failed")
        }
        folds = counts
        stage.fitViewport()
        stage.layOut()
        report["foldLatencyMs"] = milliseconds(since: started)
    } else {
        folds = reader.foldPerformanceCounts
    }
    pumpRunLoop()
    pumpRunLoop()
    guard waitUntil(timeout: 10, condition: { stage.firstLineIsLaidOut }) else {
        fail("the first line was not laid out", status: "timeout")
    }

    let samples = resolutions.withLock { $0 }
    guard samples.count == 1, let resolution = samples.first else {
        fail("expected exactly one resolution sample, got \(samples.count)")
    }
    let viewport = stage.scrollView.contentView.bounds.size
    let effective = reader.foldPerformanceEffectiveSettings
    let wrapLines = reader.view.textContainer?.widthTracksTextView == true
    let configurationIsExact = !wrapLines && stage.matchesConfiguration(viewport: viewport)
    report.merge([
        "fixtureSHA256": hex(document.contentID),
        "perfConfig": [
            "wrapLines": wrapLines,
            "resolvedFontName": stage.font?.fontName ?? "",
            "resolvedFontSizePt": stage.font?.pointSize ?? 0,
            "windowPt": [stage.host.bounds.width, stage.host.bounds.height],
            "viewportPt": [viewport.width, viewport.height],
            "lineNumbers": effective.lineNumbers,
            "theme": effective.theme.rawValue,
        ],
        "observed": [
            "candidateCount": resolution.candidates,
            "acceptedFoldCount": resolution.accepted,
            "logicalFoldCount": folds.logical,
            "renderedFoldCount": folds.rendered,
        ],
        "status": configurationIsExact ? "ok" : "error",
        "resolutionMs": resolution.milliseconds,
    ]) { _, new in new }
    if !configurationIsExact { report["error"] = "effective performance configuration mismatch" }
    withExtendedLifetime(stage) {}
    write(report, passed: configurationIsExact)
}

/// How late the main thread runs what it is asked to every 5 ms. The largest
/// lateness over the window approximates the longest contiguous stall.
@MainActor
private final class MainThreadStallProbe {
    private let state = OSAllocatedUnfairLock(initialState: (
        generation: UInt64(0), max: 0.0, ignoredPreWindowSamples: 0
    ))
    private let queue = DispatchQueue(label: "com.codeinsight.wrap-perf-stall")
    private let timer: any DispatchSourceTimer

    init() {
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        let state = state
        // Explicit @Sendable typing keeps this handler nonisolated: it runs on the
        // probe queue, only its main-queue continuation touches main state.
        let heartbeat: @Sendable () -> Void = {
            let sample = state.withLock {
                (generation: $0.generation, scheduled: ContinuousClock.now)
            }
            DispatchQueue.main.async {
                let lateness = milliseconds(since: sample.scheduled)
                state.withLock {
                    guard $0.generation == sample.generation else {
                        $0.ignoredPreWindowSamples += 1
                        return
                    }
                    $0.max = max($0.max, lateness)
                }
            }
        }
        timer.setEventHandler(handler: heartbeat)
        timer.resume()
    }

    // Stall samples during fixture load and initial setup would swamp the
    // per-scenario budget; the measurement window starts clean (§7.4.2).
    func restart() {
        state.withLock {
            $0.generation &+= 1
            $0.max = 0
            $0.ignoredPreWindowSamples = 0
        }
    }

    func stop() -> (longestStallMs: Double, ignoredPreWindowSamples: Int) {
        timer.cancel()
        queue.sync {}
        return state.withLock { ($0.max, $0.ignoredPreWindowSamples) }
    }
}

/// Soft-wrap performance mode (§7.4.1/§7.4.2). Unlike the fold runner, this
/// entry must not hard-code `wrapLines = false`: the requested wrap state is
/// a parameter, and the effective configuration (width tracking, scroller
/// visibility) is verified against the request instead of echoing it back.
@MainActor
func runWrapPerformance(_ request: WrapPerformanceRequest) -> Never {
    let sampler = FootprintSampler()
    let stallProbe = MainThreadStallProbe()
    func write(_ report: [String: Any], status: Int32) -> Never {
        writePerformanceReport(report, to: request.output, status: status)
    }
    func fail(_ error: String, status: String = "error") -> Never {
        write([
            "schemaVersion": 1,
            "codeSHA": request.codeSHA,
            "scenario": request.scenario.rawValue,
            "requestedWrap": request.wrapOn,
            "status": status,
            "error": error,
            "samplePeriodMs": 25,
            "peakPhysBytes": sampler.stop().max() ?? 0,
        ], status: 1)
    }
    func stopProbes() -> (peak: UInt64, longestStallMs: Double, ignoredPreWindowSamples: Int) {
        let stall = stallProbe.stop()
        return (sampler.stop().max() ?? 0, stall.longestStallMs, stall.ignoredPreWindowSamples)
    }

    var baseSettings = ReaderSettings()
    baseSettings.fontSize = 13
    baseSettings.lineNumbers = true
    baseSettings.theme = .siClassic
    if let name = request.fontPostScriptName {
        guard NSFont(name: name, size: 13) != nil else {
            write(["status": "blocked", "error": "Requested font unavailable: \(name)"], status: 2)
        }
        baseSettings.codeFont = .postScriptName(name)
    }
    baseSettings.codeLigatures = request.ligatureMode
    func settings(wrap: Bool) -> ReaderSettings {
        var settings = baseSettings
        settings.wrapLines = wrap
        return settings
    }

    let stage = PerformanceStage()
    let reader = stage.reader
    let scrollView = stage.scrollView
    // Overlay + autohide scrollers never consume content-view space, so the
    // clip geometry stays exactly 1200x760 across wrap toggles (legacy
    // scrollers appearing and disappearing would drift it by a knob width
    // and break the configuration check).
    scrollView.scrollerStyle = .overlay
    scrollView.autohidesScrollers = true
    reader.view.frame = scrollView.contentView.bounds

    // Offscreen windows never order front, so displayIfNeeded performs no
    // drawing. cacheDisplay runs the real draw callbacks (including the
    // reader's background pass) into a bitmap: that counter is the honest
    // "frame actually rendered" signal (§7.4.2).
    guard let drawBitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 1200 * 2,
        pixelsHigh: 760 * 2,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { fail("draw bitmap allocation failed") }

    if request.scenario == .readingSet {
        let fixtureBytes: [UInt8]
        do {
            fixtureBytes = try mappedBytes(of: request.fixture)
        } catch {
            fail("fixture read failed: \(error)")
        }
        measureReadingSet(fixtureBytes)
    }

    func measureFirstFrame(since start: ContinuousClock.Instant) -> Double? {
        let deadline = Date(timeIntervalSinceNow: 10)
        let baselineDraws = reader.backgroundDrawCount
        while Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.004))
            stage.layOut()
            // Render the VISIBLE region, exactly what a real first frame
            // paints; rendering the full document bounds would charge
            // off-screen layout to the first-frame metric.
            var drawRect = reader.view.visibleRect.intersection(reader.view.bounds)
            if drawRect.isEmpty { drawRect = reader.view.bounds }
            reader.view.cacheDisplay(in: drawRect, to: drawBitmap)
            if reader.backgroundDrawCount > baselineDraws,
               reader.view.textLayoutManager?.textViewportLayoutController.viewportRange != nil,
               stage.firstLineIsLaidOut
            {
                return milliseconds(since: start)
            }
        }
        return nil
    }

    // Settled = geometry stops moving for three consecutive 16ms pumps. This
    // is an observed quiet period, not a fixed sleep, and each geometry
    // adjustment during the window is counted (the pre-S1 stand-in for
    // restorePassCount diagnostics).
    func measureSettled() -> (ms: Double, adjustments: Int)? {
        let started = ContinuousClock.now
        let deadline = Date(timeIntervalSinceNow: 10)
        var last: [CGFloat]?
        var stablePumps = 0
        var adjustments = 0
        while Date() < deadline {
            // 5ms pumps keep the quiet-period floor small while still letting
            // main-queue follow-ups (deferred validation, TextKit height
            // corrections) land and register as signature changes.
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
            stage.layOut()
            let signature = [
                reader.view.frame.height,
                reader.view.enclosingScrollView?.contentView.bounds.minY ?? 0,
            ]
            if last == signature {
                stablePumps += 1
                if stablePumps >= 3 { return (milliseconds(since: started), adjustments) }
            } else {
                stablePumps = 0
                if last != nil { adjustments += 1 }
                last = signature
            }
        }
        return nil
    }

    let loader = DocumentLoader()
    let initial: ReaderDocument
    do {
        initial = try loader.load(file: request.fixture).document
    } catch {
        fail("fixture load failed: \(error)")
    }
    let document: ReaderDocument
    switch selfTestSyntax(for: initial, loader: loader, timeout: 30) {
    case let .success(loaded): document = loaded
    case let .failure(error): fail("syntax load failed: \(error)")
    case nil: fail("syntax load timed out", status: "timeout")
    }

    var samples: [[String: Any]] = []
    func addSample(_ cycle: Int, _ values: [String: Any]) {
        samples.append(values.merging([
            "cycle": cycle, "warmup": cycle < request.warmupCount,
        ]) { _, new in new })
    }
    func wrapState() -> (
        widthTracking: Bool, horizontalScroller: Bool, resizable: Bool, viewport: NSSize
    ) {
        (
            reader.view.textContainer?.widthTracksTextView == true,
            scrollView.hasHorizontalScroller,
            reader.view.isHorizontallyResizable,
            scrollView.contentView.bounds.size
        )
    }
    // Wrap-state bits captured while the requested configuration was actually
    // installed: the toggle scenario leaves the opposite state behind for the
    // next cycle, so reading end state would misreport the measured run.
    var measuredState = wrapState()
    func captureWrapState() {
        // The machine's legacy scroll-bar preference can be re-delivered
        // mid-run (long fixtures), resetting scrollers styled before it;
        // re-pin per cycle so the measured geometry stays overlay-stable.
        scrollView.scrollerStyle = .overlay
        measuredState = wrapState()
    }
    func startMeasuring() {
        // The machine's real scroll-bar preference (often legacy "Always")
        // is only delivered once the runloop runs during fixture/syntax
        // loading, and that notification resets scrollers that were styled
        // before it arrived. Re-pin the overlay style here so the clip
        // geometry is stable across the whole measurement window.
        scrollView.scrollerStyle = .overlay
        stage.window.displayIfNeeded()
        stage.fitViewport()
        stallProbe.restart()
    }
    /// Times `action` through its first rendered frame and until it settles.
    func time(
        _ action: () -> Void
    ) -> (firstFrame: Double, settled: Double, adjustments: Int, total: Double) {
        let started = ContinuousClock.now
        action()
        guard let firstFrame = measureFirstFrame(since: started), let settled = measureSettled()
        else { fail("layout or draw did not settle within the 10s budget", status: "timeout") }
        return (firstFrame, settled.ms, settled.adjustments, milliseconds(since: started))
    }

    let cycles = 0 ..< request.warmupCount + request.sampleCount
    switch request.scenario {
    case .initial:
        reader.apply(settings: settings(wrap: request.wrapOn))
        startMeasuring()
        for cycle in cycles {
            // The timed action is the full re-display: projection build,
            // storage install, layout, and first render.
            let frame = time { reader.display(document: document, fileURL: request.fixture) }
            captureWrapState()
            addSample(cycle, [
                "firstFrameMs": frame.firstFrame,
                "settledMs": frame.settled,
                "settleAdjustments": frame.adjustments,
            ])
        }
    case .toggle:
        reader.apply(settings: settings(wrap: !request.wrapOn))
        reader.display(document: document, fileURL: request.fixture)
        startMeasuring()
        _ = time {}
        for cycle in cycles {
            // Timed half: the settings apply that flips to the requested
            // wrap state, through the first rendered frame.
            let frame = time { reader.apply(settings: settings(wrap: request.wrapOn)) }
            captureWrapState()
            addSample(cycle, [
                "toggleFirstFrameMs": frame.firstFrame,
                "toggleSettledMs": frame.total,
                "settleQuietPeriodMs": frame.settled,
                "settleAdjustments": frame.adjustments,
            ])
            // Untimed half: return to the opposite state for the next cycle.
            _ = time { reader.apply(settings: settings(wrap: !request.wrapOn)) }
        }
    case .resize:
        reader.apply(settings: settings(wrap: request.wrapOn))
        reader.display(document: document, fileURL: request.fixture)
        startMeasuring()
        _ = time {}
        let baseWidth = scrollView.frame.width
        for cycle in cycles {
            let steps = [baseWidth - 340, baseWidth].map { width -> [String: Any] in
                let frame = time {
                    scrollView.setFrameSize(NSSize(width: width, height: scrollView.frame.height))
                    scrollView.tile()
                }
                return [
                    "widthPt": width,
                    "stepMs": frame.total,
                    "firstFrameMs": frame.firstFrame,
                    "settledMs": frame.settled,
                    "settleAdjustments": frame.adjustments,
                ]
            }
            addSample(cycle, ["steps": steps, "rawResizeRequests": steps.count])
            captureWrapState()
        }
    case .readingSet:
        break
    }

    let probes = stopProbes()
    let measured = samples.filter { $0["warmup"] as? Bool == false }
    var summary: [String: Any] = [:]
    for key in ["firstFrameMs", "settledMs", "toggleFirstFrameMs", "toggleSettledMs"] {
        summary[key] = percentiles(measured.compactMap { $0[key] as? Double })
    }
    summary["resizeStepMs"] = percentiles(measured.flatMap {
        ($0["steps"] as? [[String: Any]] ?? []).compactMap { $0["stepMs"] as? Double }
    })
    let lineStarts = document.lineTable.lineStarts
    let effective = reader.foldPerformanceEffectiveSettings
    func name(_ style: NSScroller.Style) -> String { style == .legacy ? "legacy" : "overlay" }
    // Independent configuration validation for wrap scenarios (§7.4.1): the
    // observed layout must match the request, not echo it.
    let configurationIsExact = measuredState.widthTracking == request.wrapOn
        && measuredState.horizontalScroller == !request.wrapOn
        && measuredState.resizable == !request.wrapOn
        && stage.matchesConfiguration(viewport: measuredState.viewport)
    var report: [String: Any] = [
        "schemaVersion": 2,
        "codeSHA": request.codeSHA,
        "fixtureSHA256": hex(document.contentID),
        "scenario": request.scenario.rawValue,
        "requestedWrap": request.wrapOn,
        "samplePeriodMs": 25,
        "warmupCount": request.warmupCount,
        "sampleCount": measured.count,
        "perfConfig": [
            "wrapLines": measuredState.widthTracking,
            "widthTracksTextView": measuredState.widthTracking,
            "horizontalScroller": measuredState.horizontalScroller,
            "ligatureMode": request.ligatureMode.rawValue,
            "requestedFont": request.fontPostScriptName ?? "systemMonospaced",
            "resolvedFontName": stage.font?.fontName ?? "",
            "resolvedFontSizePt": stage.font?.pointSize ?? 0,
            "windowPt": [stage.host.bounds.width, stage.host.bounds.height],
            "viewportPt": [measuredState.viewport.width, measuredState.viewport.height],
            "lineNumbers": effective.lineNumbers,
            "theme": "SI Classic",
            "gutterThicknessPt": reader.rulerThickness,
            "renderedFoldCount": reader.foldPerformanceCounts.rendered,
            "scrollerStyle": name(NSScroller.preferredScrollerStyle),
            "scrollViewScrollerStyle": name(scrollView.scrollerStyle),
            "scrollViewAutohidesScrollers": scrollView.autohidesScrollers,
            "backingScale": stage.window.backingScaleFactor,
            "lineHeightPt": reader.view.textLayoutManager?
                .textLayoutFragment(for: .zero)?.layoutFragmentFrame.height ?? 0,
            "logicalLineCount": lineStarts.count,
            "maxLineUTF8Bytes": zip(lineStarts, lineStarts.dropFirst()).map { $1 - $0 }.max() ?? 0,
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "machineModel": sysctlString("hw.model") ?? "",
        ],
        "observed": [
            "reflowCount": reader.projectionInstallCount,
            "drawPassCount": reader.backgroundDrawCount,
            "paragraphUpdateCount": reader.paragraphUpdateCount,
            "restorePassCount": reader.viewportRestorePassCount,
            "viewportRestoreLimited": reader.lastViewportRestoreWasLimited,
            "anchorErrorPt": orNull(reader.lastViewportAnchorErrorPt),
            "mergedResizeRequests": reader.mergedWidthReflowCount,
            "rawResizeRequests": samples.reduce(0) {
                $0 + ($1["rawResizeRequests"] as? Int ?? 0)
            } + reader.widthReflowNotificationCount,
            "longestMainThreadStallMs": probes.longestStallMs,
            "ignoredPreWindowSamples": probes.ignoredPreWindowSamples,
        ],
        "samples": samples,
        "summary": summary,
        "status": configurationIsExact ? "ok" : "error",
        "peakPhysBytes": probes.peak,
    ]
    if !configurationIsExact {
        report["error"] = "effective wrap configuration does not match request"
    }
    withExtendedLifetime((stage, drawBitmap)) {}
    write(report, status: configurationIsExact ? 0 : 1)

    func measureReadingSet(_ fixtureBytes: [UInt8]) -> Never {
        // F5 is a bundle of frozen excerpts, not a source file. Preserve the
        // omission marker literally, as the production excerpt model does.
        let chunks = String(decoding: fixtureBytes, as: UTF8.self)
            .components(separatedBy: "### card ").dropFirst()
        let capturedAt = Date(timeIntervalSince1970: 0)
        let excerpts = chunks.enumerated().compactMap { index, chunk -> ReadingSetExcerpt? in
            guard let newline = chunk.firstIndex(of: "\n") else { return nil }
            let source = String(chunk[chunk.index(after: newline)...])
            let bytes = Array(source.utf8)
            let symbol = "F5 card \(index)"
            let inspector = ReadingSetExcerpt.FrozenInspectorDisplay(
                nodeTitle: symbol, badge: .verified, why: "F5 fixture",
                sourceBody: "Frozen source", verificationTitle: "VERIFICATION",
                verificationBody: "Fixture", correctionBody: "",
                availabilityBody: "Captured", environmentBody: "Performance fixture",
                auditRows: [], accessibilityValue: symbol, capturedAt: capturedAt,
                formerCandidateAvailable: false
            )
            return ReadingSetExcerpt(
                role: "DEFINITION", symbol: symbol, path: "f5.rs", line: 1,
                column: 1, firstLine: 1,
                byteRange: ByteRange(lowerBound: 0, upperBound: UInt32(bytes.count)),
                sourceText: source, contentID: .sha256(of: bytes), revision: nil,
                capturedAt: capturedAt, sourceKind: .worktreeCaptured,
                inspector: inspector, caveat: nil
            )
        }
        guard excerpts.count == 31, excerpts.last?.sourceText.contains("\n…\n") == true else {
            fail("F5 requires 30 cards and one omission card")
        }
        stage.scrollView.removeFromSuperview()
        let host = stage.host
        let readingSet = ReadingSetView(frame: NSRect(x: 100, y: 60, width: 1200, height: 760))
        readingSet.translatesAutoresizingMaskIntoConstraints = true
        host.addSubview(readingSet)
        func applyWrap(_ enabled: Bool) { readingSet.apply(settings: settings(wrap: enabled)) }
        applyWrap(!request.wrapOn)
        readingSet.display(title: "F5", excerpts: excerpts)
        let codeViews = readingSet.selfTestCodeViews
        func geometryValid(wrap: Bool) -> Bool {
            guard codeViews.count == 31, !readingSet.selfTestLayoutPending else { return false }
            let validText = codeViews.allSatisfy { view in
                guard view.textLayoutManager != nil, let container = view.textContainer else { return false }
                return container.widthTracksTextView == wrap
                    && view.isHorizontallyResizable == !wrap
                    && view.string.utf16.count > 0
            }
            return validText
                && readingSet.selfTestCodeScrollViews.allSatisfy { $0.hasHorizontalScroller == !wrap }
                && readingSet.selfTestLayoutState.allSatisfy {
                    $0.heightConstraints == 1 && $0.contentBottom > 0
                        && $0.contentBottom <= $0.documentHeight + 0.5
                }
        }
        // cacheDisplay invokes the real AppKit drawing callbacks offscreen.
        // Stability includes every card, outer scroll position, and measurement
        // count; elapsed time always starts BEFORE the settings action.
        func settle(since started: ContinuousClock.Instant, wrap: Bool) -> (first: Double, settled: Double)? {
            let deadline = Date(timeIntervalSinceNow: 10)
            let baselineDraws = readingSet.selfTestDrawCount
            var firstFrame: Double?
            var previous: [CGFloat] = []
            var stable = 0
            while Date() < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
                host.layoutSubtreeIfNeeded()
                readingSet.cacheDisplay(in: readingSet.bounds, to: drawBitmap)
                guard readingSet.selfTestDrawCount > baselineDraws, geometryValid(wrap: wrap) else { stable = 0; continue }
                if firstFrame == nil { firstFrame = milliseconds(since: started) }
                let signature = readingSet.selfTestCardFrames.flatMap {
                    [$0.minY, $0.width, $0.height]
                } + [CGFloat(readingSet.scrollOffset), CGFloat(readingSet.selfTestMeasurementCount)]
                stable = signature == previous ? stable + 1 : 0
                previous = signature
                if stable >= 3, let firstFrame {
                    return (firstFrame, milliseconds(since: started))
                }
            }
            return nil
        }
        var samples: [[String: Any]] = []
        var failure: String?
        var lastAnchorError: CGFloat = 0
        if settle(since: .now, wrap: !request.wrapOn) == nil {
            failure = "initial Reading Set layout timed out"
        }
        // Anchor a middle card, so the test exercises outer restoration rather
        // than trivially preserving zero. Keep a nonempty selection in every card.
        let anchorIndex = 12
        let anchorOffset: CGFloat = 8
        if failure == nil {
            readingSet.restoreScrollOffset(Double(readingSet.selfTestCardFrames[anchorIndex].minY + anchorOffset))
            for view in codeViews { view.setSelectedRange(NSRange(location: 3, length: 8)) }
            _ = settle(since: .now, wrap: !request.wrapOn)
            stallProbe.restart()
            for cycle in 0..<(request.warmupCount + request.sampleCount) {
                let countBefore = readingSet.selfTestMeasurementCount
                let started = ContinuousClock.now
                applyWrap(request.wrapOn)
                guard let timing = settle(since: started, wrap: request.wrapOn) else {
                    failure = "Reading Set toggle layout or drawing timed out"; break
                }
                let frames = readingSet.selfTestCardFrames
                lastAnchorError = abs(CGFloat(readingSet.scrollOffset) - frames[anchorIndex].minY - anchorOffset)
                let selectionOK = codeViews.allSatisfy { $0.selectedRange() == NSRange(location: 3, length: 8) }
                let measureCount = readingSet.selfTestMeasurementCount - countBefore
                let heightOK = zip(frames, frames.dropFirst()).allSatisfy { $1.minY >= $0.maxY }
                samples.append([
                    "cycle": cycle, "warmup": cycle < request.warmupCount,
                    "toggleFirstFrameMs": timing.first, "toggleSettledMs": timing.settled,
                    "cardMeasureCount": measureCount, "anchorErrorPt": lastAnchorError,
                    "selectionPreserved": selectionOK, "cardHeightsValid": heightOK,
                    "effectiveWrap": codeViews.allSatisfy { $0.textContainer?.widthTracksTextView == true },
                    "textContainerWidthsPt": codeViews.map { $0.textContainer?.size.width ?? 0 },
                ])
                if !selectionOK || !heightOK || lastAnchorError > 1 || measureCount != 31 {
                    failure = "selection, anchor, card height or single-measure invariant failed"; break
                }
                applyWrap(!request.wrapOn)
                guard settle(since: .now, wrap: !request.wrapOn) != nil else {
                    failure = "Reading Set return toggle timed out"; break
                }
            }
        }
        let probes = stopProbes()
        let measured = samples.filter { $0["warmup"] as? Bool == false }
        func summary(_ key: String) -> [String: Double] {
            percentiles(measured.compactMap { $0[key] as? Double }) ?? [:]
        }
        let font = codeViews.first?.font
        var object: [String: Any] = [
            "schemaVersion": 2, "codeSHA": request.codeSHA,
            "fixtureSHA256": hex(ContentID.sha256(of: fixtureBytes)),
            "scenario": request.scenario.rawValue, "requestedWrap": request.wrapOn,
            "status": failure == nil ? "ok" : "error", "samplePeriodMs": 25,
            "warmupCount": request.warmupCount, "sampleCount": measured.count,
            "peakPhysBytes": probes.peak, "samples": samples,
            "summary": ["toggleFirstFrameMs": summary("toggleFirstFrameMs"), "toggleSettledMs": summary("toggleSettledMs")],
            "perfConfig": ["cardCount": readingSet.selfTestCardCount,
                           "ligatureMode": request.ligatureMode.rawValue,
                           "measuredWrapLines": samples.last?["effectiveWrap"] ?? NSNull(),
                           "cardScrollerStyles": readingSet.selfTestCodeScrollViews.map { $0.scrollerStyle == .legacy ? "legacy" : "overlay" },
                           "textContainerWidthsPt": samples.last?["textContainerWidthsPt"] ?? [],
                           "lineHeightMultiple": baseSettings.lineHeightMultiple,
                           "resolvedFontName": font?.fontName ?? "", "resolvedFontSizePt": font?.pointSize ?? 0,
                           "windowPt": [host.bounds.width, host.bounds.height],
                           "viewportPt": [readingSet.bounds.width, readingSet.bounds.height],
                           "backingScale": stage.window.backingScaleFactor, "lineNumbers": true,
                           "theme": "SI Classic", "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
                           "machineModel": sysctlString("hw.model") ?? ""],
            "observed": ["cardMeasureCount": readingSet.selfTestMeasurementCount,
                         "drawPassCount": readingSet.selfTestDrawCount,
                         "anchorErrorPt": lastAnchorError, "longestMainThreadStallMs": probes.longestStallMs,
                         "ignoredPreWindowSamples": probes.ignoredPreWindowSamples],
        ]
        if let failure { object["error"] = failure }
        write(object, status: failure == nil ? 0 : 1)
    }
}

private func sysctlString(_ name: String) -> String? {
    var length = 0
    guard sysctlbyname(name, nil, &length, nil, 0) == 0, length > 0
    else { return nil }
    var buffer = [CChar](repeating: 0, count: length)
    guard sysctlbyname(name, &buffer, &length, nil, 0) == 0
    else { return nil }
    return String(cString: buffer)
}
