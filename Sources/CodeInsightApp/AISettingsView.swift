import AppKit
import CodeInsightAI
import CodeInsightReaderCore
import SwiftUI

/// Settings → AI: the one provider profile. The key goes to the Keychain;
/// "Test connection" asks the endpoint for a tool call, which questions about
/// code need. The endpoint's model list is fetched once there is a key, to
/// choose from; any name can still be typed. The keys for web search and
/// Overview scoring are Keychain items of their own. The ChatGPT protocol replaces the
/// address and key with signing in to a ChatGPT account.
struct AISettingsView: View {
    @State private var settings = AIProviderSettings.load()
    @State private var keyDraft = ""
    @State private var hasKey = AIKeychain.exists()
    @State private var checking = false
    @State private var checkResult: String?
    @State private var checkPassed = false
    @State private var models: [String] = []
    @State private var modelsError: String?
    @State private var loadingModels = false
    /// Bumped on every save, so replacing a saved key fetches the list again.
    @State private var keyRevision = 0
    @AppStorage(ScoringSettings.serviceKey) private var scoringService = SkeletonQuestions.Service.jev
    @AppStorage(ScoringSettings.cloudflareAccountKey) private var cloudflareAccount = ""
    @State private var scoringKeyDraft = ""
    @State private var hasScoringKey = AIKeychain.scoring(ScoringSettings.service).exists()
    @AppStorage(AIWeb.enabledKey) private var webEnabled = false
    @State private var webKeyDraft = ""
    @State private var hasWebKey = AIKeychain.web.exists()
    @AppStorage(AIMemory.enabledKey) private var memoryEnabled = true
    @State private var memories: [AIMemory.Stored] = []
    /// What is about to be cleared; more than one for all of them.
    @State private var clearing: [AIMemory.Stored] = []
    @State private var memoryError: String?
    @State private var signedIn = ChatGPTAccount.isSignedIn()
    @State private var signingIn: Task<Void, Never>?
    @State private var signInError: String?
    @State private var keychainWriteFailed = false
    /// The first sign-in says once that requests now use the ChatGPT plan.
    @AppStorage("ai.chatgpt.welcomed") private var welcomed = false
    @State private var showsWelcome = false

    private var isChatGPT: Bool { settings.wireProtocol == .chatGPT }

    /// What the model list depends on; a change fetches it again.
    private var modelSource: String {
        [settings.wireProtocol.rawValue, settings.host ?? "", settings.baseURL, String(isChatGPT ? signedIn : hasKey),
         String(keyRevision)].joined(separator: "\n")
    }

