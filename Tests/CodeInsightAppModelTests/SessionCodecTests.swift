import CodeInsightCore
import Foundation
import Testing
@testable import CodeInsightAppModel

@Test
func sessionCodecWritesV2LanguageArrayAndDecodesV1Singleton() throws {
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .python,
        revision: nil,
        activeTabOrdinal: nil,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: []
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let object = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    #expect(object["schemaVersion"] as? Int == 5)
    #expect(object["languages"] as? [Int] == [Int(LanguageID.python.rawValue)])
    #expect(object["language"] == nil)
    #expect(try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    ).languages == [.python])

    var v1Explicit = object
    v1Explicit["schemaVersion"] = 1
    v1Explicit["language"] = NSNumber(value: LanguageID.typescript.rawValue)
    v1Explicit.removeValue(forKey: "languages")
    let explicit = try JSONSerialization.data(withJSONObject: v1Explicit)
    #expect(try SessionCodec.decode(
        explicit,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    ).languages == [.typescript])

    v1Explicit.removeValue(forKey: "language")
    let missing = try JSONSerialization.data(withJSONObject: v1Explicit)
    #expect(try SessionCodec.decode(
        missing,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    ).languages == [.rust])
}

@Test
func sessionCodecRoundTripsTypeScriptRawValueTwo() throws {
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/ts-project",
        language: .typescript,
        revision: nil,
        activeTabOrdinal: nil,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: []
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let object = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    #expect(object["languages"] as? [Int] == [2])
    #expect(try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    ).languages == [.typescript])
}

@Test
func sessionCodecRoundTripsCanonicalLanguageArrayWithSortedKeys() throws {
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust, .python, .typescript],
        revision: nil,
        activeTabOrdinal: nil,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: []
    )

    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    #expect(decoded.languages == [.rust, .python, .typescript])
    #expect(decoded.language == .rust)

    let json = try #require(String(data: data, encoding: .utf8))
    #expect(json == "{\"languages\":[0,1,2],\"panelPreset\":\"reading\",\"projectRoot\":\"\\/tmp\\/project\",\"schemaVersion\":5,\"tabs\":[]}")
}

@Test
func sessionCodecRejectsV2InvalidLanguageArraysAndMixedV1V2Fields() throws {
    let valid = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust, .python],
        revision: nil,
        activeTabOrdinal: nil,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: []
    )
    let data = try SessionCodec.encode(
        valid,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )

    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            SessionCodec.Snapshot(
                projectRoot: "/tmp/project",
                languages: [],
                revision: nil,
                activeTabOrdinal: nil,
                panelPreset: "reading",
                tabs: []
            ),
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            SessionCodec.Snapshot(
                projectRoot: "/tmp/project",
                languages: [.rust, .rust],
                revision: nil,
                activeTabOrdinal: nil,
                panelPreset: "reading",
                tabs: []
            ),
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            SessionCodec.Snapshot(
                projectRoot: "/tmp/project",
                languages: [.python, .rust],
                revision: nil,
                activeTabOrdinal: nil,
                panelPreset: "reading",
                tabs: []
            ),
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            SessionCodec.Snapshot(
                projectRoot: "/tmp/project",
                languages: [.javascript],
                revision: nil,
                activeTabOrdinal: nil,
                panelPreset: "reading",
                tabs: []
            ),
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            SessionCodec.Snapshot(
                projectRoot: "/tmp/project",
                languages: [.rust, .python, .typescript, .rust],
                revision: nil,
                activeTabOrdinal: nil,
                panelPreset: "reading",
                tabs: []
            ),
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    var object = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    object["languages"] = nil
    object["language"] = Int(LanguageID.rust.rawValue)
    let mixed = try JSONSerialization.data(withJSONObject: object)
    #expect(sessionCodecFails {
        _ = try SessionCodec.decode(
            mixed,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    let invalidLanguageArrays: [[Int]] = [
        [],
        [0, 0],
        [1, 0],
        [3],
        [99],
        [0, 1, 2, 0],
    ]
    for languages in invalidLanguageArrays {
        var invalid = object
        invalid["schemaVersion"] = 2
        invalid["languages"] = languages
        invalid.removeValue(forKey: "language")
        let data = try JSONSerialization.data(withJSONObject: invalid)
        #expect(sessionCodecFails {
            _ = try SessionCodec.decode(
                data,
                maximumTabCount: 10,
                dependencyAllowed: { _ in false }
            )
        })
    }
}

