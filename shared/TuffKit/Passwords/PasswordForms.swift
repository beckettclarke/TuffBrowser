import Foundation
import WebKit

/// The sign-in field that has the keyboard, and what Tuff can fill into it.
struct PasswordSuggestions: Identifiable {
    enum Field: String { case username, password, newPassword = "new-password", oneTimeCode = "one-time-code" }

    let id = UUID()
    let frame: WKFrameInfo
    let origin: String
    let field: Field
    /// Where the field is, in the web view's points; nil for a field in a frame inside the
    /// page, whose position on screen isn't known.
    let rect: CGRect?
    var logins: [SavedLogin]
    /// Logins saved for other origins of the same site (hidden behind an explicit reveal click).
    var otherOriginLogins: [SavedLogin] = []
    var showOtherOrigins: Bool = false
    /// Offered for a new-password field (signing up, changing a password).
    var strongPassword: String?
    /// The row picked with the arrow keys; Return fills it.
    var highlighted: Int?
    /// Earliest time clicks or Return are accepted (clickjacking guard after appear or move).
    var interactiveAt: Date = Date().addingTimeInterval(0.4)

    var visibleLogins: [SavedLogin] { showOtherOrigins ? logins + otherOriginLogins : logins }
    var count: Int { visibleLogins.count + (strongPassword == nil ? 0 : 1) }
    var isInteractive: Bool { Date() >= interactiveAt }
}

/// A sign-in the page just sent, waiting to be offered for saving.
struct CapturedLogin: Equatable {
    var origin: String
    var username: String
    var password: String
}

/// Sign-in forms in pages: the script that finds, reads and fills them, and what fits a field. The script runs in
/// the app's own content world, where pages can't see it or its messages; each app shows the list its own way
/// (desktop: `PasswordAutofill`, mobile: `PagePasswords`).
enum PasswordForms {
    static let handlerName = "tuffPasswords"

    /// 20 characters from an alphabet without look-alikes, in dash-separated groups of five, as
    /// Safari makes them: about 110 bits, and sites that want a symbol or digit get both.
    static func strongPassword() -> String {
        let lower = Array("abcdefghjkmnpqrstuvwxyz"), upper = Array("ABCDEFGHJKMNPQRSTUVWXYZ"), digits = Array("23456789")
        let all = lower + upper + digits
        var chars = (0..<18).map { _ in all.randomElement()! }
        chars.insert(upper.randomElement()!, at: Int.random(in: 0...chars.count))
        chars.insert(digits.randomElement()!, at: Int.random(in: 0...chars.count))
        let groups = stride(from: 0, to: 20, by: 5).map { String(chars[$0..<$0 + 5]) }
        return groups.joined(separator: "-")
    }

    /// What there is for `field` of a page from `origin`: logins of that very origin, others of the same site, and
    /// for a new password, a strong one. Nil when there's nothing.
    static func matches(for field: PasswordSuggestions.Field, origin: String) -> (exact: [SavedLogin], related: [SavedLogin], strong: String?)? {
        if field == .newPassword { return ([], [], strongPassword()) }
        let logins = PasswordStore.shared.logins(for: origin)
            .filter { field != .oneTimeCode || $0.totpSecret.flatMap { TOTP.parse($0) } != nil }
        guard !logins.isEmpty else { return nil }
        return (logins.filter { $0.origin == origin }, logins.filter { $0.origin != origin }, nil)
    }

    /// Fills `login`, its one-time code, or a new password into the field the suggestions are for. The script checks
    /// the frame is still on the same origin first.
    static func fill(_ suggestions: PasswordSuggestions, login: SavedLogin?, newPassword: String?, in webView: WKWebView, world: WKContentWorld) {
        if suggestions.field == .oneTimeCode, let secret = login?.totpSecret, let generated = TOTP.generate(from: secret) {
            webView.callAsyncJavaScript(
                "return window.__tuffPasswords ? window.__tuffPasswords.fillCode(origin, code) : false",
                arguments: ["origin": suggestions.origin, "code": generated.code], in: suggestions.frame, in: world
            ) { _ in }
        } else {
            let arguments: [String: Any] = [
                "origin": suggestions.origin,
                "username": login?.username ?? "",
                "password": login?.password ?? newPassword ?? "",
                "isNew": newPassword != nil,
            ]
            webView.callAsyncJavaScript(
                "return window.__tuffPasswords ? window.__tuffPasswords.fill(origin, username, password, isNew) : false",
                arguments: arguments, in: suggestions.frame, in: world
            ) { _ in }
        }
        if let login { PasswordStore.shared.markUsed(login.id) }
    }

