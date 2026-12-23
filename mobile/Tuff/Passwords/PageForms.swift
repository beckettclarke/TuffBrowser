import SwiftUI
import UIKit
import WebKit

/// The address or card field that has the keyboard, and what can go in it.
struct FormSuggestions: Identifiable {
    enum Choices {
        case addresses([SavedAddress])
        case cards([SavedCard])
    }

    let id = UUID()
    let frame: WKFrameInfo
    /// The frame's own origin (from WebKit, never from the page), and the page's.
    let origin: String
    let pageOrigin: String
    let field: String
    let choices: Choices

    var isForCards: Bool { if case .cards = choices { true } else { false } }
    var siteName: String { URL(string: origin)?.displayHost ?? origin }
    var pageName: String { URL(string: pageOrigin)?.displayHost ?? pageOrigin }
    /// The card goes to another site than the page's own (a payment provider's frame).
    var crossSite: Bool {
        guard let a = URL(string: origin)?.host(percentEncoded: false), let b = URL(string: pageOrigin)?.host(percentEncoded: false) else { return true }
        return !PublicSuffix.sameSite(a, b)
    }
}

/// Filling saved addresses and cards into pages. The script is the Mac app's (`AutofillForms`), and so are the rules:
/// - nothing is filled but by a tap on it, and only in fields that can be seen;
/// - cards only over https, both the page and the frame, with Face ID every time, and never the security code;
/// - a card goes to the one site the bar names. A payment provider's other frames get it too, and the page around them
///   only the name on it;
/// - a private tab fills, but isn't remembered as having done so.
@MainActor
enum PageForms {
    private static let world = WebEngine.scriptWorld
    private static let handler = Handler()
    private static let script = WKUserScript(source: AutofillForms.script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world)

    static func install(into controller: WKUserContentController) {
        controller.addUserScript(script)
        controller.add(handler, contentWorld: world, name: AutofillForms.handlerName)
    }

    /// Addresses and cards are the user's in every profile here, kept under the first one's name.
    static var profile: UUID { AppSettings.shared.profileID }

    static func fill(_ suggestions: FormSuggestions, address: SavedAddress, in tab: WebTab) async {
        tab.formSuggestions = nil
        guard let view = tab.loadedWebView else { return }
        _ = try? await view.callAsyncJavaScript(
            "return window.__tuffContacts ? window.__tuffContacts.fill(origin, values, true) : 0",
            arguments: ["origin": suggestions.origin, "values": AutofillValues.contact(address)], in: suggestions.frame, contentWorld: world)
        if !tab.isPrivate { AutofillStore.shared.markAddressUsed(address.id) }
    }

    static func fill(_ suggestions: FormSuggestions, card: SavedCard, in tab: WebTab) async {
        guard let view = tab.loadedWebView, await OwnerCheck.pass("Fill in your card ending \(card.last4) on \(suggestions.siteName)", always: true)
        else { return }
        tab.formSuggestions = nil
        // It may have moved on meanwhile.
        guard tab.loadedWebView === view, view.url?.webOrigin == suggestions.pageOrigin else { return }
        let call = "return window.__tuffContacts ? window.__tuffContacts.fillCard(origin, card, focused) : 0"
        _ = try? await view.callAsyncJavaScript(call, arguments: ["origin": suggestions.origin, "card": AutofillValues.card(card), "focused": true],
                                                in: suggestions.frame, contentWorld: world)
        // The provider's other frames (one per field, often), and the page's own.
        for frame in tab.frames + (suggestions.frame.isMainFrame ? [] : [nil]) {
            // What it holds now, before it's sent anything: it may have gone elsewhere since it was noted.
            guard let origin = try? await view.callAsyncJavaScript("return location.origin", arguments: [:], in: frame, contentWorld: world) as? String,
                  origin.hasPrefix("https://"), origin == suggestions.origin || origin == suggestions.pageOrigin else { continue }
            let values = AutofillValues.card(card, nameOnly: origin != suggestions.origin)
            _ = try? await view.callAsyncJavaScript(call, arguments: ["origin": origin, "card": values, "focused": false], in: frame, contentWorld: world)
        }
        if !tab.isPrivate { AutofillStore.shared.markCardUsed(card.id) }
    }

