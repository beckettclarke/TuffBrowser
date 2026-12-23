import AuthenticationServices
import LocalAuthentication
import SwiftUI

/// Tuff's passwords in other apps, and in other browsers: iOS shows this when the user picks Tuff over the keyboard.
/// It asks for Face ID each time, before it shows or hands over anything.
final class CredentialProviderController: ASCredentialProviderViewController {
    private var shown: UIViewController?

    // MARK: Picked over the keyboard

    /// Never without asking for Face ID, which can't be done from here.
    override func provideCredentialWithoutUserInteraction(for request: any ASCredentialRequest) {
        extensionContext.cancelRequest(withError: ASExtensionError(.userInteractionRequired))
    }

    override func prepareInterfaceToProvideCredential(for request: any ASCredentialRequest) {
        let id = request.credentialIdentity.recordIdentifier.flatMap(UUID.init(uuidString:)), code = request.type == .oneTimeCode
        Task {
            guard await unlock() else { return cancel() }
            guard let login = id.flatMap(PasswordStore.shared.login(withID:)) else {
                return extensionContext.cancelRequest(withError: ASExtensionError(.credentialIdentityNotFound))
            }
            give(login, code: code)
        }
    }

    // MARK: The list

    override func prepareCredentialList(for services: [ASCredentialServiceIdentifier]) { list(for: services, codes: false) }
    override func prepareOneTimeCodeCredentialList(for services: [ASCredentialServiceIdentifier]) { list(for: services, codes: true) }

    private func list(for services: [ASCredentialServiceIdentifier], codes: Bool) {
        Task { [weak self] in
            guard let self else { return }
            guard await unlock() else { return cancel() }
            let store = PasswordStore.shared
            let usable = store.logins.filter { !codes || $0.totpSecret.flatMap(TOTP.parse) != nil }
            var fitting: [SavedLogin] = []
            for service in services {
                let origin = service.type == .URL ? URL(string: service.identifier)?.webOrigin : "https://\(service.identifier)"
                for login in origin.map(store.logins(for:)) ?? [] where usable.contains(login) && !fitting.contains(login) { fitting.append(login) }
            }
            let rest = usable.filter { !fitting.contains($0) }.sorted { ($0.displayName, $0.username) < ($1.displayName, $1.username) }
            let site = services.first.map { URL(string: $0.identifier)?.displayHost ?? $0.identifier }
            show(UIHostingController(rootView: LoginList(site: site, fitting: fitting, rest: rest, codes: codes,
                                                         onPick: { [weak self] in self?.give($0, code: codes) },
                                                         onCancel: { [weak self] in self?.cancel() })))
        }
    }

    private func show(_ controller: UIViewController) {
        shown?.view.removeFromSuperview()
        shown?.removeFromParent()
        shown = controller
        addChild(controller)
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(controller.view)
        controller.didMove(toParent: self)
    }

    // MARK: Answers

    private func give(_ login: SavedLogin, code: Bool) {
        if code {
            guard let made = login.totpSecret.flatMap({ TOTP.generate(from: $0) }) else { return cancel() }
            extensionContext.completeOneTimeCodeRequest(using: ASOneTimeCodeCredential(code: made.code))
        } else {
            extensionContext.completeRequest(withSelectedCredential: ASPasswordCredential(user: login.username, password: login.password))
        }
    }

    private func cancel() { extensionContext.cancelRequest(withError: ASExtensionError(.userCanceled)) }

    private func unlock() async -> Bool {
        let context = LAContext()
        var problem: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &problem) else {
            return problem?.code == LAError.passcodeNotSet.rawValue
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Fill in your password")) == true
    }
}

/// The saved sign-ins, those for the site or app first.
private struct LoginList: View {
    let site: String?
    let fitting: [SavedLogin]
    let rest: [SavedLogin]
    let codes: Bool
    let onPick: (SavedLogin) -> Void
    let onCancel: () -> Void
    @State private var query = ""

    var body: some View {
        let words = query.trimmed.lowercased()
        let shown = { (logins: [SavedLogin]) in
            logins.filter { words.isEmpty || $0.displayName.lowercased().contains(words) || $0.username.lowercased().contains(words) }
        }
        NavigationStack {
            List {
                if !shown(fitting).isEmpty { Section(site.map { "For \($0)" } ?? "") { ForEach(shown(fitting), content: row) } }
                if !shown(rest).isEmpty { Section(fitting.isEmpty ? "" : "Others") { ForEach(shown(rest), content: row) } }
            }
            .overlay {
                if fitting.isEmpty, rest.isEmpty {
                    Text(codes ? "No one-time codes saved in Tuff" : "No passwords saved in Tuff").foregroundStyle(.secondary)
                }
            }
            .searchable(text: $query)
            .navigationTitle(codes ? "One-Time Codes" : "Passwords")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel, action: onCancel) } }
        }
    }

    private func row(_ login: SavedLogin) -> some View {
        Button { onPick(login) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(login.displayName).font(.system(size: 16, weight: .medium)).lineLimit(1)
                Text(login.username.isEmpty ? "No username" : login.username).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
