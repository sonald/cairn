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
    func runExactSelfTest(root: URL) -> Never {
        launch(offscreen: true)
        let projectRoot = exactSelfTestFixtureRoot(root: root)
        func stop(_ reason: String) -> Never {
            finishExactSelfTest(
                controller: windowController,
                checks: [:],
                realProvider: "not-run",
                error: reason
            )
        }
        guard let window = windowController,
              let fake = exactSelfTestProviderState,
              let target = exactSelfTestTarget(root: projectRoot),
              let localReferenceDeclarationOffset =
                  target.localReferenceDeclarationOffset,
              let localReferenceUseOffset = target.localReferenceUseOffset
        else { stop("exact self-test target unavailable") }
        window.window?.setContentSize(NSSize(width: 1_600, height: 1_000))
        pumpRunLoop()
        guard window.selfTestOpenProject(projectRoot) else { stop("project unavailable") }

        let check = SelfTestChecks()
        let tree = model.relationTree
        let relations = window.relationController
        let context = window.contextController
        func report(_ step: String, variant: String = "fake", _ extra: [String: Any] = [:]) {
            Self.emitExactStep(step, variant: variant, controller: window, extra: extra)
        }
        func show(_ direction: RelationTreeModel.Direction, at offset: UInt32) {
            window.selfTestReaderRelation(offset: offset, direction: direction)
        }
        func click(_ offset: UInt32) {
            window.selfTestReaderClick(offset: offset, commandClick: false)
        }
        func provenanceSays(_ text: String) -> Bool? {
            window.selfTestContextProvenance?.contains(text)
        }
        func contextIsStillInferred() -> Bool {
            context.selfTestCandidateCount >= 1 && provenanceSays("Exact") == false
        }
        func rootIs(_ title: String, _ direction: RelationTreeModel.Direction) -> Bool {
            tree.root?.title == title && tree.direction == direction
        }
        func edgeTitles(_ group: String = "") -> [String] {
            relations.selfTestVisibleEdgeTitles(inGroup: group)
        }
        func firstFrame(_ group: String) -> NSRect {
            relations.selfTestVisibleEdgeFrames(inGroup: group).first ?? .zero
        }

        check("initialStatusSafeBeforeClick", waitUntil {
            model.exactCoordinator.readiness == .ready
                && window.selfTestExactStatusVisible
                && window.selfTestExactStatusText.contains("Safe")
        })
        let initialProfileTitle =
            "Rust · \(projectRoot.lastPathComponent) · default · Safe"
        let initialProfileVisible = check("initialProfileVisible", waitUntil {
            window.selfTestProfileToolbarItemExistsAndVisible
                && window.selfTestProfileTitle == initialProfileTitle
        })
        check("initialProfileTitleSafe", window.selfTestProfileTitle == initialProfileTitle)
        report("initial-status", [
            "profileVisible": initialProfileVisible,
            "profileTitle": window.selfTestProfileTitle,
        ])

        let sessionCountBefore = fake.trustModes.count
        var cold = RelationTiming()
        var warm = RelationTiming()
        if check("relationTimingFileVisible", window.selfTestOpen(target.relationFile)) {
            fake.delayNextRelation(by: 0.25)
            cold = measureRelationTiming(
                controller: window, offset: target.relationCallOffset, direction: .callers, timeout: 5
            )
            fake.delayNextRelation(by: 0.25)
            warm = measureRelationTiming(
                controller: window, offset: target.relationCallOffset, direction: .callers, timeout: 5
            )
        }
        let sessionCountAfter = fake.trustModes.count
        let coldSelectable = check("relationColdFirstActionableSelectable", cold.selectsFirstRow(in: relations))
        let warmSelectable = check("relationWarmFirstActionableSelectable", warm.selectsFirstRow(in: relations))
        relations.selfTestDeselect()
        check("relationColdTimingFieldsValid", cold.isValid)
        check("relationWarmTimingFieldsValid", warm.isValid)
        check("relationColdHeuristicFirst", cold.firstActionableKind == "heuristic")
        check("relationWarmHeuristicFirst", warm.firstActionableKind == "heuristic")
        let sameSession = check(
            "relationTimingSameSession",
            sessionCountBefore > 0 && sessionCountAfter == sessionCountBefore
        )
        report("relation-timing", variant: "delayed-exact-fake", [
            "measurementScope": "instrumentation-only; not real rust-analyzer",
            "thresholdBasis":
                "structural-only; real threshold pending host measurement",
            "cold": cold.json,
            "warm": warm.json,
            "sameSession": sameSession,
            "coldFirstActionableSelectable": coldSelectable,
            "warmFirstActionableSelectable": warmSelectable,
        ])
        guard window.selfTestOpen(target.file) else {
            stop("could not open exact self-test file"
                + " (treeContainsTarget="
                + "\(model.fileTree?.selectionPath(for: target.file) != nil))")
        }

        let clickedAt = ContinuousClock.now
        click(target.clickOffset)
        check("fuzzyVisible", waitUntil(condition: contextIsStillInferred))
        let fuzzyFirstAnswerMS = milliseconds(since: clickedAt)
        let fuzzyCount = context.selfTestCandidateCount
        report("fuzzy", ["fuzzyFirstAnswerMS": fuzzyFirstAnswerMS])

        check("exactVisible", waitUntil { provenanceSays("Exact") == true })
        let exactUpgradeMS = milliseconds(since: clickedAt)
        check("fuzzyRetained", context.selfTestCandidateCount >= fuzzyCount)
        report("exact", ["exactUpgradeMS": exactUpgradeMS])
        var exactSummary = context.selfTestSummary
        var exactCount = context.selfTestCandidateCount

        let probeFileVisible = check("featureProbeFileVisible", window.selfTestOpen(target.relationFile))
        func showBackendCalls() {
            if probeFileVisible, let offset = target.signatureTraitOffset { show(.calls, at: offset) }
        }
        showBackendCalls()
        let relationActiveBeforeSwitch = check("featureRelationActiveBeforeSwitch", waitUntil {
            tree.root?.title == "Backend" && tree.selfTestIsLoaded
        })
        fake.definition.blockNext()
        fake.relation.blockNext()
        let oldGeneration = model.generation
        showBackendCalls()
        if probeFileVisible { click(target.relationCallOffset) }
        let oldRequestInFlight = check("featureOldGenerationRequestInFlight", waitUntil {
            fake.definition.isBlocked && fake.relation.isBlocked && contextIsStillInferred()
        })
        let menuActionTriggered = check(
            "featureMenuActionTriggered",
            window.selfTestSwitchFeatureSelection(.allFeatures)
        )
        let reprofiledAt = ContinuousClock.now
        let featurePrepared = check("featurePrepared", menuActionTriggered && waitUntil {
            model.currentFeatureSelection == .allFeatures
                && model.generation == oldGeneration + 1
                && model.exactCoordinator.readiness == .ready
                && fake.featureSelections.last == .allFeatures
        })
        let contextVisibleDuringSwitch = context.selfTestCandidateCount >= 1
        check("featureContextClearedDuringSwitch", !contextVisibleDuringSwitch)
        fake.definition.release()
        fake.relation.release()
        let oldResultReturned = check(
            "featureOldGenerationResultReturned", waitUntil { fake.definition.hasReturned }
        )
        let oldRelationReturned = check(
            "featureOldGenerationRelationResultReturned", waitUntil { fake.relation.hasReturned }
        )
        let relationRestoredAfterSwitch = check("featureRelationRestoredAfterSwitch", waitUntil {
            tree.root?.title == "Backend"
                && tree.root?.children?.isEmpty == false
                && tree.selfTestIsLoaded
        })
        if probeFileVisible { click(target.relationCallOffset) }
        let fuzzyAfterSwitch = check("featureFuzzyAfterSwitch", waitUntil(condition: contextIsStillInferred))
        let switchedExactVisible = check(
            "featureSwitchedExactVisible", waitUntil { provenanceSays("features: all") == true }
        )
        let oldResultDiscarded = check(
            "featureOldGenerationResultDiscarded",
            oldResultReturned && oldRelationReturned
                && model.generation == oldGeneration + 1
                && switchedExactVisible
        )
        let contextReadyMS = milliseconds(since: reprofiledAt)
        let reprofileExtracted = if case let .ready(session, _) = model.projectState {
            session.stats.extractedCount
        } else {
            -1
        }
        if switchedExactVisible {
            exactSummary = context.selfTestSummary
            exactCount = context.selfTestCandidateCount
        }
        let switchedProfileTitle =
            "Rust · \(projectRoot.lastPathComponent) · all · Safe"
        let profileButtonVisible = check("featureProfileButtonVisibleWithGeometry", waitUntil {
            window.selfTestProfileButtonVisibleWithGeometry
                && window.selfTestProfileTitle == switchedProfileTitle
        })
        report("feature-switch", [
            "menuActionTriggered": menuActionTriggered,
            "featurePrepared": featurePrepared,
            "fakePrepareFeatures": fake.featureSelections.map(\.rawValue),
            "contextVisibleDuringSwitch": contextVisibleDuringSwitch,
            "fuzzyAfterSwitch": fuzzyAfterSwitch,
            "oldGenerationRequestInFlight": oldRequestInFlight,
            "oldGenerationResultReturned": oldResultReturned,
            "oldGenerationRelationResultReturned": oldRelationReturned,
            "oldGenerationResultDiscarded": oldResultDiscarded,
            "relationActiveBeforeSwitch": relationActiveBeforeSwitch,
            "relationRestoredAfterSwitch": relationRestoredAfterSwitch,
            "switchedExactVisible": switchedExactVisible,
            "contextReadyMS": contextReadyMS,
            "extracted": reprofileExtracted,
            "profileButtonVisibleWithGeometry": profileButtonVisible,
            "profileButtonFrame": NSStringFromRect(window.selfTestProfileButtonFrame),
            "profileContainerBounds": NSStringFromRect(window.selfTestProfileContainerBounds),
            "profileTitle": window.selfTestProfileTitle,
        ])

        let relationFileVisible = check("relationFileVisible", window.selfTestOpen(target.relationFile))
        if relationFileVisible, waitUntil(timeout: 10, condition: {
            window.readerController.textView.identifierPreparationState == .ready
        }) {
            _ = window.readerController.textView.activate(atByteOffset: localReferenceDeclarationOffset)
            pumpRunLoop()
            show(.references, at: localReferenceDeclarationOffset)
        }
        check("localReferencesVisible", waitUntil {
            tree.direction == .references
                && relations.selfTestReferenceGroup?.title == nil
                && edgeTitles("References").count == 1
        })
        check("localReferenceCountHonest", edgeTitles("References").count == 1)
        let localGroupVisible = check(
            "localReferenceGroupVisibleWithGeometry",
            relations.selfTestShows(relations.selfTestReferenceGroupFrame)
        )
        let localGroupFrame = relations.selfTestReferenceGroupFrame
        let localVisibleRect = relations.selfTestVisibleRect
        let segments = relations.directionControl
        let segmentFrames = relations.selfTestSegmentFrames
        let segmentVisible = check(
            "referenceSegmentVisibleWithGeometry",
            segmentFrames.count == 4 && segments.segmentCount == 4
                && segments.label(forSegment: 3) == localized("relation.references")
                && segments.selfTestIsVisibleInWindow && !segmentFrames[3].isEmpty
                && segments.window?.convertToScreen(segments.frameInWindow).contains(segmentFrames[3]) == true
        )
        let segmentsDoNotOverlap = check(
            "referenceSegmentDoesNotOverlapOtherDirections",
            segmentFrames.count == 4 && segmentFrames[..<3].allSatisfy { $0.selfTestIsApart(from: segmentFrames[3]) }
        )
        let localOriginOffset = window.readerController.currentReadingPosition()?.byteOffset
        let historyCountBeforeOpen = model.navigationHistory.records.count
        let localSelected = check("localReferenceSelected", edgeTitles("References").first.map {
            relations.selfTestSelectEdge(titled: $0)
        } == true)
        let localOpened = check("localReferenceOpenedAtCorrectOffset", waitUntil {
            model.selectedByteOffset == localReferenceUseOffset
        })
        let localOpenedOffset = model.selectedByteOffset
        let localHistoryRecorded = check(
            "localReferenceHistoryRecorded",
            model.navigationHistory.records.count > historyCountBeforeOpen
        )
        if localOpened { window.goBack(nil) }
        let localHistoryBack = check("localReferenceHistoryBack", localOriginOffset.map { origin in
            waitUntil {
                model.selectedByteOffset == origin && window.selfTestShows(target.relationFile)
            }
        } ?? false)
        if relationFileVisible { click(target.relationCallOffset) }
        let localContextRestored = check(
            "localReferenceContextRestored", waitUntil { provenanceSays("Exact") == true }
        )
        if localContextRestored {
            exactSummary = context.selfTestSummary
            exactCount = context.selfTestCandidateCount
        }
        report("local-references", variant: "reader-index", [
            "direction": "\(tree.direction)",
            "groupTitle": relations.selfTestReferenceGroup?.title ?? "",
            "groupFrame": NSStringFromRect(localGroupFrame),
            "visibleRect": NSStringFromRect(localVisibleRect),
            "intersection": NSStringFromRect(localVisibleRect.intersection(localGroupFrame)),
            "treeVisible": relations.scrollView.selfTestIsVisibleInWindow,
            "segmentFrames": relations.selfTestSegmentFrames.map(NSStringFromRect),
            "groupVisibleWithGeometry": localGroupVisible,
            "referenceSegmentVisibleWithGeometry": segmentVisible,
            "referenceSegmentDoesNotOverlapOtherDirections": segmentsDoNotOverlap,
            "selected": localSelected,
            "openedOffset": orNull(localOpenedOffset),
            "returnedOffset": orNull(model.selectedByteOffset),
            "expectedUseOffset": localReferenceUseOffset,
            "historyRecorded": localHistoryRecorded,
            "historyBack": localHistoryBack,
            "contextRestored": localContextRestored,
            "originOffset": orNull(localOriginOffset),
        ])

        if relationFileVisible,
           let definitionOffset = UInt32(exactly: target.definition.byteOffset)
        {
            show(.references, at: definitionOffset)
        }
        let exactReferencesVisible = check("exactReferencesVisible", waitUntil {
            tree.direction == .references && tree.selfTestIsLoaded
                && tree.selfTestVerifiedEdges.contains { $0.title.hasPrefix("main.rs:") }
        })
        _ = relations.selfTestExpandPossibleMatches()
        let referenceNodes = tree.selfTestEdges
        let exactNodes = tree.selfTestVerifiedEdges
        let fuzzyNodes = referenceNodes.filter { $0.badge != "Verified" }
        let referenceTitles = referenceNodes.map(\.title)
        let possibleDisclosure = tree.root?.children?.first {
            $0.kind == .group && $0.candidateGroup == .possible
        }
        let possibleCountHonest = possibleDisclosure.map {
            let count = $0.children?.count ?? 0
            return $0.title == "Show \(count) possible \(count == 1 ? "match" : "matches")"
        } ?? true
        let noCertaintyNamedGroups = tree.root?.children?.allSatisfy {
            $0.kind != .group
                || !["Exact", "Strong", "Probable", "Possible"].contains($0.title)
        } == true
        let mixedPresentationHonest = check(
            "mixedReferencePresentationHonest",
            !exactNodes.isEmpty && !fuzzyNodes.isEmpty
                && exactNodes.count + fuzzyNodes.count == referenceNodes.count
                && possibleCountHonest
                && noCertaintyNamedGroups
        )
        check("projectReferencesVisible", exactReferencesVisible && !referenceTitles.isEmpty)
        let crossFile = check(
            "projectReferencesCrossFile",
            referenceTitles.contains { $0.hasPrefix("main.rs:") }
        )
        let alsoMatched = exactNodes.first {
            $0.subtitle?.contains("heuristic also matched") == true
        }
        let provenanceRetained = check("exactReferencesHeuristicProvenanceRetained", alsoMatched != nil)
        let declarationExcluded = check(
            "exactReferencesDeclarationExcluded",
            !referenceNodes.contains {
                $0.target?.path == target.definition.file
                    && $0.target?.byteOffset == UInt32(target.definition.byteOffset)
            }
        )
        let accessibility = alsoMatched.flatMap {
            relations.selfTestCell(titled: $0.title)?.selfTestAccessibility
        }
        let axProvenanceReachable = check("projectReferenceAXProvenanceReachable", accessibility.map {
            let spoken = [$0.label, $0.value].joined(separator: " ")
            return spoken.contains("Verified") && spoken.contains("heuristic also matched")
        } == true)
        let axReadOnly = check("projectReferenceAXReadOnly", accessibility.map {
            $0.role != NSAccessibility.Role.textField.rawValue && !$0.valueSettable
        } == true)
        let layoutPassesBeforeGeometryRead = relations.layoutPassCount
        let edgeFrames = relations.selfTestVisibleEdgeFrames(inGroup: "")
        let visibleRect = relations.selfTestVisibleRect
        let rowsVisible = check(
            "projectReferenceRowsVisibleWithGeometry",
            !edgeFrames.isEmpty && edgeFrames.allSatisfy(relations.selfTestShows)
        )
        let groupsDoNotOverlap = check(
            "projectReferenceGroupsDoNotOverlap",
            possibleDisclosure == nil
                || firstFrame("Exact").selfTestIsApart(from: relations.selfTestReferenceGroupFrame)
        )
        let controlsDoNotOverlap = check(
            "projectReferenceResultsAndControlsDoNotOverlap",
            relations.scrollView.frameInWindow.selfTestIsApart(from: relations.directionControl.frameInWindow)
        )
        let didNotForceLayout = check(
            "relationGeometryReadDidNotForceLayout",
            layoutPassesBeforeGeometryRead == relations.layoutPassCount
        )
        report("project-references", variant: "exact+fuzzy", [
            "direction": "\(tree.direction)",
            "groupTitle": relations.selfTestReferenceGroup?.title ?? "",
            "edgeCount": referenceTitles.count,
            "edgeTitles": referenceTitles,
            "exactEdgeTitles": exactNodes.map(\.title),
            "fuzzyEdgeTitles": fuzzyNodes.map(\.title),
            "exactRowCount": exactNodes.count,
            "fuzzyRowCount": fuzzyNodes.count,
            "possibleDisclosure": possibleDisclosure?.title ?? "",
            "mixedPresentationHonest": mixedPresentationHonest,
            "exactVisible": exactReferencesVisible,
            "heuristicProvenanceRetained": provenanceRetained,
            "declarationExcluded": declarationExcluded,
            "crossFile": crossFile,
            "axLabel": accessibility?.label ?? "",
            "axValue": accessibility?.value ?? "",
            "axRole": accessibility?.role ?? "",
            "axValueSettable": accessibility?.valueSettable ?? true,
            "axProvenanceReachable": axProvenanceReachable,
            "axReadOnly": axReadOnly,
            "rowsVisibleWithGeometry": rowsVisible,
            "edgeFrames": edgeFrames.map(NSStringFromRect),
            "visibleRect": NSStringFromRect(visibleRect),
            "groupsDoNotOverlap": groupsDoNotOverlap,
            "resultsAndControlsDoNotOverlap": controlsDoNotOverlap,
            "geometryReadDidNotForceLayout": didNotForceLayout,
        ])

        let reference = referenceNodes.first {
            $0.title.hasPrefix("main.rs:") && $0.symbol == nil && $0.target != nil
        }
        let referenceRoot = tree.root
        let treeGenerationBefore = tree.generation
        let navigationBefore = model.navigationGeneration
        let originalOnSelect = tree.onSelect
        var selectionCount = 0
        tree.onSelect = { node in
            selectionCount += 1
            originalOnSelect(node)
        }
        let clickSelected = check("referenceSingleClickSelected", reference.map {
            relations.selfTestSelectEdge(titled: $0.title)
        } == true)
        let clickNavigated = check("referenceSingleClickNavigated", reference?.target.map { target in
            waitUntil {
                window.selfTestShows(projectRoot.appendingPathComponent(target.path))
                    && model.selectedByteOffset == target.byteOffset
            }
        } ?? false)
        pumpRunLoop()
        let exactlyOnce = check(
            "referenceSingleClickExactlyOnce", model.navigationGeneration == navigationBefore + 1
        )
        let noFeedback = check("referenceSingleClickNoFeedback", selectionCount == 1)
        let noReroot = check(
            "referenceSingleClickNoReroot",
            tree.root === referenceRoot && tree.generation == treeGenerationBefore
        )
        let navigationAfterClick = model.navigationGeneration
        if clickSelected { relations.openSelection(relations.outlineView) }
        pumpRunLoop()
        let didNotNavigateTwice = check(
            "referenceDoubleClickDidNotNavigateTwice",
            model.navigationGeneration == navigationAfterClick
        )
        tree.onSelect = originalOnSelect
        if clickNavigated { window.goBack(nil) }
        let clickHistoryBack = check(
            "referenceSingleClickHistoryBack",
            clickNavigated && waitUntil { window.selfTestShows(target.relationFile) }
        )
        var keyboard = [
            "DownMovedSelection": false, "UpMovedSelection": false, "SelectionNavigated": false,
            "AXNotificationCorrect": false, "EnterOpened": false, "KeypadEnterOpened": false,
            "RestoredRelationFile": false,
        ]
        if referenceTitles.count >= 2 {
            func press(_ key: UInt16, selects title: String) -> Bool {
                relations.selfTestPressKey(key) && relations.selfTestSelectedEdgeTitle == title
            }
            func pressOpens(_ key: UInt16) -> Bool {
                let before = relations.openSelectionCount
                return relations.selfTestPressKey(key) && relations.openSelectionCount == before + 1
            }
            let selectedFirst = relations.selfTestSelectEdge(titled: referenceTitles[0])
            let navigationBeforeDown = model.navigationGeneration
            let notificationsBeforeDown = relations.outlineView.accessibilityNotificationCount
            let moved = selectedFirst && press(125, selects: referenceTitles[1])
            keyboard["DownMovedSelection"] = moved
            keyboard["SelectionNavigated"] = moved && waitUntil {
                model.navigationGeneration > navigationBeforeDown
            }
            keyboard["AXNotificationCorrect"] =
                relations.outlineView.lastAccessibilityNotification == .selectedRowsChanged
                && relations.outlineView.accessibilityNotificationCount == notificationsBeforeDown + 1
            keyboard["UpMovedSelection"] = press(126, selects: referenceTitles[0])
            keyboard["EnterOpened"] = pressOpens(36)
            keyboard["KeypadEnterOpened"] = pressOpens(76)
            keyboard["RestoredRelationFile"] = window.selfTestOpen(target.relationFile)
        }
        for (name, passed) in keyboard { check("referenceKeyboard" + name, passed) }
        report("reference-single-click-navigation", variant: "fuzzy-two-stage", [
            "selected": clickSelected,
            "navigated": clickNavigated,
            "navigationExactlyOnce": exactlyOnce,
            "selectionCount": selectionCount,
            "noFeedback": noFeedback,
            "noReroot": noReroot,
            "doubleClickDidNotNavigateTwice": didNotNavigateTwice,
            "historyBack": clickHistoryBack,
        ].merging(keyboard.map { ("keyboard" + $0, $1) }) { first, _ in first })

        if relationFileVisible { show(.callers, at: target.relationCallOffset) }
        check("verifiedRowsVisible", waitUntil {
            rootIs("answer", .callers)
                && tree.selfTestVerifiedEdges.contains { $0.title == "exact_dependency_caller" }
        })
        let contextAndRelationsReadyMS = milliseconds(since: reprofiledAt)
        check(
            "verifiedBadgesHonest",
            relations.selfTestEdges(inGroup: "Exact").count > 0
                && tree.selfTestVerifiedEdges.allSatisfy { $0.badge == "Verified" }
        )
        check(
            "exactStatusVisible",
            window.selfTestExactStatusText.contains("Exact:") && window.selfTestExactStatusVisible
        )
        let exactCaller = tree.selfTestVerifiedEdges.first { $0.title == "exact_dependency_caller" }
        let callerVisible = check("exactCallerVisible", exactCaller != nil)
        let callerCallSitesHonest = check(
            "exactCallerCallSitesHonest", exactCaller?.subtitle?.contains("2 call sites") == true
        )
        let callerIsOneLevel = check(
            "exactCallerIsOneLevel",
            callerVisible
                && exactCaller?.isExpandable == false
                && exactCaller?.children?.isEmpty == true
                && !relations.selfTestEdges().contains { $0.title == "exact_dependency_caller" && $0.isExpandable }
        )
        check("verifiedBadgeVisibleWithGeometry", relations.selfTestShows(firstFrame("Exact")))
        check("verifiedAndInferredRowsDoNotOverlap", firstFrame("Exact").selfTestIsApart(from: firstFrame("Strong")))
        report("relations", [
            "contextAndRelationsReadyMS": contextAndRelationsReadyMS,
            "extracted": reprofileExtracted,
            "exactCallerVisible": callerVisible,
            "exactCallerCallSitesHonest": callerCallSitesHonest,
            "exactCallerIsOneLevel": callerIsOneLevel,
            "verifiedRowFrame": NSStringFromRect(firstFrame("Exact")),
            "inferredRowFrame": NSStringFromRect(firstFrame("Strong")),
            "relationsVisibleRect": NSStringFromRect(relations.selfTestVisibleRect),
            // metric-only：physicalFootprint 是进程级净指标，而本通道在同一进程里可能
            // 已经跑过真实 rust-analyzer 变体（RA 子进程 + 真实索引会把 footprint 抬到
            // ~150MB）。用 100MB 空载预算去守这个场景不可归因——沿用 M5 对巨档
            // footprint 的同一裁决：只报数，不设布尔门。
            // 空载内存预算由 --self-test / --self-test-reading 的独立进程守。
            "footprintMB": physicalFootprintMB(),
        ])

        if relationFileVisible, let signatureTraitOffset = target.signatureTraitOffset {
            // S2a's async offset commits can leave the reader on the last
            // edge target; this step resolves from the relation file.
            window.selfTestOpen(target.relationFile)
            show(.implementations, at: signatureTraitOffset)
        }
        check("exactImplementationsVisible", waitUntil {
            tree.direction == .implementations && relations.selfTestEdges(inGroup: "Exact").count > 0
        })
        report("relation-exact-implementations")
        func answerHasVerifiedCallers() -> Bool {
            rootIs("answer", .callers) && relations.selfTestEdges(inGroup: "Exact").count > 0
        }
        show(.callers, at: target.relationCallOffset)
        check("exactCallersRestored", waitUntil {
            answerHasVerifiedCallers() && edgeTitles().contains("relation_root")
        })

        let selectedFirst = check(
            "selectedFirstFollowCaller", relations.selfTestSelectEdge(titled: "relation_root")
        )
        let firstSummary = selectedFirst && waitUntil { context.selfTestSummary != exactSummary }
            ? context.selfTestSummary
            : nil
        _ = relations.selfTestExpandPossibleMatches()
        let selectedSecond = check(
            "selectedSecondFollowCaller",
            waitUntil { edgeTitles().contains("main") }
                && relations.selfTestSelectEdge(titled: "main")
        )
        let updatedTwice = check(
            "relationRowsUpdateFollowContext",
            firstSummary != nil && selectedSecond && waitUntil {
                let summary = context.selfTestSummary
                return summary != nil && summary != firstSummary
            }
        )
        let secondSummary = updatedTwice ? context.selfTestSummary : nil
        // S2a made offset navigations commit after their content-identity
        // validation task, so the reader can legitimately sit on the last
        // opened edge target here. This step's intent is clicking the call
        // in the relation file — re-establish it first.
        window.selfTestOpen(target.relationFile)
        click(target.relationCallOffset)
        let followContextRestored = check(
            "relationFollowContextRestored", waitUntil { context.selfTestSummary == exactSummary }
        )
        report("relation-follow-context", [
            "selectedFirst": selectedFirst,
            "firstSummary": firstSummary ?? "",
            "selectedSecond": selectedSecond,
            "secondSummary": secondSummary ?? "",
            "updatedTwice": updatedTwice,
            "restored": followContextRestored,
        ])

        context.selfTestSetPinned(true)
        check("pinnedTargetStable", waitUntil {
            context.selfTestPinned
                && context.selfTestSummary == exactSummary
                && context.selfTestCandidateCount == exactCount
        })
        report("pinnedExact")

        let selectedForDirection = check(
            "selectedForDirection", relations.selfTestSelectEdge(titled: "relation_root")
        )
        let directionGeneration = tree.generation
        if selectedForDirection { relations.selfTestChangeDirection(.calls) }
        check("selectedEdgeDrivesRoot", waitUntil { rootIs("relation_root", .calls) })
        let generationIncremented = check(
            "directionGenerationIncremented", tree.generation > directionGeneration
        )
        report("relation-direction-root", [
            "selectedEdge": selectedForDirection,
            "rootTitle": tree.root?.title ?? "",
            "generationIncremented": generationIncremented,
        ])

        show(.callers, at: target.relationCallOffset)
        let deselectRootReady = check("deselectRootReady", waitUntil(condition: answerHasVerifiedCallers))
        let selectedForDeselect = check(
            "selectedForDeselect",
            deselectRootReady && relations.selfTestSelectEdge(titled: "relation_root")
        )
        func contextState() -> (String?, String?, Int, Bool) {
            (
                context.selfTestSummary, window.selfTestContextProvenance,
                context.selfTestCandidateCount, context.selfTestPinned
            )
        }
        let contextBeforeDeselect = contextState()
        relations.selfTestDeselect()
        let contextPreserved = check("deselectPreservedContext", contextState() == contextBeforeDeselect)
        if selectedForDeselect { relations.selfTestChangeDirection(.calls) }
        check("deselectedRootPreserved", waitUntil { rootIs("answer", .calls) })
        report("relation-deselect-root", [
            "selectedEdge": selectedForDeselect,
            "rootTitle": tree.root?.title ?? "",
            "contextPreserved": contextPreserved,
        ])

        show(.callers, at: target.relationCallOffset)
        let answerCallersReady = check("answerCallersReady", waitUntil(condition: answerHasVerifiedCallers))
        _ = relations.selfTestExpandPossibleMatches()
        // The exact row can arrive before the inferred caller we want to open.
        let selectedForOpen = check(
            "selectedForOpen",
            answerCallersReady && waitUntil { edgeTitles().contains("main") }
                && relations.selfTestSelectEdge(titled: "main")
        )
        let openGeneration = tree.generation
        if selectedForOpen { relations.openSelection(relations.outlineView) }
        check("doubleClickNavigatesAndSetsRoot", waitUntil {
            window.selfTestShows(target.file)
                && tree.root?.title == "main"
                && tree.generation > openGeneration
        })
        report("relation-double-click", [
            "selectedEdge": selectedForOpen,
            "rootTitle": tree.root?.title ?? "",
            "navigated": window.selfTestShows(target.file),
        ])

        let signatureTraitFileVisible = check(
            "signatureTraitFileVisible",
            target.signatureTraitOffset != nil && window.selfTestOpen(target.relationFile)
        )
        if signatureTraitFileVisible, let offset = target.signatureTraitOffset { show(.calls, at: offset) }
        func externalTitle() -> String? {
            relations.selfTestEdges().first { $0.certainty == .unresolved }?.subtitle
        }
        check("externalGroupVisible", waitUntil {
            tree.root?.title == "Backend" && externalTitle() == nil
        })
        check("externalGroupHeaderHonest", externalTitle() == nil)
        report("relation-empty-external", [
            "externalGroupTitle": externalTitle() ?? "",
            "rootTitle": tree.root?.title ?? "",
        ])

        let externalFileVisible = check(
            "externalDemotionFileVisible",
            target.externalRootOffset != nil && window.selfTestOpen(target.relationFile)
        )
        if externalFileVisible, let externalRootOffset = target.externalRootOffset {
            fake.relation.blockNext()
            let requestsBefore = fake.definitionRequestCount
            func definitionRequests() -> Int { fake.definitionRequestCount - requestsBefore }
            func onePossibleRow() -> Bool {
                relations.group(.possible)?.title == "Show 1 possible match"
            }
            let nodeReloadsBefore = relations.nodeReloadCount
            show(.calls, at: externalRootOffset)
            let published = check("heuristicPublishedWhileExactBlocked", waitUntil {
                fake.relation.isBlocked && tree.root?.title == "dependency_call" && onePossibleRow()
            })
            let usedNodeReload = check(
                "firstBatchUsedNodeReload", relations.nodeReloadCount > nodeReloadsBefore
            )
            fake.relation.release()
            let bothFinished = check("bothRelationQueriesFinished", waitUntil { tree.selfTestIsLoaded })
            let promotionRequests = definitionRequests()
            check("defaultDefinitionPromotionSkipped", promotionRequests == 0)
            let rowRetained = check("possibleRowRetainedWithoutPromotion", onePossibleRow())
            let expanded = check("possibleExpandedForValidation", relations.selfTestExpandPossibleMatches())
            check("expandedDefinitionValidationOnDemand", waitUntil { definitionRequests() == 1 })
            report("relation-first-batch", variant: "blocked-root-exact-fake", [
                "heuristicPublishedWhileExactBlocked": published,
                "firstBatchUsedNodeReload": usedNodeReload,
                "bothQueriesFinished": bothFinished,
                "defaultDefinitionPromotionRequests": promotionRequests,
                "possibleRowRetained": rowRetained,
                "possibleExpanded": expanded,
                "expandedDefinitionValidationRequests": definitionRequests(),
            ])
        } else {
            for name in [
                "heuristicPublishedWhileExactBlocked", "firstBatchUsedNodeReload",
                "bothRelationQueriesFinished", "defaultDefinitionPromotionSkipped",
                "possibleRowRetainedWithoutPromotion", "possibleExpandedForValidation",
                "expandedDefinitionValidationOnDemand",
            ] { check(name, false) }
        }
        check("relationFileRestoredAfterDependency", window.selfTestOpen(target.relationFile))

        func receiverRelationCheck(
            offset: UInt32?,
            rootTitle: String,
            edgeTitle: String,
            expectedGroup: String,
            expectedSubtitle: String,
            absentGroup: String
        ) -> (present: Bool, absent: Bool, subtitleHonest: Bool, subtitle: String) {
            guard relationFileVisible, let offset else {
                return (false, false, false, "")
            }
            show(.calls, at: offset)
            if expectedGroup == "Possible" {
                _ = waitUntil { relations.group(.possible)?.title != nil }
            }
            let present = waitUntil {
                if expectedGroup == "Possible" { _ = relations.selfTestExpandPossibleMatches() }
                return tree.root?.title == rootTitle && edgeTitles(expectedGroup).contains(edgeTitle)
            }
            let subtitle = relations.selfTestEdges(inGroup: expectedGroup)
                .first { $0.title == edgeTitle }?.subtitle ?? ""
            return (
                present, !edgeTitles(absentGroup).contains(edgeTitle),
                subtitle == expectedSubtitle, subtitle
            )
        }

        let typed = receiverRelationCheck(
            offset: target.typedReceiverRootOffset,
            rootTitle: "typed_receiver_call",
            edgeTitle: "typed_edge",
            expectedGroup: "Strong",
            expectedSubtitle: "direct",
            absentGroup: "Possible"
        )
        check("typedReceiverStrong", typed.present)
        check("typedReceiverAbsentFromPossible", typed.absent)
        check("typedReceiverNameMatchNoteAbsent", typed.subtitleHonest)
        let inferred = receiverRelationCheck(
            offset: target.inferredReceiverRootOffset,
            rootTitle: "inferred_receiver_call",
            edgeTitle: "inferred_edge",
            expectedGroup: "Possible",
            expectedSubtitle: "direct",
            absentGroup: "Strong"
        )
        check("inferredReceiverProbable", inferred.present)
        check("inferredReceiverAbsentFromPossible", inferred.absent)
        check("inferredReceiverNameMatchNoteAbsent", inferred.subtitleHonest)
        let traitObject = receiverRelationCheck(
            offset: target.traitObjectReceiverRootOffset,
            rootTitle: "trait_object_receiver_call",
            edgeTitle: "trait_object_edge",
            expectedGroup: "Possible",
            expectedSubtitle: "dynamic · name match only",
            absentGroup: "Strong"
        )
        check("traitObjectStaysPossible", traitObject.present)
        check("traitObjectAbsentFromStrongAndProbable", traitObject.absent)
        check("traitObjectSubtitleHonest", traitObject.subtitleHonest)
        report("relation-receiver-types", [
            "typedStrong": typed.present,
            "typedPossible": !typed.absent,
            "typedSubtitle": typed.subtitle,
            "inferredProbable": inferred.present,
            "inferredPossible": !inferred.absent,
            "inferredSubtitle": inferred.subtitle,
            "traitObjectPossible": traitObject.present,
            "traitObjectSubtitle": traitObject.subtitle,
        ])

        let full = runExactZeroCoverageVariant(root: projectRoot, limitations: [])
        let partial = runExactZeroCoverageVariant(
            root: projectRoot, limitations: [.buildScriptsDisabled, .procMacrosDisabled]
        )
        let offline = runExactZeroCoverageVariant(
            root: projectRoot, limitations: [.dependenciesUnavailableOffline]
        )
        check("exactZeroFullCopyHonest", full == "No verified references")
        check(
            "exactZeroPartialCopyHonest",
            partial == "Analysis limited: build scripts disabled; proc macros disabled"
        )
        check("exactZeroOfflineCopyHonest", offline == "Analysis limited: dependencies missing on this Mac")
        check("exactZeroCoverageCopyDistinct", Set([full, partial, offline]).count == 3)
        report("relation-zero-coverage", [
            "full": full ?? "",
            "partial": partial ?? "",
            "offline": offline ?? "",
        ])

        runTrustRevokeExactVariant(check)
        let real = runRealExactVariant(root: root, check)
        check("realProviderPassedOrSkipped", real.passed)
        let realOffline = runRealOfflineCoverageVariant(root: root)
        check("realOfflineCoveragePassedOrSkipped", realOffline.passed)
        runHistoricalExactVariant(check)
        finishExactSelfTest(
            controller: window,
            checks: check.results,
            realProvider: real.status,
            realOfflineCoverage: realOffline.status,
            error: nil
        )
    }

    private func runExactZeroCoverageVariant(
        root: URL,
        limitations: Set<ExactAnalysisLimitation>
    ) -> String? {
        let cache = selfTestTemporaryURL("CodeInsightExactZeroCoverageSelfTest")
        defer { try? FileManager.default.removeItem(at: cache) }
        let coordinator = ExactCoordinator(
            providerFactory: { _ in
                InProcessExactProvider(
                    location: nil,
                    capabilities: [.references],
                    referenceLocations: [],
                    limitations: limitations
                )
            },
            snapshotFactory: ExactSelfTestDirectorySnapshot.factory,
            sandboxAvailable: { true },
            trustRegistry: TrustRegistry(fileURL: cache.appendingPathComponent("trust.json"))
        )
        defer { coordinator.shutdown() }
        let variant = AppModel(indexService: ExactSelfTestIndexService(), exactCoordinator: coordinator)
        variant.openProject(root: root)
        guard waitUntil(condition: {
            guard case .ready = variant.projectState else { return false }
            return coordinator.readiness == .ready
                && coordinator.analysisEnvironment?.limitations == limitations
        }), case let .ready(session, context) = variant.projectState,
        let symbol = try? session.definitions(of: "answer", context: context).first?.0
        else { return nil }

        let tree = variant.relationTree
        tree.setRoot(target: .engine(symbol), direction: .references)
        guard waitUntil(condition: { tree.selfTestIsLoaded }) else { return nil }
        return tree.root?.children?.first { row in
            row.kind == .truncated
                && ["Verified ", "No verified ", "Analysis limited:"].contains {
                    row.title.hasPrefix($0)
                }
        }?.title
    }

    private func runTrustRevokeExactVariant(_ results: SelfTestChecks) {
        let run = ExactSelfTestVariant("fake")
        func fail(_ name: String, _ reason: String) {
            run.report("trust-revoke", ["reason": reason])
            results(name, false)
        }
        guard let fixture = try? makeHistoricalExactSelfTestRepository() else {
            return fail("trustRevokeFixtureReady", "fixture unavailable")
        }
        defer { try? FileManager.default.removeItem(at: fixture) }
        let cache = selfTestTemporaryURL("CodeInsightExactTrustRevokeSelfTest")
        defer { try? FileManager.default.removeItem(at: cache) }
        let provider = ExactSelfTestProviderState()
        let trustFile = cache.appendingPathComponent("trust.json")
        let coordinator = ExactCoordinator(
            providerFactory: { _ in InProcessExactProvider(location: nil, state: provider) },
            snapshotFactory: ExactSelfTestDirectorySnapshot.factory,
            sandboxAvailable: { true },
            trustRegistry: TrustRegistry(fileURL: trustFile)
        )
        let (trustModel, controller) = run.openWindow(coordinator, settings: readerSettings)
        defer { controller.close() }
        func isReady(after modes: [String]) -> Bool {
            coordinator.readiness == .ready && provider.trustModes == modes
        }
        guard controller.selfTestOpenProject(fixture),
              waitUntil(timeout: 30, condition: { isReady(after: ["safe"]) })
        else { return fail("trustRevokeSafeSessionReady", "safe session unavailable") }

        let check = SelfTestChecks()
        let unit = trustModel.activeAnalysisProfileDisplay?
            .projectUnitName ?? fixture.lastPathComponent
        let safeProfileTitle = "Rust · \(unit) · default · Safe"
        func showsStatus(_ text: String) -> Bool {
            waitUntil { controller.selfTestShowsExactStatus(text) }
        }
        func showsProfile(_ title: String) -> Bool {
            waitUntil { controller.selfTestShowsProfile(title) }
        }
        check("trustInitialStatusSafe", showsStatus("Safe"))
        check("trustInitialProfileVisible", showsProfile(safeProfileTitle))
        check("trustInitialProfileTitleSafe", controller.selfTestProfileTitle == safeProfileTitle)

        Task { try? await trustModel.grantCurrentRepositoryTrust() }
        let trusted = check("trustRevokeTrustedReady", waitUntil {
            isReady(after: ["safe", "trusted"]) && coordinator.trustedRepositories.count == 1
        })
        check("trustStatusTrusted", trusted && showsStatus("Trusted"))
        check("trustProfileTitleTrusted", trusted && showsProfile("Rust · \(unit) · default · Trusted"))
        run.report("trusted-status", ["profileTitle": controller.selfTestProfileTitle])

        let settingsTrustModel = TrustListModel()
        settingsTrustModel.replace(coordinator.trustedRepositories)
        let revoke: @MainActor (URL) async -> Void = { repositoryURL in
            try? await trustModel.revokeRepositoryTrust(repositoryURL)
            await settingsTrustModel.refresh(from: coordinator.trustRegistry)
        }
        let settingsController = ReaderSettingsWindowController(
            settings: readerSettings,
            trustModel: settingsTrustModel,
            keyBindingsModel: KeyBindingSettingsModel(table: keyBindingTable) { _ in },
            onRevoke: revoke,
            onClearCache: { .cleared },
            onChange: { _ in }
        )
        settingsController.window?.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        settingsController.showWindow(nil)
        defer { settingsController.close() }

        let trustView = NSHostingView(
            rootView: TrustSettingsView(trustModel: settingsTrustModel, onRevoke: revoke)
        )
        let layoutWindow = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 560, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        layoutWindow.contentView = trustView
        layoutWindow.orderFront(nil)
        defer { layoutWindow.close() }
        func layOut() {
            trustView.layoutSubtreeIfNeeded()
            settingsController.window?.displayIfNeeded()
            layoutWindow.displayIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
        }
        layOut()
        check("trustRevokeListRowLaidOut", selfTestListRowCount(in: trustView) == 1)

        Task { try? await trustModel.revokeRepositoryTrust(fixture) }
        let rebuiltSafe = check("trustRevokePreparedSafe", waitUntil {
            isReady(after: ["safe", "trusted", "safe"])
        })
        layOut()
        check("trustRevokeRepositoriesEmpty", coordinator.trustedRepositories.isEmpty)
        let trustJSON = try? JSONSerialization.jsonObject(with: Data(contentsOf: trustFile))
        check("trustRevokeJSONEmpty", (trustJSON as? [String: Any])?.isEmpty == true)
        check("trustRevokeClosedTrustedSession", provider.closedSessions.contains(2))
        check("trustRevokeStatusIsSafe", rebuiltSafe && showsStatus("Safe"))
        check("trustRevokeProfileTitleIsSafe", rebuiltSafe && showsProfile(safeProfileTitle))
        run.report("trust-revoke", check.results)
        results.add(check)
    }

    private func runHistoricalExactVariant(_ check: SelfTestChecks) {
        let run = ExactSelfTestVariant("historical-fake")
        func fail(_ reason: String) {
            run.report("failed", ["reason": reason])
            for name in [
                "historicalExactVisible", "historicalInitialStatusSafe", "providerRootIsCheckout",
                "uiPathIsRepoRelative", "historicalProvenanceAttributed",
            ] { check(name, false) }
        }
        let fixture: URL
        do {
            fixture = try makeHistoricalExactSelfTestRepository()
        } catch {
            return fail(error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: fixture) }

        let snapshot: CommitSnapshot
        do {
            snapshot = try CommitSnapshot(repositoryURL: fixture, revision: "HEAD~1")
        } catch {
            return fail(error.localizedDescription)
        }
        guard let target = exactSelfTestTarget(root: fixture) else {
            return fail("target unavailable")
        }

        let cache = selfTestTemporaryURL("CodeInsightExactHistorySelfTest")
        defer { try? FileManager.default.removeItem(at: cache) }
        let checkoutStore = CheckoutStore(parentURL: cache.appendingPathComponent("checkouts"))
        let provider = ExactSelfTestProviderState()
        let coordinator = ExactCoordinator(
            providerFactory: { root in
                provider.root = root
                return InProcessExactProvider(location: ExactLocation(
                    file: root.appendingPathComponent("src/lib.rs").path,
                    byteOffset: 7,
                    line: 1,
                    column: 8
                ))
            },
            trustRegistry: TrustRegistry(fileURL: cache.appendingPathComponent("trust.json")),
            checkoutStore: checkoutStore
        )
        let (historyModel, controller) = run.openWindow(
            coordinator, indexService: ProjectIndexService(), settings: readerSettings
        )
        defer { controller.close() }
        let revision = snapshot.commitOID.hex
        guard controller.selfTestOpenProject(fixture),
              waitUntil(timeout: 30, condition: { !historyModel.commitPicker.isLoading }),
              controller.selectCommit(revision),
              waitUntil(timeout: 30, condition: {
                  historyModel.currentRevision == revision
                      && historyModel.snapshotPhase == .fullReady
                      && coordinator.readiness == .ready
              }),
              controller.selfTestOpen(target.file)
        else { return fail("HEAD~1 switch or file open failed") }

        check("historicalInitialStatusSafe", waitUntil {
            controller.selfTestExactStatusText.contains("Safe")
        })
        controller.selfTestReaderClick(offset: target.clickOffset, commandClick: false)
        check("historicalExactVisible", waitUntil {
            controller.selfTestContextProvenance?.contains("Exact") == true
        })
        let providerRoot = provider.root?.path
        let uiPath = historyModel.contextWindow.displayedCandidate?.path
        let provenance = controller.selfTestContextProvenance ?? ""
        run.report("historicalExact", [
            "revision": revision,
            "providerRoot": orNull(providerRoot),
            "providerRootIsCheckout": check(
                "providerRootIsCheckout",
                providerRoot?.hasPrefix(checkoutStore.parentURL.path) == true
            ),
            "uiPath": orNull(uiPath),
            "uiPathIsRepoRelative": check("uiPathIsRepoRelative", uiPath == "src/lib.rs"),
            "provenanceAttributed": check(
                "historicalProvenanceAttributed",
                provenance.contains(revision.prefix(7)) && provenance.contains("(checkout)")
            ),
        ])
    }

    private func runRealExactVariant(
        root: URL,
        _ check: SelfTestChecks
    ) -> ExactSelfTestVariant.Outcome {
        let run = ExactSelfTestVariant("rust-analyzer")
        func skip(_ status: String, _ reason: String) -> ExactSelfTestVariant.Outcome {
            run.skip(status, reason, [
                "textDocumentImplementationReached": false,
                "callHierarchyIncomingCallsReached": false,
                "callHierarchyOutgoingCallsReached": false,
            ])
        }
        guard let executable = RustAnalyzerProvider.findExecutable() else {
            return skip("not-installed", "rust-analyzer not installed")
        }
        let fixtureRoot = exactSelfTestFixtureRoot(root: root)
        guard let target = exactSelfTestTarget(root: fixtureRoot) else {
            return skip("fixture-unavailable", "real-provider fixture unavailable")
        }
        let cache = selfTestTemporaryURL("CodeInsightExactRealSelfTest")
        defer { try? FileManager.default.removeItem(at: cache) }
        let coordinator = ExactCoordinator(
            providerFactory: { projectURL in
                try RustAnalyzerProvider(
                    projectURL: projectURL,
                    executableURL: executable,
                    cacheURL: cache,
                    requestTimeout: 30,
                    closeGrace: 0.5
                )
            },
            snapshotFactory: ExactSelfTestDirectorySnapshot.factory,
            trustRegistry: TrustRegistry(fileURL: cache.appendingPathComponent("trust.json"))
        )
        let (model, controller) = run.openWindow(coordinator, settings: readerSettings)
        defer { controller.close() }
        guard controller.selfTestOpenProject(fixtureRoot), controller.selfTestOpen(target.file) else {
            return run.fail("project", "project or file unavailable")
        }
        if case .off(let reason) = coordinator.readiness {
            return skip("sandbox-unavailable", reason)
        }
        // Ready now means rust-analyzer finished loading, not just started.
        let initialStatusSafe = waitUntil(timeout: 45) {
            coordinator.readiness == .ready && controller.selfTestExactStatusText.contains("Safe")
        }
        run.report("initial-status")
        guard initialStatusSafe else {
            if case .off(let reason) = coordinator.readiness {
                return skip("sandbox-unavailable", reason)
            }
            return run.fail("initial-status")
        }
        guard let definitionOffset = UInt32(exactly: target.definition.byteOffset) else {
            return run.fail("fixture")
        }

        var cold = RelationTiming()
        var warm = RelationTiming()
        let relations = controller.relationController
        var timed = [check("realRelationTimingFileVisible", controller.selfTestOpen(target.relationFile))]
        if timed[0] {
            func measure() -> RelationTiming {
                measureRelationTiming(
                    controller: controller, offset: definitionOffset, direction: .callers, timeout: 45
                )
            }
            cold = measure()
            warm = measure()
        }
        timed += [
            check("realRelationColdFirstActionableSelectable", cold.selectsFirstRow(in: relations)),
            check("realRelationWarmFirstActionableSelectable", warm.selectsFirstRow(in: relations)),
            check("realRelationColdTimingFieldsValid", cold.isValid),
            check("realRelationWarmTimingFieldsValid", warm.isValid),
        ]
        relations.selfTestDeselect()
        run.report("relation-timing", [
            "measurementScope": "real rust-analyzer",
            "thresholdBasis": "structural-only; threshold pending host measurement",
            "cold": cold.json,
            "warm": warm.json,
            "coldHeuristicFirstObserved": cold.firstActionableKind == "heuristic",
            "warmHeuristicFirstObserved": warm.firstActionableKind == "heuristic",
        ])
        guard !timed.contains(false), controller.selfTestOpen(target.file) else {
            return run.fail("relation-timing")
        }

        func contextIsExact() -> Bool {
            controller.selfTestContextProvenance?.contains("Exact") == true
        }
        let context = controller.contextController
        let contextStartedAt = ContinuousClock.now
        controller.selfTestReaderClick(offset: target.clickOffset, commandClick: false)
        let contextVisible = waitUntil { context.selfTestCandidateCount >= 1 }
        let contextFirstActionableMS = contextVisible ? milliseconds(since: contextStartedAt) : 0
        let fuzzyCount = context.selfTestCandidateCount
        run.report("fuzzy", [
            "fuzzyVisibleBeforeExact": contextVisible
                && controller.selfTestContextProvenance?.contains("Exact") == false,
        ])
        guard contextVisible else { return run.fail("context") }

        let finished = waitUntil(timeout: 45) {
            if contextIsExact() { return true }
            return switch coordinator.readiness {
            case .off, .unavailable: true
            case .preparing, .ready: false
            }
        }
        if case .off(let reason) = coordinator.readiness {
            return skip("sandbox-unavailable", reason)
        }
        if case .unavailable(let reason) = coordinator.readiness {
            return run.fail("unavailable", reason)
        }
        let exactVisible = finished && contextIsExact()
        let contextExactMS = exactVisible ? milliseconds(since: contextStartedAt) : 0
        let fuzzyRetained = context.selfTestCandidateCount >= fuzzyCount
        run.report("exact", [
            "contextFirstActionableMS": contextFirstActionableMS,
            "contextExactMS": contextExactMS,
        ])
        guard exactVisible && fuzzyRetained,
              let signatureTraitOffset = target.signatureTraitOffset,
              let relationRootOffset = target.relationRootOffset,
              controller.selfTestOpen(target.relationFile)
        else { return run.fail("exact") }

        let tree = model.relationTree
        /// Asks for one relation and waits for the verified edges it must have.
        func reaches(
            _ direction: RelationTreeModel.Direction,
            at offset: UInt32,
            root: String,
            edges expected: [String: String],
            step: String,
            name: String
        ) -> Bool {
            func edges() -> [[String: String]] {
                tree.selfTestVerifiedEdges.compactMap { edge in
                    edge.target.map { ["symbol": edge.title, "file": $0.path] }
                }
            }
            controller.selfTestReaderRelation(offset: offset, direction: direction)
            let reached = check(name, waitUntil(timeout: 45) {
                tree.direction == direction && tree.root?.title == root
                    && expected.allSatisfy { edges().contains(["symbol": $0, "file": $1]) }
            })
            run.report(reached ? step : "failed", [name: reached, "exactEdges": edges()])
            return reached
        }
        guard reaches(
            .implementations, at: signatureTraitOffset, root: "Backend",
            edges: ["ExactFixtureBackend": "src/lib.rs"],
            step: "real-implementations", name: "textDocumentImplementationReached"
        ) else { return run.fail("implementations") }
        guard reaches(
            .callers, at: definitionOffset, root: "answer",
            edges: ["relation_root": "src/lib.rs", "main": "src/main.rs"],
            step: "real-incoming-calls", name: "callHierarchyIncomingCallsReached"
        ) else { return run.fail("incoming-calls") }
        guard reaches(
            .calls, at: relationRootOffset, root: "relation_root",
            edges: ["answer": "src/lib.rs"],
            step: "real-outgoing-calls", name: "callHierarchyOutgoingCallsReached"
        ) else { return run.fail("outgoing-calls") }

        controller.selfTestReaderRelation(offset: definitionOffset, direction: .references)
        let referencesReached = waitUntil(timeout: 45) {
            tree.direction == .references
                && tree.selfTestVerifiedEdges.contains {
                    $0.target != nil && $0.title.hasPrefix("main.rs:")
                }
        }
        run.report(
            referencesReached ? "real-references" : "failed",
            ["textDocumentReferencesReached": referencesReached]
        )
        return referencesReached ? ("passed", true) : run.fail("references")
    }

    private func runRealOfflineCoverageVariant(root: URL) -> ExactSelfTestVariant.Outcome {
        let run = ExactSelfTestVariant("rust-analyzer-offline")
        guard let executable = RustAnalyzerProvider.findExecutable() else {
            return run.skip("not-installed", "rust-analyzer not installed")
        }
        let fixture: URL
        do {
            fixture = try makeOfflineExactSelfTestFixture(source: exactSelfTestFixtureRoot(root: root))
        } catch {
            return run.fail("fixture", error.localizedDescription)
        }
        defer { try? FileManager.default.removeItem(at: fixture) }
        let cache = selfTestTemporaryURL("CodeInsightExactOfflineSelfTest")
        defer { try? FileManager.default.removeItem(at: cache) }
        let observedDiagnostic = OSAllocatedUnfairLock(initialState: "")
        let coordinator = ExactCoordinator(
            providerFactory: { projectURL in
                try RustAnalyzerProvider(
                    projectURL: projectURL,
                    executableURL: executable,
                    cacheURL: cache,
                    requestTimeout: 30,
                    closeGrace: 0.5,
                    diagnosticObserver: { diagnostic in
                        observedDiagnostic.withLock { $0 = diagnostic }
                    }
                )
            },
            snapshotFactory: ExactSelfTestDirectorySnapshot.factory,
            trustRegistry: TrustRegistry(fileURL: cache.appendingPathComponent("trust.json"))
        )
        let (_, controller) = run.openWindow(coordinator, settings: readerSettings)
        defer { controller.close() }
        controller.openProject(root: fixture)
        _ = waitUntil(timeout: 45) { coordinator.readiness != .preparing }
        switch coordinator.readiness {
        case .ready: break
        case .off(let reason): return run.skip("sandbox-unavailable", reason)
        case .unavailable(let reason): return run.fail("unavailable", reason)
        case .preparing: return run.fail("readiness-timeout", "provider-readiness-timeout")
        }
        guard waitUntil(timeout: 15, condition: {
            coordinator.analysisEnvironment?.limitations.contains(.dependenciesUnavailableOffline) == true
        }) else {
            let diagnostic = observedDiagnostic.withLock { $0.lowercased() }
            func mentions(_ texts: String...) -> Bool { texts.contains(where: diagnostic.contains) }
            let offlineDiagnosticArrived =
                mentions("--offline", "offline mode", "cargo_net_offline")
                && mentions("failed", "no matching package", "not found")
            let extra: [String: Any] = [
                "diagnosticsObserved": offlineDiagnosticArrived,
                "noDefinitionRequest": true,
            ]
            return offlineDiagnosticArrived
                ? run.fail("coverage", "offline-diagnostics-without-coverage", extra)
                : run.skip("diagnostics-timeout", "diagnostics-timeout", extra)
        }
        let passed = waitUntil {
            let status = controller.selfTestExactStatusText
            return status.contains("deps missing") && status.contains("Safe")
        }
        run.report(passed ? "offline-coverage" : "failed", ["noDefinitionRequest": true])
        return passed ? ("passed", true) : run.fail("coverage")
    }

    fileprivate static func emitExactStep(
        _ step: String,
        variant: String,
        controller: MainWindowController?,
        extra: [String: Any] = [:]
    ) {
        let context = controller?.contextController
        let object: [String: Any] = [
            "step": step,
            "variant": variant,
            "readerFile": orNull(controller?.displayedReaderFile?.lastPathComponent),
            "contextSummary": orNull(context?.selfTestSummary),
            "contextProvenance": orNull(controller?.selfTestContextProvenance),
            "candidateCount": context?.selfTestCandidateCount ?? 0,
            "pinned": context?.selfTestPinned ?? false,
            "exactGroupRowCount": controller?.relationController.selfTestEdges(inGroup: "Exact").count ?? 0,
            "exactGroupTitle": NSNull(),
            "exactStatusText": controller?.selfTestExactStatusText ?? "Exact: unavailable",
        ]
        writeJSON(object.merging(extra) { _, new in new })
    }

    private func finishExactSelfTest(
        controller: MainWindowController?,
        checks: [String: Bool],
        realProvider: String,
        realOfflineCoverage: String = "not-run",
        error: String?
    ) -> Never {
        let passed = error == nil && !checks.isEmpty && !checks.values.contains(false)
        var summary: [String: Any] = checks
        summary["passed"] = passed
        summary["realProvider"] = realProvider
        summary["realOfflineCoverage"] = realOfflineCoverage
        if let error { summary["error"] = error }
        Self.emitExactStep("summary", variant: "all", controller: controller, extra: summary)
        Self.exitSelfTest(channel: "exact", status: passed ? 0 : 1)
    }
}

