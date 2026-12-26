import AppKit
import CodeInsightCore
import CodeInsightEngine
import CodeInsightExact
import CodeInsightReaderCore
import Foundation
import Testing
@testable import CodeInsightApp
@testable import CodeInsightAppModel

@Suite(.serialized)
struct RelationUXTests {

    @MainActor
    @Test
    func relationsFreezePublishedLocationsIntoAReadingSetInProducerOrder() async throws {
        let fixture = try await makeRelationUXFixture()
        defer { fixture.close() }
        var captured: (String, [ReadingSetExcerpt], [String])?
        fixture.controller.onOpenReadingSet = { captured = ($0, $1, $2) }
        let button = fixture.controller.readingSetButton

        #expect(button.title == CodeInsightApp.localized("relation.freeze"))
        #expect(button.isEnabled)
        #expect(button.accessibilityLabel() == CodeInsightApp.localized("relation.freeze.title"))
        fixture.controller.openAsReadingSet(nil)
        let result = try #require(captured)
        #expect(result.0 == "subject")
        #expect(result.1.map(\.symbol).first == "first")
        #expect(result.1.allSatisfy { !$0.sourceText.isEmpty })
        #expect(result.1.allSatisfy {
            $0.contentID.algorithm == 1 && $0.contentID.bytes.count == 32
        })
        #expect(result.1.first?.inspector.auditRows.map(\.label) == [
            "Source", "Content", "Captured at",
        ])
        #expect(result.1.first?.inspector.availabilityBody.contains("at capture") == true)
        #expect(result.2.isEmpty)

        let display = try #require(result.1.first?.inspector)
        fixture.controller.showFrozenInspector(display)
        #expect(fixture.controller.isInspectorFrozen)
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(CodeInsightApp.localized("relation.capture")))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(display.nodeTitle))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(display.availabilityBody))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(display.environmentBody))
        #expect(!fixture.controller.inspectorView.selfTestVisibleText.contains {
            $0.localizedCaseInsensitiveContains("snapshot")
        })
        #expect(fixture.controller.inspectorView.selfTestAccessibility.0
            == CodeInsightApp.localizedFormat("relation.inspector.node.capture", display.nodeTitle))

        fixture.model.updateProjectState(.empty)
        #expect(await relationTestWaitUntil("inspector leaves with the project") {
            !fixture.controller.isInspectorFrozen && !fixture.controller.isInspectorShown
        })
        // The frozen excerpt remains valid, but a departed project must
        // not leave its inspector visible in the next project's window.
        #expect(!fixture.controller.isInspectorFrozen)
        #expect(!fixture.controller.isInspectorShown)
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(CodeInsightApp.localized("relation.capture")))
    }

    @MainActor
    @Test
    func relationsReportTheFiftyExcerptCapWithoutReorderingSeeds() async throws {
        let fixture = try await makeRelationUXFixture(
            includesExactMatch: false,
            possibleMatchCount: 55
        )
        defer { fixture.close() }
        var captured: (String, [ReadingSetExcerpt], [String])?
        fixture.controller.onOpenReadingSet = { captured = ($0, $1, $2) }

        fixture.controller.openAsReadingSet(nil)

        let result = try #require(captured)
        #expect(result.1.count == 50)
        #expect(result.1.prefix(3).map(\.symbol) == [
            "first", "second", "possible2",
        ])
        #expect(result.2 == Array(
            repeating: CodeInsightApp.localized("relation.skip.cap"),
            count: 5
        ))
    }

    @MainActor
    @Test
    func relationsExcerptCapCountsOnlyShownExcerpts() async throws {
        let fixture = try await makeRelationUXFixture(
            includesExactMatch: false,
            possibleMatchCount: 55,
            capturedSourceAvailable: false
        )
        defer { fixture.close() }
        var captured: (String, [ReadingSetExcerpt], [String])?
        fixture.controller.onOpenReadingSet = { captured = ($0, $1, $2) }

        fixture.controller.openAsReadingSet(nil)

        // Skipped nodes show nothing, so they must not use up the cap.
        let result = try #require(captured)
        #expect(result.1.isEmpty)
        #expect(!result.2.isEmpty)
        #expect(result.2.allSatisfy {
            $0 == CodeInsightApp.localized("relation.skip.source")
        })
    }

    @MainActor
    @Test
    func relationsOpenAnEmptyReadingSetWithEverySourceSkipReason() async throws {
        let fixture = try await makeRelationUXFixture(
            capturedSourceAvailable: false
        )
        defer { fixture.close() }
        var captured: (String, [ReadingSetExcerpt], [String])?
        fixture.controller.onOpenReadingSet = { captured = ($0, $1, $2) }

        fixture.controller.openAsReadingSet(nil)

        let result = try #require(captured)
        #expect(result.1.isEmpty)
        #expect(!result.2.isEmpty)
        #expect(result.2.allSatisfy {
            $0 == CodeInsightApp.localized("relation.skip.source")
        })
    }

    @MainActor
    @Test
    func resolutionInspectorMatchesProgressiveDisclosureAndAX() async throws {
        let fixture = try await makeRelationUXFixture()
        defer { fixture.close() }
        var opens = 0
        fixture.controller.onOpen = { _ in opens += 1 }

        #expect(fixture.controller.selfTestClickBadge(titled: "first"))
        #expect(await relationTestWaitUntil("inspector visible") { fixture.controller.isInspectorShown })
        await pumpRunLoop() // negative check below: a stray open must have time to arrive
        let text = fixture.controller.inspectorView.selfTestVisibleText
        let accessibility = fixture.controller.inspectorView.selfTestAccessibility
        #expect(fixture.controller.isInspectorShown)
        #expect(fixture.controller.inspectButton.title == CodeInsightApp.localized("relation.inspector"))
        #expect(opens == 0)
        #expect(text.contains(CodeInsightApp.localized("relation.inspector.source")))
        #expect(text.contains("VERIFICATION"))
        #expect(text.contains(CodeInsightApp.localized("relation.inspector.availability")))
        #expect(text.contains { $0.contains("Candidate generation was complete") })
        #expect(text.contains { $0.contains("The exact provider returned this target") })
        #expect(text.contains { $0.contains("Safe") })
        #expect(fixture.controller.inspectorView.auditStack.isHidden)
        #expect(text.contains(CodeInsightApp.localized("relation.audit.show")))
        #expect(accessibility.0 == CodeInsightApp.localizedFormat("relation.inspector.node", "first"))
        #expect(accessibility.1.contains("Verified"))
        #expect(accessibility.2 == NSAccessibility.Role.group.rawValue)
        #expect(accessibility.3 == false)
        let listFrame = fixture.controller.listPane.frameInWindow
        let inspectorFrame = fixture.controller.inspectorView.frameInWindow
        #expect(listFrame.width > 0 && inspectorFrame.width > 0)
        #expect(listFrame.intersection(inspectorFrame).isEmpty)
        if let directory = ProcessInfo.processInfo.environment[
            "CODEINSIGHT_M10_CAPTURE_DIR"
        ] {
            for (name, selection) in [
                ("light", ReaderSettings.Theme.light),
                ("dark", ReaderSettings.Theme.dark),
                ("si-classic", ReaderSettings.Theme.siClassic),
            ] {
                var settings = ReaderSettings()
                settings.theme = selection
                fixture.controller.apply(settings: settings)
                fixture.controller.view.layoutSubtreeIfNeeded()
                try capturePNG(
                    fixture.controller.view,
                    at: URL(fileURLWithPath: directory)
                        .appendingPathComponent(
                            "resolution-inspector-\(name).png"
                        )
                )
            }
        }

        fixture.controller.inspectorView.toggleAudit(nil)
        #expect(!fixture.controller.inspectorView.auditStack.isHidden)
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(CodeInsightApp.localized("relation.audit.hide")))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains("Source"))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains("Content"))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains("Captured at"))
        #expect(!fixture.controller.inspectorView.selfTestVisibleText.contains("Snapshot"))
        let openListWidth = fixture.controller.listPane.frameInWindow.width
        fixture.controller.hideInspector()
        #expect(!fixture.controller.isInspectorShown)
        #expect(fixture.controller.listPane.frameInWindow.width > openListWidth * 1.8)
        #expect(fixture.controller.selfTestPressKey(34, "i", .command))
        #expect(fixture.controller.isInspectorShown)
        #expect(abs(
            fixture.controller.listPane.frameInWindow.width - openListWidth
        ) <= 1)
        #expect(opens == 0)
    }

    @MainActor
    @Test
    func correctedCandidateOnlyNavigatesThroughExplicitInspectorAction()
        async throws
    {
        let fixture = try await makeRelationUXFixture(
            includesExactMatch: false,
            expandPossible: false,
            exactResolver: { _, _, _, _ in
                .completed([
                    relationUXExactEntry(file: "main.rs", byteOffset: 3),
                ])
            }
        )
        defer { fixture.close() }
        #expect(fixture.controller.selfTestExpandPossibleMatches())
        try #require(await relationTestWaitUntil(
            "corrected candidates are published"
        ) {
            fixture.controller.selfTestCell(for: fixture.controller.group(.corrected))?.selfTestTitleAndCount
                == [CodeInsightApp.localized("relation.corrected.show"), "2"]
        })
        #expect((fixture.model.root?.children ?? []).filter {
            $0.kind == .group && $0.candidateGroup != nil
        }.count <= 2)
        var opens: [String] = []
        fixture.controller.onOpen = { opens.append($0.title) }

        let corrected = try #require(fixture.controller.group(.corrected))
        fixture.controller.outlineView.expandItem(corrected)
        #expect(fixture.controller.selfTestSelect(
            try #require(corrected.children?.first { $0.title == "first" })))
        #expect(opens.isEmpty)
        fixture.controller.openSelection(fixture.controller.outlineView)
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(
            "VERIFICATION CONFLICT"
        ))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains(
            CodeInsightApp.localized("relation.former.open")
        ))
        fixture.controller.openSelection(fixture.controller.outlineView)
        #expect(opens.isEmpty)
        fixture.controller.inspectorView.onOpenFormerCandidate?()
        #expect(opens == ["first"])

        let provider = try #require(fixture.model.root?.children?.first {
            $0.kind == .edge && $0.certainty == .exact
        })
        #expect(provider.modifiers.contains("corrected 2"))
        #expect(fixture.controller.selfTestClickBadge(titled: provider.title))
        #expect(fixture.controller.inspectorView.selfTestVisibleText.contains {
            $0.contains("replaced earlier source candidates: first, second")
        })
    }

    @MainActor
    @Test
    func ambiguityTrapInspectorSeparatesCandidateAndResultSetCompleteness()
        async throws
    {
        let exactGate = RelationLoadGate()
        let fixture = try await makeRelationUXFixture(
            direction: .calls,
            includesExactMatch: false,
            blockedExactLoad: exactGate,
            expandPossible: false,
            sourceResultIsTruncated: true,
            usesMethodNameOnlyEvidence: true
        )
        defer {
            Task { await exactGate.release() }
            fixture.close()
        }
        try #require(await relationTestWaitUntil("trap candidate is visible") {
            fixture.controller.group(.possible)?.title
                == "Show 2 possible matches"
        })
        #expect(fixture.controller.selfTestExpandPossibleMatches())
        #expect(fixture.controller.selfTestClickBadge(titled: "first"))
        let text = fixture.controller.inspectorView.selfTestVisibleText.joined(separator: " ")
        let accessibility = try #require(
            fixture.controller.selfTestCell(titled: "first")?.selfTestAccessibility
        )
        #expect(accessibility.value.contains("Inferred"))
        #expect(!accessibility.value.contains("Verified"))
        #expect(accessibility.value.contains("name match only"))
        #expect(text.contains("Matched by method name only"))
        #expect(text.contains("Candidate generation was complete"))
        #expect(text.contains("source relation result set was truncated"))
        #expect(text.contains("Exact verification is in progress"))
        #expect(!text.localizedCaseInsensitiveContains("unique target"))
    }

    @MainActor
    @Test
    func relationReferenceGeometryReadsDoNotForceLayout() async throws {
        let fixture = try await makeRelationUXFixture()
        defer { fixture.close() }
        let contentSize = NSSize(width: 1_600, height: 1_000)
        fixture.window.contentView?.setFrameSize(contentSize)
        fixture.controller.view.setFrameSize(contentSize)
        fixture.controller.view.layoutSubtreeIfNeeded()
        fixture.window.displayIfNeeded()
        await pumpRunLoop()
        let contentBounds = fixture.controller.view.bounds
        let layoutPassesBeforeReads = fixture.controller.layoutPassCount
        let visibleRect = fixture.controller.selfTestVisibleRect
        let verifiedRows = fixture.controller.selfTestVisibleEdgeFrames(
            inGroup: "Exact"
        )
        let verifiedFrame = try #require(verifiedRows.first)
        let disclosureFrame = fixture.controller.rowFrame(of: fixture.controller.group(.possible))
        let badge = try #require(fixture.controller.selfTestCell(titled: "first")).badge
        let badgeFrame = badge.convert(badge.bounds, to: fixture.controller.outlineView)
        let badgeLabelFrame = badge.convert(badge.label.frame, to: fixture.controller.outlineView)
        let panelDoesNotOverlapControl = fixture.controller.scrollView.frameInWindow
            .selfTestIsApart(from: fixture.controller.directionControl.frameInWindow)
        let layoutPassesAfterReads = fixture.controller.layoutPassCount
        #expect(contentBounds.size == contentSize)
        #expect(verifiedFrame.width > 0 && verifiedFrame.height > 0)
        #expect(verifiedFrame.height == 44)
        #expect(disclosureFrame.width > 0 && disclosureFrame.height > 0)
        #expect([verifiedFrame, disclosureFrame, badgeFrame].allSatisfy {
            $0.width > 0 && $0.height > 0 && visibleRect.contains($0)
        })
        #expect(verifiedFrame.contains(badgeFrame))
        #expect((6...10).contains(badgeFrame.width - badgeLabelFrame.width))
        #expect(abs(badgeLabelFrame.minY - badgeFrame.minY - 1) <= 0.5)
        #expect(abs(badgeFrame.maxY - badgeLabelFrame.maxY - 1) <= 0.5)
        #expect(badge.layer?.cornerRadius == 4)
        #expect(verifiedFrame.maxX - badgeFrame.maxX >= 10)
        #expect(verifiedFrame.intersection(disclosureFrame).isEmpty)
        #expect(panelDoesNotOverlapControl)
        #expect(layoutPassesAfterReads == layoutPassesBeforeReads)
    }

    @MainActor
    @Test
    func relationPossibleMatchesAreCollapsedThenExpandInPlace() async throws {
        let fixture = try await makeRelationUXFixture(
            includesExactMatch: false,
            expandPossible: false
        )
        defer { fixture.close() }

        #expect(
            fixture.controller.group(.possible)?.title
                == "Show 2 possible matches"
        )
        #expect(
            fixture.controller.selfTestCell(for: fixture.controller.group(.possible))?.selfTestTitleAndCount
                == [CodeInsightApp.localized("relation.possible.show"), "2"]
        )
        #expect(
            fixture.controller.selfTestVisibleEdgeTitles(inGroup: "Possible")
                .isEmpty
        )
        #expect(fixture.controller.selfTestExpandPossibleMatches())
        #expect(
            fixture.controller.selfTestVisibleEdgeTitles(inGroup: "Possible")
                == ["first", "second"]
        )
        let visibleText = fixture.controller.selfTestVisibleText()
            .joined(separator: "\n")
        #expect(!visibleText.contains("Probable"))
        #expect(!visibleText.split(separator: "\n").contains("Strong"))
        #expect(!visibleText.split(separator: "\n").contains("Possible"))
        #expect(relationEdges(in: fixture.model.root).allSatisfy {
            !$0.isExpandable && $0.children?.isEmpty == true
        })
    }

    @MainActor
    @Test
    func relationPossibleExpansionStartsExactValidationOnDemand() async throws {
        var definitionRequests = 0
        let fixture = try await makeRelationUXFixture(
            includesExactMatch: false,
            expandPossible: false,
            exactResolver: { file, offset, _, _ in
                definitionRequests += 1
                return .completed([
                    relationUXExactEntry(file: file, byteOffset: offset),
                ])
            }
        )
        defer { fixture.close() }

        #expect(definitionRequests == 0)
        #expect(fixture.controller.selfTestExpandPossibleMatches())
        let validated = await waitUntil { definitionRequests == 2 }

        #expect(validated)
        #expect(definitionRequests == 2)
    }

    @MainActor
    @Test
    func relationPossibleValidationFollowsTheVisibleViewportInBatches()
        async throws
    {
        var requestedOffsets: [UInt32] = []
        let fixture = try await makeRelationUXFixture(
            includesExactMatch: false,
            expandPossible: false,
            possibleMatchCount: 64,
            exactResolver: { file, offset, _, _ in
                requestedOffsets.append(offset)
                return .completed([
                    relationUXExactEntry(file: file, byteOffset: offset),
                ])
            }
        )
        defer { fixture.close() }
        let possible = try #require(fixture.model.root?.children?.first {
            $0.kind == .group && $0.title == "Show 64 possible matches"
        }?.children)
        let firstBatchOffsets = Set(
            possible.prefix(RelationTreeModel.possibleValidationBatchSize)
                .compactMap { $0.target?.byteOffset }
        )

        #expect(requestedOffsets.isEmpty)
        #expect(fixture.controller.selfTestExpandPossibleMatches())
        _ = await relationTestWaitUntil("first possible-match batch requested") {
            requestedOffsets.count >= RelationTreeModel.possibleValidationBatchSize
        }
        #expect(
            requestedOffsets.count
                == RelationTreeModel.possibleValidationBatchSize
        )
        #expect(Set(requestedOffsets) == firstBatchOffsets)
        #expect(requestedOffsets.count < possible.count)

        _ = await relationTestWaitUntil("validated matches leave the possible group") {
            fixture.model.root?.children?.first {
                $0.kind == .group
                    && $0.title.hasSuffix("possible matches")
            }?.children?.count == possible.count - requestedOffsets.count
        }
        let remainingPossible = try #require(fixture.model.root?.children?.first {
            $0.kind == .group
                && $0.title.hasSuffix("possible matches")
        }?.children)
        #expect(remainingPossible.count == possible.count - requestedOffsets.count)
        #expect(fixture.controller.selfTestExpandPossibleMatches())
        await pumpRunLoop()
        #expect(fixture.controller.selfTestScrollPossibleMatchToVisible(
            at: remainingPossible.count - 1
        ))
        _ = await relationTestWaitUntil("scrolled possible matches requested") {
            requestedOffsets.count >= possible.count
        }
        print(
            "possible viewport requests first="
                + "\(RelationTreeModel.possibleValidationBatchSize)"
                + " afterScroll=\(requestedOffsets.count)"
        )
        #expect(requestedOffsets.count == possible.count)
        #expect(Set(requestedOffsets).count == possible.count)
    }

    @MainActor
    @Test
    func relationOutlineKeyboardPreservesReferenceConsumptionRules()
        async throws
    {
        let references = try await makeRelationUXFixture(
            includesExactMatch: false
        )
        defer { references.close() }
        var referenceSelections: [String] = []
        var referenceOpens: [(String, UInt32)] = []
        references.model.onSelect = { referenceSelections.append($0.title) }
        references.controller.onOpen = {
            if let target = $0.target {
                referenceOpens.append((target.path, target.byteOffset))
            }
        }
        #expect(references.controller.selfTestSelectEdge(titled: "first"))
        referenceSelections.removeAll()
        referenceOpens.removeAll()
        let notificationsBeforeArrow =
            references.controller.outlineView.accessibilityNotificationCount

        #expect(references.controller.selfTestPressKey(125))
        #expect(references.controller.selfTestSelectedEdgeTitle == "second")
        #expect(referenceSelections == ["second"])
        #expect(referenceOpens.map(\.1) == [references.secondLocation.byteOffset])
        #expect(
            references.controller.outlineView.lastAccessibilityNotification == .selectedRowsChanged
        )
        #expect(
            references.controller.outlineView.accessibilityNotificationCount
                == notificationsBeforeArrow + 1
        )

        referenceOpens.removeAll()
        #expect(references.controller.selfTestPressKey(36))
        #expect(referenceOpens.map(\.1) == [references.secondLocation.byteOffset])
        #expect(references.controller.selfTestPressKey(126))
        #expect(references.controller.selfTestSelectedEdgeTitle == "first")

        let symbols = try await makeRelationUXFixture(
            direction: .calls,
            includesExactMatch: false
        )
        defer { symbols.close() }
        var symbolSelections: [String] = []
        var symbolOpens: [(String, UInt32)] = []
        symbols.model.onSelect = { symbolSelections.append($0.title) }
        symbols.controller.onOpen = {
            if let target = $0.target {
                symbolOpens.append((target.path, target.byteOffset))
            }
        }
        #expect(symbols.controller.selfTestSelectEdge(titled: "first"))
        symbolSelections.removeAll()
        symbolOpens.removeAll()

        #expect(symbols.controller.selfTestPressKey(125))
        #expect(symbols.controller.selfTestSelectedEdgeTitle == "second")
        #expect(symbolSelections == ["second"])
        #expect(symbolOpens.isEmpty)
        #expect(symbols.controller.selfTestPressKey(36))
        #expect(symbols.controller.selfTestPressKey(76))
        #expect(symbolOpens.map(\.1) == [
            symbols.secondLocation.byteOffset,
            symbols.secondLocation.byteOffset,
        ])
    }

    @MainActor
    @Test
    func relationViewDoesNotPublishRowsFromACancelledReferenceLoad()
        async throws
    {
        let gate = RelationLoadGate()
        let fixture = try await makeRelationUXFixture(
            includesExactMatch: false,
            blockedSubjectLoad: gate
        )
        defer { fixture.close() }
        try #require(await relationTestWaitUntil("await gate.started") { await gate.started })
        let staleRoot = try #require(fixture.model.root)
        var treeChanges = 0
        fixture.controller.onTreeChange = { treeChanges += 1 }

        fixture.controller.setRoot(
            target: .engine(fixture.firstSymbol),
            direction: .calls
        )
        try #require(await relationTestWaitUntil("fixture.model.root?.title == \"first\" && fixture.controller.selfTestVisibleEdgeTitles( inGroup: \"Strong\" ) == [\"first\", \"second\"]") {
            fixture.model.root?.title == "first"
                && fixture.model.root?.children?.contains {
                    $0.kind == .loading
                } == false
                && fixture.controller.selfTestVisibleEdgeTitles(
                    inGroup: "Strong"
                ) == ["first", "second"]
        })
        await pumpRunLoop()
        let changesBeforeStaleReturn = treeChanges
        await gate.release()
        try #require(await relationTestWaitUntil("await gate.finished") { await gate.finished })
        await pumpRunLoop()
        try? await Task.sleep(for: .milliseconds(500))
        _ = staleRoot.children

        #expect(fixture.model.root?.title == "first")
        #expect(
            fixture.controller.selfTestVisibleEdgeTitles(inGroup: "Strong")
                == ["first", "second"]
        )
        #expect(
            fixture.controller.selfTestVisibleEdgeTitles(
                inGroup: "References"
            ).contains("stale-reference") == false
        )
        #expect(treeChanges == changesBeforeStaleReturn)
    }

    @MainActor
    @Test
    func relationIncrementalPublicationReloadsOnlyTheChangedNode() async throws {
        let heuristic = RelationLoadGate()
        let exact = RelationLoadGate()
        let fixture = try await makeRelationUXFixture(
            direction: .calls,
            blockedSubjectLoad: heuristic,
            blockedExactLoad: exact
        )
        defer { fixture.close() }
        try #require(await relationTestWaitUntil(
            "heuristic and root Exact relation loads have both started"
        ) {
            let heuristicStarted = await heuristic.started
            let exactStarted = await exact.started
            return heuristicStarted && exactStarted
        })
        await pumpRunLoop()
        let wholeReloadsBeforeBatch = fixture.controller.wholeTreeReloadCount
        let nodeReloadsBeforeBatch = fixture.controller.nodeReloadCount

        await exact.release()
        let exactPublished = await relationTestWaitUntil(
            "the exact-first relation batch is visible"
        ) {
            fixture.controller.selfTestVisibleEdgeTitles(inGroup: "Exact")
                == ["first"]
        }
        let wholeReloadsAfterBatch = fixture.controller.wholeTreeReloadCount
        let nodeReloadsAfterBatch = fixture.controller.nodeReloadCount
        let selectedFirstBatchRow = exactPublished
            && fixture.controller.selfTestSelectEdge(titled: "first")
        await heuristic.release()
        try #require(await relationTestWaitUntil(
            "the heuristic relation load has finished"
        ) {
            await heuristic.finished
        })
        try #require(await relationTestWaitUntil(
            "all relation batches have finished loading"
        ) {
            fixture.model.root?.children?.contains {
                $0.kind == .loading
            } == false
        })
        await pumpRunLoop()

        #expect(exactPublished)
        #expect(wholeReloadsAfterBatch == wholeReloadsBeforeBatch)
        #expect(nodeReloadsAfterBatch == nodeReloadsBeforeBatch + 1)
        #expect(selectedFirstBatchRow)
        #expect(fixture.controller.selfTestSelectedEdgeTitle == "first")
        #expect(fixture.controller.wholeTreeReloadCount == wholeReloadsAfterBatch)
    }
}

