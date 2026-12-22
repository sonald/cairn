import CodeInsightCore
import CryptoKit
import Foundation
import Observation

/// One window's file guides: shows the saved guide of the file in front and
/// writes a new one on request. A guide is saved by file content, so it shows
/// again while the file is unchanged and is marked out of date after.
@MainActor
@Observable
public final class AIGuideModel {
    public enum State: Equatable, Sendable {
        case idle
        case working
        case done
        case cancelled
        case failed(String)

        public var isRunning: Bool { self == .working }
    }

    public struct Guide: Sendable, Equatable, Codable {
        public let path: String
        /// SHA-256 of the file's bytes the guide was written from.
        public let contentHash: String
        public let promptVersion: String
        public let model: String
        public let draft: String
        public let createdAt: Date
        public internal(set) var referenceHashes: [String: String]?
        /// The third-party sources the draft cites.
        public internal(set) var sources: [AISource]?

        /// What a code span citing one of `sources` points at.
        public func sourceTarget(_ text: String) -> GuideTarget? {
            guard let cited = AISourceCitation.exactly(text), let source = source(cited.number),
                  let lines = cited.lines(in: source) else { return nil }
            return GuideTarget(path: source.label, start: lines.lowerBound, end: lines.upperBound, source: source.number)
        }

        public func source(_ number: Int) -> AISource? { sources?.first { $0.number == number } }
    }

    /// The last draft of a run that failed before one was accepted, with
    /// what was wrong in it. It can be looked at but is never saved.
    public struct RejectedDraft: Equatable, Sendable {
        public let draft: String
        public let problems: [String]
        let root: URL
        let contentHash: String
    }

    /// The file in front, by project-relative path.
    public private(set) var path: String?
    /// The file's saved guide, if any; it may be out of date.
    public private(set) var guide: Guide?
    /// The file changed (or the format did) since `guide` was written.
    public private(set) var isStale = false
    /// The file a guide is being written for; it keeps going when another
    /// file comes to the front.
    public private(set) var runningPath: String?
    public private(set) var state = State.idle
    /// The file the last run was for; `state` is about it.
    public private(set) var statePath: String?
    private var rejected: RejectedDraft?
    public private(set) var steps: [AIToolStep] = []
    public private(set) var runningStep: AIToolStep?
    /// The snapshot the shown file is read from.
    public private(set) var snapshot: AISnapshot?

    private static func system(for snapshot: AISnapshot) -> String {
        AIGuide.system
        + "\n\n<third-party>\n" + AISources.rules + (snapshot.docs == nil ? "" : "\n\n" + AIDocs.rules)
        + " Such a citation belongs in prose and explains what the library does; steps, roles and the other "
        + "anchors of components always name this project's code.\n</third-party>"
        + "\n\n<budget>\n" + AIRun.budgetRules(finish: "hand in the guide") + "\n</budget>"
    }

    @ObservationIgnored private let access: AIAccess
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var run: AIRun!
    @ObservationIgnored private var runFile: (file: GuideFile, hash: String, model: String)?
    @ObservationIgnored private var nudged = false

    public init(
        helper: @escaping @MainActor () throws -> AIHelper? = { try AIHelper.shared() },
        settings: @escaping @MainActor () -> AIProviderSettings = { AIProviderSettings.load() },
        apiKey: @escaping @MainActor () -> String? = { AIKeychain.read() },
        hasKey: (@MainActor () -> Bool)? = nil,
        directory: URL = AIGuideModel.defaultDirectory
    ) {
        access = AIAccess(settings: settings, apiKey: apiKey, hasKey: hasKey ?? { AIKeychain.exists() })
        self.directory = directory
        run = AIRun(
            helper: helper, tools: AITools.specs + [AIGuide.submitTool], maxRounds: AIConversationModel.maxRounds,
            answerAbove: AIConversationModel.answerAbove, trimAbove: AIConversationModel.trimAbove,
            terminal: AIRun.Terminal(name: "submit_guide") { [weak self] call in self?.check(call) }
        )
        run.update = { [weak self] in self?.apply($0) }
    }