/// A second window over its own model and provider, and the lines it prints.
@MainActor
private final class ExactSelfTestVariant {
    typealias Outcome = (status: String, passed: Bool)

    private let name: String
    private var controller: MainWindowController?

    init(_ name: String) { self.name = name }

    func openWindow(
        _ coordinator: ExactCoordinator,
        indexService: any IndexService = ExactSelfTestIndexService(),
        settings: ReaderSettings
    ) -> (AppModel, MainWindowController) {
        let model = AppModel(indexService: indexService, exactCoordinator: coordinator)
        let controller = MainWindowController(model: model, settings: settings, offscreen: true)
        controller.showWindow(nil)
        self.controller = controller
        return (model, controller)
    }

    func report(_ step: String, _ extra: [String: Any] = [:]) {
        AppDelegate.emitExactStep(step, variant: name, controller: controller, extra: extra)
    }

    func skip(_ status: String, _ reason: String, _ extra: [String: Any] = [:]) -> Outcome {
        report("skipped", extra.merging(["reason": reason]) { _, new in new })
        return ("skipped:" + status, true)
    }

    /// Prints a line only when there is a reason no earlier line gave.
    func fail(_ status: String, _ reason: String? = nil, _ extra: [String: Any] = [:]) -> Outcome {
        if let reason { report("failed", extra.merging(["reason": reason]) { _, new in new }) }
        return ("failed:" + status, false)
    }
}

