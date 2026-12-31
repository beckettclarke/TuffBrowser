import AppKit
import SwiftUI
import WebKit

/// Saving and filling passwords in pages. A script in Tuff's content world (pages can't see
/// it or its messages) reports when a sign-in field gets the keyboard and when a form with a
/// password is sent; Tuff lists matching logins under the field (`PasswordSuggestionList`) and
/// offers to save new ones on a card after the page moves on.
enum PasswordAutofill {
    static let world = WebEngine.scriptWorld
    static let handlerName = PasswordForms.handlerName
    private static let handler = MessageHandler()
    private static let installedScript = ExtensionContentScripts.makeScript(
        source: PasswordForms.script, time: .atDocumentEnd, mainFrameOnly: false,
        include: WebEngine.webURLPatterns, exclude: [], world: world
    )
    private static let controllers = NSHashTable<WKUserContentController>.weakObjects()
    private static let removeScriptSelector = NSSelectorFromString("_removeUserScript:")

    static func install(into controller: WKUserContentController) {
        controllers.add(controller)
        controller.add(handler, contentWorld: world, name: handlerName)
        if enabled { controller.addUserScript(installedScript) }
    }

    static func settingChanged() {
        let on = enabled
        for controller in controllers.allObjects {
            if controller.responds(to: removeScriptSelector) {
                controller.perform(removeScriptSelector, with: installedScript)
            }
            if on { controller.addUserScript(installedScript) }
        }
    }

    static var enabled: Bool { AppSettings.shared.privacy.passwords }

    /// Fills a saved login (or with only a password, a new strong password, or a TOTP one-time code)
    /// into the field the suggestions are for.
    static func fill(_ suggestions: PasswordSuggestions, login: SavedLogin?, newPassword: String?, in tab: Tab) {
        guard let webView = tab.webView else { return }
        PasswordForms.fill(suggestions, login: login, newPassword: newPassword, in: webView, world: world)
        tab.passwordSuggestions = nil
    }

    // MARK: Messages

    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard PasswordAutofill.enabled, let webView = message.webView as? TuffWebView, let tab = webView.tab,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            // The frame's real origin, not anything the page could claim.
            let securityOrigin = message.frameInfo.securityOrigin
            let scheme = securityOrigin.protocol.lowercased()
            guard scheme == "https" || scheme == "http" else { return }
            let origin = SitePermissions.origin(of: securityOrigin)
            switch type {
            case "focus":
                // Only show suggestions when focus followed a real mouse/keyboard action on the web view.
                let sinceInput = ProcessInfo.processInfo.systemUptime - webView.lastUserInteractionAt
                guard webView.lastUserInteractionAt > 0, sinceInput <= 0.75 else { return }
                guard let field = PasswordSuggestions.Field(rawValue: body["field"] as? String ?? "") else { return }
                guard let (exactLogins, relatedLogins, strong) = PasswordForms.matches(for: field, origin: origin) else {
                    tab.passwordSuggestions = nil
                    return
                }
                var rect: CGRect?
                if message.frameInfo.isMainFrame, let r = body["rect"] as? [Double], r.count == 4 {
                    let zoom = webView.pageZoom * webView.magnification
                    rect = CGRect(x: r[0] * zoom, y: r[1] * zoom, width: r[2] * zoom, height: r[3] * zoom)
                }
                let previous = tab.passwordSuggestions
                let moved: Bool = {
                    guard let prev = previous, prev.origin == origin, prev.field == field else { return true }
                    guard let oldRect = prev.rect, let newRect = rect else { return prev.rect != rect }
                    return abs(oldRect.origin.x - newRect.origin.x) > 2 || abs(oldRect.origin.y - newRect.origin.y) > 2
                }()
                let interactiveAt = moved ? Date().addingTimeInterval(0.4) : (previous?.interactiveAt ?? Date().addingTimeInterval(0.4))
                tab.contactSuggestions = nil
                tab.passwordSuggestions = PasswordSuggestions(
                    frame: message.frameInfo,
                    origin: origin,
                    field: field,
                    rect: rect,
                    logins: exactLogins,
                    otherOriginLogins: relatedLogins,
                    showOtherOrigins: !moved && (previous?.showOtherOrigins ?? false),
                    strongPassword: strong,
                    interactiveAt: interactiveAt
                )
            case "blur":
                // A click on the list takes the keyboard from the page too; the list closes itself.
                guard let current = tab.passwordSuggestions, !PasswordSuggestionList.pointerInside else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if tab.passwordSuggestions?.id == current.id, !PasswordSuggestionList.pointerInside { tab.passwordSuggestions = nil }
                }
            case "submit":
                guard let password = body["password"] as? String, !password.isEmpty else { return }
                let username = (body["username"] as? String ?? "").trimmed
                tab.captured(CapturedLogin(origin: origin, username: username, password: password))
            default:
                break
            }
        }
    }
}

// MARK: - Tab

