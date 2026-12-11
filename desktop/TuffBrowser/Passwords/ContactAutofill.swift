import AppKit
import Contacts
import SwiftUI
import WebKit

/// Normalized contact details from the macOS Contacts Me card (or a test profile), used by
/// `ContactAutofill` to populate web forms.
struct ContactProfile: Equatable {
    var fullName: String = ""
    var givenName: String = ""
    var familyName: String = ""
    var email: String = ""
    var phone: String = ""
    var street: String = ""
    var city: String = ""
    var state: String = ""
    var postalCode: String = ""
    var country: String = ""

    var isEmpty: Bool {
        fullName.isEmpty && givenName.isEmpty && familyName.isEmpty
            && email.isEmpty && phone.isEmpty && street.isEmpty
            && city.isEmpty && state.isEmpty && postalCode.isEmpty && country.isEmpty
    }

    var summary: String {
        let parts = [email, phone, [city, state].filter { !$0.isEmpty }.joined(separator: ", ")]
            .filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    func value(for kind: ContactFieldKind) -> String? {
        let raw: String
        switch kind {
        case .name: raw = fullName.isEmpty ? [givenName, familyName].filter { !$0.isEmpty }.joined(separator: " ") : fullName
        case .givenName: raw = givenName
        case .familyName: raw = familyName
        case .email: raw = email
        case .tel: raw = phone
        case .streetAddress: raw = street
        case .city: raw = city
        case .state: raw = state
        case .postalCode: raw = postalCode
        case .country: raw = country
        }
        return raw.isEmpty ? nil : raw
    }

    /// Map sent to the isolated-world page script when filling the whole form.
    var fieldMap: [String: String] {
        var out: [String: String] = [:]
        for kind in ContactFieldKind.allCases {
            if let v = value(for: kind) { out[kind.rawValue] = v }
        }
        return out
    }
}

enum ContactFieldKind: String, CaseIterable {
    case name
    case givenName = "given-name"
    case familyName = "family-name"
    case email
    case tel
    case streetAddress = "street-address"
    case city = "address-level2"
    case state = "address-level1"
    case postalCode = "postal-code"
    case country

    var label: String {
        switch self {
        case .name: "Full Name"
        case .givenName: "First Name"
        case .familyName: "Last Name"
        case .email: "Email"
        case .tel: "Phone"
        case .streetAddress: "Street Address"
        case .city: "City"
        case .state: "State"
        case .postalCode: "Postal Code"
        case .country: "Country"
        }
    }

    var symbol: String {
        switch self {
        case .name, .givenName, .familyName: "person.fill"
        case .email: "envelope.fill"
        case .tel: "phone.fill"
        case .streetAddress, .city, .state, .postalCode, .country: "mappin.and.ellipse"
        }
    }
}

/// Active contact autofill popup state for a tab.
struct ContactSuggestions: Identifiable {
    let id = UUID()
    let frame: WKFrameInfo
    let origin: String
    let field: ContactFieldKind
    let rect: CGRect?
    let profile: ContactProfile
    var highlighted: Int?
    /// Earliest time clicks or Return are accepted (clickjacking guard after appear or move).
    var interactiveAt: Date = Date().addingTimeInterval(0.4)

    var fieldValue: String? { profile.value(for: field) }
    var count: Int { fieldValue == nil ? 1 : 2 }
    var isInteractive: Bool { Date() >= interactiveAt }
}

/// Fills name, email, phone, and address fields from the user's macOS Contacts Me card.
///
/// Shares `WebEngine.scriptWorld` with `PasswordAutofill` (no extra JS global per frame), arms
/// listeners lazily only on pages with contact fields, enforces real user interaction + clickjacking
/// delay, and never prompts for Contacts access until the user turns the feature on in Settings.
final class ContactAutofill {
    static let shared = ContactAutofill()

    static let world = WebEngine.scriptWorld
    static let handlerName = "tuffContacts"
    private static let handler = MessageHandler()
    private static let installedScript = WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world)

    /// Test hook: overrides the Me card when running unit tests without Contacts access.
    var testProfile: ContactProfile?