@MainActor
@Test
func relationReferenceSingleClicksNavigateEachLocationOnce() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    let a = fixture.root.appendingPathComponent("a.rs")
    let b = fixture.root.appendingPathComponent("b.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    fixture.controller.openInNewTab(a)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == a.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == a.standardizedFileURL
    })
    fixture.controller.openInNewTab(b)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == b.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == b.standardizedFileURL
    })
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    #expect(fixture.controller.model.tabStrip.tabs.count == 3)

    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .references
    )
    try #require(await relationTestWaitUntil("reference rows are loaded") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
            && referenceEdge(path: "b.rs", in: fixture.model) != nil
    })
    #expect(fixture.controller.relationController.selfTestExpandPossibleMatches())
    try #require(await relationTestWaitUntil("reference rows are visible") {
        fixture.controller.relationController.selfTestVisibleEdgeTitles(
            inGroup: "References"
        ).count >= 2
    })
    let first = try #require(referenceEdge(path: "a.rs", in: fixture.model))
    let second = try #require(referenceEdge(path: "b.rs", in: fixture.model))
    let originalOnSelect = fixture.model.relationTree.onSelect
    var selectionCount = 0
    fixture.model.relationTree.onSelect = { node in
        selectionCount += 1
        originalOnSelect(node)
    }
    defer { fixture.model.relationTree.onSelect = originalOnSelect }

    for (index, edge, file, bytes) in [
        (0, first, a, Array(fixture.aSource.utf8)),
        (1, second, b, Array(fixture.bSource.utf8)),
    ] {
        let beforeNavigation = fixture.model.navigationGeneration
        #expect(fixture.controller.relationController.selfTestSelectEdge(titled: edge.title))
        try #require(await relationTestWaitUntil("fixture.model.selectedFile?.standardizedFileURL == file.standardizedFileURL && fixture.model.selectedByteOffset == edge.target?.byteOffset && fixture.controller.readerController.displayedFile?.standardizedFileURL == file.standar...") {
            fixture.model.selectedFile?.standardizedFileURL == file.standardizedFileURL
                && fixture.model.selectedByteOffset == edge.target?.byteOffset
                && fixture.controller.readerController.displayedFile?.standardizedFileURL
                    == file.standardizedFileURL
                && fixture.controller.readerController.displayedBytes == bytes
        })
        await pumpRunLoop()
        #expect(fixture.model.navigationGeneration == beforeNavigation + 1)
        #expect(selectionCount == index + 1)
        #expect(fixture.controller.model.tabStrip.tabs.count == 3)
        #expect(
            fixture.controller.model.tabStrip.activeTab?.fileURL?.standardizedFileURL
                == file.standardizedFileURL
        )
    }
}