@Test
func sessionCodecNeverAddsLanguageOrProfileToTabJSON() throws {
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust, .python],
        revision: nil,
        activeTabOrdinal: nil,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [
            .file(.init(
                path: "src/lib.rs",
                anchorContentID: nil,
                scrollAnchor: nil,
                selectionAnchor: nil
            )),
        ]
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let json = try #require(String(data: data, encoding: .utf8))
    #expect(!json.contains("languageMode"))
    #expect(!json.contains("analysisProfileID"))
}

@Test
func sessionCodecRoundTripsTaggedTabsAndEveryFrozenInspectorField() throws {
    let capturedAt = Date(timeIntervalSince1970: 1_786_270_000.125)
    let excerpt = sessionExcerpt(capturedAt: capturedAt)
    let contentID = excerpt.contentID
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: "abc123",
        activeTabOrdinal: 1,
        panelPreset: PanelPresetModel.relations.rawValue,
        tabs: [
            .file(.init(
                path: "src/main.rs",
                anchorContentID: contentID,
                scrollAnchor: .init(
                    byteOffset: 7,
                    line: 2,
                    column: 3,
                    symbolAnchor: "render"
                ),
                selectionAnchor: .init(
                    byteOffset: 9,
                    line: 2,
                    column: 5,
                    symbolAnchor: "value"
                )
            )),
            .readingSet(.init(
                title: "spawn trace",
                excerpts: [excerpt],
                scrollOffset: 144.5,
                skippedReasons: ["recorded source is unreadable"]
            )),
        ]
    )

    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let json = try #require(String(data: data, encoding: .utf8))
    #expect(json.contains("\"kind\":\"file\""))
    #expect(json.contains("\"kind\":\"readingSet\""))
    #expect(!json.contains("SnapshotID"))
    #expect(!json.contains("ResolutionExplanationID"))

    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    #expect(decoded.projectRoot == "/tmp/project")
    #expect(decoded.revision == "abc123")
    #expect(decoded.activeTabOrdinal == 1)
    #expect(decoded.panelPreset == "relations")
    #expect(decoded.tabs.count == 2)
    guard case .file(let file) = decoded.tabs[0],
          case .readingSet(let readingSet) = decoded.tabs[1]
    else {
        Issue.record("tagged tabs changed kind")
        return
    }
    #expect(file.path == "src/main.rs")
    #expect(file.anchorContentID == contentID)
    #expect(file.scrollAnchor?.byteOffset == 7)
    #expect(file.selectionAnchor?.byteOffset == 9)
    #expect(readingSet.title == "spawn trace")
    #expect(readingSet.scrollOffset == 144.5)
    #expect(readingSet.skippedReasons == ["recorded source is unreadable"])

    let restored = try #require(readingSet.excerpts.first)
    #expect(restored.role == excerpt.role)
    #expect(restored.symbol == excerpt.symbol)
    #expect(restored.path == excerpt.path)
    #expect(restored.line == excerpt.line)
    #expect(restored.column == excerpt.column)
    #expect(restored.firstLine == excerpt.firstLine)
    #expect(restored.byteRange == excerpt.byteRange)
    #expect(restored.sourceText == excerpt.sourceText)
    #expect(restored.contentID == excerpt.contentID)
    #expect(restored.revision == excerpt.revision)
    #expect(restored.capturedAt == capturedAt)
    #expect(restored.caveat == excerpt.caveat)
    #expect(restored.partialLine == excerpt.partialLine)
    #expect(restored.inspector.nodeTitle == excerpt.inspector.nodeTitle)
    #expect(restored.inspector.badge.rawValue == excerpt.inspector.badge.rawValue)
    #expect(restored.inspector.why == excerpt.inspector.why)
    #expect(restored.inspector.sourceBody == excerpt.inspector.sourceBody)
    #expect(restored.inspector.verificationTitle
        == excerpt.inspector.verificationTitle)
    #expect(restored.inspector.verificationBody
        == excerpt.inspector.verificationBody)
    #expect(restored.inspector.correctionBody == excerpt.inspector.correctionBody)
    #expect(restored.inspector.availabilityBody
        == excerpt.inspector.availabilityBody)
    #expect(restored.inspector.environmentBody == excerpt.inspector.environmentBody)
    #expect(restored.inspector.auditRows.map(\.label)
        == excerpt.inspector.auditRows.map(\.label))
    #expect(restored.inspector.auditRows.map(\.value)
        == excerpt.inspector.auditRows.map(\.value))
    #expect(restored.inspector.accessibilityValue
        == excerpt.inspector.accessibilityValue)
    #expect(restored.inspector.capturedAt == capturedAt)
    #expect(restored.inspector.formerCandidateAvailable)

    // New captures retain both languages even when saved from a Chinese view.
    let clause = NarrativeClause.exactPending
    let english = renderLocalized(clause, language: "en")
    let chinese = renderLocalized(clause, language: "zh-Hans")
    #expect(english == "Exact verification is in progress.")
    #expect(chinese == "正在进行精确验证。")
    var captured = excerpt.inspector
    captured.localizedDisplays = [
        "en": sessionExcerpt(displayBody: english).inspector,
        "zh-Hans": sessionExcerpt(displayBody: chinese).inspector,
    ]
    func snapshotWithInspector(_ inspector: ReadingSetExcerpt.FrozenInspectorDisplay) -> SessionCodec.Snapshot {
        SessionCodec.Snapshot(
            projectRoot: "/tmp/project", language: .rust, revision: nil,
            activeTabOrdinal: 0, panelPreset: "relations",
            tabs: [.readingSet(.init(title: "trace", excerpts: [
                sessionExcerpt(inspectorOverride: inspector),
            ], scrollOffset: 0, skippedReasons: []))]
        )
    }
    var bilingual = snapshotWithInspector(captured.display(language: "zh-Hans"))
    for _ in 0..<2 {
        let encoded = try SessionCodec.encode(bilingual, maximumTabCount: 10, dependencyAllowed: { _ in false })
        bilingual = try SessionCodec.decode(encoded, maximumTabCount: 10, dependencyAllowed: { _ in false })
        guard case .readingSet(let tab) = bilingual.tabs[0] else {
            Issue.record("bilingual frozen tab changed kind")
            return
        }
        let frozen = try #require(tab.excerpts.first)
        #expect(frozen.sourceText == excerpt.sourceText)
        #expect(frozen.contentID == excerpt.contentID)
        #expect(frozen.inspector.display(language: "en").sourceBody == english)
        #expect(frozen.inspector.display(language: "zh-Hans").sourceBody == chinese)
        #expect(frozen.inspector.display(language: "fr").sourceBody == english)
        #expect(frozen.inspector.localizedDisplays?.count == 2)
    }
    // A valid localized leaf must not hide invalid fields in the stored outer copy.
    let bilingualData = try SessionCodec.encode(bilingual, maximumTabCount: 10, dependencyAllowed: { _ in false })
    for field in ["sourceBody", "auditRows"] {
        var object = try #require(JSONSerialization.jsonObject(with: bilingualData) as? [String: Any])
        var tabs = try #require(object["tabs"] as? [[String: Any]])
        var excerpts = try #require(tabs[0]["excerpts"] as? [[String: Any]])
        var inspector = try #require(excerpts[0]["inspector"] as? [String: Any])
        #expect(inspector["localizedDisplays"] != nil)
        inspector[field] = field == "sourceBody"
            ? String(repeating: "x", count: 16_385) as Any
            : Array(repeating: ["label": "x", "value": "y"], count: 33) as Any
        excerpts[0]["inspector"] = inspector
        tabs[0]["excerpts"] = excerpts
        object["tabs"] = tabs
        let malformed = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: (any Error).self) {
            try SessionCodec.decode(malformed, maximumTabCount: 10, dependencyAllowed: { _ in false })
        }
    }
    #expect(readingSetDisplayText("name match only") == readingSetDisplayText("Name-only match"))
    #expect(readingSetDisplayText("TRAIL TARGET") == localized("model.app.trailTarget"))
    var nested = captured
    nested.localizedDisplays = ["en": captured]
    #expect(throws: (any Error).self) {
        try SessionCodec.encode(snapshotWithInspector(nested), maximumTabCount: 10, dependencyAllowed: { _ in false })
    }
    var oversized = captured
    oversized.localizedDisplays = ["en": sessionExcerpt(displayBody: String(repeating: "x", count: 16_385)).inspector]
    #expect(throws: (any Error).self) {
        try SessionCodec.encode(snapshotWithInspector(oversized), maximumTabCount: 10, dependencyAllowed: { _ in false })
    }
}

