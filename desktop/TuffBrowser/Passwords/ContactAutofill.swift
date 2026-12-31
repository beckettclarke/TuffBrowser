import AppKit
import Contacts
import SwiftUI
import WebKit

/// Active contact autofill popup state for a tab.
struct ContactSuggestions: Identifiable {
    let id = UUID()
    let frame: WKFrameInfo
    let origin: String
    /// The focused field's kind (`ContactField`).
    let field: String
    let rect: CGRect?
    /// The addresses to choose from: the Me card's first, then those saved in Tuff.
    let sources: [SavedAddress]
    var highlighted: Int?
    /// Earliest time clicks or Return are accepted (clickjacking guard after appear or move).
    var interactiveAt: Date = Date().addingTimeInterval(0.4)

    /// With a single address, the field's own value can be filled alone.
    var fieldValue: String? {
        guard sources.count == 1 else { return nil }
        return AutofillValues.contact(sources[0])[field]?.first
    }
    var count: Int { sources.count + (fieldValue == nil ? 0 : 1) }
    var isInteractive: Bool { Date() >= interactiveAt }
}

/// Fills name, email, phone, company and address fields from the addresses saved in Settings →
/// Passwords and, if the user allows it, their macOS Contacts Me card (one entry per address on it).
///
/// Shares `WebEngine.scriptWorld` with `PasswordAutofill` (no extra JS global per frame), adds no
/// listener beyond focus until a contact field has had the keyboard, fills only after the user's
/// own click or key (with the 0.4 s clickjacking delay), and fills only the fields of the form
/// the user is in that they can see: never hidden, see-through, clipped or off-page ones, which
/// is how pages harvest details nobody noticed being filled. It never asks for Contacts access
/// until the user turns on the Me card in Settings.
final class ContactAutofill {
    static let shared = ContactAutofill()

    static let world = WebEngine.scriptWorld
    static let handlerName = AutofillForms.handlerName
    private static let handler = MessageHandler()
    private static let installedScript = ExtensionContentScripts.makeScript(
        source: AutofillForms.script, time: .atDocumentEnd, mainFrameOnly: false,
        include: WebEngine.webURLPatterns, exclude: [], world: world
    )

    /// Test hook: stands in for the Me card when running unit tests without Contacts access.
    var testMeCards: [SavedAddress]?

    private let store = CNContactStore()
    private var cached: [SavedAddress]?

    private init() {
        NotificationCenter.default.addObserver(
            forName: .CNContactStoreDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.invalidateCache()
        }
    }

    static var enabled: Bool { AppSettings.shared.privacy.contactAutofill }

    static func install(into controller: WKUserContentController) {
        controller.addUserScript(installedScript)
        controller.add(handler, contentWorld: world, name: handlerName)
    }

    func invalidateCache() {
        cached = nil
    }

    var authorizationStatus: CNAuthorizationStatus {
        CNContactStore.authorizationStatus(for: .contacts)
    }

    /// Requests Contacts access explicitly (called when the user turns on the Me card in Settings).
    func requestAccess(completion: @escaping (Bool) -> Void) {
        let status = authorizationStatus
        if status == .authorized {
            invalidateCache()
            completion(true)
            return
        }
        guard status == .notDetermined else {
            completion(false)
            return
        }
        store.requestAccess(for: .contacts) { [weak self] granted, _ in
            DispatchQueue.main.async {
                self?.invalidateCache()
                completion(granted)
            }
        }
    }