@MainActor
@Test
func mixedProjectUnsupportedLanguageFileUsesTextPreviewWithoutActiveLanguageFallback()
    async throws
{
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("main is displayed") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
            && fixture.controller.readerController.displayedBytes
                == Array(fixture.mainSource.utf8)
    })

    let plainText = "class Notes { String plain = \"plain\"; }\n"
    let unsupported = fixture.root.appendingPathComponent("Notes.java")
    try plainText.write(to: unsupported, atomically: true, encoding: .utf8)
    fixture.controller.navigate(to: unsupported)
    #expect(fixture.model.selectedFile?.standardizedFileURL
        == unsupported.standardizedFileURL)
    #expect(fixture.model.languageMode(for: unsupported) == nil)
    #expect(fixture.controller.readerController.displayedFile?.standardizedFileURL
        == unsupported.standardizedFileURL)
    #expect(fixture.controller.readerController.displayedBytes == nil)
    #expect(fixture.controller.readerController.selfTestPlaceholderText == nil)
    #expect(fixture.controller.readerController.selfTestPreviewState.kind == "Java")
    #expect(fixture.controller.readerController.selfTestPreviewState.renderedText == plainText)

    // JavaScript, not analysed, reads in the source reader as `.javascript`,
    // never as the active Rust.
    let script = "const notes = \"plain\";\n"
    let javaScript = fixture.root.appendingPathComponent("notes.js")
    try script.write(to: javaScript, atomically: true, encoding: .utf8)
    fixture.controller.navigate(to: javaScript)
    #expect(fixture.model.languageMode(for: javaScript) == LanguageMode(language: .javascript))
    #expect(fixture.controller.readerController.displayedBytes == Array(script.utf8))
    #expect(fixture.controller.readerController.selfTestPreviewState.kind == nil)
}

@MainActor
@Test
func mixedProjectReaderDisplaysFourModesWithTsxVariant() async throws {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightRelationRoute-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try "fn target() {}\n".write(
        to: root.appendingPathComponent("main.rs"),
        atomically: true,
        encoding: .utf8
    )
    try "def target():\n    pass\n".write(
        to: root.appendingPathComponent("lib.py"),
        atomically: true,
        encoding: .utf8
    )
    try "export function target() {}\n".write(
        to: root.appendingPathComponent("a.ts"),
        atomically: true,
        encoding: .utf8
    )
    try "export const button = <div />\n".write(
        to: root.appendingPathComponent("b.tsx"),
        atomically: true,
        encoding: .utf8
    )
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.environment = hermeticGitEnvironment
    process.arguments = ["-C", root.path, "init", "-q"]
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        try? FileManager.default.removeItem(at: root)
        throw CocoaError(.fileWriteUnknown)
    }
    let model = AppModel(indexService: ProjectIndexService())
    let controller = MainWindowController(
        model: model,
        settings: ReaderSettings(),
        offscreen: true
    )
    defer {
        controller.close()
        try? FileManager.default.removeItem(at: root)
    }
    await model.openProject(root: root).value
    try #require(await relationTestWaitUntil(
        "mixed project ready"
    ) {
        model.snapshotPhase == .fullReady
            && model.projectLanguages == [.rust, .python, .typescript]
    })

    for (name, source) in [
        ("main.rs", "fn target() {}\n"),
        ("lib.py", "def target():\n    pass\n"),
        ("a.ts", "export function target() {}\n"),
        ("b.tsx", "export const button = <div />\n"),
    ] {
        let file = root.appendingPathComponent(name)
        controller.navigate(to: file)
        try #require(await relationTestWaitUntil("\(name) displays") {
            controller.readerController.displayedFile?.standardizedFileURL
                == file.standardizedFileURL
                && controller.readerController.displayedBytes == Array(source.utf8)
        })
        #expect(model.languageMode(for: file) != nil)
        #expect(controller.readerController.selfTestPlaceholderText == nil)
    }
    #expect(model.languageMode(for: root.appendingPathComponent("a.ts"))
        == LanguageMode(language: .typescript))
    #expect(model.languageMode(for: root.appendingPathComponent("b.tsx"))
        == LanguageMode(language: .typescript, variant: "tsx"))
}

