import AppKit
import CodeInsightAI
import CodeInsightReaderCore
import SwiftUI

extension AIAccess.Blocker {
    var notice: String {
        switch self {
        case .noProject: localized("ai.empty.noProject")
        case .needsSettings, .needsKey: localized("ai.empty.needsSettings")
        case .helperMissing: localized("ai.helper.missing")
        }
    }

    var isInSettings: Bool { self == .needsSettings || self == .needsKey }
}

/// Settings → AI: the one provider profile. The key goes to the Keychain;
/// "Test connection" asks the endpoint for a tool call, which questions about
/// code need. The endpoint's model list is fetched once there is a key, to
/// choose from; any name can still be typed. The keys for web search and
/// Overview scoring are Keychain items of their own. The ChatGPT protocol replaces the
/// address and key with signing in to a ChatGPT account.
struct AISettingsView: View {
    @State private var settings = AIProviderSettings.load()
    @State private var modelKey = KeyDraft(AIKeychain.provider)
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
    @State private var scoringKey = KeyDraft(AIKeychain.scoring(ScoringSettings.service))
    @AppStorage(AINextQuestion.enabledKey) private var offersQuestions = true
    @AppStorage(AINextQuestion.shownKey) private var questionsShown = 0
    @AppStorage(AINextQuestion.clickedKey) private var questionsClicked = 0
    @AppStorage(AIWeb.enabledKey) private var webEnabled = false
    @State private var webKey = KeyDraft(AIKeychain.web)
    @State private var signedIn = ChatGPTAccount.isSignedIn()
    @State private var signingIn: Task<Void, Never>?
    @State private var signInError: String?
    @State private var keychainWriteFailed = false
    /// The first sign-in says once that requests now use the ChatGPT plan.
    @AppStorage("ai.chatgpt.welcomed") private var welcomed = false
    @State private var showsWelcome = false

    /// One Keychain item and the text typed to replace it.
    private struct KeyDraft {
        let keychain: KeychainKey
        var saved: Bool
        var text = ""
        var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

        init(_ keychain: KeychainKey) {
            self.keychain = keychain
            saved = keychain.exists()
        }
    }

    private var isChatGPT: Bool { settings.wireProtocol == .chatGPT }