    nonisolated public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Cairn", isDirectory: true)
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.cairn.Cairn", isDirectory: true)
            .appendingPathComponent("guides", isDirectory: true)
    }

    /// Whether a guide is being written for the file in front.
    public var isRunningHere: Bool {
        guard let file = runFile?.file else { return false }
        return file.path == path && file.snapshot.root == snapshot?.root
    }

    /// The rejected draft of the file in front, once its run failed.
    public var rejectedDraft: RejectedDraft? {
        guard case .failed = state, statePath == path, let rejected, rejected.root == snapshot?.root else { return nil }
        return rejected
    }

    public func blocker(project: URL?) -> AIAccess.Blocker? {
        access.blocker(project: snapshot?.root ?? project, helperConnected: run.connectedHelper != nil)
    }


    /// Brings `path` of `snapshot` to the front and loads its saved guide.
    public func show(path: String, in snapshot: AISnapshot) {
        verification?.cancel()
        self.path = path
        self.snapshot = snapshot
        guide = nil
        isStale = false
        // Its problems are about the lines the file had then.
        if let rejected, path == statePath, rejected.root == snapshot.root,
           (try? snapshot.bytes(of: path)).map(Self.hash) != rejected.contentHash {
            self.rejected = nil
        }
        guard let saved = try? Data(contentsOf: fileURL(project: snapshot.root, path: path)),
              let decoded = try? JSONDecoder().decode(Guide.self, from: saved)
        else { return }
        guide = decoded
        verify(decoded, in: snapshot)
    }

    /// No file in front (a run for another file keeps going).
    public func showNothing() {
        verification?.cancel()
        path = nil
        snapshot = nil
        guide = nil
        isStale = false
    }

    /// Writes a guide for the file in front. The caller checks `blocker` first.
    public func generate(language: String) {
        guard let path, var snapshot, runningPath == nil else { return }
        // Numbers of an earlier run mean nothing to this one.
        snapshot.sources = snapshot.sources.map { _ in AISources() }
        snapshot.docs = snapshot.docs?.fresh(for: LanguageMode.classify(path: path)?.language)
        statePath = path
        rejected = nil
        guard !AISnapshot.mayHoldSecrets(path) else {
            state = .failed("withheldFile")
            return
        }
        let file: GuideFile
        let bytes: [UInt8]
        do {
            bytes = try snapshot.bytes(of: path)
            file = GuideFile(path: path, in: snapshot, bytes: bytes)
        } catch {
            state = .failed(String(describing: error))
            return
        }
        runningPath = path
        runFile = (file, Self.hash(bytes), access.settings().model)
        state = .working
        steps = []
        runningStep = nil
        nudged = false
        run.reset()
        run.ask(AIGuide.request(for: file, language: language), in: snapshot, system: Self.system(for: snapshot),
                config: access.helperConfig)
    }

    public func cancel() {
        guard run.cancel() else { return }
        finish(.cancelled)
    }

    @ObservationIgnored private var referenceHashes: [String: String] = [:]
    @ObservationIgnored private var citedSources: [AISource] = []
    @ObservationIgnored private(set) var verification: Task<Void, Never>?

    private func verify(_ saved: Guide, in snapshot: AISnapshot) {
        verification?.cancel()
        isStale = saved.promptVersion != AIGuide.promptVersion ||
            (try? snapshot.bytes(of: saved.path)).map(Self.hash) != saved.contentHash
        guard !isStale else { return }
        guard let expected = saved.referenceHashes else {
            isStale = saved.draft.contains(#/`[\w./-]+\.\w+:\d+(?:-\d+)?`/#)
            return
        }
        let sources = saved.sources ?? []
        guard !expected.isEmpty || !sources.isEmpty else { return }
        isStale = true
        verification = Task { [weak self] in
            let changed = await Task.detached {
                expected.contains { cited, version in
                    guard let path = snapshot.resolve(cited: cited), let bytes = try? snapshot.bytes(of: path) else { return true }
                    return version != path + "\n" + Self.hash(bytes)
                } || sources.contains(where: \.hasChanged)
            }.value
            guard !Task.isCancelled else { return }
            self?.isStale = changed
        }
    }

    /// The third-party sources `draft` cites, and what is wrong with a
    /// citation: a number no tool gave, or lines the file does not have.
    nonisolated static func checkSources(
        in draft: String, against known: AISources?
    ) -> (sources: [AISource], errors: [String]) {
        var sources: [AISource] = [], errors: [String] = []
        for (index, line) in draft.components(separatedBy: "\n").enumerated() {
            for cited in AISourceCitation.all(in: line) {
                if let source = known?[cited.number] {
                    if cited.lines(in: source) == nil {
                        errors.append("L\(index + 1): @\(source.number) has \(source.lineCount) lines. Fix: cite lines you read")
                    } else if !sources.contains(source) {
                        sources.append(source)
                    }
                } else {
                    errors.append("L\(index + 1): no tool gave the source @\(cited.number). "
                        + "Fix: use a number a tool returned, or leave the citation out")
                }
            }
        }
        return (sources.sorted { $0.number < $1.number }, errors)
    }

    private func check(_ call: AIToolCall) -> String? {
        guard let runFile else { return "error: nothing is being written" }
        let draft = (try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any])?["draft"] as? String ?? ""
        referenceHashes.removeAll()
        var errors = GuideDraft.check(draft, in: runFile.file) { cited, path, bytes in
            guard path != runFile.file.path, referenceHashes[cited] == nil else { return }
            referenceHashes[cited] = path + "\n" + Self.hash(bytes)
        }.errors
        let cited = Self.checkSources(in: draft, against: runFile.file.snapshot.sources)
        citedSources = cited.sources
        errors += cited.errors
        rejected = errors.isEmpty ? nil
            : RejectedDraft(draft: draft, problems: errors,
                            root: runFile.file.snapshot.root, contentHash: runFile.hash)
        guard errors.isEmpty else {
            return "error: the draft has \(errors.count) problem\(errors.count == 1 ? "" : "s"):\n"
                + errors.joined(separator: "\n") + "\nFix only these lines and call submit_guide again with the whole draft."
        }
        return nil
    }

    private func apply(_ update: AIRun.Update) {
        switch update {
        case .text, .tools:
            break
        case .stepStarted(let step):
            runningStep = step
        case .stepFinished(let step, _):
            runningStep = nil
            steps.append(step)
        case .submitted(let call):
            guard let runFile,
                  let draft = (try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any])?["draft"] as? String
            else { return finish(.failed("noDraft")) }
            var written = Guide(path: runFile.file.path, contentHash: runFile.hash, promptVersion: AIGuide.promptVersion,
                                model: runFile.model, draft: draft, createdAt: Date())
            written.referenceHashes = referenceHashes
            written.sources = citedSources
            do {
                try save(written, project: runFile.file.snapshot.root)
            } catch {
                return finish(.failed(error.localizedDescription))
            }
            if isRunningHere, let snapshot {
                guide = written
                verify(written, in: snapshot)
            }
            finish(.done)
        case .done:
            // The model wrote its answer as text instead of handing it in.
            guard !nudged, let snapshot = runFile?.file.snapshot else { return finish(.failed("noDraft")) }
            nudged = true
            run.ask("You ended without handing in the guide. Call submit_guide with the whole draft now.",
                    in: snapshot, system: Self.system(for: snapshot), continuing: true, config: access.helperConfig)
        case .failed(let message):
            finish(.failed(message))
        }
    }

    private func finish(_ state: State) {
        self.state = state
        runningStep = nil
        runningPath = nil
        runFile = nil
        run.reset()
    }

    nonisolated static func hash(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(project: URL, path: String) -> URL {
        let key = Self.hash(Array((project.resolvingSymlinksInPath().standardizedFileURL.path + "\n" + path).utf8))
        return directory.appendingPathComponent(key + ".json")
    }

    private func save(_ guide: Guide, project: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(guide)
        try data.write(to: fileURL(project: project, path: guide.path), options: .atomic)
    }
}