@MainActor
@Test
func sessionCheckpointCapturesTwoAnchorsAndSynchronizesCloseAndLRU() async throws {
    let stateRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightSessionCheckpoint-\(UUID().uuidString)",
        isDirectory: true
    )
    let sessionURL = stateRoot.appendingPathComponent("session.json")
    let fixture = try await makeRelationNavigationFixture(sessionURL: sessionURL)
    let perProjectURL = stateRoot.appendingPathComponent("sessions")
        .appendingPathComponent(
            AppModel.sessionProjectKey(for: fixture.root) + ".json"
        )
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
        try? FileManager.default.removeItem(at: stateRoot)
        #expect(!FileManager.default.fileExists(atPath: perProjectURL.path))
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    let selection = byteOffset(of: "target();", in: fixture.mainSource)
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil(
        "the main document is loaded",
        {
            fixture.controller.readerController.displayedFile?.standardizedFileURL
                == main.standardizedFileURL
                && fixture.model.tabStrip.activeDocument != nil
        }
    ))
    fixture.controller.setReadingPositionForSelfTest(
        scrollByteOffset: 0,
        selectionByteOffset: selection
    )
    await pumpRunLoop()
    fixture.controller.checkpointSessionSynchronously()

    var snapshot = try SessionCodec.decode(
        Data(contentsOf: perProjectURL),
        maximumTabCount: fixture.model.tabStrip.maximumCount,
        dependencyAllowed: { _ in false }
    )
    #expect(snapshot.projectRoot == fixture.root.path)
    #expect(snapshot.revision == nil)
    #expect(snapshot.activeTabOrdinal == 0)
    #expect(snapshot.panelPreset == PanelPresetModel.reading.rawValue)
    let fileTab: SessionCodec.FileTab? = if case .file(let tab) = snapshot.tabs.first {
        tab
    } else {
        nil
    }
    #expect(fileTab?.path == "main.rs")
    #expect(fileTab?.anchorContentID == ContentID.sha256(of: Array(fixture.mainSource.utf8)))
    #expect(fileTab?.scrollAnchor?.byteOffset == 0)
    #expect(fileTab?.selectionAnchor?.byteOffset == selection)
    #expect(fileTab?.selectionAnchor?.byteOffset != fileTab?.scrollAnchor?.byteOffset)

    fixture.model.openReadingSet(
        title: "frozen target",
        excerpts: [],
        skippedReasons: [CodeInsightApp.localized("relation.skip.source")]
    )
    fixture.model.tabStrip.updateActiveReadingSetScroll(37)
    try fixture.model.writeSessionCheckpoint(panelPreset: .reading)
    snapshot = try SessionCodec.decode(
        Data(contentsOf: perProjectURL),
        maximumTabCount: fixture.model.tabStrip.maximumCount,
        dependencyAllowed: { _ in false }
    )
    let readingSet: SessionCodec.ReadingSetTab? = if case .readingSet(let tab) = snapshot.tabs.last {
        tab
    } else {
        nil
    }
    #expect(readingSet?.title == "frozen target")
    #expect(readingSet?.scrollOffset == 37)
    #expect(readingSet?.skippedReasons == [CodeInsightApp.localized("relation.skip.source")])

    fixture.controller.closeActiveTab()
    snapshot = try SessionCodec.decode(
        Data(contentsOf: perProjectURL),
        maximumTabCount: fixture.model.tabStrip.maximumCount,
        dependencyAllowed: { _ in false }
    )
    #expect(snapshot.tabs.count == 1)
    #expect(snapshot.activeTabOrdinal == 0)

    fixture.controller.closeActiveTab()
    for index in 0...fixture.model.tabStrip.maximumCount {
        fixture.controller.openInNewTab(
            fixture.root.appendingPathComponent("generated\(index).rs")
        )
    }
    snapshot = try SessionCodec.decode(
        Data(contentsOf: perProjectURL),
        maximumTabCount: fixture.model.tabStrip.maximumCount,
        dependencyAllowed: { _ in false }
    )
    #expect(snapshot.tabs.count == fixture.model.tabStrip.maximumCount)
    #expect(snapshot.activeTabOrdinal == fixture.model.tabStrip.maximumCount - 1)
    #expect(snapshot.tabs.compactMap { tab -> String? in
        guard case .file(let file) = tab else { return nil }
        return file.path
    } == (1...fixture.model.tabStrip.maximumCount).map { "generated\($0).rs" })

    // An old session may restore a strip of Reading Sets only. The file opened
    // next evicts none of them, and the session still saves.
    let strip = fixture.model.tabStrip
    strip.reset()
    strip.beginRestoredBatch()
    for index in 0..<strip.maximumCount {
        strip.installRestoredReadingSetTab(
            title: "set \(index)", excerpts: [], skippedReasons: [], scrollOffset: nil, activationRank: index)
    }
    strip.endRestoredBatch(activating: 0)
    fixture.controller.openInNewTab(fixture.root.appendingPathComponent("generated0.rs"))
    #expect(strip.readingSetCount == strip.maximumCount)
    snapshot = try SessionCodec.decode(
        Data(contentsOf: perProjectURL),
        maximumTabCount: strip.maximumCount + 1,
        dependencyAllowed: { _ in false }
    )
    #expect(snapshot.tabs.count == strip.maximumCount + 1)
}

@MainActor
@Test
func sessionRestoreRemembersPresetAndDistinctViewportAndSelectionAnchors() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let source = "fn target() {\n" + (0..<180).map { "    // checkpoint \($0)\n" }.joined() + "}\n"
    let file = fixture.root.appendingPathComponent("main.rs")
    try source.write(to: file, atomically: true, encoding: .utf8)
    let scroll = byteOffset(of: "    // checkpoint 90", in: source)
    let selection = scroll + 4
    let snapshot = SessionCodec.Snapshot(
        projectRoot: fixture.root.path,
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: PanelPresetModel.relations.rawValue,
        tabs: [
            .file(.init(
                path: "main.rs",
                anchorContentID: ContentID.sha256(
                    of: Array(source.utf8)
                ),
                scrollAnchor: .init(
                    byteOffset: scroll,
                    line: 92,
                    column: 1,
                    symbolAnchor: "target"
                ),
                selectionAnchor: .init(
                    byteOffset: selection,
                    line: 92,
                    column: 5,
                    symbolAnchor: "target"
                )
            )),
        ]
    )

    fixture.controller.restoreSession(snapshot)
    #expect(await relationTestWaitUntil("restored file, viewport and caret") {
        fixture.model.selectedFile?.standardizedFileURL == file.standardizedFileURL
            && fixture.controller.model.tabStrip.tabs.count == 1
            && fixture.controller.readerController.currentReadingPosition()?.byteOffset == scroll
            && fixture.controller.readerController.textView.selectedByteOffset == selection
    })
    #expect(fixture.model.selectedFile?.standardizedFileURL == file.standardizedFileURL)

    #expect(fixture.controller.panelPreset == .relations)
    #expect(!fixture.controller.isPanelShown(.relations),
            "Restoring a session keeps the stored panel visibility; the preset is only remembered")
    #expect(fixture.controller.model.tabStrip.tabs.count == 1)
    #expect(fixture.controller.model.tabStrip.activeIndex == 0)
    #expect(fixture.controller.readerController.currentReadingPosition()?.byteOffset == scroll)
    #expect(fixture.controller.readerController.textView.selectedByteOffset == selection)
}

@MainActor
@Test
func rightClickRelationsUsePagedContextCandidateInAllDirections() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    let offset = byteOffset(of: "value.close();", in: fixture.mainSource)
        + UInt32("value.".utf8.count)
    fixture.controller.selfTestReaderClick(offset: offset, commandClick: false)
    try #require(await relationTestWaitUntil("fixture.model.contextWindow.candidateCount == 2") {
        fixture.model.contextWindow.candidateCount == 2
    })
    let first = try #require(fixture.model.contextWindow.symbolCandidate?.symbol)
    fixture.model.contextWindow.selectNext()
    let selected = try #require(fixture.model.contextWindow.symbolCandidate?.symbol)
    #expect(selected != first)

    for direction in [
        RelationTreeModel.Direction.callers,
        .calls,
        .implementations,
        .references,
    ] {
        let generation = fixture.model.relationTree.generation
        fixture.controller.handleReaderRelation(offset: offset, direction: direction)
        try #require(await relationTestWaitUntil("fixture.model.relationTree.generation > generation && fixture.model.relationTree.direction == direction") {
            fixture.model.relationTree.generation > generation
                && fixture.model.relationTree.direction == direction
        })
        #expect(fixture.model.relationTree.root?.symbol == selected)
    }
}

@MainActor
@Test
func rightClickRelationReparsesAStaleContextSelection() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    let ambiguousOffset = byteOffset(of: "value.close();", in: fixture.mainSource)
        + UInt32("value.".utf8.count)
    fixture.controller.selfTestReaderClick(
        offset: ambiguousOffset,
        commandClick: false
    )
    try #require(await relationTestWaitUntil("fixture.model.contextWindow.candidateCount == 2") {
        fixture.model.contextWindow.candidateCount == 2
    })
    fixture.model.contextWindow.selectNext()
    let stale = try #require(fixture.model.contextWindow.symbolCandidate?.symbol)
    guard case let .ready(session, context) = fixture.model.projectState else {
        Issue.record("project is not ready")
        return
    }
    let target = try #require(
        session.definitions(of: "target", context: context).first?.0
    )

    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .callers
    )
    try #require(await relationTestWaitUntil("fixture.model.relationTree.root?.symbol == target") {
        fixture.model.relationTree.root?.symbol == target
    })
    #expect(fixture.model.relationTree.root?.symbol == target)
    #expect(fixture.model.relationTree.root?.symbol != stale)
}

@MainActor
@Test
func pinnedRightClickReparsesNewTokenAndReusesDisplayedToken() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    let pinnedOffset = byteOffset(of: "value.close();", in: fixture.mainSource)
        + UInt32("value.".utf8.count)
    fixture.controller.selfTestReaderClick(offset: pinnedOffset, commandClick: false)
    try #require(await relationTestWaitUntil("fixture.model.contextWindow.candidateCount == 2") {
        fixture.model.contextWindow.candidateCount == 2
    })
    fixture.model.contextWindow.selectNext()
    let pinned = try #require(fixture.model.contextWindow.symbolCandidate?.symbol)
    fixture.controller.contextController.selfTestSetPinned(true)
    guard case let .ready(session, context) = fixture.model.projectState else {
        Issue.record("project is not ready")
        return
    }
    let target = try #require(
        session.definitions(of: "target", context: context).first?.0
    )

    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .callers
    )
    try #require(await relationTestWaitUntil("fixture.model.relationTree.root?.symbol == target") {
        fixture.model.relationTree.root?.symbol == target
    })
    #expect(fixture.model.relationTree.root?.symbol == target)
    #expect(fixture.model.relationTree.root?.symbol != pinned)

    fixture.controller.handleReaderRelation(
        offset: pinnedOffset,
        direction: .callers
    )
    try #require(await relationTestWaitUntil("fixture.model.relationTree.root?.symbol != target") {
        fixture.model.relationTree.root?.symbol != target
    })
    #expect(fixture.model.relationTree.root?.symbol == pinned)
    #expect(fixture.model.contextWindow.mode == .pinned)
    #expect(fixture.model.contextWindow.symbolCandidate?.symbol == pinned)
}

@MainActor
@Test
func relationReferenceSingleClickNavigatesWhileContextIsPinned() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    let a = fixture.root.appendingPathComponent("a.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    fixture.controller.selfTestReaderClick(
        offset: byteOffset(of: "target();", in: fixture.mainSource),
        commandClick: false
    )
    try #require(await relationTestWaitUntil("fixture.model.contextWindow.symbolCandidate != nil") { fixture.model.contextWindow.symbolCandidate != nil })
    fixture.controller.contextController.selfTestSetPinned(true)
    let pinnedCandidate = try #require(fixture.model.contextWindow.symbolCandidate)
    let pinnedRequest = fixture.model.contextWindow.requestID

    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .references
    )
    try #require(await relationTestWaitUntil("a.rs reference is loaded") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
    })
    #expect(fixture.controller.relationController.selfTestExpandPossibleMatches())
    try #require(await relationTestWaitUntil("a.rs reference is visible") {
        fixture.controller.relationController.selfTestVisibleEdgeTitles(
            inGroup: "References"
        ).contains { $0.hasPrefix("a.rs:") }
    })
    let edge = try #require(referenceEdge(path: "a.rs", in: fixture.model))
    #expect(fixture.controller.relationController.selfTestSelectEdge(titled: edge.title))
    try #require(await relationTestWaitUntil("fixture.model.selectedFile?.standardizedFileURL == a.standardizedFileURL && fixture.model.selectedByteOffset == edge.target?.byteOffset") {
        fixture.model.selectedFile?.standardizedFileURL == a.standardizedFileURL
            && fixture.model.selectedByteOffset == edge.target?.byteOffset
    })
    await pumpRunLoop()

    #expect(fixture.model.contextWindow.mode == .pinned)
    #expect(fixture.model.contextWindow.requestID == pinnedRequest)
    #expect(fixture.model.contextWindow.symbolCandidate?.symbol == pinnedCandidate.symbol)
    #expect(fixture.model.contextWindow.symbolCandidate?.path == pinnedCandidate.path)
    #expect(
        fixture.model.contextWindow.symbolCandidate?.targetByteOffset
            == pinnedCandidate.targetByteOffset
    )
}

