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
    func runReaderTextSelfTest(_ channel: String, checks: [String: Bool]) -> Never {
        let passed = !checks.isEmpty && !checks.values.contains(false)
        Self.writeJSON((checks as [String: Any]).merging([
            "channel": channel, "passed": passed,
        ]) { _, new in new })
        Self.exitSelfTest(channel: channel, status: passed ? 0 : 1)
    }

    func runTabsSelfTest() -> Never {
        let check = SelfTestChecks()
        let root: URL
        do {
            root = try makeTabsSelfTestRepository()
        } catch {
            Self.summarizeSelfTest("tabs", check, ["geometry": [String: Double]()], error: error.localizedDescription)
        }
        func finish(error: String? = nil) -> Never {
            try? FileManager.default.removeItem(at: root)
            Self.summarizeSelfTest(
                "tabs", check,
                ["geometry": windowController.map(tabGeometryJSON) ?? [:]],
                error: error
            )
        }

        // Exclude the titled-window WindowServer cache from the tab footprint measurement.
        launch(offscreen: true, measuresIdleFootprint: true)
        guard let controller = windowController else { finish(error: "window unavailable") }
        let reader = controller.readerController
        controller.selfTestUseLargeWindow()
        pumpRunLoop()
        guard controller.selfTestOpenProject(root),
              waitUntil(timeout: 30, condition: { !model.commitPicker.isLoading }),
              model.commitPicker.errorMessage == nil,
              model.commitPicker.commits.indices.contains(1)
        else { finish(error: "project or HEAD~1 unavailable") }

        let fileA = root.appendingPathComponent("src/a.rs").standardizedFileURL
        let fileB = root.appendingPathComponent("src/b.rs").standardizedFileURL
        let previousTab = selfTestMenuItem("Go ▸ Previous Tab")
        let nextTab = selfTestMenuItem("Go ▸ Next Tab")
        let closeTab = selfTestMenuItem("File ▸ Close Tab")
        func has(
            _ item: NSMenuItem?, _ key: String, _ modifiers: NSEvent.ModifierFlags, _ action: Selector
        ) -> Bool {
            item?.selfTestHas(key, modifiers, action) == true && item?.target === self
        }
        check(
            "sidebarHasOpenInNewTab",
            controller.sidebarController.fileOutlineView.menu?.items.contains {
                $0.action == #selector(SidebarViewController.openFileInNewTab(_:))
            } == true
        )
        check("commandShiftReturnOpensNewTab", has(
            selfTestMenuItem("File ▸ Open in New Tab"),
            "\r", [.command, .shift], #selector(openSelectedFileInNewTab(_:))
        ))
        check("commandWClosesTab", has(closeTab, "w", .command, #selector(closeActiveTab(_:))))
        check(
            "commandShiftBracketSwitchesTabs",
            has(previousTab, "[", [.command, .shift], #selector(selectPreviousTab(_:)))
                && has(nextTab, "]", [.command, .shift], #selector(selectNextTab(_:)))
        )

        guard let bytesA = try? [UInt8](Data(contentsOf: fileA)),
              let bytesB = try? [UInt8](Data(contentsOf: fileB)),
              let anchor = selfTestOffset(of: "let anchor_180", in: fileA)
        else { finish(error: "could not open tab fixture A") }
        func shows(_ file: URL, _ bytes: [UInt8]) -> Bool {
            controller.selfTestShows(file) && reader.displayedBytes == bytes
        }
        func checkGeometry(_ prefix: String) {
            let geometry = reader.selfTestTabGeometry
            let strip = geometry.stripFrame
            func near(_ first: CGFloat, _ second: CGFloat) -> Bool { abs(first - second) <= 1 }
            check(
                "\(prefix)StripVisible",
                !geometry.stripHidden && !geometry.stripHiddenOrHasHiddenAncestor
                    && strip.width > 0 && strip.height > 0
            )
            check(
                "\(prefix)StripInsideWindowContent",
                controller.selfTestContentFrame.insetBy(dx: -1, dy: -1).contains(strip)
            )
            check(
                "\(prefix)StripInsideHeader",
                geometry.headerFrame.insetBy(dx: -1, dy: -1).contains(strip)
            )
            check("\(prefix)StripSharesReadingHeightRow", near(strip.midY, geometry.controlFrame.midY))
            check(
                "\(prefix)StripStopsBeforeReadingHeight",
                strip.maxX <= geometry.controlFrame.minX - 9
            )
            check(
                "\(prefix)ReadingHeightRightAligned",
                near(geometry.controlFrame.maxX, geometry.headerFrame.maxX - 13)
            )
            check(
                "\(prefix)ReaderFillsContainerHeight",
                near(geometry.readerFrame.minY, reader.view.frameInWindow.minY)
            )
            check(
                "\(prefix)ReaderFillsContainerWidth",
                near(geometry.readerFrame.width, reader.view.frameInWindow.width)
            )
        }
        func report(_ step: String, _ extra: [String: Any]) {
            Self.writeJSON([
                "step": step,
                "tabs": controller.selfTestTabCount,
                "active": controller.selfTestActiveTabIndex ?? -1,
            ].merging(extra) { _, new in new })
        }

        guard controller.selfTestOpen(fileA), waitUntil(condition: { shows(fileA, bytesA) }) else {
            finish(error: "could not open tab fixture A")
        }
        controller.setReadingPositionForSelfTest(
            scrollByteOffset: anchor, selectionByteOffset: anchor + 4
        )
        pumpRunLoop()
        guard let recordedScroll = reader.currentReadingPosition()?.byteOffset else {
            finish(error: "could not record A reading position")
        }
        checkGeometry("oneTab")
        check(
            "oneTabOpened",
            controller.selfTestTabCount == 1 && controller.selfTestActiveTabIndex == 0
                && reader.displayedBytes == bytesA
        )
        report("openA", [
            "stripHidden": reader.selfTestTabGeometry.stripHidden,
            "recordedScroll": recordedScroll,
        ])

        controller.openFileInNewTabForSelfTest(fileB)
        guard waitUntil(condition: { shows(fileB, bytesB) }) else {
            finish(error: "could not open tab fixture B")
        }
        pumpRunLoop()
        checkGeometry("twoTabs")
        check(
            "openedBInNewTab",
            controller.selfTestTabCount == 2 && controller.selfTestActiveTabIndex == 1
                && controller.selfTestActiveTabFile?.standardizedFileURL == fileB
                && reader.displayedBytes == bytesB
        )
        let footprintMB = physicalFootprintMB()
        report("openB", [
            "bytesEqual": reader.displayedBytes == bytesB,
            "footprintMB": footprintMB,
            "footprintUnderBudget": footprintMB >= 0 && footprintMB < SelfTestBudgets.idleFootprintMB,
            "geometry": tabGeometryJSON(controller),
        ])

        let restoredA = previousTab?.selfTestSend() == true && waitUntil { shows(fileA, bytesA) }
        check("switchedBackToA", restoredA)
        check("aBytesRestored", restoredA)
        pumpRunLoop()
        let restoredScroll = reader.currentReadingPosition()?.byteOffset
        Self.writeJSON([
            "step": "switchA",
            "bytesEqual": reader.displayedBytes == bytesA,
            "recordedScroll": recordedScroll,
            "restoredScroll": restoredScroll.map(Int.init) ?? -1,
            "scrollRestored": check("scrollRestored", restoredScroll.map {
                abs(Int64($0) - Int64(recordedScroll)) <= 4
            } == true),
            "selectionRestored": check(
                "selectionAnchorRestored",
                controller.selfTestActiveTabSelectionByteOffset == anchor + 4
            ),
        ])

        func showsOnlyA() -> Bool { controller.selfTestTabCount == 1 && shows(fileA, bytesA) }
        let selectedB = nextTab?.selfTestSend() == true && waitUntil { shows(fileB, bytesB) }
        let closedB = closeTab?.selfTestSend() == true && waitUntil(condition: showsOnlyA)
        pumpRunLoop()
        check(
            "closedBWhileReaderStayedOnA",
            selectedB && closedB && showsOnlyA() && controller.selfTestActiveTabIndex == 0
        )
        checkGeometry("oneTabAfterClose")
        report("closeB", [
            "readerStillA": controller.selfTestShows(fileA),
            "stripHidden": reader.selfTestTabGeometry.stripHidden,
            "geometry": tabGeometryJSON(controller),
        ])

        controller.openFileInNewTabForSelfTest(fileB)
        controller.selectPreviousTab()
        let previousRevision = model.commitPicker.commits[1].fullSHA
        guard controller.selectCommit(previousRevision), waitUntil(timeout: 30, condition: {
            model.currentRevision == previousRevision && model.snapshotPhase == .fullReady
        }) else { finish(error: "snapshot switch did not complete") }
        controller.selectNextTab()
        let honestPlaceholder = check("missingSnapshotFileShowsHonestPlaceholder", waitUntil {
            controller.selfTestShows(fileB)
                && reader.displayedBytes == nil
                && reader.selfTestPlaceholderVisible
                && reader.selfTestPlaceholderText == "Could not open b.rs"
        })
        Self.writeJSON([
            "step": "missingSnapshotFile",
            "revision": previousRevision,
            "file": controller.displayedReaderFile?.path ?? "",
            "placeholder": reader.selfTestPlaceholderText ?? "",
            "bytesAreNil": reader.displayedBytes == nil,
            "honestPlaceholder": honestPlaceholder,
        ])
        finish()
    }

    private func tabGeometryJSON(_ controller: MainWindowController) -> [String: Double] {
        let geometry = controller.readerController.selfTestTabGeometry
        let content = controller.selfTestContentFrame
        return [
            "stripMinY": geometry.stripFrame.minY,
            "stripMaxY": geometry.stripFrame.maxY,
            "stripWidth": geometry.stripFrame.width,
            "stripHeight": geometry.stripFrame.height,
            "headerMinY": geometry.headerFrame.minY,
            "headerMaxY": geometry.headerFrame.maxY,
            "controlMinX": geometry.controlFrame.minX,
            "controlMaxX": geometry.controlFrame.maxX,
            "scopeHeight": geometry.scopeHidden ? 0 : geometry.scopeFrame.height,
            "readerMinY": geometry.readerFrame.minY,
            "readerMaxY": geometry.readerFrame.maxY,
            "readerWidth": geometry.readerFrame.width,
            "readerHeight": geometry.readerFrame.height,
            "containerWidth": geometry.readerFrame.width,
            "containerHeight": geometry.readerFrame.height,
            "contentWidth": content.width,
            "contentHeight": content.height,
        ]
    }

    func runSearchSelfTest() -> Never {
        let root = selfTestTemporaryURL("CodeInsightSearchSelfTest")
        func finish(error: String? = nil) -> Never {
            try? FileManager.default.removeItem(at: root)
            let state = windowController?.searchPanel?.selfTestOutlineState
            let checks = [
                "matchRowsCappedAt2000": state?.matchRows == 2_000,
                "statusContainsTrueTotal": state?.status.contains(
                    localizedFormat("panel.search.matches", Int64(2_001))
                ) == true,
                "truncationRowExists": state?.truncationRows == 1,
                "truncationRowVisible": state?.truncationVisible == true,
            ]
            Self.writeJSON([
                "checks": checks,
                "error": orNull(error),
                "groupRows": orNull(state?.groupRows),
                "matchRows": orNull(state?.matchRows),
                "searching": orNull(state?.searching),
                "selfTest": "search",
                "status": orNull(state?.status),
                "totalRows": orNull(state?.totalRows),
                "truncationRows": orNull(state?.truncationRows),
                "truncationDiagnostic": orNull(state?.truncationDiagnostic),
            ])
            Self.exitSelfTest(
                channel: "search",
                status: error == nil && !checks.values.contains(false) ? 0 : 1
            )
        }
        do {
            try writeSearchSelfTestFixture(to: root)
        } catch {
            finish(error: error.localizedDescription)
        }
        launch(offscreen: true)
        guard let controller = windowController else { finish(error: "window unavailable") }
        controller.selfTestUseLargeWindow()
        pumpRunLoop()
        guard controller.selfTestOpenProject(root) else { finish(error: "fixture indexing failed") }
        controller.showProjectSearch()
        controller.searchPanel?.selfTestSetQuery("zzqqmarker")
        guard waitUntil(timeout: 30, condition: {
            guard let state = controller.searchPanel?.selfTestOutlineState else { return false }
            return !state.searching
                && state.status.contains(localizedFormat("panel.search.matches", Int64(2_001)))
        }) else { finish(error: "search did not finish") }
        controller.searchPanel?.selfTestRevealTruncationRow()
        pumpRunLoop()
        finish()
    }

    func runReadingSelfTest() -> Never {
        let check = SelfTestChecks()
        var metrics: [String: Double] = [:]
        let root = selfTestTemporaryURL("CodeInsightReadingFixture")
        func finish(error: String? = nil) -> Never {
            try? FileManager.default.removeItem(at: root)
            Self.summarizeSelfTest("reading", check, ["metrics": metrics], error: error)
        }
        do {
            try writeReadingSelfTestFixture(to: root)
        } catch {
            finish(error: error.localizedDescription)
        }
        launch(offscreen: true, measuresIdleFootprint: true)
        guard let controller = windowController else { finish(error: "window unavailable") }
        let reader = controller.readerController
        let textView = reader.textView
        // The design's 100 MB budget is for an idle app, before a project
        // or the enlarged reading viewport is loaded. Report loaded memory
        // separately instead of comparing it with the idle budget.
        let idleFootprintMB = physicalFootprintMB()
        controller.selfTestUseLargeWindow()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        controller.window?.displayIfNeeded()
        guard controller.selfTestOpenProject(root, timeout: 10) else {
            finish(error: "fixture project unavailable")
        }

        /// How long `file` took to show, or nil when it did not.
        func open(_ file: URL, timeout: TimeInterval = 5) -> Double? {
            guard let bytes = try? [UInt8](Data(contentsOf: file)) else { return nil }
            let openedAt = ContinuousClock.now
            controller.openFileForSelfTest(file)
            guard waitUntil(timeout: timeout, condition: { reader.displayedBytes == bytes }) else {
                return nil
            }
            pumpRunLoop()
            return milliseconds(since: openedAt)
        }
        func identifiersAreReady(timeout: TimeInterval) -> Bool {
            waitUntil(timeout: timeout) { textView.identifierPreparationState == .ready }
        }
        let regular = root.appendingPathComponent("regular.rs")
        guard let alpha = selfTestOffset(of: "alpha", in: regular),
              let beta = selfTestOffset(of: "beta", in: regular)
        else { finish(error: "regular fixture unavailable") }
        guard open(regular) != nil else { finish(error: "regular reader did not open") }
        let withRuler = reader.selfTestReadingGeometry
        guard identifiersAreReady(timeout: 10) else {
            finish(error: "regular identifier preparation did not finish")
        }
        let alphaCount = reader.textView.activate(atByteOffset: alpha)
        check("alphaOccurrenceCountMatches", alphaCount == 3)
        let betaCount = reader.textView.activate(atByteOffset: beta)
        check("switchingToBetaReplacesOccurrences", betaCount == 2)
        let currentLine = textView.currentLineNumber
        check(
            "currentLineIsExclusive",
            currentLine == 2 && reader.selfTestVisibleCurrentLineNumbers == [2]
        )
        let visibleLineNumbers = reader.selfTestVisibleLineNumbers
        check(
            "visibleLineNumbersMatchFixture",
            visibleLineNumbers.contains(1) && visibleLineNumbers.allSatisfy { (1...3).contains($0) }
        )
        let regularFootprintMB = physicalFootprintMB()
        let blankCount = textView.activate(atByteOffset: 2)
        check("blankClickClearsOccurrences", blankCount == 0 && textView.occurrenceCount == 0)

        var withoutLineNumbers = readerSettings
        withoutLineNumbers.lineNumbers = false
        controller.applyReaderSettings(withoutLineNumbers)
        pumpRunLoop()
        let withoutRuler = reader.selfTestReadingGeometry
        func near(_ first: CGFloat, _ second: CGFloat) -> Bool { abs(first - second) <= 1 }
        func isReadable(_ gap: CGFloat?) -> Bool { gap.map { (8...12).contains($0) } ?? false }
        let rulerInClip = withRuler.clipFrame.intersection(withRuler.rulerFrame)
        let rulerWidth = rulerInClip.isNull ? 0 : rulerInClip.width
        let availableWidth = withRuler.clipFrame.width - rulerWidth
        check("rulerExistsByDefault", withRuler.hasRuler && withRuler.rulerThickness > 0)
        check(
            "rulerInsideWindowContent",
            controller.selfTestContentFrame.insetBy(dx: -1, dy: -1).contains(withRuler.rulerFrame)
        )
        check("readerWidthEqualsContainerMinusRuler", near(withRuler.contentFrame.width, availableWidth))
        check("firstGlyphGapIsReadableWithRuler", isReadable(withRuler.firstGlyphGap))
        check("firstGlyphGapIsReadableWithoutRuler", isReadable(withoutRuler.firstGlyphGap))
        check(
            "disabledRulerRestoresFullWidth",
            !withoutRuler.hasRuler && withoutRuler.rulerThickness == 0
                && near(withoutRuler.contentFrame.width, withoutRuler.clipFrame.width)
        )
        check(
            "disabledRulerExpandsReaderByRulerWidth",
            near(withoutRuler.clipFrame.width, withRuler.clipFrame.width)
                && near(withoutRuler.contentFrame.width - withRuler.contentFrame.width, rulerWidth)
        )
        checkReaderSettings(functionOffset: alpha, check)
        Self.writeJSON([
            "step": "regular",
            "alphaOccurrences": alphaCount,
            "betaOccurrences": betaCount,
            "currentLine": currentLine ?? -1,
            "visibleLineNumbers": visibleLineNumbers,
            "footprintMB": regularFootprintMB,
            "idleFootprintMB": idleFootprintMB,
            "idleFootprintUnderBudget":
                idleFootprintMB >= 0 && idleFootprintMB < SelfTestBudgets.idleFootprintMB,
            "rulerWidth": withRuler.rulerFrame.width,
            "rulerMinX": withRuler.rulerFrame.minX,
            "rulerMaxX": withRuler.rulerFrame.maxX,
            "readerWidth": withRuler.contentFrame.width,
            "readerMinX": withRuler.contentFrame.minX,
            "readerMaxX": withRuler.contentFrame.maxX,
            "firstGlyphGapWithRuler": withRuler.firstGlyphGap ?? -1,
            "firstGlyphGapWithoutRuler": withoutRuler.firstGlyphGap ?? -1,
            "readerWidthWithoutRuler": withoutRuler.contentFrame.width,
            "containerWidth": withRuler.scrollFrame.width,
            "containerMinX": withRuler.scrollFrame.minX,
            "containerMaxX": withRuler.scrollFrame.maxX,
            "availableContentWidth": availableWidth,
            "availableContentMinX": withRuler.contentFrame.minX,
            "availableContentMaxX": withRuler.clipFrame.maxX,
        ])
        metrics["idleFootprintMB"] = idleFootprintMB
        metrics["regularFootprintMB"] = regularFootprintMB

        let referenceFixture = root.appendingPathComponent("target/m6_reference_density.rs")
        let referenceCopy = root.appendingPathComponent("m6_reference_density.rs")
        do {
            try FileManager.default.copyItem(at: referenceFixture, to: referenceCopy)
        } catch {
            finish(error: "M6 reference scale copy failed: \(error)")
        }
        // Opening the same project now focuses its existing reading session.
        // The fixture added above needs an explicit index refresh instead.
        let generation = model.generation
        controller.refreshProjectIndex(nil)
        guard waitUntil(timeout: 30, condition: {
            !model.isRefreshingIndex && model.generation > generation
                && model.fileTree != nil && model.snapshotPhase == .fullReady
        }) else { finish(error: "reference fixture project unavailable") }
        guard open(regular) != nil else { finish(error: "reference reader did not reopen") }
        let referenceScale = checkReferenceScale(controller, regular: regular, check) {
            finish(error: $0)
        }
        metrics.merge(referenceScale) { _, new in new }

        controller.applyReaderSettings(readerSettings)
        let huge = root.appendingPathComponent("target/huge.rs")
        guard let needle = selfTestOffset(of: "needle", in: huge) else {
            finish(error: "huge fixture unavailable")
        }
        guard let hugeFirstVisibleMS = open(huge, timeout: 10) else {
            finish(error: "huge reader did not open")
        }
        let rendering = textView.renderingCoordinator
        let hugeBaselineFootprintMB = physicalFootprintMB()
        guard identifiersAreReady(timeout: 30) else {
            finish(error: "huge identifier preparation did not finish")
        }
        let hugeOccurrences = reader.textView.activate(atByteOffset: needle)
        let styledFragments = rendering.styledFragmentCount
        let hugeVisibleLines = reader.selfTestVisibleLineNumbers.count
        let hugeFootprintMB = physicalFootprintMB()
        let hugeDeltaFootprintMB = hugeFootprintMB - hugeBaselineFootprintMB
        let hugeLineCount = 100_000
        let viewportFragments = 1 ..< SelfTestBudgets.hugeStyledFragments
        check("hugeOccurrenceCountMatches", hugeOccurrences == 200)
        check("styledFragmentsTrackViewport", viewportFragments.contains(styledFragments))
        check("rulerLinesTrackViewport", viewportFragments.contains(hugeVisibleLines))
        check("styledFragmentsDoNotTrackFile", styledFragments * 100 < hugeLineCount)
        // phys_footprint is a process-wide net metric. TextKit rendering-cache
        // reclamation can dominate this interval, so it cannot gate S7 cost.
        // The >100 MB absolute baseline predates S7 and is an M7 candidate.
        metrics.merge([
            "hugeBaselineFootprintMB": hugeBaselineFootprintMB,
            "hugeAfterFootprintMB": hugeFootprintMB,
            "hugeDeltaFootprintMB": hugeDeltaFootprintMB,
            "hugeLineCount": Double(hugeLineCount),
            "hugeOccurrenceCount": Double(hugeOccurrences),
            "styledFragmentCount": Double(styledFragments),
            "visibleLineCount": Double(hugeVisibleLines),
            "firstVisibleMS": hugeFirstVisibleMS,
        ]) { _, new in new }
        Self.writeJSON([
            "step": "huge",
            "totalLines": hugeLineCount,
            "occurrences": hugeOccurrences,
            "styledFragments": styledFragments,
            "visibleLines": hugeVisibleLines,
            "firstVisibleMS": hugeFirstVisibleMS,
            "baselineFootprintMB": hugeBaselineFootprintMB,
            "afterFootprintMB": hugeFootprintMB,
            "deltaFootprintMB": hugeDeltaFootprintMB,
            // Keep the established keys for downstream readers.
            "incrementalFootprintMB": hugeDeltaFootprintMB,
            "footprintMB": hugeFootprintMB,
            "memoryAssessment":
                "metric-only: TextKit cache reclamation makes the S7 delta "
                + "non-attributable; >100 MB absolute baseline predates S7 "
                + "and is an M7 candidate after attributable measurement",
        ])

        guard open(referenceFixture, timeout: 30) != nil,
              waitUntil(timeout: 30, condition: { rendering.referenceAttributeRunCount > 0 })
        else { finish(error: "M6 reference styling did not render") }
        pumpRunLoop()
        let runs = rendering.referenceAttributeRunCount
        let fragments = rendering.referenceStyledFragmentCount
        let scanned = rendering.referenceScannedCount
        var withoutSyntax = readerSettings
        withoutSyntax.syntaxFormatting = false
        controller.applyReaderSettings(withoutSyntax)
        pumpRunLoop()
        let runsWhenOff = rendering.referenceAttributeRunCount
        let fragmentsWhenOff = rendering.referenceStyledFragmentCount
        check("referenceRunsTrackViewport", (1 ..< 350).contains(runs))
        check("referenceFragmentsTrackViewport", (1 ..< 350).contains(fragments))
        check("referenceRunsDoNotTrackFile", runs * 100 < 35_000)
        // 工作量门：输出计数会被 fragment 交集过滤，即使 viewport 门控失效
        // 也仍是 51。必须另测"实际扫描到多少候选"才能抓住门控回退。
        check("referenceLookupIsViewportGated", scanned > 0 && scanned * 50 < 35_000)
        check(
            "syntaxFormattingOffSuppressesReferenceRuns", runsWhenOff == 0 && fragmentsWhenOff == 0
        )
        metrics["referenceAttributeRunCount"] = Double(runs)
        metrics["referenceStyledFragmentCount"] = Double(fragments)
        metrics["referenceScannedCount"] = Double(scanned)
        Self.writeJSON([
            "step": "references",
            "totalReferences": 35_000,
            "referenceAttributeRuns": runs,
            "referenceStyledFragments": fragments,
            "referenceScannedCount": scanned,
            "referenceAttributeRunsWhenOff": runsWhenOff,
            "referenceStyledFragmentsWhenOff": fragmentsWhenOff,
        ])

        controller.selfTestNavigate(to: regular, byteOffset: alpha)
        pumpRunLoop()
        check(
            "navigationSetsNativePrimarySelection",
            textView.primarySelectionRange?.length == "alpha".utf16.count
        )
        let sidebar = controller.sidebarController
        let explicitRow = sidebar.symbolOutlineView.selectedRow
        reader.onOutlineFollowPositionChange?(beta)
        pumpRunLoop()
        check(
            "programmaticNavigationBlocksViewportFollow",
            explicitRow >= 0 && sidebar.symbolOutlineView.selectedRow == explicitRow
        )
        reader.selfTestPostLiveScroll()
        pumpRunLoop()
        reader.onOutlineFollowPositionChange?(beta)
        pumpRunLoop()
        check(
            "didLiveScrollResumesViewportFollow",
            sidebar.symbolOutlineView.selectedRow >= 0
                && sidebar.symbolOutlineView.selectedRow != explicitRow
        )
        finish()
    }

    /// Font weight, the font size menu and the settings window.
    private func checkReaderSettings(functionOffset: UInt32, _ check: SelfTestChecks) {
        guard let controller = windowController else { return }
        let reader = controller.readerController
        let defaults = ReaderSettings()
        func functionFont(_ weight: NSFont.Weight) -> String {
            NSFont.monospacedSystemFont(
                ofSize: defaults.fontSize + defaults.functionNameDelta, weight: weight
            ).fontName
        }
        controller.applyReaderSettings(defaults)
        let defaultFont = reader.textView.font(atByteOffset: functionOffset)?.fontName
        var regularWeight = defaults
        regularWeight.functionDeclarationFontWeight = Double(NSFont.Weight.regular.rawValue)
        controller.applyReaderSettings(regularWeight)
        pumpRunLoop()
        let changedFont = reader.textView.font(atByteOffset: functionOffset)?.fontName
        check(
            "readerVisualSettingAppliedImmediately",
            defaultFont
                == functionFont(NSFont.Weight(rawValue: defaults.functionDeclarationFontWeight))
                && changedFont == functionFont(.regular)
                && changedFont != defaultFont
        )

        let originalSettings = readerSettings
        var twelvePoints = defaults
        twelvePoints.fontSize = 12
        commitReaderSettings(twelvePoints)
        showSettings(nil)
        let offscreen = NSPoint(x: -20_000, y: -20_000)
        settingsWindowController?.window?.setFrameOrigin(offscreen)
        pumpRunLoop()
        let increase = selfTestMenuItem("View ▸ Increase Font Size")
        let decrease = selfTestMenuItem("View ▸ Decrease Font Size")
        check(
            "fontMenuUsesExactKeyEquivalents",
            increase?.selfTestHas("+", .command) == true
                && decrease?.selfTestHas("-", .command) == true
        )
        increaseReaderFontSize(nil)
        let firstIncrease = readerSettings.fontSize
        increaseReaderFontSize(nil)
        pumpRunLoop()
        check("fontMenuChangesByOnePoint", firstIncrease == 13 && readerSettings.fontSize == 14)
        check("fontMenuUpdatesFileReaderImmediately", reader.textView.font(atByteOffset: 0)?.pointSize == 14)
        check(
            "fontMenuUpdatesOpenSettingsImmediately",
            settingsWindowController?.currentSettings.fontSize == 14
        )
        check("fontMenuPersistsUserDefaults", ReaderSettings(defaults: .standard) == readerSettings)
        func stops(at bound: Double, _ item: NSMenuItem?, _ change: (Any?) -> Void) -> Bool {
            for _ in 0 ..< 20 { change(nil) }
            return readerSettings.fontSize == bound && item.map { !validateMenuItem($0) } ?? false
        }
        check("fontMenuUpperBoundDisabledAndClamped", stops(at: 24, increase, increaseReaderFontSize))
        check("fontMenuLowerBoundDisabledAndClamped", stops(at: 10, decrease, decreaseReaderFontSize))
        settingsWindowController?.close()
        commitReaderSettings(originalSettings)

        ReaderSettingsWindowController.selfTestEnableAccessibility()
        let settings = ReaderSettingsWindowController(
            settings: defaults,
            exactCoordinator: model.exactCoordinator,
            onRevoke: { _ in },
            onChange: { _ in }
        )
        settings.window?.setFrameOrigin(offscreen)
        settings.showWindow(nil)
        pumpRunLoop()
        _ = settings.selfTestPressReaderControl("Advanced typography")
        pumpRunLoop()
        let geometry = settings.selfTestVisualControlGeometry
        settings.close()
        check(
            "readerVisualControlsVisibleWithGeometry",
            geometry.frames.count == 4 && geometry.frames.allSatisfy {
                $0.width > 0 && $0.height > 0 && geometry.visibleFrame.contains($0)
            }
        )
        check("readerVisualControlsDoNotOverlap", geometry.frames.indices.allSatisfy { index in
            (geometry.frames[..<index] + geometry.existingFrames).allSatisfy {
                !geometry.frames[index].intersects($0)
            }
        })
    }

    /// Finds the references of `p0` in a file that has thousands of them,
    /// first through the engine and then in the relations panel.
    private func checkReferenceScale(
        _ controller: MainWindowController,
        regular: URL,
        _ check: SelfTestChecks,
        fail: (String) -> Never
    ) -> [String: Double] {
        let root = regular.deletingLastPathComponent()
        let uses = root.appendingPathComponent("a_reference_use.rs")
        let texts = [root.appendingPathComponent("m6_reference_density.rs"), uses].compactMap {
            try? String(contentsOf: $0, encoding: .utf8)
        }
        guard texts.count == 2 else { fail("M6 reference scale bytes unavailable") }
        let candidateCount = texts.reduce(0) { $0 + $1.components(separatedBy: "p0").count - 1 }
        guard case let .ready(session, context) = model.projectState else {
            fail("M6 reference scale session unavailable")
        }
        let files = session.manifest.files
        guard let file = files.first(where: {
            (session.paths.resolve($0.pathID) as NSString).lastPathComponent
                == regular.lastPathComponent
        }), let symbol = (try? session.definitions(of: "p0", context: context))?
            .first(where: { $0.0.pathID == file.pathID })?.0
        else {
            fail(
                "regular p0 definition unavailable; files="
                    + files.map { session.paths.resolve($0.pathID) }.joined(separator: ",")
            )
        }
        guard let declaration = session.contentIndexes
            .first(where: { $0.key.contentID == file.contentID })?.value
            .facet(symbol.localIndex)?.nameRange
        else { fail("regular p0 content index unavailable") }

        let baselineFootprintMB = physicalFootprintMB()
        var firstBatchMS: Double?
        var serviceTotalMS: Double?
        var verifiedCount = 0
        var isTruncated = false
        var searchError: String?
        let searchedAt = ContinuousClock.now
        Task { @MainActor in
            do {
                for try await batch in try session.searchReferences(
                    ContentSearchQuery(pattern: "p0", caseSensitive: true),
                    excludingPathID: symbol.pathID,
                    excludingRange: declaration,
                    context: context
                ) {
                    let count = batch.matchesByPath.values.reduce(0) { $0 + $1.count }
                    if firstBatchMS == nil, count > 0 { firstBatchMS = milliseconds(since: searchedAt) }
                    verifiedCount += count
                    isTruncated = isTruncated || batch.completeness == .truncated
                }
            } catch {
                searchError = error.localizedDescription
            }
            serviceTotalMS = milliseconds(since: searchedAt)
        }
        guard waitUntil(timeout: 10, condition: { serviceTotalMS != nil }),
              let serviceTotalMS, searchError == nil
        else { fail(searchError ?? "reference scale probe timed out") }

        let relations = controller.relationController
        let reader = controller.readerController
        func visibleTitles() -> [String] { relations.selfTestVisibleEdgeTitles(inGroup: "References") }
        let shownAt = ContinuousClock.now
        controller.selfTestReaderRelation(offset: declaration.lowerBound, direction: .references)
        let collapsed = check("largeReferencePossibleDefaultCollapsed", waitUntil(timeout: 10) {
            relations.group(.possible)?.title == "Show \(verifiedCount) possible matches"
        } && visibleTitles().isEmpty)
        let expanded = collapsed && relations.selfTestExpandPossibleMatches()
            && waitUntil(timeout: 10) { visibleTitles().count == verifiedCount }
        let resultTotalMS = milliseconds(since: shownAt)
        let visibleRowCount = visibleTitles().count
        let footer = model.relationTree.root?.children?.first {
            $0.kind == .truncated && $0.title.hasSuffix("verified references · partial")
        }?.title
        check("largeReferenceCandidateCountMeasured", candidateCount == 18_001)
        check("largeReferenceVerifiedCountMeasured", verifiedCount == 201)
        check(
            "largeReferenceFirstBatchMeasured",
            firstBatchMS.map { $0 >= 0 && $0 <= serviceTotalMS } == true
        )
        check("largeReferenceTotalMeasured", serviceTotalMS >= 0)
        check("largeReferenceRowsVisible", expanded && visibleRowCount == verifiedCount)
        check(
            "largeReferenceServicePartialHonest",
            isTruncated && footer == "\(verifiedCount) verified references · partial"
        )
        check(
            "largeReferenceResultVisibleWithGeometry",
            relations.selfTestShows(relations.selfTestReferenceGroupFrame)
        )
        let afterFootprintMB = physicalFootprintMB()
        let deltaFootprintMB = afterFootprintMB - baselineFootprintMB

        let origin = reader.currentReadingPosition()?.byteOffset
        let historyCount = model.navigationHistory.records.count
        let opened = visibleTitles().first.map { relations.selfTestSelectEdge(titled: $0) } == true
            && waitUntil { controller.selfTestShows(uses) }
        let recorded = check(
            "largeReferenceHistoryRecorded", model.navigationHistory.records.count > historyCount
        )
        if opened { controller.goBack(nil) }
        let wentBack = check("largeReferenceHistoryBack", origin.map { origin in
            waitUntil { controller.selfTestShows(regular) && model.selectedByteOffset == origin }
        } ?? false)
        Self.writeJSON([
            "step": "reference-scale",
            "candidateCount": candidateCount,
            "verifiedCount": verifiedCount,
            "firstBatchMS": firstBatchMS ?? -1,
            "serviceTotalMS": serviceTotalMS,
            "resultTotalMS": resultTotalMS,
            "visibleRowCount": visibleRowCount,
            "possibleDefaultCollapsed": collapsed,
            "serviceTruncated": isTruncated,
            "footer": footer ?? "",
            "historyRecorded": recorded,
            "historyBack": wentBack,
            "baselineFootprintMB": baselineFootprintMB,
            "afterFootprintMB": afterFootprintMB,
            "deltaFootprintMB": deltaFootprintMB,
            "footprintUnderBudget":
                baselineFootprintMB >= 0 && afterFootprintMB >= 0
                    && deltaFootprintMB < SelfTestBudgets.largeReferenceDeltaFootprintMB,
        ])
        return [
            "referenceCandidateCount": Double(candidateCount),
            "referenceVerifiedCount": Double(verifiedCount),
            "referenceFirstBatchMS": firstBatchMS ?? -1,
            "referenceServiceTotalMS": serviceTotalMS,
            "referenceResultTotalMS": resultTotalMS,
            "referenceVisibleRowCount": Double(visibleRowCount),
            "referenceScaleBaselineFootprintMB": baselineFootprintMB,
            "referenceScaleAfterFootprintMB": afterFootprintMB,
            "referenceScaleDeltaFootprintMB": deltaFootprintMB,
        ]
    }
}

private func makeTabsSelfTestRepository() throws -> URL {
    let lines = (0..<240).map {
        String(format: "    let anchor_%03d = %d;", $0, $0)
    }
    return try makeSelfTestRepository("CodeInsightTabsFixture", commits: [
        ("A only", [
            "Cargo.toml": "[package]\nname='tabs'\nversion='0.1.0'\nedition='2021'\n",
            "src/a.rs": (["pub fn a() {"] + lines + ["}"]).joined(separator: "\n"),
        ]),
        ("add B", ["src/b.rs": "pub fn b() -> &'static str { \"tab B\" }\n"]),
    ])
}

/// 2,001 matches over 11 files, one more than the panel lists.
private func writeSearchSelfTestFixture(to root: URL) throws {
    let matches = (0 ..< 2_001).map { "fn item_\($0)() { let zzqqmarker = \($0); }\n" }
    let files = (0 ..< 11).map { index in
        ("fixture_\(index).rs", matches[(index * 182)...].prefix(182).joined())
    }
    try writeSelfTestFiles(Dictionary(uniqueKeysWithValues: files), to: root)
}

private func writeReadingSelfTestFixture(to root: URL) throws {
    try writeSelfTestFiles([
        "Cargo.toml": """
            [package]
            name = "reading-self-test"
            version = "0.1.0"
            edition = "2021"
            """,
        "regular.rs": """
            fn alpha() {}
            fn beta() { alpha(); }
            fn gamma() { alpha(); beta(); } fn p0() {}
            """,
        "a_reference_use.rs": "fn use_reference() { p0(); }\n",
        "target/huge.rs": String(repeating: "needle\n", count: 200)
            + String(repeating: "\n", count: 99_799),
    ], to: root)
    try FileManager.default.copyItem(
        at: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Tests/Fixtures/m6_reference_density.rust"),
        to: root.appendingPathComponent("target/m6_reference_density.rs")
    )
}
