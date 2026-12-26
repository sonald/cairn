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
    func runNonSourceSelfTest(root: URL) -> Never {
        launch(offscreen: true)
        let root = root.standardizedFileURL
        let check = SelfTestChecks()
        var projectReadyMS = 0.0
        var treePaths: [String] = []
        var files: [[String: Any]] = []
        var captures: [[String: Any]] = []
        var contentSizes: [String: Any] = [:]
        var history: [String: Any] = [:]

        func finish(error: String? = nil) -> Never {
            let passed = error == nil && !check.results.values.contains(false)
            var object: [String: Any] = [
                "channel": "non-source",
                "passed": passed,
                "checks": check.results,
                "projectReadyMS": projectReadyMS,
                "physicalFootprintBytes": Int(physicalFootprintBytes() ?? 0),
                "treeCount": treePaths.count,
                "treePaths": treePaths,
                "files": files,
                "captures": captures,
                "contentSizes": contentSizes,
                "history": history,
            ]
            if let error { object["error"] = error }
            Self.writeJSON(object)
            Self.exitSelfTest(channel: "non-source", status: passed ? 0 : 1)
        }

        guard let controller = windowController,
              let window = controller.window,
              let contentView = window.contentView
        else {
            check("windowCreated", false)
            finish(error: "window was not created")
        }
        let reader = controller.readerController
        controller.prepareTitledWindowForSelfTest()
        window.setFrameOrigin(NSPoint(x: 80, y: 80))
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        contentView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let openedContentSize = contentView.bounds.size
        contentSizes["beforePreview"] = [
            "width": openedContentSize.width,
            "height": openedContentSize.height,
        ]

        func allViews(in view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { allViews(in: $0) }
        }
        func visible(_ view: NSView?) -> Bool {
            guard let view else { return false }
            view.layoutSubtreeIfNeeded()
            let frame = view.convert(view.bounds, to: contentView)
            return view.window === window
                && !view.isHiddenOrHasHiddenAncestor
                && frame.width > 0
                && frame.height > 0
                && !frame.intersection(contentView.bounds).isEmpty
        }
        func labeled(_ label: String) -> NSView? {
            allViews(in: contentView).first { $0.accessibilityLabel() == label }
        }
        func select(_ path: String) -> Bool {
            let file = root.appendingPathComponent(path)
            return controller.selectFileInSidebar(file) && waitUntil { controller.selfTestShows(file) }
        }
        // Markdown previews fold by heading, so they skip the fold check.
        func sourceControlsAreLocked(foldable: Bool) -> Bool {
            let height = reader.selfTestReadingHeightHeader
            return !controller.canFindInFile
                && !controller.canFocusCurrentScope
                && (foldable || !controller.canToggleFoldAtSelection)
                && !controller.readerHasReadingPosition
                && height.hidden
                && !height.enabled
        }
        /// Reports one preview, and that it left the window and the source
        /// controls as they should be.
        func inspect(
            _ name: String,
            _ path: String,
            kind: String,
            view: NSView?,
            foldable: Bool = false,
            _ passed: Bool,
            extra: [String: Any] = [:]
        ) {
            let shownKind = reader.selfTestPreviewState.kind
            let size = contentView.bounds.size
            let sizeIsStable = abs(size.width - openedContentSize.width) <= 1
                && abs(size.height - openedContentSize.height) <= 1
            contentSizes[name] = [
                "width": size.width, "height": size.height, "stable": sizeIsStable,
            ]
            check(
                name + "Preview",
                passed && shownKind == kind && sourceControlsAreLocked(foldable: foldable) && sizeIsStable
            )
            files.append([
                "path": path,
                "kind": shownKind ?? "",
                "accessibilityLabel": view?.accessibilityLabel() ?? "",
                "frameWidth": view?.frame.width ?? 0,
                "frameHeight": view?.frame.height ?? 0,
                "visible": visible(view),
            ].merging(extra) { _, new in new })
        }
        func capture(
            _ checkName: String,
            _ name: String,
            _ bitmap: NSBitmapImageRep?,
            extra: [String: Any] = [:]
        ) {
            let directory = ProcessInfo.processInfo.environment["CAIRN_NON_SOURCE_CAPTURE_DIR"]
                ?? "/tmp/cairn-non-source-captures"
            let path = "\(directory)/\(name).png"
            let png = writePNG(bitmap, path: path)
            captures.append([
                "name": name,
                "path": path,
                "width": png?.width ?? 0,
                "height": png?.height ?? 0,
                "visiblePixels": png?.visiblePixels ?? false,
            ].merging(extra) { _, new in new })
            check(checkName, png?.visiblePixels == true)
        }
        func apply(_ theme: ReaderSettings.Theme) {
            var settings = ReaderSettings()
            settings.theme = theme
            controller.applyReaderSettings(settings)
        }

        let projectStartedAt = ContinuousClock.now
        controller.openProject(root: root)
        let ready = waitUntil(timeout: 30) {
            guard case .ready = model.projectState else { return false }
            return model.snapshotPhase == .fullReady && model.fileTree != nil
        }
        projectReadyMS = milliseconds(since: projectStartedAt)
        check("projectReady", ready)
        guard ready, let tree = model.fileTree else {
            finish(error: "project did not reach fullReady")
        }
        treePaths = treeFiles(in: tree.children).map {
            $0.standardizedFileURL.pathComponents.dropFirst(root.pathComponents.count)
                .joined(separator: "/")
        }.sorted()
        check("treeContainsRequiredFiles", Set(treePaths).isSuperset(of: [
            "main.rs", "README.md", "page.html", "image.png", "paper.pdf", "notes.txt",
        ]))

        let readme = root.appendingPathComponent("README.md")
        let guide = root.appendingPathComponent("docs/guide.md")
        let markdownSelected = select("README.md")
        let markdownView = labeled("Markdown preview")
        inspect(
            "markdown", "README.md", kind: "Markdown", view: markdownView, foldable: true,
            markdownSelected && visible(markdownView)
                && reader.selfTestPreviewState.renderedText?.contains("guide") == true
        )
        apply(.light)
        pumpRunLoop()
        capture("captureLightMarkdown", "light-markdown", cachedBitmap(of: contentView))

        func recordCount() -> Int { model.navigationHistory.records.count }
        let countBeforeLink = recordCount()
        let linkActivated = reader.selfTestActivatePreviewLink(at: 0)
        let guideSelected = waitUntil { controller.selfTestShows(guide) }
        let countAfterLink = recordCount()
        history["beforeMarkdownLink"] = countBeforeLink
        history["afterMarkdownLink"] = countAfterLink
        history["markdownLinkActivated"] = linkActivated
        controller.goBack(nil)
        let back = waitUntil { controller.selfTestShows(readme) }
        controller.goForward(nil)
        let forward = waitUntil { controller.selfTestShows(guide) }
        history["afterBack"] = recordCount()
        history["afterForward"] = recordCount()
        history["trailEdges"] = model.readingTrail.edges.count
        check(
            "markdownLinkHistory",
            linkActivated && guideSelected && back && forward
                && countAfterLink == countBeforeLink + 1
                && model.readingTrail.edges.isEmpty
        )

        let htmlSelected = select("page.html")
        pumpRunLoop()
        let webView = labeled("HTML preview") as? WKWebView
            ?? allViews(in: contentView).lazy.compactMap { $0 as? WKWebView }.first
        func htmlHasLoaded() -> Bool {
            reader.selfTestReaderHTMLFinished && webView?.isLoading == false
        }
        let htmlLoaded = waitUntil(condition: htmlHasLoaded)
        let configuration = webView?.configuration
        let persistent = configuration?.websiteDataStore.isPersistent
        let javaScript = configuration?.defaultWebpagePreferences.allowsContentJavaScript
        inspect(
            "html", "page.html", kind: "HTML", view: webView,
            htmlSelected && htmlLoaded && visible(webView)
                && persistent == false && javaScript == false
                && webView?.accessibilityLabel() == "HTML preview",
            extra: [
                "loaded": htmlLoaded,
                "didFinish": reader.selfTestReaderHTMLFinished,
                "loadError": reader.selfTestReaderHTMLLoadError ?? "",
                "javaScriptEnabled": javaScript != false,
                "dataStorePersistent": persistent != false,
            ]
        )
        apply(.dark)
        let htmlReloaded = waitUntil(condition: htmlHasLoaded)
        pumpRunLoop()
        if htmlReloaded, let webView {
            let (snapshot, failure) = nonSourceSelfTestSnapshot(of: webView)
            capture("captureDarkHTML", "dark-html", snapshot, extra: failure)
        } else {
            capture("captureDarkHTML", "dark-html", nil, extra: [
                "error": reader.selfTestReaderHTMLLoadError ?? "HTML did not finish loading",
            ])
        }

        let imageSelected = select("image.png")
        let imageView = labeled("Image preview") as? NSImageView
        let hasImage = imageView?.image != nil
        inspect(
            "image", "image.png", kind: "Image", view: imageView,
            imageSelected && hasImage && visible(imageView),
            extra: ["hasImage": hasImage]
        )
        apply(.siClassic)
        pumpRunLoop()
        capture("captureSIImage", "si-image", cachedBitmap(of: contentView))

        let pdfSelected = select("paper.pdf")
        let pdfView = labeled("PDF preview") as? PDFView
        let pageCount = pdfView?.document?.pageCount ?? 0
        inspect(
            "pdf", "paper.pdf", kind: "PDF", view: pdfView,
            pdfSelected && pageCount > 0 && visible(pdfView),
            extra: ["pageCount": pageCount]
        )
        let thumbnail = pdfView.flatMap { view in
            (view.currentPage ?? view.document?.page(at: 0))?.thumbnail(
                of: NSSize(width: max(1, view.bounds.width), height: max(1, view.bounds.height)),
                for: .mediaBox
            )
        }
        capture(
            "captureSIPDF", "si-pdf",
            thumbnail?.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)),
            extra: ["captureMethod": "PDFPage.thumbnail"]
        )

        let notesSelected = select("notes.txt")
        let notesText = try? String(
            contentsOf: root.appendingPathComponent("notes.txt"), encoding: .utf8
        )
        inspect(
            "plainText", "notes.txt", kind: "Plain text", view: labeled("Plain text preview"),
            notesSelected && reader.selfTestPreviewState.renderedText == notesText
        )

        let sourceSelected = select("main.rs")
        let sourceHeight = reader.selfTestReadingHeightHeader
        history["sourceRestored"] = check(
            "sourceSurfaceRestored",
            sourceSelected
                && reader.selfTestPreviewState.kind == nil
                && reader.displayedBytes != nil
                && controller.canFindInFile
                && sourceHeight.enabled
                && !sourceHeight.hidden
        )
        history["treeCount"] = treePaths.count
        finish()
    }

    func runDiffSelfTest(root: URL) -> Never {
        launch(offscreen: true)
        guard let controller = windowController else {
            finishDiffSelfTest(error: "window unavailable")
        }
        let contentSize = NSSize(width: 1_600, height: 1_000)
        controller.window?.setContentSize(contentSize)
        controller.window?.contentView?.setFrameSize(contentSize)
        controller.window?.appearance = NSAppearance(named: .darkAqua)
        pumpRunLoop()
        guard controller.selfTestOpenProject(root),
              waitUntil(timeout: 30, condition: { !model.commitPicker.isLoading }),
              model.commitPicker.errorMessage == nil,
              model.commitPicker.commits.indices.contains(1)
        else {
            finishDiffSelfTest(error: "project or HEAD~1 unavailable")
        }
        let check = SelfTestChecks()
        func report(_ step: String, _ extra: [String: Any] = [:]) {
            emitDiffStep(step, controller: controller, extra: extra)
        }
        func checkPicker(compare: Bool, step: String) {
            controller.selfTestShowCommitPicker(compare: compare)
            pumpRunLoop()
            let geometry = controller.selfTestCommitPickerGeometry(compare: compare)
            controller.selfTestCloseCommitPicker(compare: compare)
            let rows = geometry?.commitRowFrames ?? []
            let contentHeight = geometry?.contentHeight ?? 0
            let viewportHeight = geometry?.viewportHeight ?? 0
            report(step, [
                "contentHeight": contentHeight,
                "viewportHeight": viewportHeight,
                "commitRowFrames": rows.map(NSStringFromRect),
                "visibleCommitRows": geometry?.visibleCommitRows ?? 0,
                "valid": check(
                    step + "Valid",
                    geometry?.shown == true
                        && contentHeight >= 202
                        && viewportHeight >= 116
                        && geometry?.visibleCommitRows == 2
                        && rows.allSatisfy { $0.width > 0 && $0.height > 0 }
                ),
            ])
        }
        report("openProject")
        checkPicker(compare: false, step: "darkVersionPickerGeometry")

        let found = model.commitPicker.commits.dropFirst().lazy.compactMap { commit in
            (try? CommitSnapshot(repositoryURL: root, revision: commit.fullSHA))
                .flatMap { self.diffSelfTestTarget(root: root, snapshot: $0) }
                .map { (revision: commit.fullSHA, target: $0) }
        }.first
        guard let (revision, target) = found else {
            finishDiffSelfTest(error: "no earlier commit has a multi-line source diff")
        }

        controller.openFileForSelfTest(target.file)
        guard waitUntil(condition: {
            model.selectedFile == target.file && controller.displayedReaderFile == target.file
        }) else {
            finishDiffSelfTest(error: "left reader did not open target file")
        }
        report("openFile", [
            "file": target.path,
            "worktreeByteCount": target.worktreeBytes.count,
        ])

        controller.applyPanelPreset(.compare)
        pumpRunLoop()
        checkPicker(compare: true, step: "darkComparePickerGeometry")
        let left = controller.readerController
        let right = controller.secondaryReaderController
        guard controller.selectCompareCommit(revision),
              waitUntil(timeout: 30, condition: {
                  model.compare.rightRevision == revision
                      && model.compare.diff != nil
                      && right.displayedBytes != nil
              })
        else {
            finishDiffSelfTest(error: "right CommitPicker selection did not finish")
        }
        pumpRunLoop()
        report("selectHEAD~1", [
            "revision": revision,
            "rightReaderByteCount": right.displayedBytes?.count ?? 0,
            "commitBlobByteCount": target.commitBytes.count,
            "rightReaderMatchesCommitBlob": check(
                "rightReaderMatchesCommitBlob", right.displayedBytes == target.commitBytes
            ),
            "rightReaderDiffersFromWorktree": check(
                "rightReaderDiffersFromWorktree", right.displayedBytes != target.worktreeBytes
            ),
        ])

        let gutterCounts = controller.selfTestGutterCounts
        let expectedGutterCounts = target.expected.gutterCounts
        let diffComputeMS = (0 ..< 5).map { _ in
            let diffClock = ContinuousClock.now
            _ = DiffCore().compare(left: target.worktreeBytes, right: target.commitBytes)
            return milliseconds(since: diffClock)
        }.min() ?? 0
        report("gutter", [
            "gutterCounts": Self.jsonGutterCounts(gutterCounts),
            "expectedGutterCounts": Self.jsonGutterCounts(expectedGutterCounts),
            "gutterCountsMatch": check("gutterCountsMatch", gutterCounts == expectedGutterCounts),
            "gutterCoexistsWithLineNumbers": check(
                "gutterCoexistsWithLineNumbers", controller.selfTestGutterCoexistsWithLineNumbers
            ),
            "diffComputeMS": diffComputeMS,
            "leftLineCount": target.expected.leftLineCount,
            "rightLineCount": target.expected.rightLineCount,
        ])

        let navigation = controller.selfTestNavigateNextDiffHunk()
        pumpRunLoop()
        report("nextHunk", [
            "beforeLine": orNull(navigation.before),
            "afterLine": orNull(navigation.after),
            "selectedHunkIndex": orNull(model.compare.selectedHunkIndex),
            "hunkNavMoved": check(
                "hunkNavMoved",
                navigation.before != nil
                    && navigation.after != nil
                    && navigation.before != navigation.after
                    && model.compare.selectedHunkIndex == 0
            ),
        ])

        func comparisonCloseButton(in view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.accessibilityLabel() == "Close Comparison" {
                return button
            }
            return view.subviews.lazy.compactMap(comparisonCloseButton).first
        }
        let closeButton = controller.window?.contentView.flatMap(comparisonCloseButton)
        check(
            "closeComparisonHeaderAvailable",
            closeButton?.isEnabled == true && closeButton?.action != nil && closeButton?.target != nil
        )
        controller.applyPanelPreset(.reading)
        pumpRunLoop()
        report("readingPreset", [
            "rightReaderCollapsed": check(
                "readingPresetCollapsedRight", controller.selfTestSecondaryReaderCollapsed
            ),
            "comparisonPreserved": check(
                "readingPresetPreservedComparison",
                model.compare.rightRevision == revision && model.compare.diff != nil
            ),
        ])

        let leftBytesBeforeClear = left.displayedBytes
        let closeItem = NSApp.mainMenu?.items.compactMap(\.submenu)
            .first { $0.title == "View" }?.item(withTitle: "Close Comparison")
        let closeDispatched = if let closeItem, let action = closeItem.action, validateMenuItem(closeItem) {
            NSApp.sendAction(action, to: closeItem.target, from: closeItem)
        } else {
            false
        }
        pumpRunLoop()
        report("closeComparison", [
            "actionDispatched": check("closeComparisonMenuActionDispatched", closeDispatched),
            "stateCleared": check(
                "closeComparisonClearedState",
                model.compare.rightRevision == nil
                    && model.compare.rightSnapshotID == nil && model.compare.diff == nil
            ),
            "markersCleared": check(
                "closeComparisonClearedMarkers", controller.selfTestGutterCounts.isEmpty
            ),
        ])
        check("closeComparisonCollapsedRight", controller.selfTestSecondaryReaderCollapsed)
        check("closeComparisonDisabledAfterClosing", closeItem.map { !validateMenuItem($0) } ?? false)
        var siClassicSettings = readerSettings
        siClassicSettings.theme = .siClassic
        controller.applyReaderSettings(siClassicSettings)
        pumpRunLoop()
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        controller.window?.displayIfNeeded()
        report("clearCompareAndApplySIClassic", [
            "themeSwitchPreservedLeftReader": check(
                "themeSwitchPreservedLeftReader", left.displayedBytes == leftBytesBeforeClear
            ),
            "themeSwitchClearedRightReader": check(
                "themeSwitchClearedRightReader", right.displayedBytes == nil
            ),
        ])
        finishDiffSelfTest(controller: controller, checks: check.results, gutterCounts: gutterCounts)
    }

    private func diffSelfTestTarget(
        root: URL,
        snapshot: CommitSnapshot
    ) -> DiffSelfTestTarget? {
        let candidates = snapshot.listFiles().map(\.path).filter { $0.hasSuffix(".rs") }.sorted()
        for path in candidates {
            let file = root.appendingPathComponent(path).standardizedFileURL
            guard let worktree = try? Array(Data(contentsOf: file)),
                  let committed = try? snapshot.readBytes(path: path),
                  worktree != committed
            else { continue }
            let expected = DiffCore().compare(left: worktree, right: committed)
            guard !expected.truncated,
                  !expected.hunks.isEmpty,
                  max(expected.leftLineCount, expected.rightLineCount) > 1
            else { continue }
            return DiffSelfTestTarget(
                file: file,
                path: path,
                worktreeBytes: worktree,
                commitBytes: committed,
                expected: expected
            )
        }
        return nil
    }

    private func emitDiffStep(
        _ step: String,
        controller: MainWindowController,
        extra: [String: Any]
    ) {
        Self.writeJSON([
            "step": step,
            "leftRevision": model.currentRevision ?? "worktree",
            "rightRevision": orNull(model.compare.rightRevision),
            "file": orNull(model.selectedFile?.path),
            "hunkCount": model.compare.diff?.hunks.count ?? 0,
            "rightReaderCollapsed": controller.selfTestSecondaryReaderCollapsed,
        ].merging(extra) { _, new in new })
    }

    private func finishDiffSelfTest(
        controller: MainWindowController? = nil,
        checks: [String: Bool] = [:],
        gutterCounts: [DiffCore.MarkerKind: Int] = [:],
        error: String? = nil
    ) -> Never {
        let passed = error == nil && !checks.isEmpty && !checks.values.contains(false)
        var summary: [String: Any] = checks
        summary["step"] = "summary"
        summary["passed"] = passed
        summary["gutterCounts"] = Self.jsonGutterCounts(gutterCounts)
        summary["rightReaderCollapsed"] = controller?.selfTestSecondaryReaderCollapsed ?? true
        if let error { summary["error"] = error }
        Self.writeJSON(summary)
        Self.exitSelfTest(channel: "diff", status: passed ? 0 : 1)
    }

    private static func jsonGutterCounts(
        _ counts: [DiffCore.MarkerKind: Int]
    ) -> [String: Int] {
        [
            "added": counts[.added] ?? 0,
            "removed": counts[.removed] ?? 0,
            "changed": counts[.changed] ?? 0,
        ]
    }

    func runPythonSelfTest(root: URL) async -> Never {
        launch(offscreen: true, measuresIdleFootprint: false)
        let run = LanguageSelfTestRun("python", root: root, delegate: self)
        let controller = run.controller
        let check = run.check
        let coordinator = model.exactCoordinator
        let tree = model.relationTree
        let memoryPath = "src/mcp/shared/memory.py"
        let hierarchyPath = "src/mcp/cli/cli.py"

        let cold = await run.openProject(.python)
        let sourceCount = cold.session.manifest.files.count { $0.detectedLanguage == .python }
        guard check("sourceFileCountMatchesCorpus", sourceCount == 204) else {
            run.fail("Python workspace/index mismatch: sources=\(sourceCount)")
        }
        check("semanticIndexOnlyPython", true)
        await run.checkWorktreeConfiguration("pyproject.toml", kind: "TOML", in: cold.session)
        run.report("cold-open", [
            "language": "python",
            "projectUnit": cold.session.analysisProfile.projectUnitName,
            "fileCount": cold.fileCount,
            "sourceFileCount": sourceCount,
            "treeMatchesSnapshot": true,
            "configurationPreview": "pyproject.toml",
            "reused": cold.session.stats.reusedCount,
            "extracted": cold.session.stats.extractedCount,
            "snapshotPhase": orNull(model.snapshotPhase?.rawValue),
        ])
        let attribution = await run.waitForProvider()
        let streams = "create_client_server_memory_streams"
        _ = await run.search(streams, finds: memoryPath, in: cold)
        check("contentSearchMemory", true)
        check("symbolSearchMemory", true)

        await run.openFile(memoryPath)
        let counts = run.checkReader()
        guard let callOffset = run.offset(of: streams, in: memoryPath, occurrence: 1) else {
            run.fail("call-site offset unavailable")
        }
        guard let fuzzySymbol = await model.contextWindow.resolvedCandidate(
            file: memoryPath, offset: callOffset
        )?.symbol else {
            run.fail("fuzzy context had no Python symbol")
        }
        check("fuzzyContextSymbol", true)
        controller.selfTestReaderRelation(offset: callOffset, direction: .references)
        guard await run.wait(30, { tree.selfTestIsLoaded && !tree.selfTestEdges.isEmpty }) else {
            run.fail("local relation tree did not load")
        }
        run.report("reader-context", counts.merging([
            "fuzzySymbol": fuzzySymbol.localIndex,
            "localRelationLoaded": check("localRelationLoaded", true),
        ]) { _, new in new })

        guard case let .completed(definitions) = await coordinator.definition(
            file: memoryPath, byteOffset: callOffset, generation: cold.context.generation
        ), !definitions.isEmpty else {
            run.fail("Pyright definition unavailable")
        }
        check("exactDefinition", true)
        let referenceCount = await run.verifiedEdgeCount(of: fuzzySymbol, .references)
        check("exactReferences", referenceCount > 0)

        guard let hierarchyOffset = run.offset(
                  of: "def _parse_file_path", name: "_parse_file_path", in: hierarchyPath
              ),
              let hierarchySymbol = await model.contextWindow.resolvedCandidate(
                  file: hierarchyPath, offset: hierarchyOffset
              )?.symbol
        else {
            run.fail("hierarchy symbol unavailable")
        }
        let callerCount = await run.verifiedEdgeCount(of: hierarchySymbol, .callers)
        let callCount = await run.verifiedEdgeCount(of: hierarchySymbol, .calls)
        run.report("real-python-hierarchy-counts", [
            "hierarchyFile": hierarchyPath,
            "hierarchyOffset": hierarchyOffset,
            "referenceCount": referenceCount,
            "callerCount": callerCount,
            "callCount": callCount,
        ])
        guard check("exactCallHierarchy", callerCount > 0 || callCount > 0) else {
            run.fail("Pyright call hierarchy unavailable")
        }
        model.contextWindow.tokenClicked(file: hierarchyPath, offset: hierarchyOffset)
        guard await run.wait(5, {
            model.contextWindow.symbolCandidate?.symbol == hierarchySymbol
        }) else {
            run.fail("implementations context symbol unavailable")
        }
        // S5/D3: the global relation commands resolve from the Reader's
        // selection, so place it on the hierarchy symbol first.
        controller.selfTestNavigate(
            to: run.file(hierarchyPath), byteOffset: hierarchyOffset
        )
        controller.showRelations(direction: .implementations)
        func saysImplementationsUnsupported() -> Bool {
            controller.relationController.selfTestVisibleText().contains {
                $0.contains("server does not support implementations")
            }
        }
        guard check("implementationsUnsupported", await run.wait(5, {
            controller.relationController.selfTestVisibleText().contains {
                $0.contains("Verified unavailable: server does not support implementations")
            }
        })) else {
            run.fail("implementations must be unsupported")
        }
        guard let document = model.tabStrip.activeDocument,
              let local = document.localBinding(at: hierarchyOffset),
              local.binding.kind == .letBinding,
              !local.references.isEmpty,
              cold.session.manifest.files.contains(where: {
                  cold.session.paths.resolve($0.pathID) == hierarchyPath
                      && $0.contentID == document.contentID
              })
        else { run.fail("hierarchy Reader binding or snapshot identity unavailable") }
        controller.showRelations(direction: .references)
        guard check("localReferencesAfterUnsupported", await run.wait(5, {
            guard coordinator.readiness == .ready,
                  tree.direction == .references,
                  let root = tree.root,
                  root.kind == .root, root.symbol == nil, root.subtitle == "Local",
                  let target = root.target,
                  target.path == hierarchyPath,
                  target.byteOffset == local.binding.declarationRange.lowerBound,
                  document.localBinding(at: target.byteOffset)?.bindingIndex == local.bindingIndex,
                  let edges = root.children,
                  edges.count == local.references.count,
                  edges.allSatisfy({ $0.kind == .edge })
            else { return false }
            return zip(edges, local.references).allSatisfy { edge, range in
                edge.target?.path == target.path
                    && edge.target?.byteOffset == range.lowerBound
                    && edge.line == document.lineTable.lineColumn(at: range.lowerBound)?.line
            } && !saysImplementationsUnsupported()
        })) else {
            run.report("references-after-unsupported-diagnostic", [
                "visible": controller.relationController.selfTestVisibleText(),
                "readiness": String(describing: coordinator.readiness),
                "expectedBindingIndex": local.bindingIndex,
                "expectedPath": hierarchyPath,
                "expectedReferenceOffsets": local.references.map(\.lowerBound),
            ])
            run.fail("local references after unsupported implementations did not match Reader binding")
        }
        let referencesAfterUnsupported = await run.verifiedEdgeCount(of: hierarchySymbol, .references)
        guard check(
            "exactReferencesAfterUnsupported",
            coordinator.readiness == .ready
                && tree.direction == .references
                && tree.root?.symbol == hierarchySymbol
                && referencesAfterUnsupported > 0
        ) else {
            run.fail("Pyright references after unsupported implementations unavailable")
        }
        run.report("real-python-exact", [
            "provider": attribution.provider,
            "toolVersion": attribution.toolVersion,
            "definitionTargets": definitions.count,
            "references": referenceCount,
            "localReferencesAfterUnsupported": local.references.count,
            "exactReferencesAfterUnsupported": referencesAfterUnsupported,
            "callers": callerCount,
            "calls": callCount,
            "implementations": "unsupported",
        ])

        await run.compareSwitchAndReopen(
            "src/mcp/server/fastmcp/server.py", language: .python, name: "Python",
            configuration: "pyproject.toml", kind: "TOML", cold: cold
        )
    }

    func runTypeScriptSelfTest(root: URL) async -> Never {
        launch(offscreen: true, measuresIdleFootprint: false)
        let run = LanguageSelfTestRun("typescript", root: root, delegate: self)
        let check = run.check
        let tsPath = "lib/utils/index.ts"
        let tsxPath = "components/search-results-image.tsx"

        let cold = await run.openProject(.typescript)
        let sources = cold.session.manifest.files.filter { $0.detectedLanguage == .typescript }
            .map { cold.session.paths.resolve($0.pathID) }
        let counts = sourceCounts(sources)
        let tsCount = (counts["ts"] ?? 0) + (counts["dts"] ?? 0)
        let tsxCount = counts["tsx"] ?? 0
        guard check("treeHasTsAndTsx", tsCount == 2 && tsxCount == 51),
              check("manifestHasTsAndTsx", sources.contains(tsPath) && sources.contains(tsxPath))
        else {
            run.fail("TypeScript workspace/index mismatch: ts=\(tsCount) tsx=\(tsxCount)")
        }
        check("semanticIndexOnlyTypeScript", true)
        check("coldReusedZero", cold.session.stats.reusedCount == 0)
        check("coldExtractedPositive", cold.session.stats.extractedCount > 0)
        await run.checkWorktreeConfiguration("package.json", kind: "JSON", in: cold.session)
        let unit = cold.session.analysisProfile.projectUnitName
        check("profileUnitTSConfig", unit == "tsconfig.json")
        run.report("cold-open", [
            "language": "typescript",
            "projectUnit": unit,
            "tsCount": tsCount,
            "tsxCount": tsxCount,
            "fileCount": cold.fileCount,
            "sourceFileCount": sources.count,
            "treeMatchesSnapshot": true,
            "configurationPreview": "package.json",
            "reused": cold.session.stats.reusedCount,
            "extracted": cold.session.stats.extractedCount,
            "snapshotPhase": orNull(model.snapshotPhase?.rawValue),
        ])
        let attribution = await run.waitForProvider()
        let sectionSymbol = await run.search("SearchResultsImageSection", finds: tsxPath, in: cold)
        check("searchHitTSX", true)

        let readers: [(String, String?)] = [(tsPath, nil), (tsxPath, "tsx")]
        for (path, variant) in readers {
            await run.openFile(path)
            guard let document = model.tabStrip.activeDocument,
                  !document.outlineFacets.isEmpty,
                  !document.foldRegions.isEmpty,
                  document.languageMode == LanguageMode(language: .typescript, variant: variant)
            else {
                run.fail("Reader/outline/fold/mode unavailable for " + path)
            }
        }
        check("tsxReaderExplicitMode", true)
        _ = run.checkReader()
        let profileTitle = run.controller.selfTestProfileTitle
        let profileMenu = run.controller.selfTestProfileMenuTitles.joined(separator: " ")
        check(
            "profileHasNoCargo",
            profileTitle.localizedCaseInsensitiveContains("TypeScript")
                && profileTitle.localizedCaseInsensitiveContains("tsconfig")
                && !(profileTitle + profileMenu).localizedCaseInsensitiveContains("features")
                && !profileMenu.localizedCaseInsensitiveContains("edition")
                && profileMenu.contains("Trust This Repository")
        )

        func resolve(_ path: String, _ offset: UInt32) -> [ResolutionCandidate] {
            (try? cold.session.resolve(
                file: cold.session.paths.intern(path), offset: offset, context: cold.context
            )) ?? []
        }
        let chatPath = "components/chat.tsx"
        guard let importOffset = run.offset(
            of: "import { ChatPanel }", name: "ChatPanel", in: chatPath
        ) else {
            run.fail("relative import ChatPanel token offset unavailable")
        }
        let imports = resolve(chatPath, importOffset)
        let importTarget = imports.first.map { cold.session.paths.resolve($0.target.pathID) }
        guard check(
            "fuzzyRelativeResolved",
            importTarget == "components/chat-panel.tsx"
                && imports.first?.certainty == .probable
                && imports.first?.completeness == .partial
        ) else {
            run.fail("fuzzy-relative did not match frozen import binding contract: \(imports)")
        }
        run.report("fuzzy-relative", [
            "file": chatPath,
            "offset": Int(importOffset),
            "resolved": true,
            "target": orNull(importTarget),
            "certainty": imports.map { $0.certainty.rawValue },
        ])

        guard let aliasOffset = run.offset(of: "Card", in: tsxPath) else {
            run.fail("alias import offset unavailable")
        }
        let aliasUnresolved = check(
            "fuzzyAliasUnresolved",
            resolve(tsxPath, aliasOffset).allSatisfy { $0.certainty == .unresolved }
        )
        let cardResult = await model.exactCoordinator.definition(
            file: tsxPath, byteOffset: aliasOffset, generation: cold.context.generation
        )
        let cards: [ExactOverlay.Entry] = if case .completed(let entries) = cardResult { entries } else { [] }
        let cardResolved = check(
            "exactCardDefinition",
            cards.contains { $0.location.file.hasSuffix("components/ui/card.tsx") }
        )
        run.report("alias", [
            "file": tsxPath,
            "offset": Int(aliasOffset),
            "fuzzyUnresolved": aliasUnresolved,
            "exactCardResolved": cardResolved,
            "provider": attribution.provider,
        ])
        guard check(
            "providerMatchesTypeScriptLanguageServer",
            attribution.provider == "typescript-language-server"
        ), aliasUnresolved, cardResolved else {
            run.fail("alias fuzzy should stay unresolved, exact Card must resolve, provider must be typescript-language-server")
        }

        guard check(
            "exactReferences", await run.verifiedEdgeCount(of: sectionSymbol, .references) > 0
        ) else {
            run.fail("TypeScript references unavailable")
        }
        run.report("real-typescript-exact", [
            "provider": attribution.provider,
            "toolVersion": attribution.toolVersion,
            "definitionTargets": cards.count,
            "exactReferences": true,
        ])

        await run.compareSwitchAndReopen(
            tsxPath, language: .typescript, name: "TypeScript",
            configuration: "package.json", kind: "JSON", cold: cold
        )
    }

    func runMixedSelfTest(root: URL) async -> Never {
        let run = LanguageSelfTestRun("mixed", root: root, delegate: self)
        let root = run.root
        func report(_ step: String, _ values: [String: Any]) {
            run.report("MIXED_SELF_TEST_" + step, values.merging(["channel": "mixed"]) { _, new in new })
        }

        let fixedCommit = "457b66e72da1967c2432131a7ff8adc4341eb337"
        func requireFixedCheckout() {
            do {
                let head = try selfTestGit(root, "rev-parse", "HEAD")
                let status = try selfTestGit(
                    root, "status", "--porcelain=v1", "--untracked-files=all", "--ignored=matching"
                )
                guard head == fixedCommit, status.isEmpty else {
                    run.fail("mixed checkout is not a clean \(fixedCommit): HEAD=\(head) \(status)")
                }
            } catch {
                run.fail("mixed git check failed: \(error)")
            }
        }
        requireFixedCheckout()
        let expectedConfigHashes: [String: String] = [
            "pyproject.toml":
                "0c48694c3cc9668d7e062a03e98ab41d53a5b68a7500bd977da826e5f01273e6",
            "uv.lock":
                "562ebad06578ceca1bbcd1888942fcb8bf001340dbd63ce6c4d5737c144dbe4c",
            "crates/qrcode2txt/Cargo.toml":
                "e0079b229039a8a02b440878c4235f6ac05a0c5e6db71b6cf61fcf28eee947a2",
            "tools/model-files-web/tsconfig.json":
                "770b4140bbb581e2dfd9ea9946ffc9c75a1d86ba7d2db5f77c83e37cbdf9d808",
            "tools/model-files-web/package.json":
                "798565f0dc3bcb30375457bd8e003d7c30b14679f0e79bc6a1c50ddd0d63eb6c",
            "tools/model-files-web/package-lock.json":
                "8373619bda0840fb24893976201504404cd0fde71f61621057b529dfc1719d31",
        ]
        do {
            let listed = try selfTestGit(root, "ls-files").split(separator: "\n").map(String.init)
            let counts = sourceCounts(listed)
            guard counts == ["rust": 11, "python": 8, "ts": 22, "tsx": 4, "dts": 1] else {
                run.fail("preflight counts \(counts) mismatch")
            }
            for (path, hash) in expectedConfigHashes {
                guard listed.contains(path),
                      let data = try? Data(contentsOf: run.file(path)),
                      ContentID.sha256(of: data).bytes
                        .map({ String(format: "%02x", $0) }).joined() == hash
                else {
                    run.fail("preflight config hash mismatch \(path)")
                }
            }
        } catch {
            run.fail("mixed git preflight failed: \(error)")
        }

        launch(offscreen: true, measuresIdleFootprint: false)
        let controller = run.controller
        let coordinator = model.exactCoordinator
        let tree = model.relationTree
        let languages: [LanguageID] = [.rust, .python, .typescript]
        func isFull() -> Bool {
            model.snapshotPhase == .fullReady && model.querySessions.count == 3
                && model.projectLanguages == languages
        }
        func profileRoots() -> [LanguageID: String] {
            Dictionary(uniqueKeysWithValues: model.querySessions.map { session, _ in
                (session.analysisProfile.language, session.paths.resolve(session.analysisProfile.projectRoot))
            })
        }
        func statsByLanguage() -> [String: [String: Int]] {
            Dictionary(uniqueKeysWithValues: model.querySessions.map { session, _ in
                (String(describing: session.analysisProfile.language), [
                    "files": sourcePaths(of: session).count,
                    "extracted": session.stats.extractedCount,
                    "reused": session.stats.reusedCount,
                ])
            })
        }

        controller.openProject(root: root)
        var sawFirstPaint = false
        guard await run.wait(30, {
            if model.snapshotPhase == .firstPaint { sawFirstPaint = true }
            return isFull()
        }), sawFirstPaint, model.fileTree?.root.standardizedFileURL == root else {
            run.fail("mixed cold open did not reach firstPaint/fullReady")
        }
        let sessions = model.querySessions
        let coldRoots = profileRoots()
        guard coldRoots == [
            .rust: "crates/qrcode2txt", .python: ".", .typescript: "tools/model-files-web",
        ] else {
            run.fail("mixed profile roots do not match fixed corpus")
        }
        guard Set(sessions.map { $0.0.snapshotID }).count == 1 else {
            run.fail("mixed sessions do not share one snapshot")
        }
        let coldCounts = sourceCounts(sessions.flatMap { sourcePaths(of: $0.0) })
        guard coldCounts == ["rust": 11, "python": 8, "ts": 22, "tsx": 4] else {
            run.fail("mixed counts \(coldCounts) mismatch")
        }
        let coldSnapshotID = sessions[0].0.snapshotID.rawValue.uuidString
        let coldStats = statsByLanguage()
        report("COLD", [
            "passed": true,
            "commit": fixedCommit,
            "languages": languages.map(\.rawValue),
            "root": root.path,
            "sessionSnapshot": coldSnapshotID,
            "treeFileCount": orNull(model.fileTree?.fileCount),
            "counts": coldCounts.merging(["dts": 0]) { old, _ in old },
            "sessions": sessions.map { session, _ in
                [
                    "language": session.analysisProfile.language.rawValue,
                    "files": sourcePaths(of: session).count,
                    "extracted": session.stats.extractedCount,
                    "reused": session.stats.reusedCount,
                    "profileRoot": session.paths.resolve(session.analysisProfile.projectRoot),
                ] as [String: Any]
            },
        ])

        var contentPaths: [String: [String]] = [:]
        var symbolPaths: [String: [String]] = [:]
        for (session, context) in sessions {
            let language = session.analysisProfile.language
            let key = String(describing: language)
            do {
                contentPaths[key] = try await contentSearchHits(
                    session: session,
                    context: context,
                    query: ContentSearchQuery(pattern: "main", caseSensitive: false)
                ).filter { LanguageMode.classify(path: $0, language: language) != nil }
                symbolPaths[key] = try session.searchSymbols(
                    query: "main", limit: 50, boost: SearchBoost(), context: context
                ).map(\.path)
            } catch {
                run.fail("mixed search failed for \(key): \(error)")
            }
        }
        guard contentPaths.values.count(where: { !$0.isEmpty }) >= 2,
              symbolPaths.values.count(where: { !$0.isEmpty }) >= 2
        else {
            run.fail("mixed search did not cover at least two languages")
        }
        report("SEARCH", [
            "passed": true,
            "languageContentMatches": contentPaths.mapValues(\.count),
            "languageSymbolMatches": symbolPaths.mapValues(\.count),
            "contentPaths": contentPaths.mapValues { Array(Set($0)).sorted() },
            "symbolPaths": symbolPaths.mapValues { Array(Set($0)).sorted() },
        ])

        func shows(_ path: String, _ language: LanguageID) -> Bool {
            guard case let .ready(session, _) = model.projectState else { return false }
            return session.analysisProfile.language == language && controller.selfTestShows(run.file(path))
        }
        /// Asks for references and waits for the new tree to hold some.
        func references(at offset: UInt32, timeout: TimeInterval, verified: Bool) async -> [RelationTreeModel.Node] {
            let previousRoot = tree.root
            func edges() -> [RelationTreeModel.Node] {
                verified ? tree.selfTestVerifiedEdges : tree.selfTestEdges
            }
            controller.selfTestReaderRelation(offset: offset, direction: .references)
            _ = await run.wait(timeout) {
                tree.root !== previousRoot && tree.selfTestIsLoaded && !edges().isEmpty
            }
            return tree.root !== previousRoot && tree.selfTestIsLoaded ? edges() : []
        }

        let libraryPath = "crates/qrcode2txt/src/lib.rs"
        let analysisPath = "src/tools/analysis/analysis.py"
        let tokenizerPath = "tools/model-files-web/src/core/tokenizer.ts"
        let appPath = "tools/model-files-web/src/App.tsx"
        let appMode = LanguageMode(language: .typescript, variant: "tsx")
        let readerCases: [(LanguageID, String, LanguageMode, String, Int)] = [
            (.rust, libraryPath, LanguageMode(language: .rust), "from_results", 1),
            (.python, analysisPath, LanguageMode(language: .python), "get_top_tokens", 1),
            (.typescript, tokenizerPath, LanguageMode(language: .typescript), "isRecord", 1),
            (.typescript, appPath, appMode, "loadRepository", 0),
        ]
        var readerOutputs: [[String: Any]] = []
        for (language, path, mode, needle, occurrence) in readerCases {
            controller.openFileForSelfTest(run.file(path))
            let rendering = controller.readerController.textView.renderingCoordinator
            guard await run.wait(60, {
                guard let document = model.tabStrip.activeDocument else { return false }
                return shows(path, language)
                    && document.languageMode == mode
                    && rendering.styledFragmentCount > 0
                    && !document.outlineFacets.isEmpty
                    && !document.foldRegions.isEmpty
            }), let document = model.tabStrip.activeDocument else {
                run.fail("mixed reader did not ready \(path)")
            }
            var edges: [RelationTreeModel.Node] = []
            var contextResolved = false
            if let offset = run.offset(of: needle, in: path, occurrence: occurrence) {
                contextResolved = await model.contextWindow.resolvedCandidate(file: path, offset: offset) != nil
                if contextResolved {
                    edges = await references(at: offset, timeout: 60, verified: false)
                    guard !edges.isEmpty, edges.allSatisfy({ edge in
                        edge.target.flatMap {
                            LanguageMode.classify(path: $0.path, languages: [language])
                        }?.language == language
                    }) else {
                        run.fail("mixed relation foreign for \(path)")
                    }
                }
            }
            // The TSX component may be known by name only.
            guard contextResolved || path == appPath else {
                run.fail("mixed context did not resolve \(path)")
            }
            readerOutputs.append([
                "path": path,
                "mode": mode.variant ?? "base",
                "styled": rendering.styledFragmentCount,
                "outline": document.outlineFacets.count,
                "folds": document.foldRegions.count,
                "activeLanguage": String(describing: language),
                "context": contextResolved,
                "relationEdges": edges.count,
            ])
        }
        report("READER", ["passed": true, "readers": readerOutputs])

        let exactCases: [(LanguageID, String, String, Int, String)] = [
            (.rust, libraryPath, "from_results", 1, "rust-analyzer"),
            (.python, analysisPath, "get_top_tokens", 1, "pyright"),
            (.typescript, tokenizerPath, "inspectTokenizerStructure", 0, "typescript-language-server"),
        ]
        var exactOutputs: [[String: Any]] = []
        for (language, path, needle, occurrence, provider) in exactCases {
            controller.openFileForSelfTest(run.file(path))
            let waitStartedAt = ContinuousClock.now
            guard await run.wait(30, {
                coordinator.readiness == .ready
                    && coordinator.attribution?.provider == provider
                    && shows(path, language)
                    && controller.readerController.displayedBytes != nil
            }), let attribution = coordinator.attribution,
            case let .ready(session, context) = model.projectState else {
                run.fail("mixed exact \(provider) not ready for \(path): \(coordinator.readiness)"
                    + " attribution=\(String(describing: coordinator.attribution?.provider))")
            }
            let readyMS = milliseconds(since: waitStartedAt)
            guard let offset = run.offset(of: needle, in: path, occurrence: occurrence) else {
                run.fail("mixed exact needle unavailable \(path)")
            }
            guard case let .completed(definitions) = await coordinator.definition(
                file: path, byteOffset: offset, generation: context.generation
            ), !definitions.isEmpty else {
                run.fail("mixed exact definition failed for \(path)")
            }
            let edges = await references(at: offset, timeout: 30, verified: true)
            guard !edges.isEmpty else {
                run.fail("mixed exact references empty for \(path)")
            }
            exactOutputs.append([
                "provider": attribution.provider,
                "toolVersion": attribution.toolVersion,
                "definitionCount": definitions.count,
                "verifiedReferenceCount": edges.count,
                "readyMS": readyMS,
                "profileRoot": session.paths.resolve(session.analysisProfile.projectRoot),
            ])
        }
        report("EXACT", ["passed": true, "exact": exactOutputs])

        let historicalCommit = "6cc5b52f9f1bef28b27133155bbb858b2891c829"
        let commitSwitchStarted = ContinuousClock.now
        model.switchToCommit(historicalCommit)
        guard await run.wait(30, { model.currentRevision == historicalCommit && isFull() }) else {
            run.fail("mixed snapshot commit did not reach fullReady")
        }
        let commitSwitchMS = milliseconds(since: commitSwitchStarted)
        let historicalCounts = sourceCounts(model.querySessions.flatMap { sourcePaths(of: $0.0) })
        guard profileRoots() == [.rust: "crates/qrcode2txt", .python: ".", .typescript: "."],
              historicalCounts == ["rust": 11, "python": 9]
        else {
            run.fail("historical snapshot language/profile/counts mismatch "
                + "\(historicalCounts) roots=\(profileRoots())")
        }
        let commitSnapshotID = model.currentSnapshotID!.rawValue.uuidString
        report("SNAPSHOT", [
            "coldSnapshot": coldSnapshotID,
            "commitSnapshot": commitSnapshotID,
            "commit": historicalCommit,
            "switchMS": commitSwitchMS,
            "languages": languages.map { String(describing: $0) },
            "counts": historicalCounts.merging(["ts": 0]) { old, _ in old },
        ])

        let worktreeSwitchStarted = ContinuousClock.now
        model.switchToWorktree()
        guard await run.wait(30, {
            model.currentRevision == nil && isFull() && coordinator.readiness == .ready
        }) else {
            run.fail("worktree switch did not reach ready")
        }
        let worktreeSwitchMS = milliseconds(since: worktreeSwitchStarted)
        guard profileRoots() == coldRoots else {
            run.fail("worktree profile roots did not restore to cold")
        }
        let worktreeSnapshotID = model.currentSnapshotID!.rawValue.uuidString
        report("WORKTREE", [
            "worktreeSnapshot": worktreeSnapshotID,
            "ready": String(describing: coordinator.readiness),
            "switchMS": worktreeSwitchMS,
        ])

        let (_, diff) = await run.compare(
            "crates/qrcode2txt/tests/qrcode_monkey_fixtures.rs", with: historicalCommit
        )
        guard diff.leftLineCount == 62, diff.rightLineCount == 45, diff.changeCount == 17 else {
            run.fail("compare fixed Rust hunk mismatch")
        }
        report("COMPARE", [
            "revision": historicalCommit,
            "leftLineCount": diff.leftLineCount,
            "rightLineCount": diff.rightLineCount,
            "changeCount": diff.changeCount,
            "truncated": diff.truncated,
            "hunkCount": diff.hunks.count,
        ])

        func showsApp() -> Bool {
            model.tabStrip.activeDocument?.languageMode == appMode
                && controller.selfTestShows(run.file(appPath))
        }
        controller.openFileForSelfTest(run.file(appPath))
        guard await run.wait(30, showsApp) else {
            run.fail("checkpoint TSX reader was not active")
        }
        controller.checkpointSessionSynchronously()
        guard let saved = model.loadSessionSnapshot(forProject: root).snapshot,
              saved.languages == languages,
              saved.revision == nil
        else {
            run.fail("checkpoint did not persist the session's languages and revision")
        }
        coordinator.shutdown()
        controller.openProject(root: root, forcingReopen: true)
        guard await run.wait(30, { isFull() && coordinator.readiness == .ready }) else {
            run.fail("hot recent reopen did not reach fullReady")
        }
        let hotStats = statsByLanguage()
        let hotReused = hotStats.values.compactMap { $0["reused"] }.reduce(0, +)
        guard hotReused > 0 else {
            run.fail("hot reopen did not reuse cache")
        }
        let generationBeforeRestore = model.generation
        controller.restoreSession(saved)
        guard await run.wait(30, {
            model.generation != generationBeforeRestore
                && isFull()
                && showsApp()
                && coordinator.readiness == .ready
                && coordinator.attribution?.provider == "typescript-language-server"
        }) else {
            run.fail("checkpoint restore did not reach mixed fullReady")
        }
        recentProjectsStore.clear()
        report("HOT", [
            "savedLanguages": saved.languages.map { String(describing: $0) },
            "hotReused": hotReused,
            "restoreGeneration": model.generation,
            "restoreTSX": true,
        ])

        requireFixedCheckout()
        // Every step above ends the run when it fails.
        let checks = [
            "cold", "search", "reader", "exact", "snapshot", "compare", "hot", "restore", "cleanHead",
        ]
        report("SUMMARY", [
            "passed": true,
            "checks": Dictionary(uniqueKeysWithValues: checks.map { ($0, true) }),
            "coldSnapshot": coldSnapshotID,
            "commitSnapshot": commitSnapshotID,
            "worktreeSnapshot": worktreeSnapshotID,
            "profileRoots": coldRoots.values.sorted(),
            "coldStats": coldStats,
            "hotStats": hotStats,
            "providerVersions": exactOutputs.map { output in
                output.filter { ["provider", "toolVersion", "readyMS"].contains($0.key) }
            },
            "commitSwitchMS": commitSwitchMS,
            "worktreeSwitchMS": worktreeSwitchMS,
        ])
        coordinator.shutdown()
        Self.exitSelfTest(channel: "mixed", status: 0)
    }
}

