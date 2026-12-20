import AppKit
import Contacts
import SwiftUI
import WebKit

/// The kinds of contact field the page script recognises (the `autocomplete` field names), and
/// what the "only this field" row calls them.
enum ContactField {
    static let labels: [String: String] = [
        "name": "Name", "given-name": "First Name", "family-name": "Last Name", "organization": "Company",
        "email": "Email", "tel": "Phone", "tel-country-code": "Country Code", "tel-national": "Phone",
        "tel-area-code": "Area Code", "tel-local": "Phone", "tel-local-prefix": "Phone", "tel-local-suffix": "Phone",
        "street-address": "Street Address", "address-line1": "Address", "address-line2": "Address Line 2",
        "address-level2": "City", "address-level1": "State", "postal-code": "Postal Code",
        "country": "Country", "country-name": "Country",
    ]

    static func symbol(for kind: String) -> String {
        if kind == "email" { return "envelope.fill" }
        if kind.hasPrefix("tel") { return "phone.fill" }
        if kind.contains("name") && !kind.hasPrefix("country") { return "person.fill" }
        if kind == "organization" { return "building.2.fill" }
        return "mappin.and.ellipse"
    }
}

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
    static let handlerName = "tuffContacts"
    private static let handler = MessageHandler()
    private static let installedScript = WKUserScript(source: script, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: world)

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

    // MARK: Script (runs in WebEngine.scriptWorld; a focus listener only, until a contact field gets the keyboard)

    static let script = #"""
    (function () {
      if (window.__tuffContacts) return;
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffContacts;
      if (!bridge) return;
      var post = function (m) { try { bridge.postMessage(m); } catch (e) {} };
      var textTypes = ['text', 'email', 'tel', ''];
      var contactFields = { 'name': 1, 'given-name': 1, 'family-name': 1, 'organization': 1, 'email': 1, 'tel': 1,
        'tel-country-code': 1, 'tel-national': 1, 'tel-area-code': 1, 'tel-local': 1, 'tel-local-prefix': 1,
        'tel-local-suffix': 1, 'street-address': 1, 'address-line1': 1, 'address-line2': 1, 'address-level2': 1,
        'address-level1': 1, 'postal-code': 1, 'country': 1, 'country-name': 1 };
      // autocomplete names that are something else: never guessed at.
      var otherFields = /^(username|current-password|new-password|one-time-code|nickname|honorific-(prefix|suffix)|additional-name|organization-title|address-line3|address-level[34]|tel-extension|bday.*|sex|url|photo|impp|language|transaction-.*|cc-.*)$/;

      function isField(el) {
        if (el instanceof HTMLInputElement) return textTypes.indexOf((el.type || '').toLowerCase()) >= 0;
        return el instanceof HTMLSelectElement || el instanceof HTMLTextAreaElement;
      }
      function scopeOf(el) { return (el && (el.form || el.closest('form'))) || document; }
      function hasPasswordInScope(el) {
        var pws = scopeOf(el).querySelectorAll('input[type="password"]');
        for (var i = 0; i < pws.length; i++) {
          var r = pws[i].getBoundingClientRect();
          if (r.width >= 2 && r.height >= 2) return true;
        }
        return false;
      }
      // The autocomplete attribute read as the spec writes it: [section-x] [shipping|billing]
      // [home|work|mobile…] field [webauthn].
      function tokens(el) {
        var raw = (el.getAttribute('autocomplete') || '').toLowerCase().trim();
        if (!raw || raw === 'on' || raw === 'off') return null;
        var t = raw.split(/\s+/).filter(function (x) { return x !== 'webauthn'; });
        if (!t.length) return null;
        var section = '', mode = '';
        for (var i = 0; i < t.length - 1; i++) {
          if (t[i].indexOf('section-') === 0) section = t[i];
          else if (t[i] === 'shipping' || t[i] === 'billing') mode = t[i];
        }
        return { field: t[t.length - 1], section: section + ' ' + mode };
      }
      function hintOf(el) {
        var label = '';
        try { if (el.labels && el.labels.length) label = (el.labels[0].textContent || '').slice(0, 80); } catch (e) {}
        return ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.placeholder || '') + ' ' +
          (el.getAttribute('aria-label') || '') + ' ' + label).toLowerCase();
      }

      function contactKind(el) {
        if (!isField(el)) return null;
        var ac = tokens(el);
        if (ac && contactFields[ac.field]) {
          if (ac.field === 'email' && hasPasswordInScope(el)) return null;
          return { kind: ac.field, section: ac.section };
        }
        if (ac && otherFields.test(ac.field)) return null;
        var hint = hintOf(el);
        if (/card|cvv|cvc|expir|search|query|promo|coupon|otp|totp|captcha|password|user[-_ ]?name|login/.test(hint)) return null;
        var mode = /billing/.test(hint) ? 'billing' : /shipping|delivery/.test(hint) ? 'shipping' : '';
        var kind = null;
        if (el.type === 'email' || /\be-?mail\b/.test(hint)) kind = hasPasswordInScope(el) ? null : 'email';
        else if (el.type === 'tel' || /\b(phone|telephone|mobile|cell)\b/.test(hint)) kind = 'tel';
        else if (/\b(first[-_ ]?name|given[-_ ]?name|fname)\b/.test(hint)) kind = 'given-name';
        else if (/\b(last[-_ ]?name|family[-_ ]?name|surname|lname)\b/.test(hint)) kind = 'family-name';
        else if (/\b(full[-_ ]?name|your[-_ ]?name)\b/.test(hint)) kind = 'name';
        else if (/\b(company|organi[sz]ation|business[-_ ]?name)\b/.test(hint)) kind = 'organization';
        else if (/\b(address[-_ ]?(line)?[-_ ]?2|addr2|apt|apartment|suite)\b/.test(hint)) kind = 'address-line2';
        else if (/\b(street|address[-_ ]?(line)?[-_ ]?1|addr1)\b/.test(hint)) kind = 'address-line1';
        else if (/\b(city|town|locality|suburb)\b/.test(hint)) kind = 'address-level2';
        else if (/\b(state|province|region)\b/.test(hint)) kind = 'address-level1';
        else if (/\b(zip|postal|postcode|zipcode)\b/.test(hint)) kind = 'postal-code';
        else if (/\bcountry\b/.test(hint)) kind = 'country';
        else if (/\baddress\b/.test(hint)) kind = el instanceof HTMLTextAreaElement ? 'street-address' : 'address-line1';
        return kind ? { kind: kind, section: ' ' + mode } : null;
      }

      // Can the user see it? Not hidden, not (or inside something) see-through, not clipped
      // away by an overflow:hidden box, not pushed off the page, not too small to notice.
      function looksVisible(el) {
        var r = el.getBoundingClientRect();
        if (r.width < 20 || r.height < 12) return false;
        if (r.right + scrollX <= 0 || r.bottom + scrollY <= 0) return false;
        if (r.left + scrollX >= document.documentElement.scrollWidth) return false;
        var s = getComputedStyle(el);
        if (s.visibility !== 'visible' || s.display === 'none' || (s.clipPath && s.clipPath !== 'none')) return false;
        if (el.checkVisibility && !el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) return false;
        var opacity = 1, box = { l: r.left, t: r.top, r: r.right, b: r.bottom };
        for (var n = el; n && n.nodeType === 1; n = n.parentElement) {
          var cs = n === el ? s : getComputedStyle(n);
          opacity *= Number(cs.opacity);
          if (opacity < 0.5) return false;
          if (n !== el && /hidden|clip/.test(cs.overflowX + ' ' + cs.overflowY)) {
            var p = n.getBoundingClientRect();
            box = { l: Math.max(box.l, p.left), t: Math.max(box.t, p.top), r: Math.min(box.r, p.right), b: Math.min(box.b, p.bottom) };
            if (box.r - box.l < 20 || box.b - box.t < 12) return false;
          }
        }
        // A frame of this page's own origin can be checked from inside it too.
        try { if (window.frameElement && !looksVisible(window.frameElement)) return false; } catch (e) {}
        return true;
      }
      function fillable(el) {
        return !el.disabled && !el.readOnly && looksVisible(el);
      }
      // The focused field: also on screen now.
      function onScreen(el) {
        if (!el || !fillable(el)) return false;
        var r = el.getBoundingClientRect();
        return !(r.bottom <= 0 || r.right <= 0 || r.top >= window.innerHeight || r.left >= window.innerWidth);
      }

      // Payment card fields. A wrong guess would put a card number in the wrong box, so a
      // field counts only when autocomplete says cc-…, or its name / id / label clearly says so
      // and its form (or frame) has a card number field too. The security code never counts.
      var cardFields = { 'cc-name': 1, 'cc-given-name': 1, 'cc-family-name': 1, 'cc-number': 1, 'cc-exp': 1, 'cc-exp-month': 1, 'cc-exp-year': 1 };
      var cardTypes = ['text', 'tel', 'number', ''];
      function cardKind(el) {
        var input = el instanceof HTMLInputElement;
        if (!(input && cardTypes.indexOf((el.type || '').toLowerCase()) >= 0) && !(el instanceof HTMLSelectElement)) return null;
        var ac = tokens(el), k = null, sure = false;
        if (ac && ac.field.indexOf('cc-') === 0) {
          if (!cardFields[ac.field]) return null;
          k = ac.field; sure = true;
        } else {
          if (ac && (contactFields[ac.field] || otherFields.test(ac.field))) return null;
          var hint = hintOf(el);
          if (/cvv|cvc|csc|\bcid\b|security|verif|\bpin\b|zip|postal|coupon|gift|promo|search/.test(hint)) return null;
          if (/(card|cc|credit)[-_ ]?(number|num\b|no\b)|cardnumber|ccnumber|ccnum/.test(hint)) k = 'cc-number';
          else if (/card[-_ ]?holder|name[-_ ]?on[-_ ]?(the[-_ ]?)?card|\b(cc|card)[-_ ]?name/.test(hint)) k = 'cc-name';
          else if (/(exp|expiry|expiration)[a-z]*[-_ ]?(date[-_ ]?)?(month|mm)\b|\b(cc|card)[-_ ]?(exp[a-z]*[-_ ]?)?month/.test(hint)) k = 'cc-exp-month';
          else if (/(exp|expiry|expiration)[a-z]*[-_ ]?(date[-_ ]?)?(year|yy|yyyy)\b|\b(cc|card)[-_ ]?(exp[a-z]*[-_ ]?)?year/.test(hint)) k = 'cc-exp-year';
          else if (/\b(cc[-_ ]?)?(exp|expiry|expiration)([-_ ]?date)?\b|mm\s*\/\s*yy/.test(hint)) k = 'cc-exp';
          if (!k) return null;
        }
        // A number split over several short boxes isn't one Tuff fills.
        if (k === 'cc-number' && input && el.maxLength > 0 && el.maxLength < 12) return null;
        return { kind: k, sure: sure };
      }
      function cardScopeHasNumber(el) {
        var list = scopeOf(el).querySelectorAll('input, select');
        for (var i = 0; i < list.length; i++) {
          var k = cardKind(list[i]);
          if (k && k.kind === 'cc-number' && (list[i] === el || fillable(list[i]))) return true;
        }
        return false;
      }
      // A card field Tuff may offer cards in: named so by autocomplete, or a clear guess
      // beside a card number.
      function offeredCardKind(el) {
        var k = cardKind(el);
        return k && (k.sure || cardScopeHasNumber(el)) ? k : null;
      }

      function two(n) { return (n < 10 ? '0' : '') + n; }
      var monthNames = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];
      // The value a card field gets, in the shape it asks for; null when nothing fits.
      function cardValue(el, kind, card) {
        var max = el.maxLength > 0 ? el.maxLength : Infinity;
        var select = el instanceof HTMLSelectElement;
        var m = card.month, y = card.year, yy = two(y % 100);
        function fit(list) { for (var i = 0; i < list.length; i++) if (String(list[i]).length <= max) return String(list[i]); return null; }
        // A page around the frame the user agreed to is sent the name alone.
        if (!card['cc-number'] && !/name$/.test(kind)) return null;
        if (kind === 'cc-number') return select || card['cc-number'].length > max ? null : card['cc-number'];
        if (kind === 'cc-name' || kind === 'cc-given-name' || kind === 'cc-family-name') return select ? null : fit([card[kind]]);
        if (kind === 'cc-exp-month') {
          if (!select) return fit([two(m), String(m)]);
          for (var i = 0; i < el.options.length; i++) {
            var o = el.options[i], v = o.value.trim(), t = o.text.trim().toLowerCase();
            if ((/^\d{1,2}$/.test(v) && Number(v) === m) || (/^\d{1,2}\b/.test(t) && parseInt(t, 10) === m) ||
                t.indexOf(monthNames[m - 1]) === 0) return o.value;
          }
          return null;
        }
        if (kind === 'cc-exp-year') {
          if (!select) {
            var hint = ((el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
            return max === 2 || (/\byy\b/.test(hint) && !/yyyy/.test(hint)) ? yy : fit([String(y), yy]);
          }
          return pickOption(el, [String(y), yy]);
        }
        if (kind === 'cc-exp') {
          var ph = ((el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
          var sep = / \/ /.test(ph) ? ' / ' : /-/.test(ph) && !/\//.test(ph) ? '-' : '/';
          var long = /yyyy|aaaa|jjjj/.test(ph);
          var first = two(m) + sep + (long ? String(y) : yy);
          var list = [first, two(m) + '/' + yy, two(m) + '/' + y, two(m) + yy];
          return select ? pickOption(el, list) : fit(list);
        }
        return null;
      }

      var focused = null;
      var armed = false;
      function arm() {
        if (armed) return;
        armed = true;
        window.addEventListener('scroll', onScroll, true);
      }
      function onScroll() {
        if (focused) post({ type: 'blur' });
      }

      function reportFocus(el) {
        var card = offeredCardKind(el);
        if (card) {
          if (!onScreen(el)) return;
          arm();
          focused = el;
          var cr = el.getBoundingClientRect();
          post({ type: 'card', field: card.kind, rect: [cr.left, cr.top, cr.width, cr.height] });
          return;
        }
        if (!isField(el)) return;
        var kind = contactKind(el);
        if (!kind || !onScreen(el)) return;
        arm();
        focused = el;
        var r = el.getBoundingClientRect();
        post({ type: 'focus', field: kind.kind, rect: [r.left, r.top, r.width, r.height] });
      }

      document.addEventListener('focusin', function (e) { reportFocus(e.target); }, true);
      document.addEventListener('focusout', function (e) {
        if (e.target === focused) { focused = null; post({ type: 'blur' }); }
      }, true);

      // The value setter of the element's own prototype, then input and change, so pages built
      // on React, Vue and the like see the new value.
      function setVal(el, val) {
        var proto = el instanceof HTMLSelectElement ? HTMLSelectElement.prototype
          : el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
        var d = Object.getOwnPropertyDescriptor(proto, 'value');
        if (d && d.set) d.set.call(el, val); else el.value = val;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }
      function norm(s) {
        return String(s || '').normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase().replace(/[^a-z0-9]/g, '');
      }
      // A select takes the first candidate that one of its options has as value or text.
      function pickOption(sel, list) {
        for (var c = 0; c < list.length; c++) {
          var want = norm(list[c]);
          if (!want) continue;
          for (var i = 0; i < sel.options.length; i++) {
            var o = sel.options[i];
            if (!o.disabled && (norm(o.value) === want || norm(o.text) === want)) return o.value;
          }
        }
        return null;
      }
      // A text box takes the first candidate that fits its maxlength.
      function textFor(el, list) {
        var max = el.maxLength > 0 ? el.maxLength : Infinity;
        for (var i = 0; i < list.length; i++) {
          var v = el instanceof HTMLTextAreaElement ? String(list[i]) : String(list[i]).replace(/\s*\n\s*/g, ', ');
          if (v.length <= max) return v;
        }
        return null;
      }
      function put(el, list) {
        if (!list || !list.length) return false;
        var v = el instanceof HTMLSelectElement ? pickOption(el, list) : textFor(el, list);
        if (v === null) return false;
        setVal(el, v);
        return true;
      }

      window.__tuffContacts = {
        // values: { kind: [candidates, best first] }. Returns how many fields were filled.
        fill: function (origin, values, allFields) {
          if (location.origin !== origin || !values) return 0;
          var target = focused && document.contains(focused) ? focused : document.activeElement;
          if (!isField(target) || !onScreen(target)) return 0;
          var mine = contactKind(target);
          if (!mine) return 0;
          if (!allFields) return put(target, values[mine.kind]) ? 1 : 0;
          var list = scopeOf(target).querySelectorAll('input, select, textarea');
          var done = {}, count = 0;
          for (var i = 0; i < list.length; i++) {
            var el = list[i];
            if (!isField(el)) continue;
            var k = contactKind(el);
            if (!k || !values[k.kind]) continue;
            // Only the section the user is in (shipping or billing, section-*); a field marked
            // with neither, or a field in a form that marks none, goes with any.
            if (k.section !== mine.section && k.section.trim() && mine.section.trim()) continue;
            if (el !== target && (!fillable(el) || (!(el instanceof HTMLSelectElement) && el.value))) continue;
            var key = k.kind + '|' + k.section;
            if (done[key]) continue;
            if (put(el, values[k.kind])) { done[key] = 1; count++; }
          }
          return count;
        },
        // card: { 'cc-number', 'cc-name', 'cc-given-name', 'cc-family-name', month, year }, or the
        // names alone (never a security code). In the frame the user is in, the card fields of their form; in the
        // payment provider's other frames (one per field), only fields autocomplete names.
        fillCard: function (origin, card, inFocusedFrame) {
          if (location.origin !== origin || !card) return 0;
          var scope = document, target = null;
          if (inFocusedFrame) {
            target = focused && document.contains(focused) ? focused : document.activeElement;
            if (!target || !offeredCardKind(target) || !onScreen(target)) return 0;
            scope = scopeOf(target);
          }
          var list = scope.querySelectorAll('input, select'), done = {}, count = 0;
          for (var i = 0; i < list.length; i++) {
            var el = list[i];
            var k = inFocusedFrame ? offeredCardKind(el) : cardKind(el);
            if (!k || (!inFocusedFrame && !k.sure) || done[k.kind]) continue;
            if (el !== target && (!fillable(el) || (!(el instanceof HTMLSelectElement) && el.value))) continue;
            var v = cardValue(el, k.kind, card);
            if (!v) continue; // nothing fits, or a card saved without a name: what's typed stays
            setVal(el, v);
            done[k.kind] = 1;
            count++;
          }
          return count;
        }
      };
    })();
    """#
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