    private let store = CNContactStore()
    private var cachedProfile: ContactProfile?
    private var cacheLoaded = false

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
        cachedProfile = nil
        cacheLoaded = false
    }

    var authorizationStatus: CNAuthorizationStatus {
        CNContactStore.authorizationStatus(for: .contacts)
    }

    /// Requests Contacts access explicitly (called when the user enables Contact Autofill in Settings).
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

    /// Loads the macOS Contacts Me card if already authorized. Never triggers a permission dialog on its own.
    func meCard() -> ContactProfile? {
        if let testProfile { return testProfile.isEmpty ? nil : testProfile }
        guard authorizationStatus == .authorized else { return nil }
        if cacheLoaded { return cachedProfile }
        cacheLoaded = true
        let keys: [CNKeyDescriptor] = [
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
            CNContactEmailAddressesKey as CNKeyDescriptor,
            CNContactPhoneNumbersKey as CNKeyDescriptor,
            CNContactPostalAddressesKey as CNKeyDescriptor,
        ]
        guard let me = try? store.unifiedMeContactWithKeys(toFetch: keys) else {
            cachedProfile = nil
            return nil
        }
        let given = me.givenName.trimmed
        let family = me.familyName.trimmed
        let full = [given, family].filter { !$0.isEmpty }.joined(separator: " ")
        let email = (me.emailAddresses.first?.value as String?)?.trimmed ?? ""
        let phone = me.phoneNumbers.first?.value.stringValue.trimmed ?? ""
        let address = me.postalAddresses.first?.value
        let profile = ContactProfile(
            fullName: full,
            givenName: given,
            familyName: family,
            email: email,
            phone: phone,
            street: address?.street.trimmed ?? "",
            city: address?.city.trimmed ?? "",
            state: address?.state.trimmed ?? "",
            postalCode: address?.postalCode.trimmed ?? "",
            country: address?.country.trimmed ?? ""
        )
        cachedProfile = profile.isEmpty ? nil : profile
        return cachedProfile
    }

    /// Fills either all matching contact fields in the active form (`allFields = true`) or only
    /// the focused input (`allFields = false`).
    static func fill(_ suggestions: ContactSuggestions, allFields: Bool, in tab: Tab) {
        guard let webView = tab.webView else { return }
        let values: [String: String]
        if allFields {
            values = suggestions.profile.fieldMap
        } else if let single = suggestions.fieldValue {
            values = [suggestions.field.rawValue: single]
        } else {
            tab.contactSuggestions = nil
            return
        }
        let arguments: [String: Any] = [
            "origin": suggestions.origin,
            "values": values,
            "allFields": allFields,
        ]
        webView.callAsyncJavaScript(
            "return window.__tuffContacts ? window.__tuffContacts.fill(origin, values, allFields) : false",
            arguments: arguments, in: suggestions.frame, in: world
        ) { _ in }
        tab.contactSuggestions = nil
    }

    // MARK: Messages

    private final class MessageHandler: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard ContactAutofill.enabled,
                  let webView = message.webView as? TuffWebView, let tab = webView.tab,
                  let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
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
                guard let field = ContactFieldKind(rawValue: body["field"] as? String ?? ""),
                      let profile = ContactAutofill.shared.meCard(),
                      profile.value(for: field) != nil else {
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
                    profile: profile,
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

    // MARK: Script (runs in WebEngine.scriptWorld; zero overhead unless a contact input is focused)

    private static let script = #"""
    (function () {
      if (window.__tuffContacts) return;
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffContacts;
      if (!bridge) return;
      var post = function (m) { try { bridge.postMessage(m); } catch (e) {} };
      var textTypes = ['text', 'email', 'tel', ''];

      function isInput(el) { return el instanceof HTMLInputElement && textTypes.indexOf((el.type || '').toLowerCase()) >= 0; }
      function visible(el) {
        if (!el || el.disabled || el.readOnly) return false;
        var r = el.getBoundingClientRect();
        if (r.width < 20 || r.height < 12) return false;
        if (r.bottom <= 0 || r.right <= 0 || r.top >= window.innerHeight || r.left >= window.innerWidth) return false;
        var s = getComputedStyle(el);
        return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) >= 0.5;
      }
      function scopeOf(el) { return (el && (el.form || el.closest('form'))) || document; }
      function hasPasswordInScope(el) {
        var scope = scopeOf(el);
        var pws = scope.querySelectorAll('input[type="password"]');
        for (var i = 0; i < pws.length; i++) {
          var r = pws[i].getBoundingClientRect();
          if (r.width >= 2 && r.height >= 2) return true;
        }
        return false;
      }

      function contactKind(el) {
        if (!isInput(el)) return null;
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('one-time-code') >= 0 || ac.indexOf('current-password') >= 0 || ac.indexOf('new-password') >= 0 || ac.indexOf('cc-') >= 0) return null;
        if (ac.indexOf('given-name') >= 0) return 'given-name';
        if (ac.indexOf('family-name') >= 0) return 'family-name';
        if (ac === 'name' || /\bname\b/.test(ac) && ac.indexOf('username') < 0) return 'name';
        if (ac.indexOf('email') >= 0) return hasPasswordInScope(el) ? null : 'email';
        if (ac.indexOf('tel') >= 0) return 'tel';
        if (ac.indexOf('street-address') >= 0 || ac.indexOf('address-line1') >= 0) return 'street-address';
        if (ac.indexOf('address-level2') >= 0) return 'address-level2';
        if (ac.indexOf('address-level1') >= 0) return 'address-level1';
        if (ac.indexOf('postal-code') >= 0) return 'postal-code';
        if (ac.indexOf('country') >= 0) return 'country';

        var hint = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
        if (/card|cvv|cvc|expir|search|query|promo|coupon|otp|totp|captcha/.test(hint)) return null;
        if (el.type === 'email' || /\be-?mail\b/.test(hint)) return hasPasswordInScope(el) ? null : 'email';
        if (el.type === 'tel' || /\b(phone|telephone|mobile|cell)\b/.test(hint)) return 'tel';
        if (/\b(first[-_ ]?name|given[-_ ]?name|fname)\b/.test(hint)) return 'given-name';
        if (/\b(last[-_ ]?name|family[-_ ]?name|surname|lname)\b/.test(hint)) return 'family-name';
        if (/\b(full[-_ ]?name|your[-_ ]?name)\b/.test(hint)) return 'name';
        if (/\b(street|address[-_ ]?1|street[-_ ]?address)\b/.test(hint)) return 'street-address';
        if (/\b(city|town|locality)\b/.test(hint)) return 'address-level2';
        if (/\b(state|province|region)\b/.test(hint)) return 'address-level1';
        if (/\b(zip|postal|postcode)\b/.test(hint)) return 'postal-code';
        if (/\bcountry\b/.test(hint)) return 'country';
        return null;
      }

      var focused = null;
      var armed = false;
      function arm() {
        if (armed) return;
        armed = true;
        window.addEventListener('scroll', onScroll, true);
      }

      function reportFocus(el) {
        if (!visible(el)) return;
        var kind = contactKind(el);
        if (!kind) return;
        arm();
        focused = el;
        var r = el.getBoundingClientRect();
        post({ type: 'focus', field: kind, rect: [r.left, r.top, r.width, r.height] });
      }

      function onScroll() {
        if (focused) post({ type: 'blur' });
      }

      document.addEventListener('focusin', function (e) { reportFocus(e.target); }, true);
      document.addEventListener('focusout', function (e) {
        if (e.target === focused) { focused = null; post({ type: 'blur' }); }
      }, true);

      function setVal(el, val) {
        var setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
        if (setter && setter.set) setter.set.call(el, val); else el.value = val;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }

      window.__tuffContacts = {
        fill: function (origin, values, allFields) {
          if (location.origin !== origin || !values) return false;
          var target = focused || (document.activeElement && isInput(document.activeElement) ? document.activeElement : null);
          if (!target) return false;
          if (!allFields) {
            var k = contactKind(target);
            if (!k || !values[k]) return false;
            setVal(target, values[k]);
            return true;
          }
          var scope = scopeOf(target);
          var list = scope.querySelectorAll('input');
          var filled = false;
          for (var i = 0; i < list.length; i++) {
            var el = list[i];
            if (!visible(el)) continue;
            var kind = contactKind(el);
            if (kind && values[kind]) {
              setVal(el, values[kind]);
              filled = true;
            }
          }
          return filled;
        }
      };
    })();
    """#
}

extension Tab {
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
            guard suggestions.isInteractive else { return true }
            ContactAutofill.fill(suggestions, allFields: index == 0, in: self)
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

    static var pointerInside = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            let nameTitle = suggestions.profile.fullName.isEmpty ? "My Contact Info" : suggestions.profile.fullName
            let detail = suggestions.profile.summary.isEmpty ? "Fill contact form" : suggestions.profile.summary
            row(index: 0, symbol: "person.crop.circle.fill", title: nameTitle, detail: detail) {
                guard suggestions.isInteractive else { return }
                ContactAutofill.fill(suggestions, allFields: true, in: tab)
            }
            if let fieldValue = suggestions.fieldValue {
                row(index: 1, symbol: suggestions.field.symbol, title: "Fill \(suggestions.field.label) only", detail: fieldValue) {
                    guard suggestions.isInteractive else { return }
                    ContactAutofill.fill(suggestions, allFields: false, in: tab)
                }
            }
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
        .onDisappear { Self.pointerInside = false }
    }

    private func row(index: Int, symbol: String, title: String, detail: String, action: @escaping () -> Void) -> some View {
        let highlighted = suggestions.highlighted == index
        return Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(highlighted ? .white : accent)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(highlighted ? .white.opacity(0.22) : accent.opacity(0.16)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(detail).font(.system(size: 11))
                        .foregroundStyle(highlighted ? .white.opacity(0.75) : .primary.opacity(0.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if highlighted { KeyHint("↩") }
            }
            .foregroundStyle(highlighted ? .white : .primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(highlighted ? accent : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