@Test
func sessionCodecRejectsUnknownVersionsCountsSizesAndProjectPathEscape() throws {
    let excerpt = sessionExcerpt()
    let valid = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.readingSet(.init(
            title: "trace",
            excerpts: [excerpt],
            scrollOffset: 0
        ))]
    )
    let data = try SessionCodec.encode(
        valid,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let json = try #require(String(data: data, encoding: .utf8))
    let unknown = try #require(
        json.replacingOccurrences(
            of: "\"schemaVersion\":5",
            with: "\"schemaVersion\":9"
        ).data(using: .utf8)
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.decode(
            unknown,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    var missingRootObject = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )
    missingRootObject.removeValue(forKey: "projectRoot")
    let missingRoot = try JSONSerialization.data(withJSONObject: missingRootObject)
    #expect(sessionCodecFails {
        _ = try SessionCodec.decode(
            missingRoot,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    let tooMany = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: Array(repeating: valid.tabs[0], count: 11)
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            tooMany,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    let tooManyExcerpts = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.readingSet(.init(
            title: "trace",
            excerpts: Array(repeating: excerpt, count: 51),
            scrollOffset: nil
        ))]
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            tooManyExcerpts,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    let escaping = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.file(.init(
            path: "../outside.rs",
            anchorContentID: nil,
            scrollAnchor: nil,
            selectionAnchor: nil
        ))]
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            escaping,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    let oversized = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.readingSet(.init(
            title: "trace",
            excerpts: [sessionExcerpt(sourceText: String(repeating: "x", count: 16_385))],
            scrollOffset: nil
        ))]
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            oversized,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    let tooManyAuditRows = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.readingSet(.init(
            title: "trace",
            excerpts: [sessionExcerpt(auditRowCount: 33)],
            scrollOffset: nil
        ))]
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            tooManyAuditRows,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    let oversizedDisplay = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.readingSet(.init(
            title: "trace",
            excerpts: [sessionExcerpt(
                displayBody: String(repeating: "x", count: 16_385)
            )],
            scrollOffset: nil
        ))]
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            oversizedDisplay,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })
}