struct ExactSelfTestTarget {
    let file: URL
    let clickOffset: UInt32
    let definition: ExactLocation
    let referenceLocations: [ExactLocation]
    let dependencyFile: URL
    let dependencyDefinition: ExactLocation
    let relationFile: URL
    let relationCallOffset: UInt32
    let relationRootOffset: UInt32?
    let localReferenceDeclarationOffset: UInt32?
    let localReferenceUseOffset: UInt32?
    let signatureTraitOffset: UInt32?
    let externalRootOffset: UInt32?
    let externalCallOffset: UInt32?
    let typedReceiverRootOffset: UInt32?
    let inferredReceiverRootOffset: UInt32?
    let traitObjectReceiverRootOffset: UInt32?
}

/// Indexes without the persistent cache so every self-test run starts cold.
struct ExactSelfTestIndexService: IndexService {
    func captureSnapshot(root: URL, revision: String?) async throws -> any Snapshot {
        try await Task.detached(priority: .userInitiated) {
            if let revision {
                return try CommitSnapshot(repositoryURL: root, revision: revision) as any Snapshot
            }
            return try WorktreeSnapshot(repositoryURL: root) as any Snapshot
        }.value
    }

    func prepareSnapshots(
        _ snapshot: any Snapshot,
        root: URL,
        languages: [LanguageID]
    ) async throws -> [ProjectIndexer.PreparedSnapshot] {
        try await Task.detached(priority: .userInitiated) {
            try ProjectIndexer().prepareSnapshots(snapshot, into: ProjectIndexStore(), languages: languages)
        }.value
    }

