import CodeInsightReaderCore
import SwiftUI

func aiString(_ key: String.LocalizationValue) -> String {
    String(localized: key, table: "AI")
}

extension AIProviderSettings {
    var endpoint: URL? {
        guard isComplete, var url = URL(string: resolvedBaseURL),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || isLocal else { return nil }
        switch wireProtocol {
        case .anthropic:
            if url.lastPathComponent != "v1" { url.append(path: "v1") }
            return url.appending(path: "messages")
        case .chatGPT: return url.appending(path: "responses")
        case .openAI: return url.appending(path: "chat/completions")
        }
    }

    var ready: Bool {
        endpoint != nil && (wireProtocol == .chatGPT ? ChatGPTAccount.isSignedIn() : isLocal || AIKeychain.exists())
    }
}

struct AISettings: View {
    @State private var settings = AIProviderSettings.load()
    @State private var key = AIKeychain.read() ?? ""
    @State private var email = ChatGPTAccount.email
    @State private var signedIn = ChatGPTAccount.isSignedIn()
    @State private var signing: Task<Void, Never>?
    @State private var service = ScoringSettings.service
    @State private var scoringKey = AIKeychain.scoring(ScoringSettings.service).read() ?? ""
    @State private var account = ScoringSettings.cloudflareAccount
    @State private var message: String?
    @State private var models: [String] = []
    @State private var checking: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                Picker(aiString("Provider"), selection: $settings.wireProtocol) {
                    Text("OpenAI").tag(AIProviderSettings.WireProtocol.openAI)
                    Text("Anthropic").tag(AIProviderSettings.WireProtocol.anthropic)
                    Text("ChatGPT").tag(AIProviderSettings.WireProtocol.chatGPT)
                }
                .pickerStyle(.segmented)
                .onChange(of: settings.wireProtocol) {
                    models = []
                    settings.baseURL = ""
                    settings.model = ""
                    key = ""
                }
                if settings.wireProtocol == .chatGPT {
                    if let email { Text(email).foregroundStyle(.secondary) }
                    if signing != nil {
                        Button(aiString("Cancel")) { signing?.cancel() }
                    } else {
                        Button(signedIn ? aiString("Sign out") : aiString("Sign in with ChatGPT")) {
                            signing = Task { await changeAccount() }
                        }
                    }
                } else {
                    TextField(AIProviderSettings.defaultBaseURL(for: settings.wireProtocol), text: $settings.baseURL)
                        .keyboardType(.URL)
                        .onChange(of: settings.baseURL) { old, new in
                            models = []
                            if old != new { key = "" }
                        }
                    SecureField(aiString("API key"), text: $key)
                }
                TextField(aiString("Model ID"), text: $settings.model)
                if !models.isEmpty {
                    Picker(aiString("Choose a model"), selection: $settings.model) {
                        if !models.contains(settings.model) { Text(settings.model).tag(settings.model) }
                        ForEach(models, id: \.self) { model in Text(model).tag(model) }
                    }.pickerStyle(.navigationLink)
                }
                if let checking {
                    Button(aiString("Cancel")) { checking.cancel() }
                } else {
                    Button(aiString("Load models")) { check(list: true) }
                        .disabled(signing != nil)
                    Button(aiString("Test tool calling")) { check(list: false) }
                        .disabled(signing != nil || settings.endpoint == nil)
                }
                Button(aiString("Save provider")) {
                    guard settings.endpoint != nil else {
                        message = aiString("Enter a model ID and an HTTPS endpoint or leave the URL blank.")
                        return
                    }
                    guard settings.wireProtocol == .chatGPT || AIKeychain.write(key) else {
                        message = aiString("Could not update Keychain.")
                        return
                    }
                    settings.save()
                    message = aiString("Saved")
                }.disabled(signing != nil)
            } header: {
                Text(aiString("Questions and guides"))
            } footer: {
                Text(aiString("Asking a question or generating a guide sends code, file names, Git commit messages and diffs and conversation history to this provider. Switching providers shares previous messages with the new provider. Keys are stored in Keychain. Clear the key and save to remove it."))
            }
            Section {
                Picker(aiString("Scoring service"), selection: $service) {
                    Text("Jev").tag(SkeletonQuestions.Service.jev)
                    Text("OpenAI Decisions").tag(SkeletonQuestions.Service.openAI)
                    Text("Cloudflare Clef").tag(SkeletonQuestions.Service.cloudflare)
                }
                .onChange(of: service) { scoringKey = AIKeychain.scoring(service).read() ?? "" }
                if service == .cloudflare {
                    TextField(aiString("Cloudflare account ID"), text: $account)
                }
                SecureField(aiString("Scoring key"), text: $scoringKey)
                Button(aiString("Save scoring settings")) {
                    guard AIKeychain.scoring(service).write(scoringKey) else {
                        message = aiString("Could not update Keychain.")
                        return
                    }
                    UserDefaults.standard.set(account, forKey: ScoringSettings.cloudflareAccountKey)
                    UserDefaults.standard.set(service.rawValue, forKey: ScoringSettings.serviceKey)
                    message = aiString("Saved")
                }
            } header: {
                Text(aiString("Overview"))
            } footer: {
                Text(aiString("With a scoring key saved, opening Overview sends source code to the selected scoring service. Save a blank key for local analysis."))
            }
        }
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .navigationTitle(aiString("AI settings"))
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { _ in message = nil })) {
            Button("OK") { message = nil }
        }
        .onDisappear { signing?.cancel(); checking?.cancel() }
        .onChange(of: settings) { checking?.cancel() }
        .onChange(of: key) { checking?.cancel(); models = [] }
    }

    private func check(list: Bool) {
        let profile = settings
        let credential = key.trimmingCharacters(in: .whitespacesAndNewlines)
        checking = Task {
            defer { checking = nil }
            do {
                if list {
                    let names = try await AIRequest.models(profile, key: credential)
                    try Task.checkCancellation()
                    models = names
                    if names.isEmpty { message = aiString("No models returned.") }
                    else if settings.model.isEmpty { settings.model = names[0] }
                } else {
                    var client = try await AIRequest(settings: profile, system: "Call the ping tool once.", guide: false,
                                                     history: [], prompt: "ping", testKey: credential)
                    defer { client.finish() }
                    var called = false
                    _ = try await client.round { name, _ in
                        if name == "ping" { called = true }
                        return "OK"
                    }
                    try Task.checkCancellation()
                    message = called ? aiString("Tool calling works.") : aiString("The model did not call the test tool.")
                }
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
    }

    @MainActor private func changeAccount() async {
        defer {
            signing = nil
            signedIn = ChatGPTAccount.isSignedIn()
            email = ChatGPTAccount.email
        }
        if signedIn {
            if !(await ChatGPTAccount.signOut()) { message = aiString("Could not revoke the token.") }
            return
        }
        // Keep the shared loopback callback listener alive while Safari is in front.
        let task = signing
        let background = UIApplication.shared.beginBackgroundTask { task?.cancel() }
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        do {
            try await ChatGPTAccount.signIn { url in
                Task { @MainActor in UIApplication.shared.open(url) }
            }
        } catch {
            if !Task.isCancelled { message = String(describing: error) }
        }
    }
}
