import Foundation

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

/// The page's side of filling in addresses and cards: a script in `WebEngine.scriptWorld` that says when such a field
/// gets the keyboard ("focus" or "card", then "blur"), and fills in what the app hands it (`__tuffContacts`). It has
/// nothing but a focus listener until a contact or card field has had the keyboard. It fills only the form
/// the user is in, and only fields they can see.
enum AutofillForms {
    static let handlerName = "tuffContacts"

    /// Whether a frame may receive a card: https, or in Debug builds a loopback test server.
    static func isSecure(scheme: String, host: String) -> Bool {
        if scheme.lowercased() == "https" { return true }
        #if DEBUG
        if scheme.lowercased() == "http", ["localhost", "127.0.0.1"].contains(host.lowercased()) { return true }
        #endif
        return false
    }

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
      // [home|work|mobile...] field [webauthn].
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
        try {
          if (el.id) {
            if (el.labels && el.labels.length) label = (el.labels[0].textContent || '').slice(0, 80);
          } else {
            var ancestor = el.closest && el.closest('label');
            if (ancestor) label = (ancestor.textContent || '').slice(0, 80);
          }
        } catch (e) {}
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
      // field counts only when autocomplete says cc-..., or its name / id / label clearly says so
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
      function dismiss() { post({ type: 'blur' }); }

      function reportFocus(el) {
        var card = offeredCardKind(el);
        var kind = card || contactKind(el);
        if (!kind || !onScreen(el)) return;
        focused = el;
        // Only the first scroll dismisses this announcement. Keep the field for a pending fill.
        window.addEventListener('scroll', dismiss, { capture: true, once: true });
        var r = el.getBoundingClientRect();
        post({ type: card ? 'card' : 'focus', field: kind.kind, rect: [r.left, r.top, r.width, r.height] });
      }

      document.addEventListener('focusin', function (e) { reportFocus(e.target); }, true);
      document.addEventListener('focusout', function (e) {
        if (e.target !== focused) return;
        focused = null;
        window.removeEventListener('scroll', dismiss, true);
        // Mobile keeps suggestions through a scroll while the field still has the keyboard.
        dismiss();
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
        return String(s || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase().replace(/[^a-z0-9]/g, '');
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
