import CodeInsightCore
import CodeInsightExact
import CodeInsightEngine
import SwiftUI

struct RemoteExactSection<Row: View>: View {
    let service: RemoteAnalysis
    let engine: EngineSession
    let path: String
    let line: Int
    let column: Int
    let row: (Relation) -> Row
    let freeze: ([(String, Int)]) -> Void
    let missingHover: () -> Void

    @State private var consent = false
    @State private var action: RemoteQuery?
    @State private var requestID = 0
    @State private var busy = false
    @State private var status = ""
    @State private var hits: [Relation] = []
    @State private var install: String?

    var body: some View {
        Section {
            if service.enabled {
                HStack {
                    Menu {
                        ForEach(RemoteQuery.allCases, id: \.self) { command in
                            Button(analysisLabel(command.rawValue)) {
                                action = command
                                requestID += 1
                            }
                        }
                    } label: {
                        Label(analysisLabel(action?.rawValue ?? "Ask language server"), systemImage: "server.rack")
                    }
                    Spacer()
                    if busy {
                        ProgressView()
                        Button(analysisLabel("Cancel")) { action = nil; requestID += 1 }
                    } else if action != nil {
                        Button(analysisLabel("Retry"), systemImage: "arrow.clockwise") {
                            requestID += 1
                        }.labelStyle(.iconOnly)
                    }
                }.buttonStyle(.borderless)
                if !status.isEmpty { Text(status).textSelection(.enabled).font(.footnote) }
                if let install {
                    Button(analysisLabel("Copy installation command"), systemImage: "doc.on.doc") {
                        UIPasteboard.general.string = install
                    }
                    Text(install).font(.caption.monospaced()).textSelection(.enabled)
                }
                ForEach(hits, id: \.self) { row($0) }
                if hits.contains(where: { !$0.dependency }) {
                    Button(analysisLabel("Freeze reading set"), systemImage: "books.vertical") {
                        freeze(hits.filter { !$0.dependency }.map { ($0.path, $0.line) })
                    }
                }
            } else {
                Button(analysisLabel("Enable remote analysis"), systemImage: "server.rack") { consent = true }
                    .disabled(service.clearing)
                    .confirmationDialog(analysisLabel("Run on the remote host?"), isPresented: $consent,
                                        titleVisibility: .visible) {
                        Button(analysisLabel("Enable for this session")) { service.enable(); action = .definition; requestID += 1 }
                        Button(analysisLabel("Cancel"), role: .cancel) {}
                    } message: {
                        Text(service.snapshot.projectRootName + "\n\n" + analysisLabel("Remote analysis consent") + (service.trusted ? "\n" + String(localized: "Rust build scripts and procedural macros are enabled.") : ""))
                    }
            }
        } header: { Text(analysisLabel("Remote Exact")) }
        .task(id: requestID) {
            status = ""
            install = nil
            hits = []
            guard let action, service.enabled else { busy = false; return }
            busy = true
            defer { if !Task.isCancelled { busy = false } }
            do {
                let prefix = try service.prefix(for: path)
                let exact = try await service.session(for: path)
                let result = try await request(action, exact: exact, engine: engine, snapshot: service.snapshot, prefix: prefix,
                                               path: path, line: line, column: column)
                try Task.checkCancellation()
                guard service.enabled else { return }
                let attribution = exact.attribution
                if attribution.environment.limitations.contains(.dependenciesUnavailableOffline) {
                    install = service.dependencyCommand(for: path)
                }
                let limits = attribution.environment.limitations.map { analysisLabel($0.displayName) }.sorted()
                let empty = result.0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && result.1.isEmpty
                if action == .hover && empty { missingHover() }
                let body = empty ? analysisLabel(action == .hover ? "No hover information. Checking source documentation." : "No matches") : result.0
                status = ([attribution.provider, attribution.toolVersion] + limits + [body])
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                hits = result.1
            } catch {
                guard !Task.isCancelled else { return }
                status = error.localizedDescription
                if action == .hover {
                    missingHover()
                    status += "\n" + analysisLabel("No hover information. Checking source documentation.")
                }
                install = (error as? RemoteExactUnavailable)?.installCommand
            }
        }
    }
}

private enum RemoteQuery: String, CaseIterable {
    case definition = "Definition"
    case type = "Type"
    case references = "References"
    case implementations = "Implementations"
    case callers = "Callers"
    case calls = "Calls"
    case hover = "Hover"
}

