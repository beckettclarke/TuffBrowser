import SwiftUI
import UIKit
import WebKit

/// Filling and saving passwords in pages. The script (`PasswordForms`) says when a sign-in field gets the keyboard
/// and when a password is sent; what fits is offered over the keyboard (`LoginBar`), and a new one is offered for
/// saving once the page has moved on.
@MainActor
enum PagePasswords {
    private static let world = WebEngine.scriptWorld
    private static let handler = Handler()
    private static let script = WKUserScript(source: PasswordForms.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world)

    static func install(into controller: WKUserContentController) {
        controller.addUserScript(script)
        controller.add(handler, contentWorld: world, name: PasswordForms.handlerName)
    }

    /// `login`, or a new password, into the field the suggestions are for.
    static func fill(_ suggestions: PasswordSuggestions, login: SavedLogin?, newPassword: String? = nil, in tab: WebTab) async {
        guard let webView = tab.loadedWebView else { return }
        if login != nil, AppSettings.shared.lockPasswords, await !OwnerCheck.pass("Fill in your password") { return }
        guard tab.loadedWebView === webView else { return }
        PasswordForms.fill(suggestions, login: login, newPassword: newPassword, in: webView, world: world)
        tab.passwordSuggestions = nil
    }

    private final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard AppSettings.shared.fillPasswords, let webView = message.webView as? PageWebView, let tab = webView.tab,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            // The frame's real origin, never what the page says.
            let origin = message.frameInfo.securityOrigin.webOrigin
            guard origin.hasPrefix("https://") || origin.hasPrefix("http://") else { return }
            switch type {
            case "focus":
                // Only for a field the user went to: a page can move the keyboard by itself.
                guard webView.lastTouch.timeIntervalSinceNow > -1.5,
                      let field = PasswordSuggestions.Field(rawValue: body["field"] as? String ?? ""),
                      let found = PasswordForms.matches(for: field, origin: origin) else {
                    tab.passwordSuggestions = nil
                    return
                }
                tab.passwordSuggestions = PasswordSuggestions(frame: message.frameInfo, origin: origin, field: field, rect: nil,
                                                              logins: found.exact, otherOriginLogins: found.related, strongPassword: found.strong)
            case "blur":
                // The next field may take over at once. A page scrolling under its keyboard keeps the list.
                guard let current = tab.passwordSuggestions else { return }
                Task {
                    try? await Task.sleep(for: .seconds(0.15))
                    guard tab.passwordSuggestions?.id == current.id, await !tab.keepsFocus(in: current.frame) else { return }
                    if tab.passwordSuggestions?.id == current.id { tab.passwordSuggestions = nil }
                }
            case "submit":
                guard let password = body["password"] as? String, !password.isEmpty else { return }
                tab.captured(CapturedLogin(origin: origin, username: (body["username"] as? String ?? "").trimmed, password: password))
            default: break
            }
        }
    }
}

/// A tab's web view: it knows its tab, and when it was last touched.
final class PageWebView: WKWebView {
    weak var tab: WebTab?
    private(set) var lastTouch = Date.distantPast

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let view = super.hitTest(point, with: event)
        if view != nil, event?.type == .touches { lastTouch = Date() }
        return view
    }

    #if DEBUG
    func touchedForTests() { lastTouch = Date() }
    #endif
}

extension WebTab {
    /// The field with the suggestions still has the keyboard (the script also says "blur" when the page scrolls).
    func keepsFocus(in frame: WKFrameInfo) async -> Bool {
        guard let view = loadedWebView else { return false }
        let result = try? await view.callAsyncJavaScript(
            "const e = document.activeElement; return document.hasFocus() && !!e && (/^(INPUT|SELECT|TEXTAREA)$/.test(e.tagName) || !!e.shadowRoot)",
            arguments: [:], in: frame, contentWorld: WebEngine.scriptWorld)
        return result as? Bool == true
    }