    /// What the model list depends on; a change fetches it again.
    private var modelSource: String {
        [settings.wireProtocol.rawValue, settings.host ?? "", settings.baseURL, String(isChatGPT ? signedIn : modelKey.saved),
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
                warning(localizedFormat("settings.ai.models.failed", modelsError))
            }
            if !isChatGPT { keyRow(localized("settings.ai.key"), $modelKey, changed: modelKeyChanged) }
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
            Section { note(localized("settings.ai.privacy")) }
            Section {
                Toggle(localized("settings.ai.next"), isOn: $offersQuestions)
                note(localizedFormat("settings.ai.next.note", questionsShown, questionsClicked))
            }
            Section(localized("settings.web.section")) {
                Toggle(localized("settings.web.enabled"), isOn: $webEnabled)
                keyRow(localizedFormat("settings.web.key", AIWeb.serviceName), $webKey)
                if webEnabled, !webKey.saved {
                    HStack {
                        Text(localizedFormat("settings.web.key.missing", AIWeb.serviceName)).foregroundStyle(.secondary)
                        Link(localized("settings.web.key.get"), destination: AIWeb.keysURL)
                    }
                }
                note(localizedFormat("settings.web.privacy", AIWeb.serviceName))
                note(localizedFormat("settings.web.queryData", AIWeb.serviceName))
                Link(localizedFormat("settings.web.queryData.open", AIWeb.serviceName), destination: AIWeb.queryDataURL)
            }
            Section(localized("settings.scoring.section")) {
                Picker(localized("settings.scoring.service"), selection: $scoringService) {
                    Text(localized("settings.scoring.service.jev")).tag(SkeletonQuestions.Service.jev)
                    Text(localized("settings.scoring.service.openai")).tag(SkeletonQuestions.Service.openAI)
                    Text(localized("settings.scoring.service.cloudflare")).tag(SkeletonQuestions.Service.cloudflare)
                }
                .onChange(of: scoringService) { _, service in scoringKey = KeyDraft(AIKeychain.scoring(service)) }
                if scoringService == .cloudflare {
                    TextField(localized("settings.scoring.cloudflare.account"), text: $cloudflareAccount)
                        .autocorrectionDisabled()
                }
                keyRow(localized("settings.scoring.key"), $scoringKey)
                Text(localized(scoringKey.saved ? "settings.scoring.key.configured" : "settings.scoring.key.missing"))
                    .foregroundStyle(.secondary)
                note(localizedFormat("settings.scoring.privacy", localized("settings.scoring.service.\(scoringService.rawValue)"),
                                     scoringHost))
            }
        }
        .formStyle(.grouped)
        .alert(localized("settings.ai.key.writeFailed"), isPresented: $keychainWriteFailed) {
            Button(localized("settings.chatgpt.welcome.ok")) {}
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

    private func note(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(Color.orange)
            .lineLimit(3)
            .textSelection(.enabled)
    }

    /// Return or the button saves what is typed; a saved key can be removed.
    private func keyRow(
        _ label: String, _ key: Binding<KeyDraft>, changed: @escaping @MainActor () -> Void = {}
    ) -> some View {
        HStack {
            SecureField(label, text: key.text,
                        prompt: Text(key.wrappedValue.saved ? localized("settings.ai.key.saved") : ""))
                .onSubmit { save(key, changed: changed) }
            Button(localized("settings.ai.key.save")) { save(key, changed: changed) }
                .disabled(key.wrappedValue.typed.isEmpty)
            if key.wrappedValue.saved {
                Button(localized("settings.ai.key.remove")) {
                    guard key.wrappedValue.keychain.write("") else {
                        keychainWriteFailed = true
                        return
                    }
                    key.wrappedValue.saved = false
                    changed()
                }
            }
        }
    }

    /// False only when the Keychain refused a typed key.
    @discardableResult
    private func save(_ key: Binding<KeyDraft>, changed: @MainActor () -> Void) -> Bool {
        let typed = key.wrappedValue.typed
        guard !typed.isEmpty else { return true }
        guard key.wrappedValue.keychain.write(typed) else {
            keychainWriteFailed = true
            return false
        }
        key.wrappedValue.saved = true
        key.wrappedValue.text = ""
        changed()
        return true
    }

    private func modelKeyChanged() {
        keyRevision += 1
        checkResult = nil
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
        if let signInError { warning(signInError) }
        note(localized("settings.chatgpt.about")).font(.caption)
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

    static func describe(_ error: Error) -> String {
        let message = String(describing: error)
        return message == "access_denied" ? localized("settings.chatgpt.denied") : describe(message)
    }

    /// The failures of an AI request that have text of their own; others as they came.
    static func describe(_ message: String) -> String {
        switch message {
        case "roundLimit": localizedFormat("ai.error.roundLimit", AIConversationModel.maxRounds)
        case "contextLimit": localized("ai.error.contextLimit")
        case "helperMissing": localized("ai.helper.missing")
        case "chatgptSignIn": localized("ai.error.chatgptSignIn")
        case "chatgptPlanNotShared": localized("ai.error.chatgptPlanNotShared")
        case AIHelper.exitedMessage: localized("ai.error.helperExited")
        case AIHelper.streamEndedMessage: localized("ai.error.streamEnded")
        case let usage where usage.contains("subscription_sharing_usage_limit_exceeded"):
            localized("ai.error.chatgptUsageLimit")
        case let other: other
        }
    }

    private struct ModelListFailure: Error, CustomStringConvertible {
        let description: String
    }

    private func loadModels() async {
        modelsError = nil
        guard isChatGPT ? signedIn : settings.host != nil && (modelKey.saved || settings.isLocal) else {
            models = []
            loadingModels = false
            return
        }
        loadingModels = true
        // A cancelled task (typing in Base URL restarts it) leaves the indicator to its successor.
        defer { if !Task.isCancelled { loadingModels = false } }
        do {
            let names = try await isChatGPT ? ChatGPTAccount.models() : endpointModels()
            guard !Task.isCancelled else { return }
            models = names
            // The account decides which models exist; start from its first.
            if isChatGPT, !names.contains(settings.model), let first = names.first { settings.model = first }
        } catch {
            guard !Task.isCancelled else { return }
            models = []
            modelsError = Self.describe(error)
        }
    }

    private func endpointModels() async throws -> [String] {
        let profile = settings
        // Wait for a pause in typing.
        try await Task.sleep(for: .milliseconds(600))
        guard let helper = try? AIHelper.shared() else {
            throw ModelListFailure(description: localized("ai.helper.missing"))
        }
        // A rebuilt app may have to ask for Keychain access; keep the window responsive meanwhile.
        let key = await Task.detached { AIKeychain.read() ?? "" }.value
        try Task.checkCancellation()
        switch await AIConversationModel.listModels(profile, apiKey: key, helper: helper) {
        case .models(let names): return names
        case .failed(let message):
            throw ModelListFailure(
                description: message == "timeout" ? localized("settings.ai.check.timeout") : message)
        }
    }

    /// Where the chosen scoring service receives the code.
    private var scoringHost: String {
        switch scoringService {
        case .jev: "api.typesafe.ai"
        case .openAI: "api.openai.com"
        case .cloudflare: "api.cloudflare.com"
        }
    }

    private func check() async {
        guard isChatGPT || save($modelKey, changed: modelKeyChanged) else { return }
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
        checkPassed = false
        switch outcome {
        case .ok:
            checkPassed = true
            checkResult = localized("settings.ai.check.ok")
        case .noToolCalls: checkResult = localized("settings.ai.check.noTools")
        case .failed(let message):
            checkResult = message == "timeout" ? localized("settings.ai.check.timeout") : message
        }
    }
}