@MainActor
@Test
func relationProgrammaticRootDirectionAndReloadChangesDoNotNavigate() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    let beforeNavigation = fixture.model.navigationGeneration

    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .callers
    )
    try #require(await relationTestWaitUntil("fixture.model.relationTree.root?.title == \"target\" && fixture.model.relationTree.direction == .callers") {
        fixture.model.relationTree.root?.title == "target"
            && fixture.model.relationTree.direction == .callers
    })
    #expect(fixture.model.navigationGeneration == beforeNavigation)

    fixture.controller.relationController.selfTestChangeDirection(.calls)
    try #require(await relationTestWaitUntil("fixture.model.relationTree.root?.title == \"target\" && fixture.model.relationTree.direction == .calls") {
        fixture.model.relationTree.root?.title == "target"
            && fixture.model.relationTree.direction == .calls
    })
    #expect(fixture.model.navigationGeneration == beforeNavigation)

    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .references
    )
    try #require(await relationTestWaitUntil("fixture.model.relationTree.root?.title == \"target\" && referenceEdge(path: \"a.rs\", in: fixture.model) != nil") {
        fixture.model.relationTree.root?.title == "target"
            && referenceEdge(path: "a.rs", in: fixture.model) != nil
    })
    await pumpRunLoop()
    #expect(fixture.model.navigationGeneration == beforeNavigation)
    #expect(fixture.model.selectedFile?.standardizedFileURL == main.standardizedFileURL)
}

@MainActor
@Test
func relationReferenceDoubleClickDoesNotNavigateTwiceAndHistoryReturns() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    let a = fixture.root.appendingPathComponent("a.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .references
    )
    try #require(await relationTestWaitUntil("a.rs reference is loaded") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
    })
    #expect(fixture.controller.relationController.selfTestExpandPossibleMatches())
    try #require(await relationTestWaitUntil("a.rs reference is visible") {
        fixture.controller.relationController.selfTestVisibleEdgeTitles(
            inGroup: "References"
        ).contains { $0.hasPrefix("a.rs:") }
    })
    let edge = try #require(referenceEdge(path: "a.rs", in: fixture.model))
    let relationRoot = try #require(fixture.model.relationTree.root)
    let relationGeneration = fixture.model.relationTree.generation
    let navigationBeforeClick = fixture.model.navigationGeneration
    let historyBeforeClick = fixture.model.navigationHistory.records.count
    #expect(edge.symbol == nil)

    #expect(fixture.controller.relationController.selfTestSelectEdge(titled: edge.title))
    try #require(await relationTestWaitUntil("fixture.model.selectedFile?.standardizedFileURL == a.standardizedFileURL && fixture.model.selectedByteOffset == edge.target?.byteOffset") {
        fixture.model.selectedFile?.standardizedFileURL == a.standardizedFileURL
            && fixture.model.selectedByteOffset == edge.target?.byteOffset
    })
    let navigationAfterSingleClick = fixture.model.navigationGeneration
    let historyAfterSingleClick = fixture.model.navigationHistory.records.count
    #expect(navigationAfterSingleClick == navigationBeforeClick + 1)
    #expect(historyAfterSingleClick == historyBeforeClick + 1)
    #expect(fixture.model.relationTree.root === relationRoot)
    #expect(fixture.model.relationTree.generation == relationGeneration)
    let explanation = try #require(
        fixture.model.activeNavigationRequest?.explanation
    )
    #expect(fixture.model.readingTrail.edges.last?.currentExplanationID
        == explanation.explanationID)
    let recordedEdge = try #require(fixture.model.readingTrail.edges.last)
    #expect(recordedEdge.frozenInspectorDisplay?.nodeTitle == edge.title)
    let recordedDestination = try #require(
        fixture.model.readingTrail.nodes[recordedEdge.to]
    )
    #expect(recordedDestination.jump.contentID != nil)
    #expect(recordedDestination.jump.line > 0)
    #expect(recordedDestination.jump.column > 0)
    #expect(fixture.model.resolutionExplanations.value(
        for: explanation.explanationID
    ) != nil)
    #expect(fixture.controller.canShowResolutionInspector)
    fixture.controller.relationController.hideInspector()
    #expect(!fixture.controller.relationController.isInspectorShown)
    fixture.controller.showResolutionInspector()
    #expect(fixture.controller.relationController.isInspectorShown)
    // The relation jump commits after its content-identity validation task,
    // so the window chrome renders one main-actor hop later than the model.
    fixture.controller.showWindow(nil)
    #expect(await relationTestWaitUntil("trail bar shows both nodes") {
        fixture.controller.window?.displayIfNeeded()
        return fixture.controller.trailView.selfTestIsVisibleInWindow
            && fixture.controller.trailView.breadcrumbTitles.count == 2
    })
    #expect(fixture.controller.trailView.selfTestIsVisibleInWindow)
    #expect(fixture.controller.trailView.breadcrumbTitles.count == 2)
    #expect(fixture.controller.trailView.breadcrumbText.contains("relation"))
    let trailAccessibility = fixture.controller.trailView.selfTestAccessibility
    #expect(trailAccessibility.label == "Reading Trail")
    #expect(trailAccessibility.role == NSAccessibility.Role.group.rawValue)
    let trailFrame = fixture.controller.selfTestTrailBarFrameInContentView
    let contentFrame = fixture.controller.selfTestContentSplitFrameInContentView
    #expect(trailFrame.width > 0 && trailFrame.height >= 24)
    #expect(trailFrame.intersection(contentFrame).isEmpty)
    fixture.controller.trailView.showPopover()
    #expect(fixture.controller.trailView.popover.isShown)
    #expect(Set(fixture.controller.trailView.popoverPaths) == [
        "main.rs", "a.rs",
    ])
    #expect(fixture.controller.trailView.detailText.stringValue.contains("Evidence at navigation"))
    #expect(fixture.controller.trailView.detailText.stringValue.contains("Current evidence"))
    #expect(!fixture.controller.trailView.detailText.stringValue.contains("explanation store"))
    fixture.controller.trailView.popover.close()

    fixture.controller.relationController.openSelection(fixture.controller.relationController.outlineView)
    await pumpRunLoop()
    #expect(fixture.model.navigationGeneration == navigationAfterSingleClick)
    #expect(fixture.model.navigationHistory.records.count == historyAfterSingleClick)
    #expect(fixture.model.relationTree.root === relationRoot)
    #expect(fixture.model.relationTree.generation == relationGeneration)

    fixture.controller.goBack(nil)
    try #require(await relationTestWaitUntil("fixture.model.selectedFile?.standardizedFileURL == main.standardizedFileURL && fixture.controller.readerController.displayedFile?.standardizedFileURL == main.standardizedFileURL") {
        fixture.model.selectedFile?.standardizedFileURL == main.standardizedFileURL
            && fixture.controller.readerController.displayedFile?.standardizedFileURL
                == main.standardizedFileURL
    })
}

@MainActor
@Test
func trailOpensObservedNavigationAsReadingSetWithoutReadingDriftedWorktree()
    async throws
{
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    let a = fixture.root.appendingPathComponent("a.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("main is displayed") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .references
    )
    try #require(await relationTestWaitUntil("a.rs reference is loaded") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
    })
    #expect(fixture.controller.relationController.selfTestExpandPossibleMatches())
    let edge = try #require(referenceEdge(path: "a.rs", in: fixture.model))
    #expect(fixture.controller.relationController.selfTestSelectEdge(titled: edge.title))
    try #require(await relationTestWaitUntil("a.rs is selected") {
        fixture.model.selectedFile?.standardizedFileURL == a.standardizedFileURL
    })

    try "fn drifted() {}\n".write(to: a, atomically: true, encoding: .utf8)
    fixture.model.resolutionExplanations.removeAll()
    // Let the observation-driven render publish the trail before the UI
    // assertions below inspect the popover.
    await pumpRunLoop()
    fixture.controller.trailView.showPopover()
    #expect(fixture.controller.trailView.selectNode(path: "a.rs"))
    let button = fixture.controller.trailView.readingSetButton
    #expect(button.title == "Freeze Path as Reading Set")
    #expect(button.isEnabled)
    #expect(button.accessibilityLabel() == "Freeze Path as Reading Set")
    let layoutBeforeReadingSet = fixture.controller.selfTestPanelCollapses
    fixture.controller.trailView.openReadingSet(nil)

    guard case .readingSet(let title, let excerpts) =
            fixture.model.tabStrip.activeTab?.content
    else {
        Issue.record("Expected the Trail Reading Set tab")
        return
    }
    #expect(title == edge.title)
    #expect(excerpts.count == 1)
    #expect(excerpts[0].role == "REFERENCE")
    #expect(excerpts[0].path == "a.rs")
    #expect(excerpts[0].sourceText.contains("target"))
    #expect(!excerpts[0].sourceText.contains("drifted"))
    #expect(excerpts[0].inspector.nodeTitle == edge.title)
    #expect(fixture.controller.panelPreset == .reading)
    #expect(fixture.controller.selfTestPanelCollapses == (true, true, true, true))
    fixture.controller.render()
    #expect(fixture.controller.readerController.selfTestPlaceholderText == nil)
    #expect(!fixture.controller.readerController.selfTestPreviewState.sourceVisible)

    fixture.controller.selectPreviousTab()
    #expect(fixture.controller.readerController.selfTestPreviewState.sourceVisible)
    #expect(fixture.controller.selfTestPanelCollapses == layoutBeforeReadingSet)
}