    func completeSnapshot(_ prepared: ProjectIndexer.PreparedSnapshot) async throws -> [EngineSession] {
        try await Task.detached(priority: .userInitiated) {
            try ProjectIndexer().completeSnapshot(prepared)
        }.value
    }
}

struct ExactSelfTestDirectorySnapshot: Snapshot {
    let snapshotID = SnapshotID(rawValue: UUID())
    let objectFormat = GitObjectFormat.sha1
    let sourceKind = SourceKind.untracked
    let configurationPaths = ["Cargo.toml"]
    static let factory: ExactCoordinator.SnapshotFactory = { root, _ in
        try ExactSelfTestDirectorySnapshot(root: root)
    }
    private let root: URL
    private let files = ["src/lib.rs", "src/main.rs"]

    init(root: URL) throws {
        self.root = root.standardizedFileURL
        for file in files + configurationPaths { _ = try readBytes(path: file) }
    }

    func listFiles() -> [(path: String, contentID: ContentID, fileMode: FileMode)] {
        files.compactMap { path in
            guard let bytes = try? readBytes(path: path) else { return nil }
            return (path, ContentID.sha256(of: bytes), .regular)
        }
    }

    func readBytes(path: String) throws -> [UInt8] {
        guard (files + configurationPaths).contains(path) else { throw GitError.missingPath(path) }
        return [UInt8](try Data(
            contentsOf: root.appendingPathComponent(path),
            options: .mappedIfSafe
        ))
    }
}