    /// The Me card, one entry per postal address on it (each with the email and phone of the
    /// same label, else the first), if the user turned it on and Contacts access is granted.
    /// Never triggers a permission dialog on its own.
    func meCards() -> [SavedAddress] {
        if let testMeCards { return testMeCards }
        guard AppSettings.shared.privacy.contactsMeCard, authorizationStatus == .authorized else { return [] }
        if let cached { return cached }
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactOrganizationNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactPostalAddressesKey as CNKeyDescriptor,
        ]
        guard let me = try? store.unifiedMeContactWithKeys(toFetch: keys) else {
            cached = []
            return []
        }
        let name = [me.givenName.trimmed, me.familyName.trimmed].filter { !$0.isEmpty }.joined(separator: " ")
        func pick<T>(_ values: [CNLabeledValue<T>], label: String?) -> T? {
            (values.first { $0.label == label } ?? values.first)?.value
        }
        let postal = me.postalAddresses.prefix(4)
        let entries: [(label: String?, address: CNPostalAddress?)] = postal.isEmpty
            ? [(nil, nil)] : postal.map { ($0.label, $0.value) }
        var result: [SavedAddress] = []
        for entry in entries {
            let lines = (entry.address?.street ?? "").components(separatedBy: .newlines).map(\.trimmed).filter { !$0.isEmpty }
            var address = SavedAddress(
                profile: UUID(uuidString: "00000000-0000-0000-0000-000000000000")!,
                name: name,
                organization: me.organizationName.trimmed,
                line1: lines.first ?? "",
                line2: lines.dropFirst().joined(separator: ", "),
                city: entry.address?.city.trimmed ?? "",
                state: entry.address?.state.trimmed ?? "",
                postalCode: entry.address?.postalCode.trimmed ?? "",
                country: (entry.address?.country.trimmed).flatMap { $0.isEmpty ? nil : $0 } ?? entry.address?.isoCountryCode.uppercased() ?? "",
                phone: pick(me.phoneNumbers, label: entry.label)?.stringValue.trimmed ?? "",
                email: (pick(me.emailAddresses, label: entry.label) as String?)?.trimmed ?? ""
            )
            address.contactsLabel = entries.count > 1 ? entry.label.map { CNLabeledValue<NSString>.localizedString(forLabel: $0) } ?? "" : ""
            if !address.isEmpty { result.append(address) }
        }
        cached = result
        return result
    }

    /// What to offer in a profile: the Me card's entries, then the saved addresses.
    func sources(profile: UUID?) -> [SavedAddress] {
        let saved = profile.map { AutofillStore.shared.addresses(for: $0) } ?? []
        return Array((meCards() + saved).prefix(8))
    }

    /// Fills either every recognised field of the form the user is in from `sources[index]`, or
    /// (`allFields = false`) only the focused one.
    static func fill(_ suggestions: ContactSuggestions, source index: Int, allFields: Bool, in tab: Tab) {
        guard let webView = tab.webView, suggestions.sources.indices.contains(index) else { return }
        let source = suggestions.sources[index]
        var values = AutofillValues.contact(source)
        if !allFields {
            guard let single = values[suggestions.field] else { tab.contactSuggestions = nil; return }
            values = [suggestions.field: single]
        }
        let arguments: [String: Any] = [
            "origin": suggestions.origin,
            "values": values,
            "allFields": allFields,
        ]
        webView.callAsyncJavaScript(
            "return window.__tuffContacts ? window.__tuffContacts.fill(origin, values, allFields) : 0",
            arguments: arguments, in: suggestions.frame, in: world
        ) { _ in }
        // Incognito leaves nothing behind, not even when an address was last used.
        if source.contactsLabel == nil, tab.browser?.isPrivate != true { AutofillStore.shared.markAddressUsed(source.id) }
        tab.contactSuggestions = nil
    }

    // MARK: Messages

    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let webView = message.webView as? TuffWebView, let tab = webView.tab,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            // Card fields share this script and handler (`CardAutofill`).
            if type == "card" || (type == "blur" && tab.cardSuggestions != nil) {
                CardAutofill.handle(type: type, body: body, frame: message.frameInfo, webView: webView, tab: tab)
                return
            }
            guard ContactAutofill.enabled else { return }
            let securityOrigin = message.frameInfo.securityOrigin
            let scheme = securityOrigin.protocol.lowercased()
            guard scheme == "https" || scheme == "http" else { return }
            let origin = SitePermissions.origin(of: securityOrigin)

            switch type {
            case "focus":
                // Password suggestions take precedence on sign-in forms.
                if tab.passwordSuggestions != nil { return }
                let sinceInput = ProcessInfo.processInfo.systemUptime - webView.lastUserInteractionAt
                guard webView.lastUserInteractionAt > 0, sinceInput <= 0.75 else { return }
                let field = body["field"] as? String ?? ""
                let sources = ContactAutofill.shared.sources(profile: tab.passwordProfileID)
                    .filter { AutofillValues.contact($0)[field] != nil }
                guard ContactField.labels[field] != nil, !sources.isEmpty else {
                    tab.contactSuggestions = nil
                    return
                }
                var rect: CGRect?
                if message.frameInfo.isMainFrame, let r = body["rect"] as? [Double], r.count == 4 {
                    let zoom = webView.pageZoom * webView.magnification
                    rect = CGRect(x: r[0] * zoom, y: r[1] * zoom, width: r[2] * zoom, height: r[3] * zoom)
                }
                let previous = tab.contactSuggestions
                let moved: Bool = {
                    guard let prev = previous, prev.origin == origin, prev.field == field else { return true }
                    guard let oldRect = prev.rect, let newRect = rect else { return prev.rect != rect }
                    return abs(oldRect.origin.x - newRect.origin.x) > 2 || abs(oldRect.origin.y - newRect.origin.y) > 2
                }()
                let interactiveAt = moved ? Date().addingTimeInterval(0.4) : (previous?.interactiveAt ?? Date().addingTimeInterval(0.4))
                tab.contactSuggestions = ContactSuggestions(
                    frame: message.frameInfo,
                    origin: origin,
                    field: field,
                    rect: rect,
                    sources: sources,
                    interactiveAt: interactiveAt
                )
            case "blur":
                guard let current = tab.contactSuggestions, !ContactSuggestionList.pointerInside else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    if tab.contactSuggestions?.id == current.id, !ContactSuggestionList.pointerInside {
                        tab.contactSuggestions = nil
                    }
                }
            default:
                break
            }
        }
    }
}

