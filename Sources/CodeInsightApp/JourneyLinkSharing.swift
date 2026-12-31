import AppKit
import CodeInsightAI
import Observation
import SwiftUI

/// The link of one shared journey: signing in to GitHub when needed, keeping
/// the page in a gist, writing over it, and taking it back.
@MainActor
@Observable
final class JourneyLinkSharing {
    enum Phase: Equatable {
        case idle
        /// Waiting for the author to type the code on GitHub.
        case signingIn(GitHubGist.Code)
        case working
        case failed(String)
    }

    private(set) var phase = Phase.idle
    private(set) var address: GitHubGist.Address?
    private(set) var isSignedIn: Bool
    /// The pasteboard has the link of what was just uploaded.
    private(set) var copied = false
    let isAvailable: Bool
    private(set) var task: Task<Void, Never>?

    private let gist: GitHubGist
    private let route: String
    private let defaults: UserDefaults
    private let copy: (String) -> Void
    /// Journey ID to `owner/gist`, so a later run can still update or delete it.
    static let defaultsKey = "journey.share.gists"

    init(route: UUID, gist: GitHubGist = .shared, defaults: UserDefaults = .standard,
         copy: @escaping (String) -> Void = JourneyLinkSharing.copyToPasteboard) {
        (self.route, self.gist, self.defaults, self.copy) = (route.uuidString, gist, defaults, copy)
        (isAvailable, isSignedIn) = (gist.isAvailable, gist.isAvailable && gist.isSignedIn)
        address = (defaults.dictionary(forKey: Self.defaultsKey)?[self.route] as? String).flatMap(GitHubGist.Address.init)
    }

    var isBusy: Bool { task != nil }

    /// Uploads what the author agreed to when they asked for the link: `page` is
    /// made here, so an edit during a sign-in waits for the next update.
    func publish(title: String, page: () throws -> String) {
        guard !isBusy else { return }
        let confirmed: String
        do { confirmed = try page() } catch { return phase = .failed(Self.describe(error)) }
        run { [self] in
            let made = try await signedIn {
                try await self.gist.publish(confirmed, title: title, over: self.address)
            }
            remember(made)
            copyLink()
        }
    }

    func delete() {
        guard let address else { return }
        run { [self] in
            try await signedIn { try await self.gist.delete(address) }
            remember(nil)
        }
    }

    func copyLink() {
        guard let address else { return }
        copy(address.link.absoluteString)
        copied = true
    }

    /// Copies the code and opens the page that asks for it.
    func openSignIn() {
        guard case .signingIn(let code) = phase else { return }
        copy(code.text)
        NSWorkspace.shared.open(code.page)
    }

    /// Only a sign-in is given up. An upload goes on, or its gist would have no owner here.
    func cancelSignIn() {
        if case .signingIn = phase { task?.cancel() }
    }

    func signOut() {
        guard !isBusy else { return }
        isSignedIn = !gist.signOut() && gist.isSignedIn
    }

    private func run(_ work: @escaping () async throws -> Void) {
        guard task == nil else { return }
        (phase, copied) = (.working, false)
        task = Task {
            do {
                try await work()
                phase = .idle
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(Self.describe(error))
            }
            isSignedIn = gist.isSignedIn
            task = nil
        }
    }

    /// Runs `work`, signing in first if GitHub asks for it.
    private func signedIn<Value>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() } catch GitHubGist.Failure.signInAgain {
            let code = try await gist.requestCode()
            phase = .signingIn(code)
            try await gist.signIn(with: code)
            phase = .working
            NSApp?.activate()
            return try await work()
        }
    }

    private func remember(_ address: GitHubGist.Address?) {
        self.address = address
        var saved = defaults.dictionary(forKey: Self.defaultsKey) ?? [:]
        saved[route] = address?.text
        defaults.set(saved, forKey: Self.defaultsKey)
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case GitHubGist.Failure.declined: localized("journey.link.declined")
        case GitHubGist.Failure.expired: localized("journey.link.expired")
        case GitHubGist.Failure.network: localized("journey.link.network")
        case GitHubGist.Failure.signInAgain: localized("journey.link.signInAgain")
        case GitHubGist.Failure.refused(let reason): localizedFormat("journey.link.refused", reason)
        default: error.localizedDescription
        }
    }

    nonisolated static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// What the sheet says about the link, above its buttons.
struct JourneyLinkStatus: View {
    let link: JourneyLinkSharing
    @State private var confirmsDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch link.phase {
            case .signingIn(let code):
                Text(localized("journey.link.code")).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Text(code.text).font(.title2.monospaced().weight(.semibold)).textSelection(.enabled)
                        .accessibilityIdentifier("journey.link.code")
                    Button(localized("journey.link.openGitHub"), action: link.openSignIn)
                    ProgressView().controlSize(.small)
                    Text(localized("journey.link.waiting")).foregroundStyle(.secondary)
                    Spacer()
                    Button(localized("journey.link.cancelSignIn"), action: link.cancelSignIn)
                }
            case .working:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(localized("journey.link.working")).foregroundStyle(.secondary)
                }
            case .failed(let reason):
                Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                published
            case .idle: published
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alert(localized("journey.link.delete.confirm"), isPresented: $confirmsDelete) {
            Button(localized("journey.link.delete"), role: .destructive, action: link.delete)
            Button(localized("main.cancel"), role: .cancel) {}
        } message: { Text(localized("journey.link.delete.message")) }
    }

    @ViewBuilder private var published: some View {
        if let address = link.address {
            HStack(spacing: 12) {
                Link(address.link.absoluteString, destination: address.link)
                    .lineLimit(1).truncationMode(.middle).accessibilityIdentifier("journey.link.address")
                Button(localized(link.copied ? "journey.link.copied" : "journey.link.copy"), action: link.copyLink)
                Spacer()
                Button(localized("journey.link.delete")) { confirmsDelete = true }
            }
        }
        HStack(spacing: 12) {
            Text(localized("journey.link.about")).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if link.isSignedIn {
                Spacer()
                Button(localized("journey.link.signOut"), action: link.signOut).buttonStyle(.link)
            }
        }
    }
}