/// What the language self-tests do alike on their fixed checkouts: open,
/// read, search, compare, switch versions and reopen. A step that fails
/// reports why and ends the process.
@MainActor
private final class LanguageSelfTestRun {
    typealias Opened = (
        session: EngineSession, context: QueryContext, fileCount: Int, previousRevision: String
    )

    let root: URL
    let check = SelfTestChecks()
    private let channel: String
    private let delegate: AppDelegate
    private let model: AppModel
    private let startedAt = ContinuousClock.now

    init(_ channel: String, root: URL, delegate: AppDelegate) {
        self.channel = channel
        self.root = root.standardizedFileURL
        self.delegate = delegate
        model = delegate.model
    }

    var controller: MainWindowController {
        guard let controller = delegate.windowController else { fail("window unavailable") }
        return controller
    }

    private var fileCount: Int { model.fileTree?.fileCount ?? 0 }

    func file(_ path: String) -> URL {
        root.appendingPathComponent(path).standardizedFileURL
    }

    func report(_ step: String, _ values: [String: Any]) {
        AppDelegate.writeJSON(values.merging([
            "step": step, "elapsedMS": milliseconds(since: startedAt),
        ]) { _, new in new })
    }

    func fail(_ error: String) -> Never {
        report("summary", ["channel": channel, "passed": false, "error": error])
        AppDelegate.exitSelfTest(channel: channel, status: 1)
    }

