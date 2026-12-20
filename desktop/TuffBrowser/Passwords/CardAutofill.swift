import AppKit
import LocalAuthentication
import SwiftUI
import WebKit

/// The card field that has the keyboard, and the saved cards Tuff can fill into it.
struct CardSuggestions: Identifiable {
    let id = UUID()
    let frame: WKFrameInfo
    /// The frame's own origin (from WebKit, never from the page): the site that gets the card.
    let origin: String
    /// The page's origin, whose own frames may get the card too (a name field outside the
    /// payment provider's frame).
    let pageOrigin: String
    let field: String
    let rect: CGRect?
    let cards: [SavedCard]
    var highlighted: Int?
    var interactiveAt: Date = Date().addingTimeInterval(0.4)

    /// The card goes to another site than the page's own (a payment provider's frame).
    var crossSite: Bool {
        guard let a = URL(string: origin)?.host(percentEncoded: false), let b = URL(string: pageOrigin)?.host(percentEncoded: false) else { return true }
        return !PublicSuffix.sameSite(a, b)
    }
    var siteName: String { URL(string: origin)?.displayHost ?? origin }
    var pageName: String { URL(string: pageOrigin)?.displayHost ?? pageOrigin }
    var isInteractive: Bool { Date() >= interactiveAt }
}

/// Fills payment cards saved in Settings → Passwords into checkout forms.
///
/// - Shares `ContactAutofill`'s page script and message handler (one script, in
///   `WebEngine.scriptWorld`), which listens for nothing but focus until a card field has had the
///   keyboard.
/// - Only in a secure frame of a secure page: both `https`, read from WebKit's `securityOrigin` and
///   the web view's committed URL, never from what the page says. (Debug builds also allow
///   `http://localhost` and `127.0.0.1`, to test without certificates.)
/// - A card isn't tied to a site as a password is, so the user's click (or Return) on the
///   suggestion, after the 0.4 s clickjacking delay, is the only consent. The suggestion names the
///   site that gets the card, and says so plainly when it is a payment provider's frame rather than
///   the page's own site. Every fill asks for Touch ID or the Mac's password first (stricter than
///   passwords, which ask only to show or export one).
/// - Checkout fields often sit in a payment provider's cross-site frames, one per field. The fill
///   goes to the frame the user is in (the fields of their form) and to the page's other frames of
///   that same origin, where only fields that `autocomplete` names as card fields are filled. The
///   page around a provider's frame, which the suggestion didn't name as getting the card, gets the
///   name on it for its own name box and nothing more. No other origin gets anything.
/// - The security code is never saved, asked for or filled. Card numbers are never logged.
/// - Tuff never offers to save a card after a checkout: doing it would mean reading what was typed
///   into card fields, often split over frames of another site, and guessing whether the payment
///   went through. Cards are added in Settings.
/// - Incognito fills from the main profile's cards, as passwords do, and writes nothing (not even
///   when a card was last used). Web apps fill from Tuff's cards, read-only.
enum CardAutofill {
    /// Whether a frame may receive a card: https, or in Debug builds a loopback test server.
    static func isSecure(scheme: String, host: String) -> Bool {
        if scheme.lowercased() == "https" { return true }
        #if DEBUG
        if scheme.lowercased() == "http", ["localhost", "127.0.0.1"].contains(host.lowercased()) { return true }
        #endif
        return false
    }

    #if DEBUG
    /// Debug scripts can't answer the system's Touch ID sheet (`card noauth`).
    static var skipAuthenticationForTesting = false
    #endif