    /// The page sent a sign-in. It's offered for saving once the page has moved on, unless it's saved already, the
    /// user said never for the site, or the page still asks for a password (it was wrong).
    fileprivate func captured(_ login: CapturedLogin) {
        let store = PasswordStore.shared
        guard !store.isNever(login.origin), login != pendingLogin else { return }
        if let same = store.logins(for: login.origin).first(where: { $0.origin == login.origin && $0.username == login.username && $0.password == login.password }) {
            store.markUsed(same.id)
            return
        }
        pendingLogin = login
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            self?.offerPendingLogin()
        }
    }

    /// Also called when the next page has loaded.
    func offerPendingLogin() {
        guard let login = pendingLogin, let view = loadedWebView else { return }
        pendingLogin = nil
        PasswordForms.asksForPassword(view, world: WebEngine.scriptWorld) { [weak self] asks in
            if !asks { Task { await self?.askToSave(login) } }
        }
    }

    private func askToSave(_ login: CapturedLogin) async {
        // Only for the page on screen, like its other questions.
        guard let browser, browser.selectedID == id, !browser.showsTabs else { return }
        let store = PasswordStore.shared, host = URL(string: login.origin)?.displayHost ?? login.origin
        let existing = store.logins(for: login.origin)
            .first { $0.origin == login.origin && $0.username == login.username && !login.username.isEmpty }
        let result = await PromptPresenter.ask(Prompt(
            icon: favicons.icon(for: url), symbol: "key.fill",
            title: existing == nil ? "Save password for \(host)?" : "Update password for \(host)?",
            message: existing == nil ? "Tuff fills it in next time you sign in."
                : "Replace the password saved for \(login.username) with the one you just used.",
            note: login.origin.hasPrefix("http://") ? "This site doesn’t use a secure connection, so the password could be seen by others on the network." : nil,
            confirmTitle: existing == nil ? "Save" : "Update", cancelTitle: "Not Now",
            fields: existing == nil ? [.init(placeholder: "Username", text: login.username),
                                       .init(placeholder: "Password", text: login.password, secure: true)] : [],
            checkbox: existing == nil ? "Never for this site" : nil))
        if result.confirmed {
            let password = existing == nil ? result.fields.last ?? login.password : login.password
            guard !password.isEmpty else { return }
            store.save(origin: login.origin, username: existing == nil ? (result.fields.first ?? "").trimmed : login.username, password: password)
            browser.tell("key.fill", existing == nil ? "Password saved" : "Password updated")
        } else if result.checked {
            store.neverSave(login.origin)
        }
    }
}

/// What can be filled into the field that has the keyboard, in a row over it.
struct LoginBar: View {
    @Environment(Browser.self) private var browser
    let tab: WebTab
    let suggestions: PasswordSuggestions

    var body: some View {
        FillBar(close: { tab.passwordSuggestions = nil }) {
            ForEach(suggestions.visibleLogins) { login in
                FillChoice(symbol: suggestions.field == .oneTimeCode ? "number" : "key.fill", title: title(login), detail: detail(login)) {
                    Task { await PagePasswords.fill(suggestions, login: login, in: tab) }
                }
            }
            if !suggestions.otherOriginLogins.isEmpty, !suggestions.showOtherOrigins {
                FillChoice(symbol: "ellipsis", title: "Related Sites", detail: "\(suggestions.otherOriginLogins.count) saved") {
                    tab.passwordSuggestions?.showOtherOrigins = true
                }
            }
            if let strong = suggestions.strongPassword {
                FillChoice(symbol: "key.viewfinder", title: "Use Strong Password", detail: strong) {
                    Task { await PagePasswords.fill(suggestions, login: nil, newPassword: strong, in: tab) }
                }
            }
        }
        .id(suggestions.origin + suggestions.field.rawValue)
    }

    private func title(_ login: SavedLogin) -> String {
        if suggestions.field == .oneTimeCode, let code = login.totpSecret.flatMap({ TOTP.generate(from: $0) }) { return code.formatted }
        return login.username.isEmpty ? "No username" : login.username
    }

    private func detail(_ login: SavedLogin) -> String {
        if suggestions.field == .oneTimeCode { return login.username.isEmpty ? login.displayName : login.username }
        return login.origin == suggestions.origin ? "••••••••" : login.displayName
    }
}

/// The bar over the keyboard that what can be filled in is on.
struct FillBar<Choices: View>: View {
    var caption: String?
    var warns = false
    let close: () -> Void
    @ViewBuilder let choices: Choices

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let caption {
                Label(caption, systemImage: warns ? "exclamationmark.triangle.fill" : "lock.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(warns ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.top, 9)
            }
            HStack(spacing: 0) {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) { choices }.padding(.horizontal, 8)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                Button {
                    Haptics.tap()
                    close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 56)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScale())
                .accessibilityLabel("Hide Suggestions")
            }
            .frame(height: 60)
        }
        // Not Liquid Glass: over a white page in dark mode it's too pale for the white names on it.
        .background(.thickMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }
}

struct FillChoice: View {
    let symbol: String
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                .frame(maxWidth: 220, alignment: .leading)
                .fixedSize()
            }
            .padding(.horizontal, 13)
            .frame(height: 44)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScale())
        .accessibilityElement(children: .combine)
    }
}