extension Tab {
    /// Whose saved addresses and cards this tab uses: its profile's, or in Incognito the main window's.
    var passwordProfileID: UUID? {
        guard let browser else { return nil }
        // A web app uses the autofill data of the Tuff profile it was installed from.
        if WebAppMode.isActive { return WebAppPasswords.profileID ?? browser.profile(containing: self)?.id }
        if browser.isPrivate { return BrowserState.shared.bookmarksProfileID }
        return browser.profile(containing: self)?.id ?? browser.bookmarksProfileID
    }

    /// The page sent a sign-in. It is offered for saving once the page has moved on (the next
    /// page finishing, or after a moment for sites that sign in without one), unless it is
    /// saved already, the site is on the never list, or the page still asks for a password
    /// (the sign-in failed).
    func captured(_ login: CapturedLogin) {
        let store = PasswordStore.shared
        if store.isNever(login.origin) { return }
        let saved = store.logins(for: login.origin).filter { $0.origin == login.origin }
        if let same = saved.first(where: { $0.username == login.username && $0.password == login.password }) {
            store.markUsed(same.id)
            return
        }
        if login == pendingLogin { return }
        pendingLogin = login
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.offerPendingLogin() }
    }

    /// Asks whether to save (or update) the sign-in the page last sent.
    func offerPendingLogin() {
        guard let login = pendingLogin, !pendingLoginShowing else { return }
        pendingLogin = nil
        guard let webView else { return }
        PasswordForms.asksForPassword(webView, world: PasswordAutofill.world) { [weak self] asks in
            if asks { return }
            Task { @MainActor in await self?.askToSave(login) }
        }
    }

    @MainActor
    private func askToSave(_ login: CapturedLogin) async {
        let store = PasswordStore.shared
        let host = URL(string: login.origin)?.displayHost ?? login.origin
        let existing = store.logins(for: login.origin)
            .first { $0.origin == login.origin && $0.username == login.username && !login.username.isEmpty }
        let prompt = Prompt(
            icon: favicon,
            symbol: "key.fill",
            title: existing == nil ? "Save password for \(host)?" : "Update password for \(host)?",
            message: existing == nil
                ? "Tuff fills it in next time you sign in."
                : "Replace the password saved for \(login.username) with the one you just used.",
            note: login.origin.hasPrefix("http://") ? "This site doesn’t use a secure connection, so the password could be seen by others on the network." : nil,
            confirmTitle: existing == nil ? "Save" : "Update",
            cancelTitle: "Not Now",
            fields: existing == nil ? [
                Prompt.Field(placeholder: "Username", text: login.username),
                Prompt.Field(placeholder: "Password", text: login.password, secure: true),
            ] : [],
            checkbox: existing == nil ? "Never for this site" : nil
        )
        pendingLoginShowing = true
        defer { pendingLoginShowing = false }
        guard let result = await askForPage(prompt) else { return }
        if result.confirmed {
            let username = existing == nil ? (result.fields.first ?? login.username).trimmed : login.username
            let password = existing == nil ? (result.fields.last ?? login.password) : login.password
            guard !password.isEmpty else { return }
            store.save(origin: login.origin, username: username, password: password)
            browser?.show(Toast(symbol: "key.fill", text: existing == nil ? "Password saved" : "Password updated"))
        } else if result.checked {
            store.neverSave(login.origin)
        }
    }

    /// The suggestion list's keys, while it is up and the page has the keyboard: ↓ / ↑ pick a
    /// row, Return fills it, Esc closes the list. Returns whether the key was used.
    func handlePasswordSuggestionKey(_ event: NSEvent) -> Bool {
        guard var suggestions = passwordSuggestions else { return false }
        switch event.keyCode {
        case 125, 126: // ↓ ↑
            let step = event.keyCode == 125 ? 1 : -1
            let count = suggestions.count
            guard count > 0 else { return false }
            let next = ((suggestions.highlighted ?? (step > 0 ? -1 : count)) + step + count) % count
            suggestions.highlighted = next
            passwordSuggestions = suggestions
            return true
        case 36, 76: // Return
            guard let index = suggestions.highlighted else { return false }
            guard suggestions.isInteractive else { return true }
            let shown = suggestions.visibleLogins
            if index < shown.count {
                PasswordAutofill.fill(suggestions, login: shown[index], newPassword: nil, in: self)
            } else {
                PasswordAutofill.fill(suggestions, login: nil, newPassword: suggestions.strongPassword, in: self)
            }
            return true
        case 53: // Esc
            passwordSuggestions = nil
            return true
        case 48: // Tab moves on to the next field; the list goes.
            passwordSuggestions = nil
            return false
        default:
            return false
        }
    }
}

// MARK: - List

/// Shared hover and press highlight for autofill suggestion rows (passwords, addresses, cards).
struct SuggestionRowButtonStyle: ButtonStyle {
    var highlighted = false
    var hovered = false
    @Environment(\.accent) private var accent

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = if highlighted {
            accent
        } else if configuration.isPressed {
            .primary.opacity(0.14)
        } else if hovered {
            .primary.opacity(0.09)
        } else {
            .clear
        }
        configuration.label
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(fill))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(.black.opacity(highlighted && configuration.isPressed ? 0.14 : 0))
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .animation(.easeOut(duration: Motion.duration(0.12)), value: hovered)
            .animation(.easeOut(duration: Motion.duration(0.08)), value: configuration.isPressed)
    }
}