extension Tab {
    /// Fills from the suggestion row `index` (an address, or the last row: only the focused field).
    func pickContactSuggestion(_ index: Int) {
        guard let suggestions = contactSuggestions, suggestions.isInteractive else { return }
        if index < suggestions.sources.count {
            ContactAutofill.fill(suggestions, source: index, allFields: true, in: self)
        } else if suggestions.fieldValue != nil {
            ContactAutofill.fill(suggestions, source: 0, allFields: false, in: self)
        }
    }

    /// Keyboard navigation for the contact suggestion list (↓ ↑ Return Esc).
    func handleContactSuggestionKey(_ event: NSEvent) -> Bool {
        guard var suggestions = contactSuggestions else { return false }
        let count = suggestions.count
        switch event.keyCode {
        case 125: // ↓
            suggestions.highlighted = suggestions.highlighted.map { ($0 + 1) % count } ?? 0
            contactSuggestions = suggestions
            return true
        case 126: // ↑
            suggestions.highlighted = suggestions.highlighted.map { ($0 - 1 + count) % count } ?? (count - 1)
            contactSuggestions = suggestions
            return true
        case 36, 76: // Return / Enter
            guard let index = suggestions.highlighted else { return false }
            pickContactSuggestion(index)
            return true
        case 53: // Esc
            contactSuggestions = nil
            return true
        default:
            contactSuggestions = nil
            return false
        }
    }
}

/// Floating suggestion card shown under a contact form field.
struct ContactSuggestionList: View {
    @Environment(BrowserState.self) private var state
    @Environment(\.accent) private var accent
    let tab: Tab
    let suggestions: ContactSuggestions
    @State private var hoveredRow: Int?
    @State private var hoveringManage = false

    static var pointerInside = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(suggestions.sources.enumerated()), id: \.element.id) { index, source in
                let label = source.contactsLabel.map { $0.isEmpty ? "Me card" : "Me card · \($0)" }
                row(index: index, symbol: source.contactsLabel == nil ? "house.fill" : "person.crop.circle.fill",
                    title: source.title, detail: [label, source.shortSummary].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")) {
                    tab.pickContactSuggestion(index)
                }
            }
            if let fieldValue = suggestions.fieldValue {
                row(index: suggestions.sources.count, symbol: ContactField.symbol(for: suggestions.field),
                    title: "Fill \(ContactField.labels[suggestions.field] ?? "This Field") only", detail: fieldValue) {
                    tab.pickContactSuggestion(suggestions.sources.count)
                }
            }
            Divider().padding(.vertical, 2)
            Button {
                tab.contactSuggestions = nil
                AppDelegate.shared?.showSettings(tab: .passwords)
            } label: {
                Text("Manage Addresses…")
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
            hoveringManage = false
        }
        .onDisappear {
            Self.pointerInside = false
            hoveredRow = nil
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
                    if !detail.isEmpty {
                        Text(detail).font(.system(size: 11))
                            .foregroundStyle(highlighted ? .white.opacity(0.75) : .primary.opacity(hovered ? 0.65 : 0.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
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