    func wait(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func isReady(_ language: LanguageID) -> Bool {
        guard case let .ready(session, _) = model.projectState else { return false }
        return session.analysisProfile.language == language && model.snapshotPhase == .fullReady
    }

    private var stats: (reused: Int, extracted: Int) {
        guard case let .ready(session, _) = model.projectState else { return (0, 0) }
        return (session.stats.reusedCount, session.stats.extractedCount)
    }

    /// Opens the checkout and checks that the tree lists the whole snapshot
    /// and only files of `language` are indexed.
    func openProject(_ language: LanguageID) async -> Opened {
        controller.openProject(root: root)
        guard await wait(180, {
            if case .failed = model.projectState { return true }
            return isReady(language) && model.fileTree != nil && !model.commitPicker.isLoading
        }), isReady(language),
        case let .ready(session, context) = model.projectState,
        let previousRevision = model.commitPicker.commits.dropFirst().first?.fullSHA
        else {
            fail("\(channel) project or HEAD~1 commit unavailable")
        }
        let onlyLanguageIsIndexed = session.manifest.files.allSatisfy { file in
            let mode = LanguageMode.classify(
                path: session.paths.resolve(file.pathID), language: language
            )
            return file.detectedLanguage == mode?.language
                && session.content(at: file.pathID)?.0.languageMode == mode
        } && session.contentIndexes.keys.allSatisfy { $0.languageMode.language == language }
        let tree = Set(treeFiles(in: model.fileTree?.children ?? []))
        let snapshot = Set(session.manifest.files.filter {
            $0.fileMode == .regular || $0.fileMode == .lfsPointer
        }.map { file(session.paths.resolve($0.pathID)) })
        guard check("treeMatchesSnapshot", tree == snapshot), onlyLanguageIsIndexed else {
            fail("\(channel) workspace/index mismatch: tree=\(tree.count) "
                + "snapshot=\(snapshot.count) onlyLanguageIsIndexed=\(onlyLanguageIsIndexed)")
        }
        return (session, context, tree.count, previousRevision)
    }

    func waitForProvider() async -> ExactAttribution {
        let coordinator = model.exactCoordinator
        guard await wait(90, { coordinator.readiness == .ready }),
              let attribution = coordinator.attribution
        else {
            fail("\(channel) provider missing/unready: \(coordinator.readiness)")
        }
        return attribution
    }

    private func previewsConfiguration(_ path: String, kind: String, bytes: [UInt8]) async -> Bool {
        guard controller.selectFileInSidebar(file(path)) else { return false }
        return await wait(30) {
            let preview = controller.readerController.selfTestPreviewState
            return controller.selfTestShows(file(path))
                && preview.kind == kind
                && preview.renderedText == String(decoding: bytes, as: UTF8.self)
                && model.tabStrip.activeDocument == nil
        }
    }

    func checkWorktreeConfiguration(_ path: String, kind: String, in session: EngineSession) async {
        guard let entry = session.manifest.files.first(where: {
                  session.paths.resolve($0.pathID) == path
              }), entry.detectedLanguage == nil,
              let bytes = try? Array(Data(contentsOf: file(path))),
              ContentID.sha256(of: bytes) == entry.contentID,
              await previewsConfiguration(path, kind: kind, bytes: bytes)
        else { fail("\(channel) configuration preview did not match the worktree snapshot") }
        check("configurationPreviewMatchesWorktree", true)
    }

    private func checkCommitConfiguration(_ path: String, kind: String, in commit: CommitSnapshot) async {
        guard let bytes = try? commit.readBytes(path: path),
              let shown = try? model.documentSource?(file(path)),
              shown == bytes,
              model.fileTree?.selectionPath(for: file(path)) != nil,
              await previewsConfiguration(path, kind: kind, bytes: bytes)
        else { fail("\(channel) configuration preview did not match HEAD~1") }
        check("configurationPreviewMatchesCommit", true)
    }

    /// Finds `name` in `path` by content and by symbol.
    func search(_ name: String, finds path: String, in opened: Opened) async -> SymbolOccurrenceID {
        do {
            let contentHits = try await contentSearchHits(
                session: opened.session,
                context: opened.context,
                query: ContentSearchQuery(pattern: name, caseSensitive: true)
            )
            let symbol = try opened.session.searchSymbols(
                query: name, limit: 20, boost: SearchBoost(), context: opened.context
            ).first { $0.path.hasSuffix(path) }
            guard contentHits.contains(where: { $0.hasSuffix(path) }), let symbol else {
                fail("search did not hit \(path)")
            }
            report("search", ["contentHit": path, "symbolHit": path])
            return symbol.occurrence
        } catch {
            fail("search failed: \(error)")
        }
    }

    func openFile(_ path: String) async {
        guard controller.selectFileInSidebar(file(path)), await wait(30, {
            controller.selfTestShows(file(path))
                && model.tabStrip.activeDocument != nil
                && controller.readerController.textView.renderingCoordinator.styledFragmentCount > 0
        }) else {
            fail("could not open \(path) in reader")
        }
    }

    /// Every part of the open reader has something to show.
    func checkReader() -> [String: Any] {
        let document = model.tabStrip.activeDocument
        let counts = [
            "outlineFacets": document?.outlineFacets.count ?? 0,
            "localBindings": document?.localBindings.count ?? 0,
            "localReferences": document?.referencesByBinding.compactMap(\.count).reduce(0, +) ?? 0,
            "styledFragments":
                controller.readerController.textView.renderingCoordinator.styledFragmentCount,
            "foldRegions": document?.foldRegions.count ?? 0,
        ]
        guard counts.values.allSatisfy({ $0 > 0 }) else {
            fail("Reader/outline/local reference unavailable: \(counts)")
        }
        for name in ["readerOutlineReady", "localReferencesReady", "styledFragmentsReady", "foldRegionsReady"] {
            check(name, true)
        }
        return counts
    }

    /// Where `text`, or `name` inside it, starts in the worktree's `path`.
    func offset(
        of text: String,
        name: String? = nil,
        in path: String,
        occurrence: Int = 0
    ) -> UInt32? {
        guard let source = try? Data(contentsOf: file(path)) else { return nil }
        var start = source.startIndex
        for remaining in stride(from: occurrence, through: 0, by: -1) {
            guard let found = source.range(of: Data(text.utf8), in: start ..< source.endIndex) else {
                return nil
            }
            if remaining == 0 {
                let inner = name.map { source.range(of: Data($0.utf8), in: found) } ?? found
                return inner.map { UInt32($0.lowerBound) }
            }
            start = found.upperBound
        }
        return nil
    }

    func verifiedEdgeCount(
        of symbol: SymbolOccurrenceID,
        _ direction: RelationTreeModel.Direction
    ) async -> Int {
        let tree = model.relationTree
        await tree.setRoot(target: .engine(symbol), direction: direction)?.value
        _ = await wait(60) { tree.selfTestIsLoaded }
        return tree.selfTestVerifiedEdges.count
    }

    /// Compares `path` with `revision`; the right reader must show the commit.
    func compare(
        _ path: String,
        with revision: String
    ) async -> (commit: CommitSnapshot, diff: DiffCore.Result) {
        guard let worktreeBytes = try? Array(Data(contentsOf: file(path))),
              let commit = try? CommitSnapshot(repositoryURL: root, revision: revision),
              let commitBytes = try? commit.readBytes(path: path),
              worktreeBytes != commitBytes
        else {
            fail("compare fixture or HEAD~1 diff unavailable")
        }
        controller.openFileForSelfTest(file(path))
        guard await wait(30, {
            model.selectedFile?.standardizedFileURL == file(path)
                && controller.selfTestShows(file(path))
        }) else {
            fail("compare main reader did not open")
        }
        controller.applyPanelPreset(.compare)
        guard controller.selectCompareCommit(revision) else {
            fail("compare commit picker did not select")
        }
        let right = controller.secondaryReaderController
        guard await wait(60, {
            model.compare.rightRevision == revision
                && model.compare.diff?.hunks.isEmpty == false
                && model.compare.diff?.truncated == false
                && right.displayedBytes != nil
        }), let diff = model.compare.diff else {
            fail("compare HEAD~1 did not finish")
        }
        guard right.displayedBytes == commitBytes else {
            fail("compare right reader mismatch")
        }
        return (commit, diff)
    }

    /// The last half of the Python and TypeScript runs, and their summary.
    func compareSwitchAndReopen(
        _ comparePath: String,
        language: LanguageID,
        name: String,
        configuration: String,
        kind: String,
        cold: Opened
    ) async -> Never {
        let (commit, diff) = await compare(comparePath, with: cold.previousRevision)
        report("compare", [
            "diffHunks": diff.hunks.count,
            "truncated": diff.truncated,
            "rightReaderMatchesCommit": check("compareRightMatchesCommit", true),
            "rightReaderDiffersFromWorktree": check("compareRightDiffers", true),
        ])
        check("compareHunksNonempty", true)

        func finishes(_ step: String, when condition: () -> Bool = { true }) async {
            guard await wait(180, {
                condition() && isReady(language) && model.exactCoordinator.readiness == .ready
            }) else {
                fail("\(step) did not finish \(name)")
            }
            check(step + name, true)
        }
        model.switchToCommit(cold.previousRevision)
        await finishes("switchToCommit") { model.currentRevision != nil }
        let commitStats = stats
        await checkCommitConfiguration(configuration, kind: kind, in: commit)
        model.switchToWorktree()
        await finishes("switchToWorktree") { model.currentRevision == nil }
        let worktreeStats = stats
        report("switch", [
            "commitReused": commitStats.reused,
            "commitExtracted": commitStats.extracted,
            "worktreeReused": worktreeStats.reused,
            "worktreeExtracted": worktreeStats.extracted,
        ])
        func reportReopen(_ step: String) {
            report(step, [
                "fileCount": fileCount, "reused": stats.reused, "extracted": stats.extracted,
            ])
        }
        if language == .typescript {
            controller.retryLastOpenedProject()
            await finishes("retryReopen")
            reportReopen("retry-reopen")
        }

        controller.checkpointSessionSynchronously()
        guard let saved = model.loadSessionSnapshot(forProject: root).snapshot,
              saved.language == language
        else {
            fail("session checkpoint language not \(name)")
        }
        controller.openProject(root: root, forcingReopen: true)
        await finishes("recentReopen")
        let hotStats = stats
        let hotFileCount = fileCount
        guard check("hotReusedPositive", hotStats.reused > 0) else {
            fail("recent reopen did not reuse cache")
        }
        reportReopen("hot-recent")

        let generationBeforeRestore = model.generation
        controller.restoreSession(saved)
        await finishes("sessionRestore") { model.generation != generationBeforeRestore }
        delegate.recentProjectsStore.clear()

        let passed = !check.results.values.contains(false)
        report("summary", [
            "channel": channel,
            "passed": passed,
            "cold": [
                "fileCount": cold.fileCount,
                "reused": cold.session.stats.reusedCount,
                "extracted": cold.session.stats.extractedCount,
            ],
            "hot": [
                "fileCount": hotFileCount,
                "reused": hotStats.reused,
                "extracted": hotStats.extracted,
            ],
            "checks": check.results,
        ])
        AppDelegate.exitSelfTest(channel: channel, status: passed ? 0 : 1)
    }
}

private struct DiffSelfTestTarget {
    let file: URL
    let path: String
    let worktreeBytes: [UInt8]
    let commitBytes: [UInt8]
    let expected: DiffCore.Result
}

/// WebKit's own picture of the page, or what is known about why there is none.
@MainActor
private func nonSourceSelfTestSnapshot(
    of webView: WKWebView
) -> (bitmap: NSBitmapImageRep?, report: [String: Any]) {
    webView.layoutSubtreeIfNeeded()
    webView.displayIfNeeded()
    for _ in 0..<4 { pumpRunLoop() }
    let configuration = WKSnapshotConfiguration()
    configuration.rect = webView.bounds
    configuration.afterScreenUpdates = true
    var result: (image: NSImage?, error: NSError?)?
    webView.takeSnapshot(with: configuration) { image, error in
        result = (image, error as NSError?)
    }
    _ = waitUntil { result != nil }
    if let image = result?.image {
        return (
            image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)),
            ["captureMethod": "WKWebView.takeSnapshot"]
        )
    }
    return (nil, [
        "error": result?.error?.localizedDescription ?? "snapshot timed out",
        "errorDomain": result?.error?.domain ?? "",
        "errorCode": result?.error?.code ?? 0,
        "captureMethod": "none",
        "webViewInWindow": webView.window != nil,
        "webViewHidden": webView.isHiddenOrHasHiddenAncestor,
        "webViewFrameWidth": webView.frame.width,
        "webViewFrameHeight": webView.frame.height,
        "webViewURL": webView.url?.absoluteString ?? "",
        "webViewLoading": webView.isLoading,
        "webViewProgress": webView.estimatedProgress,
    ])
}