    /// Whether the page still asks for a password: after a sign-in, that the site said no.
    static func asksForPassword(_ webView: WKWebView, world: WKContentWorld, completion: @escaping (Bool) -> Void) {
        webView.callAsyncJavaScript(
            "return window.__tuffPasswords ? window.__tuffPasswords.asksForPassword() : false",
            arguments: [:], in: nil, in: world
        ) { result in
            if case .success(let value) = result { completion(value as? Bool == true) } else { completion(false) }
        }
    }

    // MARK: Script

    static let script = #"""
    (function () {
      if (window.__tuffPasswords) return;
      var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffPasswords;
      if (!bridge) return;
      var post = function (m) { try { bridge.postMessage(m); } catch (e) {} };
      var textTypes = ['text', 'email', 'tel', ''];

      function targetOf(e) {
        if (!e) return null;
        var t = e.target;
        if (t && t.shadowRoot && e.composedPath) return e.composedPath()[0] || t;
        return t;
      }
      function activeElementDeep() {
        var el = document.activeElement;
        while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        return el;
      }
      function isInput(el) { return el instanceof HTMLInputElement; }
      function isPassword(el) { return isInput(el) && el.type === 'password'; }
      function visible(el) {
        if (!el || el.disabled || el.readOnly) return false;
        var r = el.getBoundingClientRect();
        if (r.width < 2 || r.height < 2) return false;
        var s = getComputedStyle(el);
        return s.visibility !== 'hidden' && s.display !== 'none' && Number(s.opacity) > 0.05;
      }
      function scopeOf(el) {
        if (el) {
          var form = el.form || (el.closest && el.closest('form'));
          if (form) return form;
          var root = el.getRootNode && el.getRootNode();
          if (root && root.querySelectorAll) return root;
        }
        return document;
      }
      function inputs(scope) { return Array.prototype.slice.call(scope.querySelectorAll('input')); }
      function allPasswords(scope) { return inputs(scope).filter(isPassword); }
      function passwords(scope) { return inputs(scope).filter(function (i) { return isPassword(i) && visible(i); }); }
      function labelTextFor(el) {
        if (!el) return '';
        if (el.id) {
          if (!el.labels || !el.labels.length) return '';
          return Array.prototype.map.call(el.labels, function (l) { return l.textContent || ''; }).join(' ');
        }
        var ancestor = el.closest && el.closest('label');
        return ancestor ? (ancestor.textContent || '') : '';
      }
      function isUsernameLike(el) {
        if (!isInput(el) || textTypes.indexOf(el.type) < 0) return false;
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('username') >= 0 || ac.indexOf('email') >= 0 || ac.indexOf('webauthn') >= 0) return true;
        var hint = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '') + ' ' + labelTextFor(el)).toLowerCase();
        return el.type === 'email' || /user|login|email|e-mail|account|identifier|phone/.test(hint);
      }
      // The text field a password belongs to: the last visible one before it in its form.
      function usernameFor(pw) {
        var all = inputs(scopeOf(pw)), index = all.indexOf(pw), best = null;
        for (var i = index - 1; i >= 0; i--) {
          var el = all[i];
          if (isInput(el) && textTypes.indexOf(el.type) >= 0 && visible(el)) { best = el; if (isUsernameLike(el)) return el; }
        }
        return best;
      }
      function isNewPassword(pw) {
        var ac = (pw.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('new-password') >= 0) return true;
        if (ac.indexOf('current-password') >= 0) return false;
        var hint = ((pw.name || '') + ' ' + (pw.id || '') + ' ' + (pw.placeholder || '')).toLowerCase();
        if (/new|confirm|repeat|retype|again|create/.test(hint)) return true;
        return passwords(scopeOf(pw)).length >= 2;
      }
      function isOneTimeCode(el) {
        if (!isInput(el)) return false;
        var t = (el.type || '').toLowerCase();
        if (t !== 'text' && t !== 'tel' && t !== 'number' && t !== '') return false;
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('one-time-code') >= 0) return true;
        var hint = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
        return /\b(totp|otp|2fa|mfa|one[-_ ]?time|auth.*code|verification.*code|security.*code)\b/.test(hint);
      }
      // Two-step sign-in pages (Backblaze, Google, etc.) show only the email/username field on
      // step 1, with no password input visible yet and often without `autocomplete="username"`.
      function isSignInContext(scope) {
        var visibleTexts = inputs(scope).filter(function (i) { return textTypes.indexOf(i.type) >= 0 && visible(i); });
        if (visibleTexts.length > 2) return false;
        var signInRe = /sign[-_ ]?in|log[-_ ]?in|\bauth\b|\bsso\b/;
        var signUpRe = /sign[-_ ]?up|register|create[-_ ]?account/;
        if (scope && scope !== document && scope.getAttribute) {
          var formHint = ((scope.getAttribute('action') || '') + ' ' + (scope.id || '') + ' ' + (scope.getAttribute('name') || '') + ' ' + (scope.className || '')).toLowerCase();
          if (signInRe.test(formHint) && !signUpRe.test(formHint)) return true;
        }
        var path = ((location.pathname || '') + ' ' + (location.search || '') + ' ' + (location.hash || '')).toLowerCase();
        if (signInRe.test(path) && !signUpRe.test(path)) return true;
        var controls = scope.querySelectorAll('button, input[type=submit], [role=button]');
        for (var i = 0; i < controls.length; i++) {
          var label = (controls[i].value || controls[i].textContent || '').trim().toLowerCase();
          if (/^(sign\s*in|log\s*in|login)$/.test(label)) return true;
        }
        return false;
      }
      // A field that is part of a sign-in: a password, a one-time code, or a username-like field
      // in a form that has (or is about to show) a password.
      function fieldKind(el) {
        if (isPassword(el)) return isNewPassword(el) ? 'new-password' : 'password';
        if (isOneTimeCode(el)) return 'one-time-code';
        if (!isUsernameLike(el)) return null;
        var scope = scopeOf(el);
        var visiblePws = passwords(scope);
        if (visiblePws.length) return visiblePws.every(isNewPassword) ? null : 'username';
        var hiddenPws = allPasswords(scope);
        if (hiddenPws.length && !hiddenPws.every(isNewPassword)) return 'username';
        var ac = (el.getAttribute('autocomplete') || '').toLowerCase();
        if (ac.indexOf('username') >= 0 || ac.indexOf('webauthn') >= 0) return 'username';
        return isSignInContext(scope) ? 'username' : null;
      }

      // The listeners for every click and key press are added only once a sign-in
      // field has had the keyboard or been typed in (or filled by a password manager). Most
      // pages never have one, and on them a click costs nothing: the click handler searches the
      // document for inputs, which doubled the time of Speedometer's TodoMVC steps that click
      // or press Return 100 times.
      var armed = false;
      var notSignIn = typeof WeakSet === 'function' ? new WeakSet() : null;
      function isSignInField(el) { return isPassword(el) || isOneTimeCode(el) || isUsernameLike(el); }
      function arm() {
        if (armed) return;
        armed = true;
        document.removeEventListener('input', armOnInput, true);
        document.addEventListener('keydown', onKeyDown, true);
        document.addEventListener('mousedown', onMouseDown, true);
        document.addEventListener('click', onClick, true);
      }
      function armOnInput(e) {
        var el = targetOf(e);
        if (!isInput(el)) return;
        if (el.type === 'password') { arm(); return; }
        if (notSignIn && notSignIn.has(el)) return;
        if (isSignInField(el)) { arm(); return; }
        if (notSignIn) notSignIn.add(el);
      }
      document.addEventListener('input', armOnInput, true);

      function focusVisible(el) {
        if (!visible(el)) return false;
        var r = el.getBoundingClientRect();
        if (r.width < 20 || r.height < 12) return false;
        if (r.bottom <= 0 || r.right <= 0 || r.top >= window.innerHeight || r.left >= window.innerWidth) return false;
        var s = getComputedStyle(el);
        return Number(s.opacity) >= 0.5;
      }
      var focused = null, filling = false;
      function dismiss() { post({ type: 'blur' }); }
      function notifyFocus(el) {
        if (filling || !isSignInField(el)) return;
        arm();
        if (!focusVisible(el)) return;
        var kind = fieldKind(el);
        if (!kind) return;
        focused = el;
        // Only the first scroll dismisses this announcement. Keep the field for a pending fill.
        window.addEventListener('scroll', dismiss, { capture: true, once: true });
        var r = el.getBoundingClientRect();
        post({ type: 'focus', field: kind, rect: [r.left, r.top, r.width, r.height] });
      }
      document.addEventListener('focusin', function (e) { notifyFocus(targetOf(e)); }, true);
      // Clicking an already-focused field (such as an autofocused email/password input) does not
      // fire `focusin`; notify on `mousedown` so suggestions still open when the user clicks in.
      function onMouseDown(e) {
        var el = targetOf(e);
        if (isSignInField(el) && activeElementDeep() === el) notifyFocus(el);
      }
      document.addEventListener('focusout', function (e) {
        if (targetOf(e) !== focused) return;
        window.removeEventListener('scroll', dismiss, true);
        // Mobile keeps suggestions through a scroll while the field still has the keyboard.
        dismiss();
      }, true);
      // A field that took the keyboard before this script ran (autofocus).
      if (isSignInField(activeElementDeep())) arm();

      // What was typed when a form with a password is sent. A form with several passwords
      // (sign-up, change password) sends the one typed twice: the new one.
      var lastSent = '';
      function capture(scope) {
        var pws = passwords(scope).filter(function (p) { return p.value; });
        if (!pws.length) return;
        var pw = pws[pws.length - 1];
        if (pws.length > 1) {
          for (var i = 0; i < pws.length; i++) {
            for (var j = i + 1; j < pws.length; j++) if (pws[i].value === pws[j].value) { pw = pws[i]; }
          }
        }
        var user = usernameFor(pw);
        var username = user ? user.value : '';
        if (!username) { try { username = sessionStorage.getItem('__tuffUsername') || ''; } catch (e) {} }
        var key = username + '\u0000' + pw.value;
        if (key === lastSent) return;
        lastSent = key;
        post({ type: 'submit', username: username, password: pw.value });
      }
      // Sign-in split over two pages (Google, Microsoft, Apple): remember the username from
      // the first step, in this tab only.
      function rememberUsername(scope) {
        var fields = inputs(scope).filter(function (i) { return isUsernameLike(i) && i.value && visible(i); });
        if (fields.length && !passwords(scope).length) { try { sessionStorage.setItem('__tuffUsername', fields[0].value); } catch (e) {} }
      }
      document.addEventListener('submit', function (e) { rememberUsername(e.target); capture(e.target); }, true);
      function onKeyDown(e) {
        var el = targetOf(e);
        if ((e.key === 'ArrowDown' || e.key === 'ArrowUp') && isSignInField(el) && activeElementDeep() === el) {
          notifyFocus(el);
          return;
        }
        if (e.key !== 'Enter' || !isInput(el)) return;
        rememberUsername(scopeOf(el)); capture(scopeOf(el));
      }
      function onClick(e) {
        var el = targetOf(e);
        var b = el && el.closest && el.closest('button, input[type=submit], input[type=button], [role=button], a');
        if (!b) return;
        var scope = scopeOf(b);
        rememberUsername(scope);
        if (passwords(scope).some(function (p) { return p.value; })) capture(scope);
        else if (scope !== document && passwords(document).some(function (p) { return p.value; })) capture(document);
      }
      window.addEventListener('pagehide', function () { capture(document); }, true);

      function setValue(el, value) {
        var setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
        el.focus();
        setter.call(el, value);
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
      }

      window.__tuffPasswords = {
        fill: function (origin, username, password, isNew) {
          if (location.origin !== origin) return false;
          var el = focused && focused.isConnected ? focused : activeElementDeep();
          if (!isInput(el)) return false;
          filling = true;
          try { return fillInto(el, username, password, isNew); } finally { filling = false; }
        },
        fillCode: function (origin, code) {
          if (location.origin !== origin) return false;
          var el = focused && focused.isConnected ? focused : activeElementDeep();
          if (!isInput(el)) return false;
          filling = true;
          try { setValue(el, code); return true; } finally { filling = false; }
        },
        // After a sign-in: a page still asking for a password means the site said no (most
        // show the form again, empty or not, with an error).
        asksForPassword: function () {
          return passwords(document).length > 0;
        }
      };

      function fillInto(el, username, password, isNew) {
        if (isNew) {
          var scope = scopeOf(el);
          passwords(scope).filter(function (p) { return p === el || (isNewPassword(p) && !p.value); }).forEach(function (p) { setValue(p, password); });
          setValue(el, password);
          return true;
        }
        var pw = isPassword(el) ? el : passwords(scopeOf(el))[0];
        var user = isPassword(el) ? usernameFor(el) : el;
        if (user && username) setValue(user, username);
        if (pw) setValue(pw, password);
        if (!pw && user) { try { sessionStorage.setItem('__tuffUsername', username); } catch (e) {} }
        return true;
      }
    })();
    """#
}

extension WKSecurityOrigin {
    /// `scheme://host[:port]`, as `URL.webOrigin` makes it.
    var webOrigin: String {
        let scheme = `protocol`.lowercased()
        let defaultPort = scheme == "https" ? 443 : scheme == "http" ? 80 : 0
        return "\(scheme)://\(host.lowercased())" + (port != 0 && port != defaultPort ? ":\(port)" : "")
    }
}