@Test
func sessionCodecAppliesDependencyPredicateToFileTabsButKeepsFrozenExcerpts() throws {
    let path = "/tmp/dependency/src/lib.rs"
    let file = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.file(.init(
            path: path,
            anchorContentID: nil,
            scrollAnchor: nil,
            selectionAnchor: nil
        ))]
    )
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            file,
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })
    _ = try SessionCodec.encode(
        file,
        maximumTabCount: 10,
        dependencyAllowed: { $0 == path }
    )

    let frozen = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        language: .rust,
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: "reading",
        tabs: [.readingSet(.init(
            title: "dependency evidence",
            excerpts: [sessionExcerpt(
                path: path,
                sourceKind: .dependencyCaptured
            )],
            scrollOffset: nil
        ))]
    )
    let data = try SessionCodec.encode(
        frozen,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    guard case .readingSet(let restored) = decoded.tabs[0] else {
        Issue.record("frozen dependency tab changed kind")
        return
    }
    #expect(restored.excerpts.first?.sourceText == "fn captured() {}\n")
}

private func sessionExcerpt(
    path: String = "src/lib.rs",
    sourceText: String = "fn captured() {}\n",
    sourceKind: ReadingSetExcerpt.SourceKind = .worktreeCaptured,
    capturedAt: Date = Date(timeIntervalSince1970: 1_786_270_000.125),
    auditRowCount: Int = 3,
    displayBody: String = "src/lib.rs:1",
    inspectorOverride: ReadingSetExcerpt.FrozenInspectorDisplay? = nil
) -> ReadingSetExcerpt {
    let contentID = ContentID.sha256(of: Array(sourceText.utf8))
    let auditRows: [ReadingSetExcerpt.FrozenInspectorDisplay.AuditRow] =
        if auditRowCount == 3 {
            [
                .init(label: "Source", value: "worktree captured"),
                .init(label: "Content", value: "0123456789ab"),
                .init(label: "Captured at", value: "2026-08-09T18:00:00Z"),
            ]
        } else {
            (0..<auditRowCount).map {
                .init(label: "Row \($0)", value: "value")
            }
        }
    let inspector = ReadingSetExcerpt.FrozenInspectorDisplay(
        nodeTitle: "captured",
        badge: .verified,
        why: "Exact target matched",
        sourceBody: displayBody,
        verificationTitle: "Verified target",
        verificationBody: "same target",
        correctionBody: "No correction",
        availabilityBody: "Available at capture",
        environmentBody: "Safe at capture",
        auditRows: auditRows,
        accessibilityValue: "VERIFIED captured",
        capturedAt: capturedAt,
        formerCandidateAvailable: true
    )
    return ReadingSetExcerpt(
        role: "VERIFIED CALLER",
        symbol: "captured",
        path: path,
        line: 1,
        column: 4,
        firstLine: 1,
        byteRange: ByteRange(
            lowerBound: 0,
            upperBound: UInt32(sourceText.utf8.count)
        ),
        sourceText: sourceText,
        contentID: contentID,
        revision: sourceKind == .projectCommit ? "abc123" : nil,
        capturedAt: capturedAt,
        sourceKind: sourceKind,
        inspector: inspectorOverride ?? inspector,
        caveat: "name match only",
        partialLine: true
    )
}