@MainActor
@Test
func semanticTrailKeepsBranchesVisibleAndRestorable() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    let a = fixture.root.appendingPathComponent("a.rs")
    let b = fixture.root.appendingPathComponent("b.rs")
    fixture.controller.showWindow(nil)
    fixture.controller.window?.displayIfNeeded()
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("main is displayed") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    fixture.controller.handleReaderRelation(
        offset: byteOffset(of: "target() {}", in: fixture.mainSource),
        direction: .references
    )
    try #require(await relationTestWaitUntil("reference edges are loaded") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
            && referenceEdge(path: "b.rs", in: fixture.model) != nil
    })
    #expect(fixture.controller.relationController.selfTestExpandPossibleMatches())
    let aEdge = try #require(referenceEdge(path: "a.rs", in: fixture.model))
    let bEdge = try #require(referenceEdge(path: "b.rs", in: fixture.model))
    #expect(fixture.controller.relationController.selfTestSelectEdge(titled: aEdge.title))
    try #require(await relationTestWaitUntil("a is selected") {
        fixture.model.selectedFile?.standardizedFileURL == a.standardizedFileURL
    })
    fixture.controller.goBack(nil)
    try #require(await relationTestWaitUntil("back restores main") {
        fixture.model.selectedFile?.standardizedFileURL == main.standardizedFileURL
    })
    #expect(fixture.controller.relationController.selfTestSelectEdge(titled: bEdge.title))
    try #require(await relationTestWaitUntil("b is selected") {
        fixture.model.selectedFile?.standardizedFileURL == b.standardizedFileURL
    })
    // The last relation jump commits after its content-identity validation
    // task; wait for the observation-driven render to publish the trail.
    #expect(await relationTestWaitUntil("trail publishes the b.rs branch") {
        fixture.model.readingTrail.nodes.count == 3
            && fixture.controller.trailView.breadcrumbTitles.last?.contains("b.rs") == true
    })

    #expect(fixture.model.readingTrail.nodes.count == 3)
    #expect(fixture.model.readingTrail.edges.count == 2)
    #expect(fixture.controller.trailView.branchCount == 1)
    #expect(fixture.controller.trailView.breadcrumbTitles.last?.contains("b.rs") == true)
    if let directory = ProcessInfo.processInfo.environment[
        "CODEINSIGHT_M10_M11_CAPTURE_DIR"
    ], let contentView = fixture.controller.window?.contentView {
        fixture.controller.applyPanelPreset(.reading)
        let size = NSSize(width: 900, height: 600)
        fixture.controller.window?.setContentSize(size)
        contentView.setFrameSize(size)
        contentView.layoutSubtreeIfNeeded()
        relationTestViews(in: contentView).forEach { $0.needsDisplay = true }
        contentView.display()
        try capturePNG(
            contentView,
            at: URL(fileURLWithPath: directory)
                .appendingPathComponent("s2-trail-900x600.png")
        )
    }
    fixture.controller.trailView.showPopover()
    #expect(
        fixture.controller.trailView.popover.contentViewController?.view.bounds.width ?? 0
            >= 790
    )
    #expect(fixture.controller.trailView.popoverPaths == [
        "main.rs", "a.rs", "b.rs",
    ])
    #expect(fixture.controller.trailView.selectNode(path: "a.rs"))
    #expect(fixture.controller.trailView.detailText.stringValue.contains("a.rs"))
    if let directory = ProcessInfo.processInfo.environment[
        "CODEINSIGHT_M10_CAPTURE_DIR"
    ] {
        for (name, selection) in [
            ("light", ReaderSettings.Theme.light),
            ("dark", ReaderSettings.Theme.dark),
            ("si-classic", ReaderSettings.Theme.siClassic),
        ] {
            var settings = ReaderSettings()
            settings.theme = selection
            fixture.controller.applyReaderSettings(settings)
            fixture.controller.trailView.popover.contentViewController?.view
                .layoutSubtreeIfNeeded()
            if let view = fixture.controller.trailView.popover.contentViewController?.view {
                try capturePNG(
                    view,
                    at: URL(fileURLWithPath: directory)
                        .appendingPathComponent("semantic-trail-\(name).png")
                )
            }
        }
    }
    fixture.controller.trailView.restore(nil)
    try #require(await relationTestWaitUntil("trail restore opens a") {
        fixture.model.selectedFile?.standardizedFileURL == a.standardizedFileURL
            && fixture.model.readingTrail.activeNodeID
                == fixture.controller.trailView.selectedID
    })
    #expect(fixture.model.readingTrail.edges.count == 2)
}

@MainActor
private func makeRelationNavigationFixture(
    sessionURL: URL? = nil,
    extraFiles: [(String, String)] = [],
    measuresIdleFootprint: Bool = false
) async throws -> (
    root: URL,
    mainSource: String,
    aSource: String,
    bSource: String,
    model: AppModel,
    controller: MainWindowController
) {
    _ = NSApplication.shared
    let mainSource = """
        fn target() {}
        fn caller_one() { target(); }
        fn caller_two() { target(); }
        fn first() {}
        fn second() {}
        fn call_root() { first(); second(); }
        trait Render {}
        struct Widget;
        impl Render for Widget {}
        struct AlphaCloser;
        impl AlphaCloser { fn close(&self) {} }
        struct BetaCloser;
        impl BetaCloser { fn close(&self) {} }
        fn close_unknown<T>(value: T) { value.close(); }
        """
    let aSource = "fn ca() { target(); }\n"
    let bSource = "fn cb() { target(); }\n"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightRelationNavigation-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    for (path, source) in [
        ("main.rs", mainSource),
        ("a.rs", aSource),
        ("b.rs", bSource),
    ] + extraFiles {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(source.utf8).write(to: file)
    }
    let indexService = ExactSelfTestIndexService()
    let exactCoordinator = ExactCoordinator(
        providerFactory: { _, _ in throw CocoaError(.featureUnsupported) },
        sandboxAvailable: { false }
    )
    let model = if let sessionURL {
        AppModel(
            sessionURL: sessionURL,
            indexService: indexService,
            exactCoordinator: exactCoordinator
        )
    } else {
        AppModel(
            indexService: indexService,
            exactCoordinator: exactCoordinator
        )
    }
    let controller = MainWindowController(
        model: model,
        settings: ReaderSettings(),
        offscreen: true,
        measuresIdleFootprint: measuresIdleFootprint
    )
    controller.openProject(root: root)
    guard await relationTestWaitUntil(
        "model.snapshotPhase == .fullReady and file tree matches project root",
        {
            model.snapshotPhase == .fullReady
                && model.fileTree?.root.standardizedFileURL == root.standardizedFileURL
        }
    ) else {
        controller.close()
        try? FileManager.default.removeItem(at: root)
        let details = "state=\(model.projectState), "
            + "phase=\(String(describing: model.snapshotPhase)), "
            + "tree=\(String(describing: model.fileTree?.root.path))"
        Issue.record("project did not reach fullReady: \(details)")
        throw CocoaError(.coderReadCorrupt)
    }
    return (root, mainSource, aSource, bSource, model, controller)
}

@MainActor
@Test
func markdownPreviewHeadingLinksScrollWithinAndAcrossFiles() async throws {
    let filler = (1...80).map { "filler \($0)\n" }.joined(separator: "\n")
    let fixture = try await makeRelationNavigationFixture(
        extraFiles: [
            ("README.md", "[later](#中断恢复与产物) [deep](docs/guide.md#deep-section) "
                + "[early](docs/guide.md#early-section)\n\n"
                + filler + "\n## 中断、恢复与产物\n\nhere\n\n" + filler),
            ("docs/guide.md", "# Guide\n\n" + filler + "\n## Early Section\n\n" + filler
                + "\n## Deep Section\n\nthere\n\n" + filler),
        ]
    )
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let readme = fixture.root.appendingPathComponent("README.md")
    let guide = fixture.root.appendingPathComponent("docs/guide.md")
    fixture.controller.navigate(to: readme)
    try #require(await relationTestWaitUntil("README preview shows") {
        fixture.controller.readerController.selfTestPreviewTopParagraph?.hasPrefix("later") == true
    })

    #expect(fixture.controller.readerController.selfTestActivatePreviewLink(at: 0))
    #expect(fixture.controller.readerController.selfTestPreviewTopParagraph == "中断、恢复与产物")

    #expect(fixture.controller.readerController.selfTestActivatePreviewLink(at: 1))
    try #require(await relationTestWaitUntil("guide opens at its heading") {
        fixture.model.selectedFile?.standardizedFileURL == guide.standardizedFileURL
            && fixture.controller.readerController.selfTestPreviewTopParagraph == "Deep Section"
    })

    // With the guide in its own tab, following the link focuses that tab.
    fixture.controller.openInNewTab(readme)
    try #require(await relationTestWaitUntil("README opens in a second tab") {
        fixture.model.selectedFile?.standardizedFileURL == readme.standardizedFileURL
            && fixture.controller.readerController.selfTestPreviewTopParagraph?.hasPrefix("later") == true
    })
    #expect(fixture.controller.model.tabStrip.tabs.count == 2)
    #expect(fixture.controller.readerController.selfTestActivatePreviewLink(at: 2))
    try #require(await relationTestWaitUntil("existing guide tab scrolls to the new heading") {
        fixture.model.selectedFile?.standardizedFileURL == guide.standardizedFileURL
            && fixture.controller.readerController.selfTestPreviewTopParagraph == "Early Section"
    })
}

@MainActor
@Test
func markdownPreviewLinkNavigatesProjectHistoryWithoutReadingTrailEdge()
    async throws
{
    let fixture = try await makeRelationNavigationFixture(
        extraFiles: [
        ("README.md", "[guide](docs/guide.md#install)\n"),
        ("docs/guide.md", "# Guide\n"),
        ("docs/空 白.md", "# Unicode\n"),
        ],
        measuresIdleFootprint: true
    )
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let readme = fixture.root.appendingPathComponent("README.md")
    let guide = fixture.root.appendingPathComponent("docs/guide.md")
    fixture.controller.navigate(to: readme)
    #expect(fixture.model.readingTrail.edges.isEmpty)
    #expect(fixture.controller.readerController.selfTestActivatePreviewLink(at: 0))
    try #require(await relationTestWaitUntil("guide is selected") {
        fixture.model.selectedFile?.standardizedFileURL == guide.standardizedFileURL
            && fixture.controller.model.tabStrip.activeTab?.fileURL?.standardizedFileURL
                == guide.standardizedFileURL
    })
    #expect(fixture.model.readingTrail.edges.isEmpty)

    fixture.controller.goBack(nil)
    try #require(await relationTestWaitUntil("back restores README") {
        fixture.model.selectedFile?.standardizedFileURL == readme.standardizedFileURL
    })
    fixture.controller.goForward(nil)
    try #require(await relationTestWaitUntil("forward restores guide") {
        fixture.model.selectedFile?.standardizedFileURL == guide.standardizedFileURL
    })

    #expect(fixture.controller.selfTestOpenPreviewLink(guide))
    let unicode = fixture.root.appendingPathComponent("docs/空 白.md")
    let encodedUnicode = try #require(URL(string: unicode.absoluteString))
    #expect(fixture.controller.selfTestOpenPreviewLink(encodedUnicode))
    #expect(fixture.model.selectedFile?.standardizedFileURL == unicode.standardizedFileURL)
    #expect(fixture.controller.selfTestOpenPreviewLink(
        fixture.root.appendingPathComponent("docs/../main.rs")
    ))

    let unchanged = try #require(fixture.model.selectedFile)
    let outside = fixture.root.deletingLastPathComponent()
        .appendingPathComponent("outside.md")
    let missing = fixture.root.appendingPathComponent("missing.md")
    let symlink = fixture.root.appendingPathComponent("later-link.md")
    try FileManager.default.createSymbolicLink(
        at: symlink,
        withDestinationURL: guide
    )
    for candidate in [
        outside,
        missing,
        fixture.root.appendingPathComponent("docs"),
        symlink,
        URL(string: "https://example.com")!,
    ] {
        #expect(!fixture.controller.selfTestOpenPreviewLink(candidate))
        #expect(fixture.model.selectedFile?.standardizedFileURL
            == unchanged.standardizedFileURL)
    }
}

@MainActor
private func relationTestViews(in view: NSView) -> [NSView] {
    [view] + view.subviews.flatMap(relationTestViews(in:))
}

@MainActor
private func referenceEdge(
    path: String,
    in model: AppModel
) -> RelationTreeModel.Node? {
    relationEdges(in: model.relationTree.root)
        .first { $0.kind == .edge && $0.target?.path == path }
}

@MainActor
private func relationEdges(
    in root: RelationTreeModel.Node?
) -> [RelationTreeModel.Node] {
    root?.children?.flatMap { child in
        child.kind == .edge
            ? [child]
            : (child.children ?? []).filter { $0.kind == .edge }
    } ?? []
}

private func byteOffset(of needle: String, in source: String) -> UInt32 {
    let range = source.range(of: needle)!
    return UInt32(source[..<range.lowerBound].utf8.count)
}

@MainActor
private func pumpRunLoop() async {
    try? await Task.sleep(for: .milliseconds(50))
}