/// Gives the same prepared answers whatever it is asked.
final class InProcessExactProvider: ExactProvider, @unchecked Sendable {
    let language: LanguageID = .rust
    let capabilities: ExactCapabilities
    let toolVersion = "in-process-fake-1"
    var dependencyRoots: [URL] = []
    fileprivate let location: ExactLocation?
    fileprivate let implementationLocations: [ExactLocation]?
    fileprivate let referenceLocations: [ExactLocation]?
    fileprivate let callHierarchyItems: [ExactCallHierarchyItem]?
    fileprivate let incomingRelations: [ExactCallRelation]?
    fileprivate let outgoingRelations: [ExactCallRelation]?
    fileprivate let externalFile: String?
    fileprivate let externalOffset: Int?
    fileprivate let externalLocation: ExactLocation?
    fileprivate let state: ExactSelfTestProviderState?
    private let limitations: Set<ExactAnalysisLimitation>?

    init(
        location: ExactLocation?,
        capabilities: ExactCapabilities = [.definition],
        implementationLocations: [ExactLocation]? = nil,
        referenceLocations: [ExactLocation]? = nil,
        callHierarchyItems: [ExactCallHierarchyItem]? = nil,
        incomingRelations: [ExactCallRelation]? = nil,
        outgoingRelations: [ExactCallRelation]? = nil,
        externalFile: String? = nil,
        externalOffset: Int? = nil,
        externalLocation: ExactLocation? = nil,
        state: ExactSelfTestProviderState? = nil,
        limitations: Set<ExactAnalysisLimitation>? = nil
    ) {
        self.location = location
        self.capabilities = capabilities
        self.implementationLocations = implementationLocations
        self.referenceLocations = referenceLocations
        self.callHierarchyItems = callHierarchyItems
        self.incomingRelations = incomingRelations
        self.outgoingRelations = outgoingRelations
        self.externalFile = externalFile
        self.externalOffset = externalOffset
        self.externalLocation = externalLocation
        self.state = state
        self.limitations = limitations
    }