@Test
func sessionCodecRoundTripsNavigationHistoryAndTrail() throws {
    let nodeA = UUID()
    let nodeB = UUID()
    let nodeC = UUID()
    let jumpA = SessionCodec.Jump(
        path: "a.rs",
        contentID: ContentID.sha256(of: [1]),
        byteOffset: 4,
        line: 1,
        column: 5,
        symbolAnchor: "alpha",
        revision: "abc123"
    )
    let jumpB = SessionCodec.Jump(
        path: "b.rs",
        contentID: nil,
        byteOffset: 9,
        line: 2,
        column: 3,
        symbolAnchor: nil,
        revision: nil
    )
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust],
        revision: "abc123",
        activeTabOrdinal: 0,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [],
        navigationHistory: SessionCodec.NavigationState(
            records: [
                .init(jump: jumpA, trailNodeID: nodeA),
                .init(jump: jumpB, trailNodeID: nodeB),
            ],
            cursor: 1,
            forwardRecord: .init(jump: jumpB, trailNodeID: nodeC)
        ),
        readingTrail: SessionCodec.TrailState(
            nodes: [
                .init(id: nodeA, jump: jumpA),
                .init(id: nodeB, jump: jumpB),
            ],
            edges: [
                .init(
                    from: nodeA,
                    to: nodeB,
                    cause: "relation",
                    frozenInspectorDisplay: sessionCodecInspector(),
                    readingSetRole: "Definition"
                ),
            ],
            activeNodeID: nodeB
        )
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let history = try #require(decoded.navigationHistory)
    #expect(history.records.count == 2)
    #expect(history.cursor == 1)
    #expect(history.records[0].trailNodeID == nodeA)
    #expect(history.records[0].jump.revision == "abc123")
    #expect(history.records[0].jump.contentID == ContentID.sha256(of: [1]))
    // nodeC is not a trail node in this snapshot, so the dangling
    // reference is nulled while the jump itself stays navigable.
    #expect(history.forwardRecord?.trailNodeID == nil)
    #expect(history.forwardRecord?.jump.path == "b.rs")

    let trail = try #require(decoded.readingTrail)
    #expect(trail.nodes.map(\.id) == [nodeA, nodeB])
    #expect(trail.activeNodeID == nodeB)
    #expect(trail.edges.count == 1)
    #expect(trail.edges[0].cause == "relation")
    #expect(trail.edges[0].readingSetRole == "Definition")
    // Evidence is stored as the frozen display, not a live explanation ID.
    let evidence = try #require(trail.edges[0].frozenInspectorDisplay)
    #expect(evidence.nodeTitle == "spawn")
    #expect(evidence.badge == .verified)
}

@Test
func sessionCodecSanitizesInvalidTrailEdgesAndHistoryReferences() throws {
    let nodeA = UUID()
    let nodeB = UUID()
    let nodeC = UUID()
    let jump = SessionCodec.Jump(
        path: "a.rs",
        contentID: nil,
        byteOffset: 0,
        line: 1,
        column: 1,
        symbolAnchor: nil,
        revision: nil
    )
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust],
        revision: nil,
        activeTabOrdinal: nil,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [],
        navigationHistory: SessionCodec.NavigationState(
            records: [
                // Dangling trail reference must be nulled, jump kept.
                .init(jump: jump, trailNodeID: UUID()),
            ],
            cursor: 5,
            forwardRecord: nil
        ),
        readingTrail: SessionCodec.TrailState(
            nodes: [
                .init(id: nodeA, jump: jump),
                .init(id: nodeB, jump: jump),
                .init(id: nodeC, jump: jump),
            ],
            edges: [
                // Valid edge.
                .init(
                    from: nodeA,
                    to: nodeB,
                    cause: "outline",
                    frozenInspectorDisplay: nil,
                    readingSetRole: nil
                ),
                // Self loop.
                .init(
                    from: nodeB,
                    to: nodeB,
                    cause: "outline",
                    frozenInspectorDisplay: nil,
                    readingSetRole: nil
                ),
                // Unknown cause.
                .init(
                    from: nodeB,
                    to: nodeC,
                    cause: "teleport",
                    frozenInspectorDisplay: nil,
                    readingSetRole: nil
                ),
                // Dangling endpoint.
                .init(
                    from: nodeC,
                    to: UUID(),
                    cause: "search",
                    frozenInspectorDisplay: nil,
                    readingSetRole: nil
                ),
                // Second parent for nodeC would create a branch with two
                // parents; the first parent wins.
                .init(
                    from: nodeA,
                    to: nodeC,
                    cause: "search",
                    frozenInspectorDisplay: nil,
                    readingSetRole: nil
                ),
                // Cycle attempt (nodeA already has no parent, but this
                // edge would make nodeB a child of nodeC which is a child
                // of nodeA — allowed; the real cycle is nodeA -> nodeB
                // then nodeB -> nodeA).
                .init(
                    from: nodeC,
                    to: nodeA,
                    cause: "search",
                    frozenInspectorDisplay: nil,
                    readingSetRole: nil
                ),
            ],
            activeNodeID: UUID()
        )
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let trail = try #require(decoded.readingTrail)
    #expect(trail.edges.count == 2)
    #expect(trail.edges.map(\.cause) == ["outline", "search"])
    #expect(trail.edges.map(\.to) == [nodeB, nodeC])
    // A missing active node clears the pointer instead of failing.
    #expect(trail.activeNodeID == nil)
    let history = try #require(decoded.navigationHistory)
    #expect(history.records.count == 1)
    #expect(history.records[0].trailNodeID == nil)
    #expect(history.cursor == 1)
}