private func waitUntil(
    timeout: Duration = .seconds(3),
    _ condition: @escaping @MainActor () -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await MainActor.run(body: { condition() }) { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await MainActor.run { condition() }
}

@MainActor
private final class RelationUXFixture {
    private static var retainedUntilTestProcessExit: [RelationUXFixture] = []

    let root: URL
    let window: NSWindow
    let model: RelationTreeModel
    let controller: RelationWindowController
    let firstLocation: (path: String, byteOffset: UInt32, line: UInt32)
    let secondLocation: (path: String, byteOffset: UInt32, line: UInt32)
    let firstSymbol: SymbolOccurrenceID

    init(
        root: URL,
        window: NSWindow,
        model: RelationTreeModel,
        controller: RelationWindowController,
        firstLocation: (path: String, byteOffset: UInt32, line: UInt32),
        secondLocation: (path: String, byteOffset: UInt32, line: UInt32),
        firstSymbol: SymbolOccurrenceID
    ) {
        self.root = root
        self.window = window
        self.model = model
        self.controller = controller
        self.firstLocation = firstLocation
        self.secondLocation = secondLocation
        self.firstSymbol = firstSymbol
    }

    func close() {
        window.orderOut(nil)
        try? FileManager.default.removeItem(at: root)
        // AX notifications outlive the test turn; keep their AppKit elements valid.
        Self.retainedUntilTestProcessExit.append(self)
    }
}

@MainActor
private func makeRelationUXFixture(
    direction: RelationTreeModel.Direction = .references,
    includesExactMatch: Bool = true,
    blockedSubjectLoad: RelationLoadGate? = nil,
    blockedExactLoad: RelationLoadGate? = nil,
    expandPossible: Bool = true,
    possibleMatchCount: Int = 2,
    exactResolver: RelationTreeModel.ExactResolver? = nil,
    sourceResultIsTruncated: Bool = false,
    usesMethodNameOnlyEvidence: Bool = false,
    capturedSourceAvailable: Bool = true
) async throws -> RelationUXFixture {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "CodeInsightRelationUX-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(
        at: root,
        withIntermediateDirectories: true
    )
    let possibleNames = ["first", "second"] + (2..<possibleMatchCount).map {
        "possible\($0)"
    }
    let source = """
        fn subject() {}
        \(possibleNames.map { "fn \($0)() { subject(); }" }.joined(separator: "\n"))
        """
    try Data(source.utf8).write(to: root.appendingPathComponent("main.rs"))
    let session = try await Task.detached {
        try ProjectIndexer().index(root: root)
    }.value
    let context = QueryContext(
        snapshotID: session.snapshotID,
        analysisProfileID: session.analysisProfile.id,
        generation: 1
    )
    let subject = try #require(
        session.definitions(of: "subject", context: context).first?.0
    )
    let possibleSymbols = try possibleNames.map { name in
        try #require(session.definitions(of: name, context: context).first?.0)
    }
    let first = possibleSymbols[0]
    let second = possibleSymbols[1]
    let firstLocation = try #require(relationLocation(for: first, in: session))
    let secondLocation = try #require(relationLocation(for: second, in: session))
    let fuzzyLocations = try zip(possibleNames, possibleSymbols).map {
        name, symbol in
        (
            name,
            symbol,
            try #require(relationLocation(for: symbol, in: session))
        )
    }
    let exact = ExactCoordinator.Relation(
        name: "first",
        location: ExactLocation(
            file: firstLocation.path,
            byteOffset: Int(firstLocation.byteOffset),
            line: Int(firstLocation.line),
            column: 1
        ),
        item: nil,
        callSites: []
    )
    let stale = RelationTreeModel.LoadedEdge(
        title: "stale-reference",
        certainty: .possible,
        dispatch: .direct,
        symbol: nil,
        path: firstLocation.path,
        byteOffset: firstLocation.byteOffset,
        line: firstLocation.line,
        evidence: []
    )
    let exactFirstGate =
        includesExactMatch
            && blockedSubjectLoad == nil
            && blockedExactLoad == nil
        ? RelationLoadGate()
        : nil
    let methodNameEvidence: [ResolutionEvidence] = usesMethodNameOnlyEvidence
        ? [.methodNameOnly(nameID: session.names.intern("first"))]
        : []
    let model = RelationTreeModel(
        loader: { _, _, symbol, loadDirection in
            if symbol == subject, let blockedSubjectLoad {
                await blockedSubjectLoad.wait(
                    "stale heuristic relation load release"
                )
                return .init(edges: [stale], isTruncated: false)
            }
            if symbol == subject, let exactFirstGate {
                await exactFirstGate.wait(
                    "heuristic relation load release"
                )
            }
            return .init(
                edges: fuzzyLocations.map { title, symbol, location in
                    RelationTreeModel.LoadedEdge(
                        title: title,
                        certainty: loadDirection == .references
                            || usesMethodNameOnlyEvidence
                            ? .possible
                            : .strong,
                        dispatch: .direct,
                        symbol: nil,
                        path: location.path,
                        byteOffset: location.byteOffset,
                        line: location.line,
                        evidence: methodNameEvidence,
                        candidate: CandidateObservation(
                            target: .occurrence(symbol),
                            certainty: loadDirection == .references
                                || usesMethodNameOnlyEvidence
                                ? .possible
                                : .strong,
                            dispatch: .direct,
                            provenance: .fuzzyResolver,
                            completeness: .complete,
                            evidence: methodNameEvidence
                        ),
                        exactQuery: exactResolver == nil
                            ? nil
                            : (location.path, location.byteOffset, location.line),
                        fuzzyTarget: exactResolver == nil
                            ? nil
                            : (location.path, location.byteOffset)
                    )
                },
                isTruncated: sourceResultIsTruncated
            )
        },
        exactResolver: exactResolver,
        exactRelationsResolver: { _, _, _, _, _, _ in
            if let blockedExactLoad {
                await blockedExactLoad.wait("root Exact relation release")
            }
            return includesExactMatch
                ? .relations(
                    [exact],
                    origin: .worktree,
                    attribution: relationUXExactAttribution()
                )
                : .unsupported
        }
    )
    model.updateProjectState(.ready(session, context))
    let controller = RelationWindowController(
        model: model,
        verificationReadiness: { .ready },
        capturedSource: { path in
            guard capturedSourceAvailable else { return nil }
            guard let source = try? session.capturedSource(atManifestPath: path)
            else { return nil }
            return (
                source.contentID,
                source.bytes,
                ReadingSetExcerpt.SourceKind.worktreeCaptured,
                nil
            )
        },
        languageMode: { _ in LanguageMode(language: .rust) }
    )
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1_600, height: 1_000),
        styleMask: [.titled, .resizable],
        backing: .buffered,
        defer: false
    )
    let contentSize = NSSize(width: 1_600, height: 1_000)
    let contentView = NSView(frame: NSRect(origin: .zero, size: contentSize))
    window.contentView = contentView
    controller.view.frame = contentView.bounds
    controller.view.autoresizingMask = [.width, .height]
    contentView.addSubview(controller.view)
    window.setContentSize(contentSize)
    contentView.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    controller.setRoot(target: .engine(subject), direction: direction)
    if let exactFirstGate {
        let exactPublished = await relationTestWaitUntil(
            "the exact-first fixture batch is visible"
        ) {
            controller.selfTestVisibleEdgeTitles(inGroup: "Exact") == ["first"]
        }
        await exactFirstGate.release()
        try #require(exactPublished)
    }
    if blockedSubjectLoad == nil && blockedExactLoad == nil {
        try #require(await relationTestWaitUntil(
            "the relation fixture has finished its initial load"
        ) {
            guard model.root?.children?.contains(where: {
                $0.kind == .loading
            }) == false else { return false }
            if includesExactMatch {
                return controller.selfTestVisibleEdgeTitles(inGroup: "Exact")
                    == ["first"]
            }
            if direction == .references {
                guard controller.group(.possible)?.title
                    == "Show \(possibleMatchCount) possible matches"
                else { return false }
                if !expandPossible { return true }
                return controller.selfTestExpandPossibleMatches()
                    && controller.selfTestVisibleEdgeTitles(inGroup: "Possible")
                        == possibleNames
            }
            return controller.selfTestVisibleEdgeTitles(inGroup: "Strong")
                == ["first", "second"]
        })
    }
    return RelationUXFixture(
        root: root,
        window: window,
        model: model,
        controller: controller,
        firstLocation: firstLocation,
        secondLocation: secondLocation,
        firstSymbol: first
    )
}

private func relationUXExactEntry(
    file: String,
    byteOffset: UInt32
) -> ExactOverlay.Entry {
    ExactOverlay.Entry(
        location: ExactLocation(
            file: file,
            byteOffset: Int(byteOffset),
            line: 1,
            column: Int(byteOffset) + 1
        ),
        attribution: relationUXExactAttribution(
            limitations: [.buildScriptsDisabled, .procMacrosDisabled]
        ),
        origin: .worktree
    )
}

private func relationUXExactAttribution(
    limitations: Set<ExactAnalysisLimitation> = []
) -> ExactAttribution {
    ExactAttribution(
        provider: "fake-exact",
        toolVersion: "fake-1",
        configFingerprint: "config",
        environmentFingerprint: "environment",
        environment: ExactAnalysisEnvironment(
            trustMode: .safe,
            limitations: limitations
        ),
        generatedAt: Date(timeIntervalSince1970: 0)
    )
}

@MainActor
private func capturePNG(_ view: NSView, at url: URL) throws {
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
    else {
        throw CocoaError(.fileWriteUnknown)
    }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    guard let data = bitmap.representation(using: .png, properties: [:])
    else {
        throw CocoaError(.fileWriteUnknown)
    }
    try data.write(to: url)
}

private actor RelationLoadGate {
    private var isReleased = false
    private(set) var started = false
    private(set) var finished = false

    func wait(_ waitingFor: String = "relation load release") async {
        started = true
        let deadline = ContinuousClock.now + .seconds(120)
        while !isReleased,
              !Task.isCancelled,
              ContinuousClock.now < deadline
        {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if !isReleased, !Task.isCancelled {
            Issue.record("Timed out waiting for \(waitingFor)")
        }
        finished = true
    }

    func release() {
        isReleased = true
    }
}

@MainActor
private func relationTestWaitUntil(
    _ description: String,
    _ condition: @escaping @MainActor () async -> Bool,
) async -> Bool {
    // This wall-clock bound is only a hang fuse; performance has separate budget tests.
    let deadline = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        do {
            try await Task.sleep(for: .milliseconds(10))
        } catch {
            Issue.record("Cancelled while waiting for: \(description)")
            return false
        }
    }
    if await condition() { return true }
    Issue.record("Hang fuse expired while waiting for: \(description)")
    return false
}

private func relationLocation(
    for symbol: SymbolOccurrenceID,
    in session: EngineSession
) -> (path: String, byteOffset: UInt32, line: UInt32)? {
    guard let file = session.manifest.files.first(where: {
              $0.pathID == symbol.pathID
          }),
          let index = session.contentIndexes.first(where: {
              $0.key.contentID == file.contentID
          })?.value,
          index.symbols.indices.contains(Int(symbol.localIndex)),
          let coordinate = index.lineTable.lineColumn(
              at: index.symbols[Int(symbol.localIndex)].nameRange.lowerBound
          )
    else { return nil }
    return (
        session.paths.resolve(file.pathID),
        index.symbols[Int(symbol.localIndex)].nameRange.lowerBound,
        coordinate.line
    )
}

// MARK: - S5 surface-driven relation commands