    var body: some View {
        Form {
            Picker(localized("settings.ai.protocol"), selection: $settings.wireProtocol) {
                Text(localized("settings.ai.protocol.openai")).tag(AIProviderSettings.WireProtocol.openAI)
                Text(localized("settings.ai.protocol.anthropic")).tag(AIProviderSettings.WireProtocol.anthropic)
                Text(localized("settings.ai.protocol.chatgpt")).tag(AIProviderSettings.WireProtocol.chatGPT)
            }
            if isChatGPT {
                chatGPTAccount
            } else {
                TextField(localized("settings.ai.baseURL"), text: $settings.baseURL,
                          prompt: Text(AIProviderSettings.defaultBaseURL(for: settings.wireProtocol)))
                    .font(.system(.body, design: .monospaced))
            }
            HStack {
                TextField(localized("settings.ai.model"), text: $settings.model)
                    .font(.system(.body, design: .monospaced))
                if loadingModels {
                    ProgressView().controlSize(.small)
                } else if !models.isEmpty {
                    Menu(localized("settings.ai.models.choose")) {
                        ForEach(models, id: \.self) { name in
                            Button {
                                settings.model = name
                            } label: {
                                if name == settings.model { Label(name, systemImage: "checkmark") } else { Text(name) }
                            }
                        }
                    }
                    .fixedSize()
                }
            }
            if loadingModels {
                Text(localized("settings.ai.models.loading"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let modelsError {
                Label(localizedFormat("settings.ai.models.failed", modelsError), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(Color.orange)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
            if !isChatGPT { HStack {
                SecureField(localized("settings.ai.key"), text: $keyDraft,
                            prompt: Text(hasKey ? localized("settings.ai.key.saved") : ""))
                    .onSubmit { saveKey() }
                Button(localized("settings.ai.key.save")) { saveKey() }
                    .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                if hasKey {
                    Button(localized("settings.ai.key.remove")) {
                        guard AIKeychain.write("") else {
                            keychainWriteFailed = true
                            return
                        }
                        hasKey = false
                        keyRevision += 1
                        checkResult = nil
                    }
                }
            } }
            HStack(spacing: 10) {
                Button(localized("settings.ai.check")) { Task { await check() } }
                    .disabled(checking || !settings.isComplete)
                if checking { ProgressView().controlSize(.small) }
                if let checkResult {
                    Label(checkResult, systemImage: checkPassed ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(checkPassed ? Color.secondary : Color.orange)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }
            Section {
                Text(localized("settings.ai.privacy"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section(localized("settings.memory.section")) {
                Toggle(localized("settings.memory.enabled"), isOn: $memoryEnabled)
                if !memories.isEmpty {
                    DisclosureGroup(localizedFormat("settings.memory.projects", memories.count, Self.size(memories))) {
                        ForEach(memories) { stored in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(stored.memory.project.name)
                                    Text(stored.memory.project.path).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer()
                                Text(Self.size([stored])).foregroundStyle(.secondary)
                                Button(localized("settings.memory.clear")) { clearing = [stored] }
                            }
                            .padding(.leading, 12)
                        }
                        if memories.count > 1 {
                            HStack {
                                Spacer()
                                Button(localized("settings.memory.clearAll")) { clearing = memories }
                            }
                        }
                    }
                }
                if let memoryError {
                    Label(memoryError, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Color.orange)
                }
                Text(localized("settings.memory.privacy"))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section(localized("settings.web.section")) {
                Toggle(localized("settings.web.enabled"), isOn: $webEnabled)
                HStack {
                    SecureField(localizedFormat("settings.web.key", AIWeb.serviceName), text: $webKeyDraft,
                                prompt: Text(hasWebKey ? localized("settings.ai.key.saved") : ""))
                        .onSubmit(saveWebKey)
                    Button(localized("settings.ai.key.save"), action: saveWebKey)
                        .disabled(webKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    if hasWebKey {
                        Button(localized("settings.ai.key.remove")) {
                            guard AIKeychain.web.write("") else {
                                keychainWriteFailed = true
                                return
                            }
                            hasWebKey = false
                        }
                    }
                }
                if webEnabled, !hasWebKey {
                    HStack {
                        Text(localizedFormat("settings.web.key.missing", AIWeb.serviceName)).foregroundStyle(.secondary)
                        Link(localized("settings.web.key.get"), destination: AIWeb.keysURL)
                    }
                }
                Text(localizedFormat("settings.web.privacy", AIWeb.serviceName))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(localizedFormat("settings.web.queryData", AIWeb.serviceName))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Link(localizedFormat("settings.web.queryData.open", AIWeb.serviceName), destination: AIWeb.queryDataURL)
            }
            Section(localized("settings.scoring.section")) {
                Picker(localized("settings.scoring.service"), selection: $scoringService) {
                    Text(localized("settings.scoring.service.jev")).tag(SkeletonQuestions.Service.jev)
                    Text(localized("settings.scoring.service.openai")).tag(SkeletonQuestions.Service.openAI)
                    Text(localized("settings.scoring.service.cloudflare")).tag(SkeletonQuestions.Service.cloudflare)
                }
                .onChange(of: scoringService) { _, service in
                    scoringKeyDraft = ""
                    hasScoringKey = AIKeychain.scoring(service).exists()
                }
                if scoringService == .cloudflare {
                    TextField(localized("settings.scoring.cloudflare.account"), text: $cloudflareAccount)
                        .autocorrectionDisabled()
                }
                HStack {
                    SecureField(localized("settings.scoring.key"), text: $scoringKeyDraft,
                                prompt: Text(hasScoringKey ? localized("settings.ai.key.saved") : ""))
                        .onSubmit(saveScoringKey)
                    Button(localized("settings.ai.key.save"), action: saveScoringKey)
                        .disabled(scoringKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                    if hasScoringKey {
                        Button(localized("settings.ai.key.remove")) {
                            guard AIKeychain.scoring(scoringService).write("") else {
                                keychainWriteFailed = true
                                return
                            }
                            hasScoringKey = false
                        }
                    }
                }
                Text(localized(hasScoringKey ? "settings.scoring.key.configured" : "settings.scoring.key.missing"))
                    .foregroundStyle(.secondary)
                Text(localizedFormat("settings.scoring.privacy", localized("settings.scoring.service.\(scoringService.rawValue)"),
                                     scoringHost))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .onAppear { memories = AIMemory.all() }
        .alert(localized("settings.ai.key.writeFailed"), isPresented: $keychainWriteFailed) {
            Button(localized("settings.chatgpt.welcome.ok")) {}
        }
        .confirmationDialog(
            clearing.count == 1 ? localizedFormat("settings.memory.clear.confirm", clearing[0].memory.project.name)
                : localizedFormat("settings.memory.clearAll.confirm", clearing.count),
            isPresented: Binding { !clearing.isEmpty } set: { if !$0 { clearing = [] } }
        ) {
            Button(localized("settings.memory.clear"), role: .destructive) { clear(clearing) }
        } message: {
            Text(localized("ai.memory.delete.message"))
        }
        .alert(localized("settings.chatgpt.welcome.title"), isPresented: $showsWelcome) {
            Button(localized("settings.chatgpt.welcome.ok")) {}
        } message: {
            Text(localized("settings.chatgpt.welcome.body"))
        }
        .task(id: modelSource) { await loadModels() }
        .onChange(of: settings) { _, new in
            new.save()
            checkResult = nil
        }
    }

    private static func size(_ memories: [AIMemory.Stored]) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(memories.reduce(0) { $0 + $1.bytes }), countStyle: .file)
    }

    private func clear(_ stored: [AIMemory.Stored]) {
        do {
            for one in stored { try one.memory.clear() }
            memoryError = nil
        } catch {
            memoryError = "\(error)"
        }
        memories = AIMemory.all()
    }

    /// Signed out: the sign-in button. Signed in: the account, its usage page and signing out.
    @ViewBuilder private var chatGPTAccount: some View {
        HStack(spacing: 10) {
            if signedIn {
                Label(localizedFormat("settings.chatgpt.connected", ChatGPTAccount.email ?? "ChatGPT"),
                      systemImage: "checkmark.circle")
                Spacer()
                Link(localized("settings.chatgpt.usage"), destination: ChatGPTAccount.usageURL)
                Button(localized("settings.chatgpt.signOut")) {
                    Task {
                        guard await ChatGPTAccount.signOut() else {
                            keychainWriteFailed = true
                            return
                        }
                        signedIn = false
                        checkResult = nil
                    }
                }
            } else if let signingIn {
                ProgressView().controlSize(.small)
                Text(localized("settings.chatgpt.waiting")).foregroundStyle(.secondary)
                Spacer()
                Button(localized("settings.cancel")) { signingIn.cancel() }
            } else {
                Button(localized("settings.chatgpt.signIn"), action: signIn)
            }
        }
        if let signInError {
            Label(signInError, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(Color.orange)
                .lineLimit(3)
                .textSelection(.enabled)
        }
        Text(localized("settings.chatgpt.about"))
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func signIn() {
        signInError = nil
        signingIn = Task {
            do {
                try await ChatGPTAccount.signIn { url in
                    DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                }
                signedIn = true
                checkResult = nil
                NSApp.activate()
                if !welcomed {
                    welcomed = true
                    showsWelcome = true
                }
            } catch is CancellationError {
            } catch {
                signInError = Self.describe(error)
            }
            signingIn = nil
        }
    }

    /// The ChatGPT failures that have text of their own; others as they came.
    static func describe(_ error: Error) -> String { describe(String(describing: error)) }

    static func describe(_ message: String) -> String {
        switch message {
        case "chatgptSignIn": localized("ai.error.chatgptSignIn")
        case "chatgptPlanNotShared": localized("ai.error.chatgptPlanNotShared")
        case "access_denied": localized("settings.chatgpt.denied")
        case let other: other
        }
    }

    private func loadModels() async {
        if isChatGPT { return await loadChatGPTModels() }
        let profile = settings
        guard settings.host != nil, hasKey || settings.isLocal else {
            models = []
            modelsError = nil
            loadingModels = false
            return
        }
        loadingModels = true
        modelsError = nil
        // A cancelled task (typing in Base URL restarts it) leaves the indicator to its successor.
        defer { if !Task.isCancelled { loadingModels = false } }
        // Wait for a pause in typing.
        try? await Task.sleep(for: .milliseconds(600))
        guard !Task.isCancelled else { return }
        guard let helper = try? AIHelper.shared() else {
            models = []
            modelsError = localized("ai.helper.missing")
            return
        }
        // A rebuilt app may have to ask for Keychain access; keep the window responsive meanwhile.
        let key = await Task.detached { AIKeychain.read() ?? "" }.value
        guard !Task.isCancelled else { return }
        let result = await AIConversationModel.listModels(profile, apiKey: key, helper: helper)
        guard !Task.isCancelled else { return }
        switch result {
        case .models(let names):
            models = names
            modelsError = nil
        case .failed(let message):
            models = []
            modelsError = message == "timeout" ? localized("settings.ai.check.timeout") : message
        }
    }

    private func loadChatGPTModels() async {
        guard signedIn else {
            models = []
            modelsError = nil
            loadingModels = false
            return
        }
        loadingModels = true
        modelsError = nil
        defer { if !Task.isCancelled { loadingModels = false } }
        do {
            let names = try await ChatGPTAccount.models()
            guard !Task.isCancelled else { return }
            models = names
            // The account decides which models exist; start from its first.
            if settings.model.isEmpty || !names.contains(settings.model), let first = names.first { settings.model = first }
        } catch {
            guard !Task.isCancelled else { return }
            models = []
            modelsError = Self.describe(error)
        }
    }

    @discardableResult
    private func saveKey() -> Bool {
        let key = keyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return true }
        guard AIKeychain.write(key) else {
            keychainWriteFailed = true
            return false
        }
        hasKey = true
        keyRevision += 1
        keyDraft = ""
        checkResult = nil
        return true
    }

    /// Where the chosen scoring service receives the code.
    private var scoringHost: String {
        switch scoringService {
        case .jev: "api.typesafe.ai"
        case .openAI: "api.openai.com"
        case .cloudflare: "api.cloudflare.com"
        }
    }

    private func saveScoringKey() {
        let key = scoringKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        guard AIKeychain.scoring(scoringService).write(key) else {
            keychainWriteFailed = true
            return
        }
        hasScoringKey = true
        scoringKeyDraft = ""
    }

    private func saveWebKey() {
        let key = webKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        guard AIKeychain.web.write(key) else {
            keychainWriteFailed = true
            return
        }
        hasWebKey = true
        webKeyDraft = ""
    }

    private func check() async {
        guard isChatGPT || saveKey() else { return }
        let checkedSettings = settings
        let checkedSource = modelSource
        checking = true
        defer { checking = false }
        let outcome: AIConversationModel.ConnectionCheck
        do {
            guard let helper = try AIHelper.shared() else {
                checkPassed = false
                checkResult = localized("ai.helper.missing")
                return
            }
            let key = isChatGPT ? try await ChatGPTAccount.accessToken() : AIKeychain.read() ?? ""
            outcome = await AIConversationModel.checkConnection(checkedSettings, apiKey: key, helper: helper)
        } catch {
            outcome = .failed(Self.describe(error))
        }
        guard settings == checkedSettings, modelSource == checkedSource else { return }
        switch outcome {
        case .ok:
            checkPassed = true
            checkResult = localized("settings.ai.check.ok")
        case .noToolCalls:
            checkPassed = false
            checkResult = localized("settings.ai.check.noTools")
        case .failed(let message):
            checkPassed = false
            checkResult = message == "timeout" ? localized("settings.ai.check.timeout") : message
        }
    }
}
