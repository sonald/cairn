import CodeInsightCore
import CodeInsightGit
import SwiftUI
import UniformTypeIdentifiers

struct RemoteView: View {
    private struct Destination: Codable, Identifiable {
        let host: String
        let port: UInt16
        let user: String
        let root: String
        var rules: String
        var id: String { "\(user)@\(host):\(port):\(root)" }
    }

    private static let historyKey = "ssh.destinations"
    @AppStorage(RemoteView.historyKey) private var history = Data()

    private var recent: [Destination] {
        get { (try? JSONDecoder().decode([Destination].self, from: history)) ?? [] }
        nonmutating set { history = (try? JSONEncoder().encode(newValue)) ?? history }
    }

    static func updateRules(for name: String, rules: String) {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              var entries = try? JSONDecoder().decode([Destination].self, from: data),
              let i = entries.firstIndex(where: { $0.id == name }),
              entries[i].rules != rules else { return }
        entries[i].rules = rules
        if let updated = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(updated, forKey: historyKey)
        }
    }

    let connect: (any Snapshot) -> Void
    @Environment(\.locale) private var locale
    @State private var host = ""
    @State private var port = "22"
    @State private var user = ""
    @State private var password = ""
    @State private var privateKey: Data?
    @State private var choosingKey = false
    @State private var path = ""
    @State private var exclusions = ""
    @State private var issue: String?
    @State private var key: String?
    @State private var forgetting = false
    @State private var work: Task<Void, Never>?

    private func t(_ en: String, _ zh: String) -> String {
        locale.language.languageCode == "zh" ? zh : en
    }

    private var trustID: String { "ssh.host.\(host.lowercased()):\(UInt16(port) ?? 0)" }

    private var valid: Bool {
        !host.isEmpty && !host.contains(where: \.isWhitespace) && !host.contains("\0") && !host.contains("@")
            && !user.isEmpty && !user.contains("\0") && !user.contains("@") && !password.contains("\0")
            && (!password.isEmpty || privateKey != nil)
            && (UInt16(port) ?? 0) > 0 && path.hasPrefix("/") && !path.contains("\0")
            && !path.split(separator: "/").contains("..") && !root.isEmpty
    }

    private var root: String {
        path.split(separator: "/").filter { $0 != "." }.map { "/" + $0 }.joined()
    }

    var body: some View {
        Form {
            Group {
                if !recent.isEmpty {
                    Section(t("Recent folders", "最近打开的目录")) {
                        ForEach(recent) { destination in
                            Button {
                                host = destination.host
                                port = String(destination.port)
                                user = destination.user
                                path = destination.root
                                exclusions = destination.rules
                                password = ""
                                privateKey = nil
                                issue = nil
                            } label: {
                                Label(destination.id, systemImage: "network")
                                    .lineLimit(2).truncationMode(.middle)
                            }
                        }
                        .onDelete { recent.remove(atOffsets: $0) }
                    }
                }
                Section("SSH / SFTP") {
                    TextField(t("Host", "主机"), text: $host).keyboardType(.URL)
                    TextField(t("Port", "端口"), text: $port).keyboardType(.numberPad)
                    TextField(t("Username", "用户名"), text: $user).textContentType(.username)
                    if privateKey == nil {
                        SecureField(t("Password", "密码"), text: $password).textContentType(.password)
                        Button(t("Use an SSH private key…", "使用 SSH 私钥…")) { choosingKey = true }
                    } else {
                        SecureField(t("Passphrase (optional)", "私钥口令（可选）"), text: $password)
                        Button(t("Remove key and use password", "移除私钥并使用密码")) {
                            privateKey = nil
                            password = ""
                        }
                    }
                    TextField(t("Absolute folder path", "目录绝对路径"), text: $path)
                }
                Section {
                    TextField(t("Exclude paths, one glob per line", "排除路径，每行一个匹配规则"), text: $exclusions, axis: .vertical)
                } footer: {
                    Text(t("Cairn remembers the server, username, folder, exclusions and verified host key. Passwords and private keys stay in memory until you close the project.",
                           "保存服务器、用户名、目录、排除规则及已验证的主机密钥。密码和私钥仅在项目打开期间保留在内存。"))
                }
                if let trusted = UserDefaults.standard.string(forKey: trustID) {
                    Section(t("Trusted host key", "已信任的主机密钥")) {
                        Text(trusted).font(.footnote.monospaced()).textSelection(.enabled)
                        Button(t("Forget host key", "忘记主机密钥"), role: .destructive) { forgetting = true }
                            .confirmationDialog(t("Forget the trusted key for \(host)?", "忘记 \(host) 的已信任密钥？"),
                                                isPresented: $forgetting, titleVisibility: .visible) {
                                Button(t("Forget host key", "忘记主机密钥"), role: .destructive) {
                                    UserDefaults.standard.removeObject(forKey: trustID)
                                    forgetting = false
                                    issue = nil
                                    password = ""
                                    privateKey = nil
                                }
                            }
                    }
                }
            }
            .disabled(work != nil)
            if let issue {
                Text(issue).foregroundStyle(.red)
            }
            if work == nil {
                Button(t("Connect", "连接")) { start() }.disabled(!valid)
            } else {
                HStack {
                    ProgressView()
                    Text(t("Reading folder…", "正在读取目录…"))
                    Spacer()
                    Button(t("Cancel", "取消"), role: .cancel) { stop() }
                }
            }
        }
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .navigationTitle(t("Remote Folder", "远端目录"))
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { stop() }
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.data]) { result in
            guard let url = try? result.get() else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let bytes = try file.read(upToCount: 65_537) ?? Data()
                guard bytes.count <= 65_536,
                      String(decoding: bytes.prefix(80), as: UTF8.self).contains("PRIVATE KEY-----")
                else { throw CocoaError(.fileReadCorruptFile) }
                privateKey = bytes
                password = ""
                issue = nil
            } catch {
                issue = t("Choose an OpenSSH or PEM private key.", "请选择 OpenSSH 或 PEM 格式的私钥。")
            }
        }
        .alert(t("Verify host key", "验证主机密钥"),
               isPresented: Binding(get: { key != nil }, set: { if !$0 { key = nil } }),
               presenting: key) { fingerprint in
            Button(t("Trust and Connect", "信任并连接")) {
                UserDefaults.standard.set(fingerprint, forKey: trustID)
                start()
            }
            Button(t("Cancel", "取消"), role: .cancel) {}
        } message: { fingerprint in
            Text(t("Check this fingerprint with your server administrator before signing in.",
                   "请与服务器管理员核实以下指纹，确认后才会登录。") + "\n\n\(host):\(port)\n\(fingerprint)")
        }
    }

    private func start() {
        guard valid, let number = UInt16(port), work == nil else { return }
        issue = nil
        let fingerprint = UserDefaults.standard.string(forKey: trustID)
        let rules = ProjectPathRules(lines: exclusions.components(separatedBy: .newlines))
        work = Task {
            let task = Task.detached(priority: .userInitiated) { [host, user, password, privateKey, root] in
                try SFTPSnapshot.capture(host: host, port: number, user: user, password: password,
                                         privateKey: privateKey, fingerprint: fingerprint, root: root, rules: rules)
            }
            let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
            guard !Task.isCancelled else { return }
            work = nil
            switch result {
            case .success(let snapshot):
                let entry = Destination(host: host, port: number, user: user, root: root, rules: exclusions)
                recent = [entry] + recent.filter { $0.id != entry.id }
                password = ""
                privateKey = nil
                connect(snapshot)
            case .failure(let error):
                switch error as? SFTPSnapshot.Failure {
                case .verify(let hash): key = hash
                case .changedKey:
                    issue = t("Host key changed. Connection blocked.", "主机密钥已变化，已阻止连接。")
                case .authentication:
                    issue = t("SSH authentication failed.", "SSH 认证失败。")
                case .directory:
                    issue = t("Could not read this directory. Check SFTP permissions and avoid symlinks.",
                              "无法读取目录。请检查 SFTP 权限，并避免使用符号链接。")
                default:
                    issue = t("Could not establish an SSH connection.", "无法建立 SSH 连接。")
                }
            }
        }
    }

    private func stop() {
        work?.cancel()
        work = nil
    }
}