@MainActor
@Test
func keyboardRelationCommandsFollowTheReaderSelection() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("main is displayed") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    // No Context candidate exists (nothing was ever clicked), matching the
    // review repro: a caret or selection in the Reader must be enough.
    #expect(fixture.model.contextWindow.symbolCandidate == nil)
    #expect(
        fixture.controller.canShowRelationsFromReaderSurface,
        "a caret in a project source file must enable the commands"
    )

    await fixture.controller.readerController.textView.waitForIdentifierPreparation()
    fixture.controller.readerController.textView.activate(
        atByteOffset: byteOffset(of: "target() {}", in: fixture.mainSource)
    )
    fixture.controller.showRelations(direction: .references)
    try #require(await relationTestWaitUntil("references load from the caret") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
    })
    #expect(referenceEdge(path: "b.rs", in: fixture.model) != nil)
}

@MainActor
@Test
func pinnedContextDoesNotStealRelationCommandTargets() async throws {
    let fixture = try await makeRelationNavigationFixture(extraFiles: [
        ("first_caller.rs", "fn calls_first() { first(); }\n"),
        ("second_caller.rs", "fn calls_second() { second(); }\n"),
    ])
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("main is displayed") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    // Pin a Context preview on `first` by clicking its definition token.
    let firstDefinition = byteOffset(of: "fn first() {}", in: fixture.mainSource)
        + UInt32("fn ".utf8.count)
    fixture.model.contextWindow.tokenClicked(file: "main.rs", offset: firstDefinition)
    try #require(await relationTestWaitUntil("first candidate shown") {
        fixture.model.contextWindow.symbolCandidate != nil
    })
    fixture.model.contextWindow.setMode(.pinned)
    let pinnedPath = fixture.model.contextWindow.symbolCandidate?.path

    // The Reader caret moves to a call of `second`; the global command must
    // query second, leaving the pinned preview untouched.
    await fixture.controller.readerController.textView.waitForIdentifierPreparation()
    fixture.controller.readerController.textView.activate(
        atByteOffset: byteOffset(of: "second();", in: fixture.mainSource)
    )
    fixture.controller.showRelations(direction: .references)
    try #require(await relationTestWaitUntil("second references load") {
        referenceEdge(path: "second_caller.rs", in: fixture.model) != nil
    })
    #expect(
        referenceEdge(path: "first_caller.rs", in: fixture.model) == nil,
        "the pinned preview's target must not steal the command"
    )
    #expect(fixture.model.contextWindow.mode == .pinned)
    #expect(fixture.model.contextWindow.symbolCandidate?.path == pinnedPath)
}

// MARK: - S7b reader-first layout

@MainActor
@Test
func openingRelationsInTheNarrowestWindowSqueezesZonesWithoutGrowingIt() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("main is displayed") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    fixture.controller.applyPanelPreset(.reading)
    fixture.controller.render()
    #expect(fixture.controller.isPanelShown(.files))

    // Open Relations from the reader caret at the 900pt minimum window.
    fixture.controller.window?.setContentSize(NSSize(width: 900, height: 600))
    fixture.controller.window?.contentView?.layoutSubtreeIfNeeded()
    await fixture.controller.readerController.textView.waitForIdentifierPreparation()
    fixture.controller.readerController.textView.activate(
        atByteOffset: byteOffset(of: "target() {}", in: fixture.mainSource)
    )
    fixture.controller.showRelations(direction: .references)
    try #require(await relationTestWaitUntil("references loaded") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
    })
    #expect(await relationTestWaitUntil("relations pane rendered open") {
        fixture.controller.render()
        fixture.controller.window?.contentView?.layoutSubtreeIfNeeded()
        return fixture.controller.isPanelShown(.relations)
    })

    // Both zones stay open and are squeezed: the window keeps its width
    // and the reader its 320pt floor.
    #expect(fixture.controller.isPanelShown(.files))
    #expect(fixture.controller.isPanelShown(.relations))
    #expect(abs((fixture.controller.window?.contentLayoutRect.width ?? 0) - 900) <= 1)
    #expect(fixture.controller.selfTestUpperPaneWidths.reader >= 320)
}

@MainActor
@Test
func inspectorReplacesTheListInNarrowRightAreaAndRestoresIt() async throws {
    let fixture = try await makeRelationNavigationFixture()
    defer {
        fixture.controller.close()
        try? FileManager.default.removeItem(at: fixture.root)
    }
    let main = fixture.root.appendingPathComponent("main.rs")
    fixture.controller.navigate(to: main)
    try #require(await relationTestWaitUntil("main is displayed") {
        fixture.controller.readerController.displayedFile?.standardizedFileURL
            == main.standardizedFileURL
    })
    await fixture.controller.readerController.textView.waitForIdentifierPreparation()
    fixture.controller.readerController.textView.activate(
        atByteOffset: byteOffset(of: "target() {}", in: fixture.mainSource)
    )
    fixture.controller.showRelations(direction: .references)
    try #require(await relationTestWaitUntil("references are loaded") {
        referenceEdge(path: "a.rs", in: fixture.model) != nil
    })
    #expect(fixture.controller.relationController.selfTestExpandPossibleMatches())
    try #require(await relationTestWaitUntil("a.rs reference is visible") {
        fixture.controller.relationController.selfTestVisibleEdgeTitles(
            inGroup: "References"
        ).contains { $0.hasPrefix("a.rs:") }
    })
    let selectedTitle = try #require(
        fixture.controller.relationController.selfTestVisibleEdgeTitles(
            inGroup: "References"
        ).first { $0.hasPrefix("a.rs:") }
    )
    #expect(fixture.controller.relationController.selfTestSelectEdge(titled: selectedTitle))
    let rootBefore = fixture.model.relationTree.root
    let generationBefore = fixture.model.relationTree.generation

    // The pane is below the side-by-side floor, so the inspector replaces
    // the list instead of squeezing both into word-narrow columns.
    #expect(fixture.controller.canShowResolutionInspector)
    fixture.controller.showResolutionInspector()
    #expect(fixture.controller.relationController.isInspectorShown)
    fixture.controller.render()
    #expect(
        fixture.controller.relationController.listPane.isHidden,
        "the inspector replaces the list in the narrow right area"
    )

    // Closing brings the same results back with the root and selection
    // intact; no query is rebuilt.
    fixture.controller.relationController.hideInspector()
    fixture.controller.render()
    #expect(!fixture.controller.relationController.listPane.isHidden)
    #expect(fixture.controller.relationController.selfTestVisibleEdgeTitles(
        inGroup: "References"
    ).contains { $0 == selectedTitle })
    #expect(fixture.model.relationTree.root === rootBefore)
    #expect(fixture.model.relationTree.generation == generationBefore)
}

@MainActor
@Test
func projectSearchRefreshKeepsReaderSelectionSeparateFromViewport() async throws {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("query-refresh-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let config = root.appendingPathComponent("config.rs")
    let conn = root.appendingPathComponent("conn.rs")
    try (String(repeating: "// config filler\n", count: 25) + "fn needle() {}\n").write(to: config, atomically: true, encoding: .utf8)
    let prefix = "fn work() {\n" + String(repeating: "    // connection filler\n", count: 19)
    let source = prefix + "    needle();\n" + String(repeating: "    // tail filler\n", count: 80) + "}\n"
    try source.write(to: conn, atomically: true, encoding: .utf8)
    // Same rendered size as conn.rs (monospaced line edited), different bytes.
    let twin = root.appendingPathComponent("twin.rs")
    try source.replacingOccurrences(of: "needle();", with: "noodle();").write(to: twin, atomically: true, encoding: .utf8)
    let selectedOffset = UInt32(prefix.utf8.count + 4)
    let model = AppModel(indexService: ProjectIndexService())
    let controller = MainWindowController(model: model, settings: ReaderSettings(), offscreen: true)
    defer { controller.close(); try? FileManager.default.removeItem(at: root) }
    // Pinned size: the default follows the screen, and the geometry decides
    // whether a same-content redisplay keeps its full document height.
    controller.window?.setContentSize(NSSize(width: 1440, height: 900))
    await model.openProject(root: root).value
    try #require(await relationTestWaitUntil("query fixture ready") { model.snapshotPhase == .fullReady })
    controller.showProjectSearch()
    controller.searchPanel?.selfTestSetQuery("needle")
    try #require(await relationTestWaitUntil("query results") { !model.projectSearch.isSearching && model.projectSearch.totalMatches == 2 })
    controller.nextProjectSearchResult()
    try #require(await relationTestWaitUntil("second file preview") {
        model.selectedFile?.standardizedFileURL == conn.standardizedFileURL
            && model.selectedByteOffset == selectedOffset
            && controller.readerController.displayedFile?.standardizedFileURL == conn.standardizedFileURL
    })
    await pumpRunLoop()
    // Scroll the match off-screen: re-following the selection would move the viewport.
    let tailLine = UInt32(prefix.utf8.count + "    needle();\n".utf8.count + 30 * "    // tail filler\n".utf8.count)
    controller.readerController.restoreReadingPosition(scrollByteOffset: tailLine, selectionByteOffset: nil)
    try #require(await relationTestWaitUntil("viewport below the selected match") {
        controller.readerController.currentReadingPosition()?.byteOffset == tailLine
    })
    // Mid-line, as a wheel leaves it: an unchanged file must not move at all.
    func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    let content = try #require(controller.window?.contentView)
    let reader = try #require(descendants(content)
        .compactMap { $0 as? NSTextView }.first { !$0.isFieldEditor && $0.string == source })
    let clip = try #require(reader.enclosingScrollView?.contentView)
    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + 7))
    reader.enclosingScrollView?.reflectScrolledClipView(clip)
    await pumpRunLoop()
    let viewportY = clip.bounds.minY
    let viewportOffset = try #require(controller.readerController.currentReadingPosition()?.byteOffset)
    #expect(viewportOffset > selectedOffset, "Fixture must keep the selected match above the viewport")
    func refresh(_ label: String) async throws {
        let generation = model.navigationGeneration
        controller.refreshIndex()
        try #require(await relationTestWaitUntil(label) {
            !model.isRefreshingIndex && model.navigationGeneration > generation && !model.projectSearch.isSearching
        })
        await pumpRunLoop()
    }
    try await refresh("refresh and query complete")
    #expect(model.selectedFile?.standardizedFileURL == conn.standardizedFileURL)
    #expect(model.selectedByteOffset == selectedOffset)
    #expect(controller.readerController.textView.selectedByteOffset == selectedOffset)
    #expect(controller.readerController.currentReadingPosition()?.byteOffset == viewportOffset)
    #expect(abs(clip.bounds.minY - viewportY) <= 0.5, "clip \(clip.bounds.minY) was \(viewportY)")
    #expect(model.projectSearch.openSelection()?.path == "conn.rs")
    #expect(model.projectSearch.openSelection()?.byteOffset == selectedOffset)

    // A tab switch between two same-sized documents redisplays and restores;
    // the restored document must still scroll past one screen.
    controller.openInNewTab(twin)
    try #require(await relationTestWaitUntil("twin tab shown") {
        controller.readerController.displayedFile?.standardizedFileURL == twin.standardizedFileURL
    })
    controller.selectPreviousTab()
    try #require(await relationTestWaitUntil("conn.rs restored below one screen") {
        controller.readerController.displayedFile?.standardizedFileURL == conn.standardizedFileURL
            && controller.readerController.currentReadingPosition()?.byteOffset == viewportOffset
    })
}