/// The saved logins for the focused field, under it (or at the top of the page for a field
/// inside a frame), as Safari shows them.
struct PasswordSuggestionList: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let suggestions: PasswordSuggestions
    @State private var hoveredRow: Int?
    @State private var hoveringRelated = false
    @State private var hoveringManage = false

    /// The pointer is over the list: a click on it is coming, so the page losing the keyboard
    /// doesn't close it.
    static var pointerInside = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(suggestions.visibleLogins.enumerated()), id: \.element.id) { index, login in
                let isOTP = suggestions.field == .oneTimeCode
                let otp = isOTP ? login.totpSecret.flatMap { TOTP.generate(from: $0) } : nil
                let symbol = isOTP ? "number.square.fill" : "key.fill"
                let title = isOTP
                    ? (otp.map { "\($0.formatted) · \($0.secondsRemaining)s" } ?? "One-time code")
                    : (login.username.isEmpty ? "No username" : login.username)
                let detail = isOTP
                    ? (login.username.isEmpty ? login.displayName : login.username)
                    : (login.origin == suggestions.origin ? "••••••••" : login.displayName)
                row(index: index, symbol: symbol, title: title, detail: detail) {
                    guard suggestions.isInteractive else { return }
                    PasswordAutofill.fill(suggestions, login: login, newPassword: nil, in: tab)
                }
            }
            if !suggestions.otherOriginLogins.isEmpty, !suggestions.showOtherOrigins {
                Button {
                    guard suggestions.isInteractive else { return }
                    var updated = suggestions
                    updated.showOtherOrigins = true
                    updated.interactiveAt = Date().addingTimeInterval(0.4)
                    tab.passwordSuggestions = updated
                } label: {
                    let n = suggestions.otherOriginLogins.count
                    Text("Show \(n) from related \(n == 1 ? "site" : "sites")…")
                        .font(.system(size: 12))
                        .foregroundStyle(.primary.opacity(hoveringRelated ? 0.95 : 0.65))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                }
                .buttonStyle(SuggestionRowButtonStyle(hovered: hoveringRelated))
                .onHover { hoveringRelated = $0 }
            }
            if let strong = suggestions.strongPassword {
                row(index: suggestions.visibleLogins.count, symbol: "key.viewfinder", title: "Use Strong Password", detail: strong) {
                    guard suggestions.isInteractive else { return }
                    PasswordAutofill.fill(suggestions, login: nil, newPassword: strong, in: tab)
                }
            }
            Divider().padding(.vertical, 2)
            Button {
                tab.passwordSuggestions = nil
                AppDelegate.shared?.showSettings(tab: .passwords)
            } label: {
                Text("Manage Passwords…")
                    .font(.system(size: 12))
                    .foregroundStyle(.primary.opacity(hoveringManage ? 0.95 : 0.6))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .buttonStyle(SuggestionRowButtonStyle(hovered: hoveringManage))
            .onHover { hoveringManage = $0 }
        }
        .padding(5)
        .frame(width: 280)
        .background(
            ZStack {
                VisualEffect(material: .menu, blending: .withinWindow)
                Color(nsColor: state.currentTint).opacity(0.35)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(.primary.opacity(0.14), lineWidth: 0.5))
        .modifier(CardShadow(cornerRadius: 11, opacity: 0.3, radius: 14, y: 6, hollow: true))
        .environment(\.colorScheme, AppSettings.shared.chromeScheme(for: state.currentTint))
        .onHover { Self.pointerInside = $0 }
        .onChange(of: suggestions.id) { _, _ in
            hoveredRow = nil
            hoveringRelated = false
            hoveringManage = false
        }
        .onDisappear {
            Self.pointerInside = false
            hoveredRow = nil
            hoveringRelated = false
            hoveringManage = false
        }
    }

    private func row(index: Int, symbol: String, title: String, detail: String, action: @escaping () -> Void) -> some View {
        let highlighted = suggestions.highlighted == index
        let hovered = hoveredRow == index
        return Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(highlighted ? .white : accent)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(highlighted ? .white.opacity(0.22) : accent.opacity(hovered ? 0.24 : 0.16))
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(detail).font(.system(size: 11, design: detail.hasPrefix("••") ? .default : .monospaced))
                        .foregroundStyle(highlighted ? .white.opacity(0.75) : .primary.opacity(hovered ? 0.65 : 0.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if highlighted { KeyHint("↩") }
            }
            .foregroundStyle(highlighted ? .white : .primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
        }
        .buttonStyle(SuggestionRowButtonStyle(highlighted: highlighted, hovered: hovered))
        .onHover { inside in
            if inside {
                hoveredRow = index
            } else if hoveredRow == index {
                hoveredRow = nil
            }
        }
    }
}