    /// The answers the main window's checks expect from the exact fixture.
    convenience init(fixture target: ExactSelfTestTarget?, state: ExactSelfTestProviderState) {
        guard let target else {
            self.init(location: nil, state: state)
            return
        }
        func item(_ name: String, _ file: URL, _ location: ExactLocation) -> ExactCallHierarchyItem {
            ExactCallHierarchyItem(
                name: name,
                kind: 12,
                uri: file.absoluteString,
                range: location,
                selectionRange: location,
                data: nil
            )
        }
        let caller = item(
            "exact_dependency_caller", target.dependencyFile, target.dependencyDefinition
        )
        self.init(
            location: target.definition,
            capabilities: [.definition, .implementations, .callHierarchy, .references],
            implementationLocations: [target.dependencyDefinition],
            referenceLocations: target.referenceLocations,
            callHierarchyItems: [item("answer", target.relationFile, target.definition)],
            incomingRelations: [ExactCallRelation(item: caller, callSites: (0...1).map {
                ExactLocation(
                    file: "src/lib.rs",
                    byteOffset: Int(target.relationCallOffset) + $0,
                    line: 1,
                    column: 1 + $0
                )
            })],
            outgoingRelations: [ExactCallRelation(item: caller, callSites: [])],
            externalFile: "src/lib.rs",
            externalOffset: target.externalCallOffset.map(Int.init),
            externalLocation: target.dependencyDefinition,
            state: state
        )
    }