@Test
func sessionCodecClampsHistoryCursorAndCapsTrailNodes() throws {
    let nodes = (0..<520).map { index in
        SessionCodec.TrailState.Node(
            id: UUID(),
            jump: SessionCodec.Jump(
                path: "f\(index).rs",
                contentID: nil,
                byteOffset: 0,
                line: 1,
                column: 1,
                symbolAnchor: nil,
                revision: nil
            )
        )
    }
    let edges = zip(nodes, nodes.dropFirst()).map { from, to in
        SessionCodec.TrailState.Edge(
            from: from.id,
            to: to.id,
            cause: "relation",
            frozenInspectorDisplay: nil,
            readingSetRole: nil
        )
    }
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust],
        revision: nil,
        activeTabOrdinal: nil,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [],
        navigationHistory: SessionCodec.NavigationState(
            records: [],
            cursor: 99,
            forwardRecord: nil
        ),
        readingTrail: SessionCodec.TrailState(
            nodes: nodes,
            edges: edges,
            activeNodeID: nodes.last?.id
        )
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let trail = try #require(decoded.readingTrail)
    #expect(trail.nodes.count == 500)
    #expect(trail.activeNodeID == nodes.last?.id)
    #expect(trail.edges.count == trail.nodes.count - 1)
    // The cursor clamps into 0...records.count instead of failing.
    #expect(decoded.navigationHistory?.cursor == 0)
}

@Test
func sessionCodecClampsExtremeCursorBeforeTrimmingHistory() throws {
    let record = SessionCodec.NavigationState.Record(
        jump: .init(path: "main.rs", contentID: nil, byteOffset: 0,
                    line: 1, column: 1, symbolAnchor: nil, revision: nil),
        trailNodeID: nil
    )
    for (cursor, expected) in [(Int.min, 0), (Int.max, 200)] {
        let restored = SessionCodec.sanitized(
            .init(records: Array(repeating: record, count: 201),
                  cursor: cursor, forwardRecord: nil),
            trailNodeIDs: []
        )
        #expect(restored.records.count == 200)
        #expect(restored.cursor == expected)
    }
}

private func sessionCodecInspector()
    -> ReadingSetExcerpt.FrozenInspectorDisplay
{
    ReadingSetExcerpt.FrozenInspectorDisplay(
        nodeTitle: "spawn",
        badge: .verified,
        why: "rust-analyzer returned this target.",
        sourceBody: "Matched a declaration in the same file.",
        verificationTitle: "VERIFICATION",
        verificationBody: "Verified at capture.",
        correctionBody: "",
        availabilityBody: "rust-analyzer ready at capture",
        environmentBody: "default · Trusted at capture",
        auditRows: [.init(label: "Source", value: "worktree captured")],
        accessibilityValue: "Verified spawn at capture",
        capturedAt: Date(timeIntervalSince1970: 1_786_200_000),
        formerCandidateAvailable: false
    )
}

private func sessionCodecFails(_ body: () throws -> Void) -> Bool {
    do {
        try body()
        return false
    } catch {
        return true
    }
}

