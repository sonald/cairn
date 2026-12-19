import SwiftUI
import CodeInsightCore
import UniformTypeIdentifiers

@main
struct CairnApp: App {
    var body: some Scene {
        WindowGroup { Library() }
    }
}

private struct ProjectLink: Codable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var bookmark: Data
}

struct Library: View {
    @AppStorage("projects") private var recent = Data()
    @SceneStorage("project") private var projectID: String?
    @Environment(\.scenePhase) private var phase
    @State private var workspace: Workspace?
    @State private var importing = false
    @State private var remote = false
    @State private var settings = false
    @State private var error: String?

    private var projects: [ProjectLink] {
        get { (try? JSONDecoder().decode([ProjectLink].self, from: recent)) ?? [] }
        nonmutating set { recent = (try? JSONEncoder().encode(newValue)) ?? recent }
    }

    var body: some View {
        Group {
            if let workspace, let problem = workspace.readingProblem {
                ContentUnavailableView {
                    Label("Reading Session Protected", systemImage: "lock.doc")
                } description: {
                    Text(problem)
                } actions: {
                    Button("Retry") { retry(workspace, restore: false) }
                    if workspace.canRestore {
                        Button("Restore from Backup") { retry(workspace, restore: true) }
                    }
                    Button("Close") { close(workspace) }
                }
            } else if let workspace {
                Browser(project: workspace) {
                    close(workspace)
                }.id(workspace.id)
            } else {
                NavigationStack {
                    List {
                        Section {
                            Button { importing = true } label: {
                                Label("Open Folder", systemImage: "folder.badge.plus")
                                    .font(.headline).padding(.vertical, 6)
                            }
                            .cairnShortcut(.fileOpenProject)
                            Button { remote = true } label: {
                                Label("Open Remote Folder", systemImage: "network")
                            }
                            Button(action: sample) {
                                Label("Explore Sample Project", systemImage: "books.vertical")
                            }
                        } footer: {
                            Text("Choose a project in Files. Cairn reads your code without editing the folder.")
                        }
                        if !projects.isEmpty {
                            Section("Recent Projects") {
                                ForEach(projects) { link in
                                    Button { resume(link) } label: {
                                        Label(link.name, systemImage: "folder").foregroundStyle(.primary)
                                    }
                                }
                                .onDelete { projects.remove(atOffsets: $0) }
                            }
                        }
                    }
                    .frame(maxWidth: 740)
                    .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
                    .navigationTitle("Cairn")
                    .toolbar {
                        Button("Settings", systemImage: "gearshape") { settings = true }
                    }
                    .sheet(isPresented: $remote) {
                        NavigationStack {
                            RemoteView { source in
                                guard let snapshot = source as? SFTPSnapshot else { return }
                                let name = snapshot.projectRootName
                                let id = ContentID.sha256(of: Data(name.utf8)).bytes.map { String(format: "%02x", $0) }.joined()
                                let project = Workspace(root: .applicationSupportDirectory, id: id, name: name, scoped: false)
                                remote = false
                                workspace = project
                                project.load(nil, destination: project.current, remoteSource: snapshot)
                            }
                            .toolbar { Button("Close") { remote = false } }
                        }
                    }
                    .sheet(isPresented: $settings) {
                        NavigationStack { Preferences() }
                    }
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.folder]) { result in
            do { try open(result.get()) } catch { self.error = error.localizedDescription }
        }
        .onChange(of: phase) { _, new in if new != .active { workspace?.save() } }
        .task {
            if projectID == "sample" { sample() }
            else if let link = projects.first(where: { $0.id == projectID }) { resume(link) }
        }
        .alert("Cannot Open Folder", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func close(_ project: Workspace) {
        project.close()
        projectID = nil
        workspace = nil
    }

    private func retry(_ project: Workspace, restore: Bool) {
        project.readSession(restore: restore)
        guard project.readingProblem == nil else { return }
        project.load(project.current?.revision, destination: project.current, remoteSource: project.snapshot as? SFTPSnapshot)
    }

    private func sample() {
        guard let root = Bundle.main.url(forResource: "fixtures", withExtension: nil) else { return }
        start(Workspace(root: root, id: "sample", name: String(localized: "Sample Project"), scoped: false))
    }

    private func resume(_ link: ProjectLink) {
        do {
            var stale = false
            let url = try URL(resolvingBookmarkData: link.bookmark, bookmarkDataIsStale: &stale)
            try open(url, previous: link)
        } catch { self.error = error.localizedDescription }
    }

    private func open(_ url: URL, previous: ProjectLink? = nil) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            let match = previous ?? projects.first { link in
                var stale = false
                return (try? URL(resolvingBookmarkData: link.bookmark, bookmarkDataIsStale: &stale)) == url
            }
            let link = ProjectLink(id: match?.id ?? UUID().uuidString, name: url.lastPathComponent, bookmark: bookmark)
            projects = [link] + projects.filter { $0.id != link.id }
            start(Workspace(root: url, id: link.id, name: link.name, scoped: scoped))
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private func start(_ project: Workspace) {
        workspace = project
        projectID = project.id
        project.load(project.current?.revision, destination: project.current)
    }
}

struct Preferences: View {
    var project: Workspace?
    @Environment(\.dismiss) private var dismiss
    @State private var rules = ""

    var body: some View {
        Form {
            ReaderSettings()
            NavigationLink(String(localized: "Keyboard Shortcuts", table: "Shortcuts")) { ShortcutSettings() }
            NavigationLink("AI") { AISettings() }
            if let project {
                if let service = project.exact {
                    RemoteSettings(service: service)
                    if let unit = project.session, unit.analysisProfile.language == .rust {
                        Picker("Cargo features", selection: Binding(
                            get: { unit.analysisProfile.featureSelection }, set: project.selectFeatures
                        )) {
                            Text("Default features").tag(FeatureSelection.defaultFeatures)
                            Text("All features").tag(FeatureSelection.allFeatures)
                            Text("No default features").tag(FeatureSelection.noDefaultFeatures)
                        }
                    }
                }
                Section {
                    TextEditor(text: $rules).font(.body.monospaced()).frame(minHeight: 92)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Apply and Reload") {
                        project.state.rules = rules
                        project.save()
                        project.load(project.revision)
                        dismiss()
                    }.disabled(rules == project.state.rules)
                } header: { Text("Excluded Paths") } footer: {
                    Text("One pattern per line. Prefix with ! to include a path again.")
                }
                .onAppear { rules = project.state.rules }
            }
            Button("Language", systemImage: "globe") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
        }
        .navigationTitle("Settings")
        .toolbar { Button("Done") { dismiss() } }
    }
}

#Preview { Library() }

private struct RemoteSettings: View {
    let service: RemoteAnalysis
    @State private var confirmTrust = false
    @State private var confirmClear = false
    @State private var outcome = ""

    var body: some View {
        Section {
            Text(service.snapshot.projectRootName).font(.caption.monospaced()).textSelection(.enabled)
            if service.enabled {
                Button("Stop Remote Exact") { service.stop() }
            } else {
                Button("Enable Remote Exact") { service.enable() }
            }
            Toggle("Trust Rust build scripts and procedural macros", isOn: Binding(
                get: { service.trusted },
                set: { if $0 { confirmTrust = true } else { service.setTrusted(false) } }
            ))
            .confirmationDialog("Trust this remote project?", isPresented: $confirmTrust, titleVisibility: .visible) {
                Button("Trust Project") { service.setTrusted(true) }
            } message: {
                Text("Project code may run in the remote sandbox and read files accessible to your SSH user. This permission is saved for this host key, user and folder.")
            }
            Button("Clear Remote Cache", role: .destructive) { confirmClear = true }
                .confirmationDialog("Stop analysis and delete this project’s remote analysis cache?",
                                    isPresented: $confirmClear, titleVisibility: .visible) {
                    Button("Clear Remote Cache", role: .destructive) {
                        Task {
                            do { try await service.clearCache(); outcome = String(localized: "Remote cache cleared.") }
                            catch { outcome = error.localizedDescription }
                        }
                    }
                }
            if service.clearing { ProgressView() }
            else if !outcome.isEmpty { Text(outcome).font(.footnote) }
        } header: { Text(analysisLabel("Remote Exact")) } footer: {
            Text(analysisLabel("Remote analysis consent"))
        }.disabled(service.clearing)
    }
}