    func prepare(
        snapshot: any Snapshot,
        profile: ExactProfileKey,
        trustMode: TrustMode
    ) throws -> any ExactSession {
        InProcessExactSession(
            provider: self,
            attribution: ExactAttribution(
                provider: "fake-exact",
                toolVersion: toolVersion,
                configFingerprint: profile.configFingerprint,
                environmentFingerprint: profile.environmentFingerprint,
                featureSelection: profile.featureSelection,
                environment: ExactAnalysisEnvironment(
                    trustMode: trustMode,
                    limitations: limitations ?? (trustMode == .safe
                        ? [.buildScriptsDisabled, .procMacrosDisabled]
                        : [])
                ),
                generatedAt: Date(timeIntervalSince1970: 0)
            ),
            ordinal: state?.recordPrepare(
                trustMode: trustMode,
                featureSelection: profile.featureSelection
            )
        )
    }
}

private final class InProcessExactSession: ExactSession, @unchecked Sendable {
    let readiness: ExactReadiness = .ready
    let attribution: ExactAttribution
    private let provider: InProcessExactProvider
    private let ordinal: Int?

    init(provider: InProcessExactProvider, attribution: ExactAttribution, ordinal: Int?) {
        self.provider = provider
        self.attribution = attribution
        self.ordinal = ordinal
    }