    private final class Handler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard AppSettings.shared.fillForms, let view = message.webView as? PageWebView, let tab = view.tab,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            let frame = message.frameInfo, security = frame.securityOrigin
            switch type {
            case "focus", "card":
                // Only for a field the user went to; and a sign-in's own suggestions come first.
                guard view.lastTouch.timeIntervalSinceNow > -1.5, tab.passwordSuggestions == nil, let page = view.url,
                      let choices = choices(for: body["field"] as? String ?? "", card: type == "card", frame: security, page: page) else {
                    tab.formSuggestions = nil
                    return
                }
                tab.formSuggestions = FormSuggestions(frame: frame, origin: security.webOrigin, pageOrigin: page.webOrigin ?? "",
                                                      field: body["field"] as? String ?? "", choices: choices)
            case "blur":
                // The next field may take over at once. A page scrolling under its keyboard keeps the list.
                guard let current = tab.formSuggestions else { return }
                Task {
                    try? await Task.sleep(for: .seconds(0.15))
                    guard tab.formSuggestions?.id == current.id, await !tab.keepsFocus(in: current.frame) else { return }
                    if tab.formSuggestions?.id == current.id { tab.formSuggestions = nil }
                }
            default: break
            }
        }

        private func choices(for field: String, card: Bool, frame: WKSecurityOrigin, page: URL) -> FormSuggestions.Choices? {
            if card {
                guard field.hasPrefix("cc-"), AutofillForms.isSecure(scheme: frame.protocol, host: frame.host),
                      AutofillForms.isSecure(scheme: page.scheme ?? "", host: page.host(percentEncoded: false) ?? "") else { return nil }
                let cards = AutofillStore.shared.cards(for: PageForms.profile).filter { !$0.isExpired }
                return cards.isEmpty ? nil : .cards(cards)
            }
            guard ["http", "https"].contains(frame.protocol.lowercased()) else { return nil }
            let addresses = AutofillStore.shared.addresses(for: PageForms.profile).filter { AutofillValues.contact($0)[field] != nil }
            return addresses.isEmpty ? nil : .addresses(addresses)
        }
    }
}

/// The saved addresses or cards, in a row over the keyboard. For a card it says which site gets it.
struct FormBar: View {
    let tab: WebTab
    let suggestions: FormSuggestions

    var body: some View {
        FillBar(caption: caption, warns: suggestions.crossSite, close: { tab.formSuggestions = nil }) {
            switch suggestions.choices {
            case .addresses(let addresses):
                ForEach(addresses) { address in
                    FillChoice(symbol: ContactField.symbol(for: suggestions.field), title: AutofillValues.contact(address)[suggestions.field]?.first ?? address.title,
                               detail: detail(address)) {
                        Task { await PageForms.fill(suggestions, address: address, in: tab) }
                    }
                }
            case .cards(let cards):
                ForEach(cards) { card in
                    FillChoice(symbol: "creditcard.fill", title: card.label, detail: "Expires \(card.expiry)") {
                        Task { await PageForms.fill(suggestions, card: card, in: tab) }
                    }
                }
            }
        }
        .id(suggestions.origin + (suggestions.isForCards ? "card" : "address"))
    }

    private var caption: String? {
        guard suggestions.isForCards else { return nil }
        return suggestions.crossSite ? "Your card goes to \(suggestions.siteName), the payment form on \(suggestions.pageName)." : "Your card goes to \(suggestions.siteName)."
    }

    /// Which address it's from.
    private func detail(_ address: SavedAddress) -> String {
        let value = AutofillValues.contact(address)[suggestions.field]?.first
        return [address.name, address.line1, address.email].first { !$0.isEmpty && $0 != value } ?? address.title
    }
}