@Test
func sessionCodecRoundTripsPreviewFlagAndActivationRank() throws {
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust],
        revision: nil,
        activeTabOrdinal: 1,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [
            .file(.init(
                path: "pinned.rs",
                anchorContentID: nil,
                scrollAnchor: nil,
                selectionAnchor: nil,
                isPreview: false,
                activationRank: 3
            )),
            .file(.init(
                path: "glance.rs",
                anchorContentID: nil,
                scrollAnchor: nil,
                selectionAnchor: nil,
                isPreview: true,
                activationRank: 1
            )),
            .readingSet(.init(
                title: "frozen",
                excerpts: [],
                scrollOffset: 4,
                activationRank: 2
            )),
        ]
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    guard case .file(let pinned) = decoded.tabs[0],
          case .file(let glance) = decoded.tabs[1],
          case .readingSet(let set) = decoded.tabs[2]
    else {
        Issue.record("unexpected tab kinds")
        return
    }
    #expect(pinned.isPreview == false)
    #expect(pinned.activationRank == 3)
    #expect(glance.isPreview == true)
    #expect(glance.activationRank == 1)
    #expect(set.activationRank == 2)

    // Two previews in one snapshot are invalid.
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            SessionCodec.Snapshot(
                projectRoot: "/tmp/project",
                languages: [.rust],
                revision: nil,
                activeTabOrdinal: nil,
                panelPreset: PanelPresetModel.reading.rawValue,
                tabs: [
                    .file(.init(
                        path: "a.rs",
                        anchorContentID: nil,
                        scrollAnchor: nil,
                        selectionAnchor: nil,
                        isPreview: true
                    )),
                    .file(.init(
                        path: "b.rs",
                        anchorContentID: nil,
                        scrollAnchor: nil,
                        selectionAnchor: nil,
                        isPreview: true
                    )),
                ]
            ),
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })

    // Negative activation ranks are invalid.
    #expect(sessionCodecFails {
        _ = try SessionCodec.encode(
            SessionCodec.Snapshot(
                projectRoot: "/tmp/project",
                languages: [.rust],
                revision: nil,
                activeTabOrdinal: nil,
                panelPreset: PanelPresetModel.reading.rawValue,
                tabs: [
                    .file(.init(
                        path: "a.rs",
                        anchorContentID: nil,
                        scrollAnchor: nil,
                        selectionAnchor: nil,
                        activationRank: -1
                    )),
                ]
            ),
            maximumTabCount: 10,
            dependencyAllowed: { _ in false }
        )
    })
}

@Test
func sessionCodecDecodesV2WithoutPreviewOrRankAsPinnedInSavedOrder() throws {
    let legacy = """
    {"schemaVersion":2,"projectRoot":"/tmp/project","languages":[0],
     "revision":null,"activeTabOrdinal":0,"panelPreset":"reading",
     "tabs":[{"kind":"file","path":"a.rs","anchorContentID":null,
     "scrollAnchor":null,"selectionAnchor":null},
     {"kind":"file","path":"b.rs","anchorContentID":null,
     "scrollAnchor":null,"selectionAnchor":null}]}
    """
    let decoded = try SessionCodec.decode(
        Data(legacy.data(using: .utf8)!),
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    guard case .file(let a) = decoded.tabs[0],
          case .file(let b) = decoded.tabs[1]
    else {
        Issue.record("unexpected tab kinds")
        return
    }
    #expect(a.isPreview == false)
    #expect(b.isPreview == false)
    // v1/v2 data carries no LRU information; the saved order is the rank.
    #expect(a.activationRank == 0)
    #expect(b.activationRank == 1)
}

/// R3.3: the "类型" cause persists through the session codec.
@Test
func typeDefinitionNavigationCauseRoundTrips() throws {
    let nodeA = UUID()
    let nodeB = UUID()
    let jumpA = SessionCodec.Jump(
        path: "a.rs",
        contentID: ContentID.sha256(of: [1]),
        byteOffset: 4,
        line: 1,
        column: 5,
        symbolAnchor: "alpha",
        revision: "abc123"
    )
    let jumpB = SessionCodec.Jump(
        path: "b.rs",
        contentID: nil,
        byteOffset: 9,
        line: 2,
        column: 3,
        symbolAnchor: nil,
        revision: nil
    )
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust],
        revision: "abc123",
        activeTabOrdinal: 0,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [],
        navigationHistory: SessionCodec.NavigationState(
            records: [
                .init(jump: jumpA, trailNodeID: nodeA),
                .init(jump: jumpB, trailNodeID: nodeB),
            ],
            cursor: 1,
            forwardRecord: nil
        ),
        readingTrail: SessionCodec.TrailState(
            nodes: [
                .init(id: nodeA, jump: jumpA),
                .init(id: nodeB, jump: jumpB),
            ],
            edges: [
                .init(
                    from: nodeA,
                    to: nodeB,
                    cause: "typeDefinition",
                    frozenInspectorDisplay: nil,
                    readingSetRole: nil
                ),
            ],
            activeNodeID: nodeB
        )
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let trail = try #require(decoded.readingTrail)
    #expect(trail.edges.count == 1)
    #expect(trail.edges[0].cause == "typeDefinition")
    // The model-side cause enum round-trips through its persistence key.
    #expect(NavigationCause.typeDefinition.persistenceKey == "typeDefinition")
    #expect(NavigationCause(persistenceKey: "typeDefinition") == .typeDefinition)
}