    var negotiatedCapabilities: ExactCapabilities { provider.capabilities }

    private func whenSupported<Answer>(
        _ capability: ExactCapabilities,
        _ answer: Answer?
    ) -> Answer? {
        negotiatedCapabilities.contains(capability) ? answer : nil
    }

    func definition(file: String, byteOffset: Int) throws -> ExactDefinitionQueryResult {
        guard negotiatedCapabilities.contains(.definition) else {
            return .unavailable("definition unsupported")
        }
        provider.state?.recordDefinitionRequest()
        func answer() -> ExactLocation? {
            Thread.sleep(forTimeInterval: 0.25)
            let isExternal = file == provider.externalFile && byteOffset == provider.externalOffset
            return isExternal ? provider.externalLocation : provider.location
        }
        let location = if let gate = provider.state?.definition { gate.pass(answer) } else { answer() }
        return .completed(location.map { [ExactTarget(location: $0)] } ?? [])
    }

    func implementations(file: String, byteOffset: Int) throws -> [ExactLocation]? {
        whenSupported(.implementations, provider.implementationLocations)
    }

    func references(
        file: String,
        byteOffset: Int,
        includeDeclaration: Bool
    ) throws -> [ExactLocation]? {
        whenSupported(.references, provider.referenceLocations)
    }

    func prepareCallHierarchy(file: String, byteOffset: Int) throws -> [ExactCallHierarchyItem]? {
        whenSupported(.callHierarchy, provider.callHierarchyItems)
    }

    func incomingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? {
        calls(provider.incomingRelations)
    }

    func outgoingCalls(item: ExactCallHierarchyItem) throws -> [ExactCallRelation]? {
        calls(provider.outgoingRelations)
    }

    private func calls(_ relations: [ExactCallRelation]?) -> [ExactCallRelation]? {
        guard negotiatedCapabilities.contains(.callHierarchy) else { return nil }
        provider.state?.waitForNextRelationDelay()
        provider.state?.relation.pass {}
        return relations
    }

    func cancel() {}
    func close() {
        if let ordinal { provider.state?.recordClose(ordinal: ordinal) }
    }
}

/// Holds the next request that arrives until the test releases it.
final class ExactSelfTestGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var shouldBlockNext = false
    private var blocked = false
    private var returned = false

    var isBlocked: Bool { condition.withLock { blocked } }
    var hasReturned: Bool { condition.withLock { returned } }

    func blockNext() {
        condition.withLock { (shouldBlockNext, blocked, returned) = (true, false, false) }
    }

    func release() {
        condition.withLock {
            (shouldBlockNext, blocked) = (false, false)
            condition.broadcast()
        }
    }

    func pass<Answer>(_ answer: () -> Answer) -> Answer {
        let wasBlocked = condition.withLock {
            guard shouldBlockNext else { return false }
            (shouldBlockNext, blocked) = (false, true)
            while blocked { condition.wait() }
            return true
        }
        defer { if wasBlocked { condition.withLock { returned = true } } }
        return answer()
    }
}

final class ExactSelfTestProviderState: @unchecked Sendable {
    private struct Record {
        var root: URL?
        var trustModes: [String] = []
        var featureSelections: [FeatureSelection] = []
        var closedSessions: Set<Int> = []
        var definitionRequestCount = 0
        var nextRelationDelay: TimeInterval = 0
    }

    let definition = ExactSelfTestGate()
    let relation = ExactSelfTestGate()
    private let record = OSAllocatedUnfairLock(initialState: Record())

    var root: URL? {
        get { record.withLock { $0.root } }
        set { record.withLock { $0.root = newValue } }
    }
    var trustModes: [String] { record.withLock { $0.trustModes } }
    var closedSessions: Set<Int> { record.withLock { $0.closedSessions } }
    var featureSelections: [FeatureSelection] { record.withLock { $0.featureSelections } }
    var definitionRequestCount: Int { record.withLock { $0.definitionRequestCount } }

    func recordDefinitionRequest() { record.withLock { $0.definitionRequestCount += 1 } }

    func delayNextRelation(by delay: TimeInterval) {
        record.withLock { $0.nextRelationDelay = delay }
    }

    func waitForNextRelationDelay() {
        let delay = record.withLock { record in
            defer { record.nextRelationDelay = 0 }
            return record.nextRelationDelay
        }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    }

    func recordPrepare(trustMode: TrustMode, featureSelection: FeatureSelection) -> Int {
        record.withLock {
            $0.trustModes.append(trustMode == .safe ? "safe" : "trusted")
            $0.featureSelections.append(featureSelection)
            return $0.trustModes.count
        }
    }

    func recordClose(ordinal: Int) {
        record.withLock { _ = $0.closedSessions.insert(ordinal) }
    }
}

/// A fixture source file, and where the texts the checks look for start.
private struct ExactSelfTestSource {
    let file: URL
    let path: String
    let text: String

    init?(_ file: URL, path: String) {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        self.file = file
        self.path = path
        self.text = text
    }

    /// The offset of `text`, or of `name` inside its first occurrence.
    func offset(of text: String, name: String? = nil, last: Bool = false) -> UInt32? {
        guard var range = self.text.range(of: text, options: last ? .backwards : []) else { return nil }
        if let name {
            guard let inner = self.text[range].range(of: name) else { return nil }
            range = inner
        }
        return UInt32(exactly: self.text[..<range.lowerBound].utf8.count)
    }

    func location(at offset: UInt32) -> ExactLocation? {
        LineTable(bytes: Array(text.utf8)).lineColumn(at: offset).map {
            ExactLocation(file: path, byteOffset: Int(offset), line: Int($0.line), column: Int($0.column))
        }
    }

    func location(of text: String) -> ExactLocation? {
        offset(of: text).flatMap(location(at:))
    }
}

func exactSelfTestTarget(root: URL) -> ExactSelfTestTarget? {
    let root = root.standardizedFileURL
    let dependencyFile = root.deletingLastPathComponent().appendingPathComponent(
        "fake-registry/registry/src/index.crates.io-1949cf8c6b5b557f/"
            + "dependency-fixture-1.2.3/src/lib.rs"
    )
    guard let main = ExactSelfTestSource(
              root.appendingPathComponent("src/main.rs"), path: "src/main.rs"
          ),
          let library = ExactSelfTestSource(
              root.appendingPathComponent("src/lib.rs"), path: "src/lib.rs"
          ),
          let clickOffset = main.offset(of: "answer();", last: true),
          let click = main.location(at: clickOffset),
          let definition = library.location(of: "answer"),
          let relationCallOffset = library.offset(of: "answer()", last: true),
          let relationCall = library.location(at: relationCallOffset)
    else { return nil }
    let dependency = ExactSelfTestSource(dependencyFile, path: dependencyFile.path)
        .flatMap { $0.location(of: "dependency_target") }
    return ExactSelfTestTarget(
        file: main.file,
        clickOffset: clickOffset,
        definition: definition,
        referenceLocations: [click, relationCall],
        dependencyFile: dependency == nil ? library.file : dependencyFile,
        dependencyDefinition: dependency ?? definition,
        relationFile: library.file,
        relationCallOffset: relationCallOffset,
        relationRootOffset: library.offset(of: "pub fn relation_root", name: "relation_root"),
        localReferenceDeclarationOffset: library.offset(of: "receiver = InferredReceiver::new()"),
        localReferenceUseOffset: library.offset(of: "receiver.inferred_edge()"),
        signatureTraitOffset: library.offset(of: "pub trait Backend", name: "Backend"),
        externalRootOffset: library.offset(of: "dependency_call"),
        externalCallOffset: library.offset(of: "values.len()", last: true),
        typedReceiverRootOffset: library.offset(of: "typed_receiver_call"),
        inferredReceiverRootOffset: library.offset(of: "inferred_receiver_call"),
        traitObjectReceiverRootOffset: library.offset(of: "trait_object_receiver_call")
    )
}

func exactSelfTestFixtureRoot(root: URL) -> URL {
    root.standardizedFileURL.appendingPathComponent(
        "Tests/CodeInsightExactTests/Fixtures/exact_fixture",
        isDirectory: true
    )
}

private func makeOfflineExactSelfTestFixture(source: URL) throws -> URL {
    let destination = selfTestTemporaryURL("CodeInsightExactOfflineFixture")
    try FileManager.default.copyItem(at: source, to: destination)
    let manifestURL = destination.appendingPathComponent("Cargo.toml")
    var manifest = try String(contentsOf: manifestURL, encoding: .utf8)
    manifest += """

        [dependencies]
        codeinsight-definitely-missing-offline-dependency = "99.99.99"
        """
    try manifest.write(to: manifestURL, atomically: true, encoding: .utf8)
    return destination
}

private func makeHistoricalExactSelfTestRepository() throws -> URL {
    try makeSelfTestRepository("CodeInsightExactHistoryFixture", commits: [
        ("definition line 1", [
            "Cargo.toml": "[package]\nname='history'\nversion='0.1.0'\nedition='2021'\n",
            "src/main.rs": "use history::answer;\nfn main() { let _ = answer(); }\n",
            "src/lib.rs": "pub fn answer() -> u8 { 1 }\n",
        ]),
        ("definition line 3", ["src/lib.rs": "// moved\n// again\npub fn answer() -> u8 { 2 }\n"]),
    ])
}

@MainActor
private func selfTestListRowCount(in view: NSView) -> Int {
    max(
        (view as? NSTableView)?.numberOfRows ?? 0,
        view.subviews.map(selfTestListRowCount(in:)).max() ?? 0
    )
}