    static func handle(type: String, body: [String: Any], frame: WKFrameInfo, webView: TuffWebView, tab: Tab) {
        switch type {
        case "card":
            if tab.passwordSuggestions != nil { return }
            let sinceInput = ProcessInfo.processInfo.systemUptime - webView.lastUserInteractionAt
            guard webView.lastUserInteractionAt > 0, sinceInput <= 0.75 else { return }
            let security = frame.securityOrigin
            guard isSecure(scheme: security.protocol, host: security.host),
                  let pageURL = webView.url, let pageScheme = pageURL.scheme,
                  isSecure(scheme: pageScheme, host: pageURL.host(percentEncoded: false) ?? ""),
                  let pageOrigin = SitePermissions.origin(of: pageURL),
                  let profile = tab.passwordProfileID else {
                tab.cardSuggestions = nil
                return
            }
            let cards = AutofillStore.shared.cards(for: profile).filter { !$0.isExpired }
            let field = body["field"] as? String ?? ""
            guard !cards.isEmpty, field.hasPrefix("cc-") else {
                tab.cardSuggestions = nil
                return
            }
            let origin = SitePermissions.origin(of: security)
            var rect: CGRect?
            if frame.isMainFrame, let r = body["rect"] as? [Double], r.count == 4 {
                let zoom = webView.pageZoom * webView.magnification
                rect = CGRect(x: r[0] * zoom, y: r[1] * zoom, width: r[2] * zoom, height: r[3] * zoom)
            }
            let previous = tab.cardSuggestions
            let moved: Bool = {
                guard let prev = previous, prev.origin == origin, prev.field == field else { return true }
                guard let oldRect = prev.rect, let newRect = rect else { return prev.rect != rect }
                return abs(oldRect.origin.x - newRect.origin.x) > 2 || abs(oldRect.origin.y - newRect.origin.y) > 2
            }()
            tab.contactSuggestions = nil
            tab.cardSuggestions = CardSuggestions(
                frame: frame, origin: origin, pageOrigin: pageOrigin, field: field, rect: rect, cards: cards,
                interactiveAt: moved ? Date().addingTimeInterval(0.4) : (previous?.interactiveAt ?? Date().addingTimeInterval(0.4))
            )
        case "blur":
            guard let current = tab.cardSuggestions, !CardSuggestionList.pointerInside else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if tab.cardSuggestions?.id == current.id, !CardSuggestionList.pointerInside { tab.cardSuggestions = nil }
            }
        default:
            break
        }
    }

    /// Asks for Touch ID or the Mac's password (the system's own sheet). A Mac with no password
    /// set can't protect anything, so then it goes ahead, as Settings → Passwords does.
    static func authenticate(reason: String, then action: @escaping () -> Void) {
        #if DEBUG
        if skipAuthenticationForTesting { action(); return }
        #endif
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            action()
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            DispatchQueue.main.async { if success { action() } }
        }
    }

    /// Fills `card` once the user has proved it's them, if the page is still the one it was.
    static func fill(_ suggestions: CardSuggestions, card: SavedCard, in tab: Tab) {
        guard suggestions.isInteractive else { return }
        tab.cardSuggestions = nil
        let reason = "fill your card ending \(card.last4) on \(suggestions.siteName)"
        authenticate(reason: reason) {
            guard let webView = tab.webView, SitePermissions.origin(of: webView.url) == suggestions.pageOrigin else { return }
            let arguments: [String: Any] = ["origin": suggestions.origin, "card": AutofillValues.card(card)]
            let call = "return window.__tuffContacts ? window.__tuffContacts.fillCard(origin, card, focused) : 0"
            webView.callAsyncJavaScript(call, arguments: arguments.merging(["focused": true]) { $1 }, in: suggestions.frame,
                                        in: ContactAutofill.world) { _ in }
            // The provider's other frames (one per field), and the page's own.
            webView.allFrames { frames in
                for frame in frames ?? [] {
                    // The user's own form in the page was done above; not the page's other forms.
                    if frame.isMainFrame, suggestions.frame.isMainFrame { continue }
                    let security = frame.securityOrigin
                    guard isSecure(scheme: security.protocol, host: security.host) else { continue }
                    let origin = SitePermissions.origin(of: security)
                    guard origin == suggestions.origin || origin == suggestions.pageOrigin else { continue }
                    // The suggestion named one site. The page around a provider's frame is another: it
                    // gets the name on the card for its own name box, never the number or expiry.
                    let values = AutofillValues.card(card, nameOnly: origin != suggestions.origin)
                    let args: [String: Any] = ["origin": origin, "card": values, "focused": false]
                    webView.callAsyncJavaScript(call, arguments: args, in: frame, in: ContactAutofill.world) { _ in }
                }
            }
            if tab.browser?.isPrivate != true { AutofillStore.shared.markCardUsed(card.id) }
        }
    }
}

extension Tab {
    func pickCardSuggestion(_ index: Int) {
        guard let suggestions = cardSuggestions, suggestions.isInteractive, suggestions.cards.indices.contains(index) else { return }
        CardAutofill.fill(suggestions, card: suggestions.cards[index], in: self)
    }

    /// ↓ ↑ pick a card, Return fills it, Esc closes the list.
    func handleCardSuggestionKey(_ event: NSEvent) -> Bool {
        guard var suggestions = cardSuggestions else { return false }
        let count = suggestions.cards.count
        switch event.keyCode {
        case 125, 126:
            let step = event.keyCode == 125 ? 1 : -1
            suggestions.highlighted = ((suggestions.highlighted ?? (step > 0 ? -1 : count)) + step + count) % count
            cardSuggestions = suggestions
            return true
        case 36, 76:
            guard let index = suggestions.highlighted else { return false }
            pickCardSuggestion(index)
            return true
        case 53:
            cardSuggestions = nil
            return true
        case 48:
            cardSuggestions = nil
            return false
        default:
            return false
        }
    }
}

/// The saved cards under a card field, with the site that would get the card.
struct CardSuggestionList: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let suggestions: CardSuggestions
    @State private var hoveredRow: Int?
    @State private var hoveringManage = false

    static var pointerInside = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: suggestions.crossSite ? "exclamationmark.triangle.fill" : "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(suggestions.crossSite ? Color.orange : .primary.opacity(0.5))
                    .padding(.top, 1)
                Text(suggestions.crossSite
                     ? "Your card goes to \(suggestions.siteName), the payment form on \(suggestions.pageName)."
                     : "Your card goes to \(suggestions.siteName).")
                    .font(.system(size: 11))
                    .foregroundStyle(.primary.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)
            .padding(.bottom, 3)
            ForEach(Array(suggestions.cards.enumerated()), id: \.element.id) { index, card in
                row(index: index, title: card.label, detail: "Expires \(card.expiry)" + (card.name.isEmpty ? "" : " · \(card.name)")) {
                    tab.pickCardSuggestion(index)
                }
            }
            Divider().padding(.vertical, 2)
            Button {
                tab.cardSuggestions = nil
                AppDelegate.shared?.showSettings(tab: .passwords)
            } label: {
                Text("Manage Cards…")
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
        .frame(width: 300)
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
            hoveringManage = false
        }
        .onDisappear {
            Self.pointerInside = false
            hoveredRow = nil
            hoveringManage = false
        }
    }

    private func row(index: Int, title: String, detail: String, action: @escaping () -> Void) -> some View {
        let highlighted = suggestions.highlighted == index
        let hovered = hoveredRow == index
        return Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: "creditcard.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(highlighted ? .white : accent)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(highlighted ? .white.opacity(0.22) : accent.opacity(hovered ? 0.24 : 0.16))
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(detail).font(.system(size: 11))
                        .foregroundStyle(highlighted ? .white.opacity(0.75) : .primary.opacity(hovered ? 0.65 : 0.5))
                        .lineLimit(1)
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