/// R6.3: the lens tracking mode round-trips through the session codec; the
/// pin has no field and never persists.
@Test
func sessionRestoresTrackingButNotPin() throws {
    let nodeA = UUID()
    let jump = SessionCodec.Jump(
        path: "a.rs",
        contentID: nil,
        byteOffset: 0,
        line: 1,
        column: 1,
        symbolAnchor: nil,
        revision: nil
    )
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust],
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [],
        navigationHistory: SessionCodec.NavigationState(
            records: [.init(jump: jump, trailNodeID: nodeA)],
            cursor: 0,
            forwardRecord: nil
        ),
        readingTrail: nil,
        contextTracking: "enclosing"
    )
    let data = try SessionCodec.encode(
        snapshot,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    let decoded = try SessionCodec.decode(
        data,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    #expect(decoded.contextTracking == "enclosing")
    #expect(ContextWindowModel.Tracking(rawValue: decoded.contextTracking ?? "") == .enclosing)

    // The default snapshot (no tracking written) decodes as nil — the pin
    // itself has no representation at all.
    let plain = SessionCodec.Snapshot(
        projectRoot: "/tmp/project",
        languages: [.rust],
        revision: nil,
        activeTabOrdinal: 0,
        panelPreset: PanelPresetModel.reading.rawValue,
        tabs: [],
        navigationHistory: nil,
        readingTrail: nil
    )
    let plainData = try SessionCodec.encode(
        plain,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    )
    #expect(try SessionCodec.decode(
        plainData,
        maximumTabCount: 10,
        dependencyAllowed: { _ in false }
    ).contextTracking == nil)
}

@Test
func sessionCodecQueryStateRoundTripsAndV4DefaultsToEmpty() throws {
    let history = [QueryState(text: "lock await same:fn", caseSensitive: true, wholeWord: true), QueryState(text: "spawn.*", isRegex: true)]
    let snapshot = SessionCodec.Snapshot(projectRoot: "/tmp/project", language: .rust, revision: nil,
                                         activeTabOrdinal: nil, panelPreset: "reading", tabs: [],
                                         queryHistory: history, lastQuery: history[1])
    let data = try SessionCodec.encode(snapshot, maximumTabCount: 10, dependencyAllowed: { _ in false })
    let decoded = try SessionCodec.decode(data, maximumTabCount: 10, dependencyAllowed: { _ in false })
    #expect(decoded.queryHistory == history)
    #expect(decoded.lastQuery == history[1])
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    object["schemaVersion"] = 4
    object.removeValue(forKey: "queryHistory")
    object.removeValue(forKey: "lastQuery")
    let v4 = try SessionCodec.decode(JSONSerialization.data(withJSONObject: object), maximumTabCount: 10, dependencyAllowed: { _ in false })
    #expect(v4.queryHistory.isEmpty)
    #expect(v4.lastQuery == nil)
    object["schemaVersion"] = 6
    #expect(throws: SessionCodec.DecodeError.unsupportedSchemaVersion(6)) {
        try SessionCodec.decode(JSONSerialization.data(withJSONObject: object), maximumTabCount: 10, dependencyAllowed: { _ in false })
    }
}

@Test
func collectedAnswerRetainsPositionAndHasNoSourceDestination() throws {
    let answer = String(repeating: "回答\n", count: 3000)
    let item = try #require(ReadingSetExcerpt.aiAnswer(question: "Why?", answer: answer, capturedAt: Date()))
    let snapshot = SessionCodec.Snapshot(
        projectRoot: "/tmp/project", language: .rust, revision: nil,
        activeTabOrdinal: 0, panelPreset: "relations",
        tabs: [.readingSet(.init(title: "review", excerpts: [sessionExcerpt(), item],
                                 scrollOffset: 0, skippedReasons: []))]
    )
    let data = try SessionCodec.encode(snapshot, maximumTabCount: 10, dependencyAllowed: { _ in false })
    let restored = try SessionCodec.decode(data, maximumTabCount: 10, dependencyAllowed: { _ in false })
    guard case .readingSet(let tab) = restored.tabs.first else {
        Issue.record("Reading set missing")
        return
    }
    #expect(tab.excerpts.map(\.sourceKind) == [.worktreeCaptured, .aiAnswer])
    #expect(tab.excerpts.last?.symbol == "Why?")
    #expect(tab.excerpts.last?.sourceText == answer)
    #expect(tab.excerpts.last?.path == "")
}
