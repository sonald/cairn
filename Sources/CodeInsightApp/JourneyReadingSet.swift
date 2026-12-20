import AppKit
import CodeInsightAI
import CodeInsightAppModel
import CodeInsightCore

extension MainWindowController {
    func freezeJourney(_ journeys: AIJourneyModel, in model: AppModel) {
        guard let journey = journeys.journey, let snapshot = journeys.snapshot,
              !journeys.isStale, !journeys.isVerifying else { return }

        Task { [weak self] in
            let excerpts = await Task.detached(priority: .userInitiated) {
                try? journey.frozenExcerpts(in: snapshot)
            }.value
            guard let self, let window, journeys.journey?.id == journey.id,
                  snapshot.root == model.fileTree?.root.standardizedFileURL,
                  snapshot.id == model.currentSnapshotID,
                  snapshot.revision == model.currentRevision else { return }
            guard let excerpts, !journeys.isStale else {
                journeys.invalidate()
                let alert = NSAlert()
                alert.messageText = localized("journey.freezeFailed")
                alert.beginSheetModal(for: window, completionHandler: nil)
                return
            }
            openFrozenSet(localized("journey.readingSet"), excerpts, [])
        }
    }
}

extension Journey {
    // Re-read the full bytes once per file. Never freeze a model quotation or
    // display preview, and never leave a partial set if a later file changed.
    func frozenExcerpts(in snapshot: AISnapshot) throws -> [ReadingSetExcerpt] {
        let date = Date()
        var items: [ReadingSetExcerpt] = []
        var files: [String: ([UInt8], [UInt32])] = [:]
        for (index, step) in steps.enumerated() {
            guard let id = contentIDs[step.path] else { throw CocoaError(.fileReadCorruptFile) }
            if files[step.path] == nil {
                let bytes = try snapshot.verifiedBytes(of: step.path, expected: id)
                files[step.path] = (bytes, LineTable(bytes: bytes).lineStarts)
            }
            guard let (bytes, starts) = files[step.path],
                  step.startLine > 0, step.startLine <= step.endLine,
                  step.endLine <= starts.count else { throw CocoaError(.fileReadCorruptFile) }
            let start = starts[step.startLine - 1]
            let end = step.endLine < starts.count ? starts[step.endLine] : UInt32(bytes.count)
            let note = [index == 0 ? question : nil, step.explanation, step.connection, step.followUp]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            guard end - start <= 16_384,
                  let text = String(bytes: bytes[Int(start)..<Int(end)], encoding: .utf8),
                  let explanation = ReadingSetExcerpt.aiAnswer(
                    question: "\(index + 1). \(step.title)", answer: note, capturedAt: date
                  ) else { throw CocoaError(.fileReadCorruptFile) }
            items.append(explanation)
            items.append(ReadingSetExcerpt(
                role: "SOURCE", symbol: snapshot.url(of: step.path).lastPathComponent, path: step.path,
                line: UInt32(step.startLine), column: 1, firstLine: UInt32(step.startLine),
                byteRange: .init(lowerBound: start, upperBound: end), sourceText: text,
                contentID: id, revision: revision, capturedAt: date,
                sourceKind: revision == nil ? .worktreeCaptured : .projectCommit,
                inspector: .manual(capturedAt: date)
            ))
        }
        return items
    }
}