private func treeFiles(in nodes: [FileTreeNode]) -> [URL] {
    nodes.flatMap { node in
        node.isDirectory ? treeFiles(in: node.children) : [node.url]
    }
}

/// How many `paths` have each source extension the fixed corpora count.
private func sourceCounts(_ paths: [String]) -> [String: Int] {
    let kinds = [
        ("rust", [".rs"]), ("python", [".py"]), ("dts", [".d.ts"]), ("tsx", [".tsx"]),
        ("ts", [".ts"]), ("js", [".js", ".jsx"]),
    ]
    return paths.reduce(into: [:]) { counts, path in
        if let kind = kinds.first(where: { $0.1.contains(where: path.hasSuffix) }) {
            counts[kind.0, default: 0] += 1
        }
    }
}

/// The files of `session` in its own language.
private func sourcePaths(of session: EngineSession) -> [String] {
    session.manifest.files.map { session.paths.resolve($0.pathID) }.filter {
        LanguageMode.classify(path: $0, language: session.analysisProfile.language) != nil
    }
}

@MainActor
private func contentSearchHits(
    session: EngineSession,
    context: QueryContext,
    query: ContentSearchQuery
) async throws -> [String] {
    var paths: [String] = []
    for try await batch in try session.search(query, context: context) {
        paths += batch.matchesByPath.keys.map(session.paths.resolve)
    }
    return paths
}