private func request(_ action: RemoteQuery, exact: any ExactSession, engine: EngineSession, snapshot: SFTPSnapshot, prefix: String,
                     path: String, line: Int, column: Int) async throws -> (String, [Relation]) {
    let batch = ExactRequestBatch()
    return try await withTaskCancellationHandler {
        let bytes = try snapshot.readBytes(path: path)
        guard try snapshot.readFile(path) == bytes else {
            throw ExactError.unavailable(analysisLabel("Source changed. Reload the project first."))
        }
        try Task.checkCancellation()
        guard let row = UInt32(exactly: line), let col = UInt32(exactly: column),
              let position = LineTable(bytes: bytes).byteOffset(line: row, column: col)
        else { throw ExactError.invalidPosition(path, line) }
        let file = prefix.isEmpty ? path : String(path.dropFirst(prefix.count + 1))
        let offset = Int(position)
        var hits: [Relation] = []
        var seen = Set<Relation>()
        var hover = ""
        let unsupported = ExactError.unavailable(analysisLabel("Unsupported by this language server"))
        func append(_ location: ExactLocation, name: String? = nil) {
            let dependency = location.file.hasPrefix("/")
            let target = dependency || prefix.isEmpty ? location.file : prefix + "/" + location.file
            let item = Relation(snapshot: snapshot.snapshotID.rawValue,
                                name: name ?? (target as NSString).lastPathComponent,
                                path: target, line: location.line,
                                detail: analysisLabel("Verified") + " · " + exact.attribution.provider,
                                excerpt: "", column: location.column)
            if seen.insert(item).inserted { hits.append(item) }
        }
        switch action {
        case .definition, .type:
            guard exact.negotiatedCapabilities.contains(action == .definition ? .definition : .typeDefinition)
            else { throw unsupported }
            let answer = try action == .definition
                ? exact.definition(file: file, byteOffset: offset, batch: batch)
                : exact.typeDefinition(file: file, byteOffset: offset, batch: batch)
            switch answer {
            case .completed(let targets): targets.forEach { append($0.location) }
            case .unavailable(let reason): throw ExactError.unavailable(reason)
            case .cancelled: throw CancellationError()
            }
        case .references:
            guard exact.negotiatedCapabilities.contains(.references),
                  let locations = try exact.references(file: file, byteOffset: offset,
                                                       includeDeclaration: false, batch: batch) else { throw unsupported }
            locations.forEach { append($0) }
        case .implementations:
            let direct = exact.negotiatedCapabilities.contains(.implementations)
                ? try exact.implementations(file: file, byteOffset: offset, batch: batch) : nil
            let confirmed = try confirmedSubtypes(engine: engine, path: path, offset: position, prefix: prefix,
                                                 exact: exact, file: file, batch: batch)
            guard direct != nil || confirmed != nil else { throw unsupported }
            for location in (direct ?? []) + (confirmed ?? []) {
                if location.file == file && location.byteOffset == offset { continue }
                if engine.analysisProfile.language == .typescript, !location.file.hasPrefix("/") {
                    let fullPath = prefix.isEmpty ? location.file : prefix + "/" + location.file
                    if let content = engine.searchIndex(for: engine.paths.intern(fullPath)),
                       let position = UInt32(exactly: location.byteOffset),
                       content.imports.contains(where: { $0.range.contains(position) }) { continue }
                }
                append(location)
            }
        case .callers, .calls:
            guard exact.negotiatedCapabilities.contains(.callHierarchy),
                  let items = try exact.prepareCallHierarchy(file: file, byteOffset: offset, batch: batch)
            else { throw unsupported }
            for item in items {
                try Task.checkCancellation()
                let calls = try action == .callers ? exact.incomingCalls(item: item, batch: batch)
                    : exact.outgoingCalls(item: item, batch: batch)
                guard let calls else { throw unsupported }
                for call in calls {
                    append(call.item.selectionRange, name: call.item.name)
                    for site in call.callSites {
                        append(site, name: analysisLabel("Call site") + " · " + call.item.name)
                    }
                }
            }
        case .hover:
            guard exact.negotiatedCapabilities.contains(.hover),
                  let result = try exact.hover(file: file, byteOffset: offset, batch: batch) else { throw unsupported }
            switch result {
            case .completed(let text): hover = text ?? ""
            case .cancelled: throw CancellationError()
            }
        }
        try Task.checkCancellation()
        return (hover, hits)
    } onCancel: {
        exact.cancel(batch: batch)
    }
}

// Some servers return references to a base but do not list its subtypes.
// Require the recorded base token or its import alias, as on macOS.
private func confirmedSubtypes(engine: EngineSession, path: String, offset: UInt32, prefix: String,
                               exact: any ExactSession, file: String, batch: ExactRequestBatch) throws -> [ExactLocation]? {
    guard engine.analysisProfile.language != .go, exact.negotiatedCapabilities.contains(.references) else { return nil }
    let context = engine.analysisContext
    let pid = engine.paths.intern(path)
    let resolved = try engine.resolve(file: pid, offset: offset, context: context)
    guard let root = resolved.first(where: { $0.target.localKind == .declarationFacet })?.target,
          let index = engine.searchIndex(for: root.pathID) else { return nil }
    let candidates = try engine.subtypes(of: root, context: context)
    guard !candidates.isEmpty,
          let references = try exact.references(file: file, byteOffset: Int(offset), includeDeclaration: false, batch: batch)
    else { return nil }
    let name = index.symbols[Int(root.localIndex)].nameID
    var positions: [String: Set<UInt32>] = [:]
    for reference in references {
        guard let position = UInt32(exactly: reference.byteOffset) else { continue }
        positions[reference.file, default: []].insert(position)
    }
    return candidates.compactMap { candidate -> ExactLocation? in
        let id = candidate.target
        let path = engine.paths.resolve(id.pathID)
        let relative = prefix.isEmpty ? path : String(path.dropFirst(prefix.count + 1))
        guard let offsets = positions[relative], let content = engine.searchIndex(for: id.pathID),
              content.supertypes.contains(where: { base in
                  base.facetIndex == id.localIndex && (offsets.contains(base.nameRange.lowerBound) ||
                      content.imports.contains { binding in
                          binding.importedName == name && binding.localName == base.nameID &&
                              offsets.contains(where: binding.range.contains)
                      })
              }) else { return nil }
        let start = content.symbols[Int(id.localIndex)].nameRange.lowerBound
        guard let point = content.lineTable.lineColumn(at: start) else { return nil }
        return ExactLocation(file: relative, byteOffset: Int(start), line: Int(point.line), column: Int(point.column))
    }
}
