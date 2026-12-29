// From shared/TuffKit/Passwords/PasswordForms.swift, by windows/scripts/shield.py. Change it there.
(function () {
  if (window.__tuffPasswords) return;
  var bridge = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tuffPasswords;
  if (!bridge) return;
  var post = function (m) { try { bridge.postMessage(m); } catch (e) {} };
  var textTypes = ['text', 'email', 'tel', ''];

  function targetOf(e) { return (e && e.composedPath && e.composedPath()[0]) || (e && e.target); }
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
    if (!el || !el.labels || !el.labels.length) return '';
    return Array.prototype.map.call(el.labels, function (l) { return l.textContent || ''; }).join(' ');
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
  function isSignInField(el) { return isPassword(el) || isOneTimeCode(el) || isUsernameLike(el); }
  function arm() {
    if (armed) return;
    armed = true;
    document.removeEventListener('input', armOnInput, true);
    document.addEventListener('keydown', onKeyDown, true);
    document.addEventListener('mousedown', onMouseDown, true);
    document.addEventListener('click', onClick, true);
  }
  function armOnInput(e) { if (isSignInField(targetOf(e))) arm(); }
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
