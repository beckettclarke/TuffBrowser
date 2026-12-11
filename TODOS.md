# Tuff — Extension & App TODO list

> **App updates: Flint (`desktop/Vendor/Flint`).** Checks GitHub Releases of `beckettclarke/TuffBrowser`
> on the stable and nightly channels (`Tuff → Check for Updates…` and Settings → About). Active in
> Release builds only; Debug builds use a separate bundle ID.

Generated from a full-source audit (every Swift file + the compat shim + the install pipeline),
cross-checked against the WebKit SDK headers (`WKWebExtensionTab.h`, `WKWebExtensionWindow.h`,
`WKWebExtensionControllerDelegate.h`, `WKWebExtensionPermission.h`) and the WebKit binary on this
Mac to confirm which APIs the engine actually implements.

**Goal: extensions should have FULL functionality.** This list is everything standing in the way,
plus general bugs found along the way.

## How to use this list (other agents)

- Pick an unchecked item, do it, then tick it `- [x]` and add your initials/date if you like.
- Don't duplicate work: check the box and the surrounding section before starting.
- **Follow `AGENTS.md` / `CLAUDE.md`:** custom `Prompt` cards only (never `NSAlert`), keep the
  window opaque unless Glass, no `.shadow` on web-view/backdrop containers, don't re-enable
  WebKit process prewarming/cache, don't grant user-installed fonts to pages.
- Test with the debug harness: `TUFF_DATA_DIR=… TUFF_DEBUG_SCRIPT="…" Tuff.app/Contents/MacOS/Tuff`
  (see `Support/DebugHooks.swift`). `TUFF_EXT_DEBUG=1` forwards an extension's background console
  and uncaught errors to the log — the fastest way to see why an extension misbehaves.
- Priority tags: **[P0]** broken-but-supported (easy, high value) · **[P1]** high-value missing
  features · **[P2]** feasible missing features · **[P3]** minor/edge · **[BUG]** correctness ·
  **[POLICY]** violates project rules · **[VERIFY]** confirm before acting · **[WONTFIX]** engine
  limitation, document only.

---

## A. [P0] APIs WebKit supports but Tuff's host adapter doesn't wire up

The engine implements the JS API; the call fails only because the `WKWebExtension*` protocol
method is missing in `Extensions/ExtensionBridge.swift`. These are the easiest, highest-value fixes.

### Tab adapter (`extension Tab: WKWebExtensionTab`)
- [x] **[P0]** Implement `takeSnapshot(using:for:completionHandler:)` → fixes `tabs.captureVisibleTab()`.
      Done: forwards to `WKWebView.takeSnapshot(with:)` using the passed `WKSnapshotConfiguration`.
- [x] **[P0]** Implement `detectWebpageLocale(for:completionHandler:)` → fixes `tabs.detectLanguage()`.
      Done: WebKit has no public detector, so it reads a slice of `document.body.innerText`, runs
      `NLLanguageRecognizer`, and falls back to the page's declared `lang`.
- [x] **[P0]** Implement `pendingURL(for:)` → returns the in-flight URL so `tabs.get`/`query` expose `pendingUrl`.
      Done: new `Tab.pendingURL`, set on load / main-frame navigation, cleared on commit / fail / teardown.
- [x] **[P0]** Implement `parentTab(for:)` + `setParentTab(_:for:completionHandler:)` → fixes `openerTabId`
      and `tabs.create({openerTabId})`. Done: new weak `Tab.openerTab`, set in `BrowserState.newTab(after:)`.
- [x] **[P0]** Implement `setSelected(_:for:completionHandler:)` → `tabs.update({active})` / `tabs.highlight`
      selection path. Done: selects via `browser.select(self)` when `selected` is true (deselect is a no-op).
- [x] **[P3]** Implement reader-mode trio `isReaderModeAvailable` / `isReaderModeActive` /
      `setReaderModeActive` (WebKit reader-mode tab APIs). Low demand; optional.
      Done (2026-11-17): on Tuff's reader mode (`Reader/Reader.swift`), which now also reports `.readerMode` changes.
      Runtime-verified: `tabs.get` gives `isArticle: true` on example.com.

### Window adapter (`BrowserWindowAdapter: WKWebExtensionWindow`)
- [x] **[P0]** Implement `setWindowState(_:for:completionHandler:)` → `windows.update({state})`
      (minimized / maximized / fullscreen / normal). Done: maps to miniaturize / zoom / toggleFullScreen.
- [x] **[P0]** Implement `setFrame(_:for:completionHandler:)` → `windows.update({left,top,width,height})`.
      Done: uses the same screen-coordinate convention as `frame(for:)` so a get/set round-trips.
- [x] **[P0]** Implement `close(for:completionHandler:)` → `windows.remove()`. Done: single-window model —
      `performClose` on the browser window; session kept, window returns from the Dock, no tabs destroyed.
- [x] **[P2]** `openNewWindowUsing` (ExtensionManager.swift:955) ignores `windowType`, incognito, and
      moving existing tabs (`configuration.tabs`). At least honour moving existing tabs; document the rest.
      Done (2026-11-17): `incognito: true` opens a real Incognito window with the URLs (the extension gets no
      window back, since extensions don't run there). Otherwise the "new window" is the main one: its URLs
      open side by side, the first (or the first tab it was asked to move) is brought forward if `focused`,
      and nothing is selected if `focused: false`. Popup windows open as tabs, and `state` / size are
      ignored (they would resize the user's only window). Runtime-verified.

> **Status: all 8 P0 items implemented and Debug build verified (`make build` → BUILD SUCCEEDED).**
> Files touched: `Extensions/ExtensionBridge.swift`, `Model/Tab.swift`, `Model/BrowserState.swift`,
> `Web/Tab+Web.swift`. Remaining warnings are pre-existing and unrelated.

---

## B. [P1] Inert namespaces Tuff can implement with machinery it already has

`ExtensionCompat.swift`'s `missing` array installs no-op proxies (methods → `undefined`, events never
fire). WebKit genuinely lacks these (verified). Each below is currently a silent no-op but Tuff has the
underlying data/capability to make it real. Implement natively, then remove the name from the shim's
`missing` list (or have the shim defer to a real implementation).

- [x] **[P1]** `chrome.history` → wired to `HistoryStore`: `search`, `getVisits`, `addUrl`, `deleteUrl`,
      `deleteRange`, `deleteAll` implemented via the native bridge. `getVisits` reports every retained
      visit, scoped to the current profile. Events (`onVisited`/`onVisitRemoved`/`onTitleChanged`) use
      native event push.
- [x] **[P1]** `chrome.downloads` → `ExtensionDownloads.swift` + `DownloadManager`: `download` (hidden web
      view on the profile store → `WKDownload`), `search`, `cancel`, `erase`, `open`, `show` implemented.
      `pause`/`resume` use `DownloadManager` (WebKit resume data and multi-connection ranges), and
      created/changed/erased events use native event push. 2026-11-18: `filename` (including safe relative
      subfolders), `saveAs`, and `uniquify` / `overwrite` / `prompt` conflict handling work in both download
      engines; a real extension download completed in the requested subfolder.
- [x] **[P1]** `chrome.notifications` → `UNUserNotificationCenter` (`ExtensionNotifications.swift`):
      `create`, `clear`, `getAll`, `getPermissionLevel`, `update` implemented; IDs are isolated per extension.
      Prompts for system permission on first use. 2026-11-18: `iconUrl` loads extension / web images, up to
      two buttons use native actions, and `onButtonClicked` reports the index. Delivery wasn't runtime-tested
      because macOS denied notification permission in the throwaway test profile.
- [x] **[P1]** `chrome.identity` → `ExtensionIdentity.swift`: `getRedirectURL` (computed synchronously in
      the shim) + `launchWebAuthFlow` (presented web view intercepting the `chromiumapp.org` redirect)
      implemented — **unblocks OAuth sign-in**. Used a WKWebView rather than ASWebAuthenticationSession
      because the `https://<id>.chromiumapp.org` redirect can't be a callbackURLScheme. Update (2026-12-04):
      `getAuthToken`, `removeCachedAuthToken`, `getProfileUserInfo`, `getAccounts` and `onSignInChanged` now work
      for Google OAuth via `manifest.oauth2`.
- [x] **[P1]** `chrome.offscreen` (MV3) → `ExtensionOffscreen.swift`: `createDocument`, `closeDocument`,
      `hasDocument` + `Reason` enum implemented as a hidden extension web view (SocketRelay pattern);
      WebKit routes its runtime messaging. One per extension; cleaned up on unload. **Verify at runtime
      that messaging reaches the worker.**
- [x] **[P1]** `chrome.management` → wired to `ExtensionManager.records`: `getAll`, `get`, `getSelf`,
      `getPermissionWarningsById`, `setEnabled`, `uninstallSelf` and events implemented. `uninstallSelf`
      uses the destructive confirmation card; runtime-verified 2026-11-18.
- [x] **[P1]** `chrome.sessions` → wired to `BrowserState.closedTabs`: `getRecentlyClosed`, `restore`
      (by id, or most recent when omitted), `getDevices` (empty — no sync) implemented. Added stable
      `id` + `closedAt` to `ClosedTab` (optional, so old sessions still decode). `onChanged` fires on close,
      restore and clear (event push).
- [x] **[P1]** `chrome.topSites` → `get` implemented, derived from `HistoryStore` visit counts.
- [x] **[P1]** `chrome.browsingData` → `remove`, `removeCache`, `removeCookies`, `removeLocalStorage`,
      `removeHistory`, `settings` implemented (async, across all profile stores).
      2026-11-17: `downloads` clears the (non-Incognito) downloads list since `since`, files kept, as in
      Chrome. `formData` / `passwords` succeed with nothing to do: Tuff saves neither.
- [x] **[P1]** `chrome.tabGroups` → map to Tuff folders (Model/Folder.swift): `get`, `query`, `update`,
      `move`, `onCreated`/`onUpdated`/`onMoved`/`onRemoved`. Also `tabs.group`/`ungroup`.
      Done (2026-11-17): `Extensions/ExtensionGroups.swift`. Grouping pins a tab into the folder; ungrouping
      returns it to the space's regular tabs; a folder made by `tabs.group` goes away with its last tab
      (the user's own folders never do). Group ids are per session; folders have no colour, so a colour an
      extension sets lasts the session. Events come from `BrowserState` (the user's folder changes fire them
      too). Extensions that declare `tabGroups` get `groupId` on `tabs.query` / `tabs.get` and can query by it.
      Runtime-verified (group, get, update, query by groupId, ungroup, onCreated/onUpdated/onRemoved).
- [x] **[P1]** Firefox `browser.contextualIdentities` → map to Tuff profiles (Model/Profile.swift):
      `query`, `get`, `create`, `update`, `remove`, `onCreated`/`onUpdated`/`onRemoved`.
      Done (2026-11-17): `cookieStoreId` is `firefox-container-<profile id>`; icons map to SF Symbols, colours
      are derived from the profile's first space (or the one an extension set, for the session). `remove`
      deletes the profile only after a destructive `Prompt` card. Extensions that declare
      `contextualIdentities` get `cookieStoreId` on tabs, can query by it, and `tabs.create({cookieStoreId})`
      opens the tab in a space of that profile (an error if the profile has no space yet). Runtime-verified.

> **Bridge built (this batch):** `Extensions/ExtensionAPIs.swift` (`ExtensionAPIBridge`) generalizes the
> side-panel bridge: the shim calls `tabs.create({url:'tuff-api://<ns>/<method>/?d=<json>'})`, Tuff answers
> with JSON carried in the call's error. It is **async-capable**. `topSites`, `history`, `browsingData`,
> `management`, `sessions`, `notifications`, `offscreen`, `identity`, `downloads`, `system`, `power`,
> `idle`, `tts`, `search` now route through it (removed from the shim's `missing` list). **Debug build + runtime smoke
> test verified** — a test extension exercised all of these through the bridge and every call returned
> correct data (offscreen create→has→close lifecycle, real cpu/memory/storage values, power assertion,
> idle state all confirmed).
>
> **Event push — DONE:** since `WKWebExtensionContext` has no public background-script-evaluation API,
> events are delivered via a per-extension relay page that Tuff scripts to call `chrome.runtime.sendMessage`
> (a wake event for the MV3 worker); the shim dispatches to real listeners. Verified end-to-end. See the
> event-push item below for which events are wired vs. remaining.
- [x] **[P1]** Event-push mechanism → `ExtensionEventPush.swift`: a per-extension relay page that Tuff
      scripts to call `chrome.runtime.sendMessage` (a wake event for the MV3 worker); the shim dispatches to
      real listeners. Subscription model, so only extensions that listen get a relay / are woken.
      **Runtime-verified: `history.onVisited` + `history.onVisitRemoved` fire end-to-end and wake the worker.**
      Wired: `history.onVisited`/`onVisitRemoved`/`onTitleChanged`, `downloads.onCreated`/`onChanged`/`onErased`,
      `notifications.onClicked`/`onClosed`, `sessions.onChanged`, `management.onInstalled`/`onUninstalled`/
      `onEnabled`/`onDisabled`, `tts.onEvent`, `idle.onStateChanged`, `notifications.onButtonClicked`.
      Remaining: `identity.onSignInChanged` (Chrome-account, N/A).

## C. [P2] Other feasible inert namespaces

- [x] **[P2]** `chrome.idle` → `ExtensionSystem.swift`: `queryState` (CGEventSource HID idle time),
      `setDetectionInterval`, and `onStateChanged` (timer polls and pushes on change) implemented.
- [x] **[P2]** `chrome.clipboard` (Firefox) + `clipboardRead`/`clipboardWrite` → `NSPasteboard`.
      Done (2026-11-17): `setImageData` (png / jpeg) writes to the pasteboard. The image travels in the bridge
      URL, so very large images may not fit. Runtime-verified.
- [x] **[P2]** `chrome.privacy` → map to `AppSettings.privacy` (network/webRTC/cookies etc. as feasible).
      Done (2026-11-17): `Extensions/ExtensionSettings.swift` (one `ChromeSetting` model for privacy, proxy,
      browserSettings and fonts, with level of control, `clear`, `onChange`, and the old value put back when
      the extension is turned off or removed). Controllable: `services.safeBrowsingEnabled`,
      `services.searchSuggestEnabled`, `websites.thirdPartyCookiesAllowed`, Firefox `websites.cookieConfig`.
      The rest report what WebKit does as `not_controllable`. Runtime-verified.
- [x] **[P2]** `chrome.contentSettings` → map to `SitePermissions` (camera/mic/cookies/JS/images…).
      Done (2026-11-17): `javascript` / `popups` on `SiteSettings` (per host, or every site via `<all_urls>`,
      which changes Settings → Privacy); `location` / `notifications` / `camera` / `microphone` on
      `SitePermissions` (allow / block / ask). `clear`, and turning the extension off or removing it, takes its changes
      back out. Runtime-verified. Update (2026-12-04): `cookies`, `images`, `automaticDownloads`, `autoVerify`,
      `clipboard` and `sound` can be set too (see `TODO_EXTENSIONS.md`).
- [x] **[P2]** Firefox `browser.browserSettings` → map to `AppSettings` (allowPopups, cookies, JS, etc.).
      Done (2026-11-17): all of Firefox's keys answer with what Tuff does; `verticalTabs` is controllable.
- [x] **[P2]** Firefox `browser.theme` → map to Tuff `Theme` (getCurrent, update, reset, onUpdated).
      Done (2026-11-17): a theme's `frame` colour tints the window over the user's tint and space colours
      (never in Incognito) until `reset` or the extension is turned off; the user's theme is never changed.
      Runtime-verified.
- [x] **[P2]** Firefox `browser.find` → wire to the find bar (RootView.swift `FindBar`): `find`, `highlightResults`, `removeHighlighting`.
      Done (2026-11-17): searched in a content world of its own instead of the find bar, with `caseSensitive`,
      `entireWord`, `matchDiacritics`, `rangeData` and `rectData`; highlights use the CSS Custom Highlight API.
      Runtime-verified.
- [x] **[P2]** `chrome.search` → `query` implemented (opens the configured engine; CURRENT_TAB / NEW_TAB).
      Firefox `browser.search.get` returns the configured engine and templates; runtime-verified 2026-11-18.
- [x] **[P2]** `chrome.omnibox` → command-bar keyword integration: `setDefaultSuggestion`, `onInputStarted/Changed/Entered/Cancelled`.
      Done (2026-11-17): typing an extension's keyword and a space in the command bar turns it into a chip;
      the rest goes to `onInputChanged`, its `suggest()` results list under the field, ↩ sends
      `onInputEntered` (`newForegroundTab` from ⌘T, `currentTab` from ⌘L), and Esc / ⌫ on the chip cancels.
      Runtime-verified, including `onDeleteSuggestion`.
- [x] **[P2]** `chrome.tts` → `ExtensionTTS.swift` (AVSpeechSynthesizer): `speak`, `stop`, `pause`, `resume`,
      `getVoices`, `isSpeaking` implemented (180 voices returned in test); `onEvent` (start/end/interrupted/
      paused/resumed) pushed via the event mechanism.
- [x] **[P2]** `chrome.system.cpu` / `system.memory` / `system.storage` → `ExtensionSystem.swift`: `getInfo`
      for all three (processor count / arch / model, physical + available memory, boot-volume capacity).
- [x] **[P2]** `chrome.power` → `ExtensionSystem.swift`: `requestKeepAwake` (system / display) +
      `releaseKeepAwake`, per-extension IOKit power assertions.
- [x] **[P2]** `chrome.userScripts` (MV3) → `WKUserScript` registration: `register`, `unregister`, `getScripts`, `update`
      (`ExtensionContentScripts.swift`). `execute`, `configureWorld` messaging and `runtime.onUserScriptMessage` were added later.
- [x] **[P2]** Firefox `browser.contentScripts` → dynamic content-script registration: `register`, `unregister`
      (also Firefox MV2 `userScripts.register`). Isolated-world scripts get a world per extension without extension APIs.
- [x] **[P2]** `chrome.proxy` → system/proxy config: `settings`, `onProxyError`. (Scope carefully; may be partial.)
      Done (2026-11-17): `fixed_servers` (HTTP / HTTPS CONNECT and SOCKS5, with `bypassList`) and `system`,
      on every website data store through `WKWebsiteDataStore.proxyConfigurations`; Firefox's
      `manual` shape too. Kept across launches.
      Update (2026-12-04): `direct`, `pac_script`, `auto_detect`, SOCKS4, `proxy.onRequest` and `onProxyError` were added
      later through a loopback relay (`ExtensionProxy`); see `TODO_EXTENSIONS.md`.
      Runtime-verified: a dead proxy blocks a new site, clearing it restores direct loads. `onProxyError` and
      proxy sign-in (`webRequest.onAuthRequired`) are inert.
- [x] **[P2]** `chrome.fontSettings` → font prefs: `getFont`, `setFont`, `clearFont`, `getFontList`, `onFontChanged`.
      Done (2026-11-17): the standard family and default / fixed sizes (WebKit private prefs) and minimum
      size (Settings) can be set; WebKit has no accessor for the other generic families, so they report
      their macOS defaults as `not_controllable`. `getFontList` lists system fonts only (pages don't get
      user-installed ones). Runtime-verified: the page font changes live and in new tabs.

## D. [P3] Hard / niche inert namespaces (list for completeness; likely leave as no-ops)

Reviewed 2026-11-17 as no-op stand-ins; most were built afterwards (per-method status is in
`TODO_EXTENSIONS.md`, updated 2026-12-04).

- [x] **[P3]** `gcm`, `instanceID` (push messaging) — done (`ExtensionGCM`).
- [x] **[P3]** `debugger` (attach debugger protocol) — done, CDP subset over WebKit's inspector.
- [x] **[P3]** `pageCapture` (save as MHTML) — done (`ExtensionPageCapture`), repacked from a Web Archive.
- [x] **[P3]** `readingList`, `webAuthenticationProxy` — done (`ExtensionReadingList`, `ExtensionWebAuthn`).
- [x] **[P3]** Firefox `dns`, `captivePortal`, `pkcs11` — done.
- [x] **[P3]** `ttsEngine` (provide TTS voices) — done (`ExtensionTTS`).
- **[WONTFIX]** `enterprise.*`, `loginState`, `documentScan`, `printing`, `vpnProvider`, `wallpaper`,
  `certificateProvider`, `platformKeys` (ChromeOS / enterprise) and Firefox `networkStatus` (privileged).
  Still inert; see "Won't do" in `TODO_EXTENSIONS.md`.

---

## E. [P3] Missing methods/events that throw or never fire

### Undefined → calling throws (NOT covered by the shim)
- [x] **[P3]** `declarativeNetRequest.testMatchOutcome` — absent from WebKit, not stubbed. Add a shim
      stand-in (or implement against the DNR engine) so rule-tester extensions don't crash.
      Done (2026-11-17): resolves `{ matchedRules: [] }` (WebKit can't say which rules match).
- [x] **[P3]** `extension.getExtensionTabs` — absent, not stubbed (legacy). Add inert stand-in.
      Done (2026-11-17): returns `[]` synchronously.
- [x] **[P3]** `declarativeNetRequest` constants (`MAX_NUMBER_OF_DYNAMIC_RULES`, `MAX_NUMBER_OF_REGEX_RULES`,
      `MAX_NUMBER_OF_SESSION_RULES`, …) — define sensible values in the shim.
      Done (2026-11-17): Chrome's published values, plus `DYNAMIC_RULESET_ID` / `SESSION_RULESET_ID`. Runtime-verified.

### Inert events (WebKit lacks them; shim stand-ins never fire)
- [x] **[P2]** `webNavigation.onHistoryStateUpdated` + `onReferenceFragmentUpdated` — SPA / hash navigation.
      Drive from `WKNavigationDelegate` (same-document navigations) in Tab+Web.swift.
      Done (2026-11-17): from `didSameDocumentNavigation` via event push; WebKit's duplicate report for a hash change is
      dropped; `{ url: [UrlFilter] }` listener filters honoured. Runtime-verified (pushState, hash, back ×2).
- [x] **[P2]** `webNavigation.onCreatedNavigationTarget` — window.open / target=_blank. Drive from
      `createWebViewWith` (Tab+Web.swift) / `openNewTabUsing`.
      Done (2026-11-17): from `createWebViewWith`, with `sourceTabId` and `tabId`. Runtime-verified.
- [x] **[P3]** `webNavigation.onTabReplaced` — fires when a tab swaps its backing `WKWebView`.
- [x] **[P3]** `tabs.onZoomChange` — fire from `Tab.setZoom` (Tab.swift:380).
      Done (2026-11-17): from `applyZoom` (also when a site's saved zoom is applied). Runtime-verified.
- [x] **[P3]** `windows.onBoundsChanged` — fire from `windowDidResize` (BrowserWindowController.swift).
      Done (2026-11-17): resize / move, debounced 0.3 s; listeners get `windows.getLastFocused()`.
- [x] **[P3]** `runtime.onSuspendCanceled` / `onUpdateAvailable` / `onBrowserUpdateAvailable` /
      `onUserScriptMessage` / `onUserScriptConnect` — done (see `TODO_EXTENSIONS.md`). `onRestartRequired` is
      ChromeOS-kiosk only (won't do).
- [x] **[P3]** `commands.onChanged` — done (2026-12-10): emitted from `ExtensionCommands.update`/`reset` via event push (`ExtensionCompat.swift`, `ExtensionCommands.swift`). `runtime.onConnectNative` remains inert (native apps initiating a connection to an extension is unsupported on macOS).
- [x] **[P3]** `webRequest.onActionIgnored`, `action.onUserSettingsChanged`,
      `declarativeNetRequest.onRuleMatchedDebug`, `extension.onRequest` / `onRequestExternal` — done.

---

## F. [BUG] Extension-code correctness

- [x] **[BUG]** **Mute lost on sleep/wake** — `Tab.wake()` (Tab.swift:102) re-applies `pageZoom` but not
      `isMuted`. Re-apply mute on wake and after navigation (`_setPageMuted:` is per-page). Also
      `setMuted` (Tab.swift:386) sets `isMuted` then returns early when `webView == nil` without firing
      `tabDidChange` — keep state consistent.
- [x] **[BUG]** **No extension auto-update** — `updateFromStore` (ExtensionManager.swift:603) always
      re-downloads with no version check. Add version comparison + a periodic update check; fire
      `runtime.onUpdateAvailable` when relevant.
      Done (2026-11-17): `Extensions/ExtensionUpdates.swift` asks the Chrome update service (`updatecheck`) / AMO API for the
      latest version, compares numerically, and reinstalls only when newer; checks a minute after launch, then every 5 h.
      The row's menu item is now "Check for Update" (toast when up to date). `onUpdateAvailable` not fired (updates install directly).
- [x] **[BUG]** `chromeDownloadURL` (ExtensionManager.swift:424) hardcodes `prodversion=140.0.0.0` and
      `arch=arm64`. Use a current prodversion and the host's real arch; honour `minimum_chrome_version`.
      Done (2026-11-17): prodversion follows Chrome's four-weekly releases (`chromeProdVersion`), arch is `arm64` / `x86-64`;
      the store download uses the current Chrome UA too.
- [x] **[BUG]** `.zip` Firefox add-ons misdetected — `performInstall` (ExtensionManager.swift:534) keys
      off `.xpi` only. Sniff the manifest (`browser_specific_settings.gecko`) to pick the source/origin.
      Done (2026-11-17): `isGeckoManifest` (also old `applications.gecko`) switches a .zip to the Firefox source.
- [x] **[BUG]** Shim skips HTML pages with no `<script>` tag — `ExtensionCompat.patch`
      (ExtensionCompat.swift:176). Inject before `</head>`/`<body>` as a fallback so every page gets it.
      Done (2026-11-17): `shimInsertionPoint` falls back to `</head>`, `<body`, after the doctype, or the top. Shim level bumped to 3
      so installed extensions are re-patched.
- [x] **[BUG]** `SidePanelManager.open` (SidePanels.swift:154) guard `url(...) != nil || tabOptions[id]?.isEmpty == false`
      can open a panel with no resolvable URL on the current tab. Tighten the condition.
      Done (2026-11-17): only opens if this tab resolves a panel URL, or another open tab has options that resolve one.
- [ ] **[BUG]** `finishInstall` (ExtensionManager.swift:595) hardcoded 800 ms teardown sleep — replace with
      a deterministic wait (completion/callback) to avoid the race on slow machines.
      Looked at 2026-11-17: WebKit has no public signal for the old background worker going away
      (`unload` returns at once; `isLoaded` flips immediately), so there is nothing to wait on yet.
- [x] **[BUG]** Native messaging (NativeMessaging.swift): `send()` silently drops when the process isn't
      running / JSON invalid — surface an error to the extension. Capture stderr for diagnostics.
      Add system-wide Chromium dir to `searchDirectories`.
      Done (2026-11-17): `send` throws (not running / not JSON / too big / write failed); `sendNativeMessage` rejects and ports
      disconnect with the error. Exit status + last stderr line reach the extension; stderr tail is logged. Added
      `/Library/Application Support/Chromium/NativeMessagingHosts`.
- [x] **[BUG]** `handleKeyEvent` (ExtensionManager.swift:847): handle `_execute_page_action`; define
      deterministic precedence when multiple extensions register the same shortcut.
      Done (2026-11-17): `_execute_page_action` runs the action (or toggles the panel); first-installed extension wins.
- [x] **[BUG]** `BrowserState.close` for pinned/favorites (BrowserState.swift:219) resets to `homeURL`
      without notifying extensions — fire a URL change so `tabs.onUpdated` isn't stale.
- [x] **[BUG]** `SocketRelay` (ExtensionManager.swift:907) mutates the extension's *shared* configuration
      preferences (`inactiveSchedulingPolicy`) — copy the configuration so other web views aren't affected.
      Done (2026-11-17): `ExtensionManager.hiddenPageConfiguration` gives socket relay, event relay and offscreen pages
      their own `WKPreferences` (a copied configuration still shares them).
- [x] **[BUG]** Fragile shim markers — module-worker re-patch (`refresh`, ExtensionCompat.swift:214)
      depends on the first 40 bytes + a unique `})();` line. Make the boundary robust (explicit sentinel).
      Done (2026-11-17): module workers carry `// __tuff_compat_start__` / `// __tuff_compat_end__`; old workers still found the old way.

---

## G. [BUG] General app correctness

- [x] **[BUG]** Latent crash — `BrowserState.currentSpace` (BrowserState.swift:81) and `profile(for:)` (:86)
      index `[0]` without an empty guard. Add safe fallbacks.
      Done (2026-11-17): placeholder space/profile before restore; `restore` always leaves at least one profile and space.
- [x] **[BUG]** `closeIdleTabs` (BrowserState.swift:837) doesn't check `tab.isLoading` (unlike
      `sleepIdleTabs`) — a stuck loading tab can be auto-closed. Add the check.
- [x] **[BUG]** `DownloadManager.uniqueDestination` (Stores.swift:273) check-then-use race for concurrent
      same-name downloads; empty filename yields `" 2"`, `" 3"`. Reserve atomically; handle empty names.
- [x] **[BUG]** `FaviconStore.fetchIcon` (Stores.swift:148) uses a separate ephemeral `URLSession`, not the
      tab's profile store — auth-gated favicons fail and per-profile isolation is bypassed. Fetch in-context.
      Done (2026-11-17): still its own cookie-less session, but each request now carries the cookies the page's
      profile store holds for the icon's address (`WKHTTPCookieStore`, RFC 6265 domain / path / secure
      matching), the page's user agent and an origin referrer. Unit-tested; favicons runtime-checked.
- [x] **[BUG]** `WebEngine` sets `developerExtrasEnabled` via KVC without a `responds` guard
      (WebEngine.swift:90, :131) — guard it like the other private prefs to avoid `NSUndefinedKeyException`.
- [x] **[BUG]** `BrowserState.newTab` before restore (BrowserState.swift:172) returns an orphaned `Tab`
      (`browser == nil`, in no space). Queue properly or document the contract.
      Done (2026-11-17): the real tab is returned (owned by the window) and inserted into the current space when `restore` finishes.
- [x] **[BUG]** `Tab.handleLoadFailure` (Tab+Web.swift:135) loads a simulated error page even in extension
      web views where it may not render. Skip/branch for extension pages.
      Done (2026-11-17): extension pages log the failure and keep what's showing.

---

## H. [POLICY] AGENTS.md violations (native dialogs)

- [x] **[POLICY]** `UpdateController.checkForUpdates` (AppDelegate.swift:284) shows a native `NSAlert`
      ("Updates aren't set up for this build") — user-visible via the menu. Replace with a `Prompt` card.
- [x] **[POLICY]** `PromptPresenter.fallbackAlert` (Prompt.swift:126) uses `NSAlert` when no host window
      exists. Rare, but still user-visible — replace or justify per the "developer-only" exception.
      Done (2026-11-17): `NSAlert` removed. The main window is brought back to hold the card; a gone Incognito window answers "no".

---

## I. [VERIFY] Confirm before acting

- [x] **[VERIFY]** **`sidePanel` bypass risk** — the shim installs Tuff's bridge only `if absent(root,'sidePanel')`.
      The WebKit binary contains `sidePanel`/`getLayout`/`setLayout` strings (possibly generic false positives).
      At runtime, check whether WebKit exposes any `sidePanel` object; if it does, Tuff's working bridge is
      bypassed for WebKit's partial one. If so, force Tuff's implementation.
      Checked 2026-11-17 in an extension page: `chrome.sidePanel.open` is the shim's own function, so WebKit
      exposes no `sidePanel` and Tuff's bridge is the one in use. Nothing to change.
- [x] **[VERIFY]** **`devtools_page` / `chrome.devtools.*`** — no host handling exists; binary has
      `inspectedWindow`/`devtools_page` but lacks `getResources`/`setContent`. Confirm whether React/Redux/Vue
      DevTools can work at all; if not, document as unsupported (see J).
      Checked 2026-11-17 (new `inspect` debug command opens Web Inspector): WebKit loads an extension's
      `devtools_page` when Web Inspector opens, with no Tuff code needed. It provides
      `devtools.inspectedWindow.eval` / `reload` / `tabId`, `devtools.panels.create` / `themeName` /
      `onThemeChanged`, and `devtools.network`. Missing: `inspectedWindow.getResources`, `panels.elements` /
      `sources` sidebars and `openResource`. So DevTools that only add a panel and `eval` in the page can work;
      ones needing the Elements sidebar won't fully work. Not tried with React / Vue DevTools themselves.
      Update (2026-12-04): `getResources`, the elements / sources sidebars and `openResource` were added since
      (`ExtensionDevTools`); still not tried with React / Vue DevTools.
- [x] **[VERIFY]** Re-confirm any "inert" namespace before implementing it — generic binary strings
      (`notifications`, `downloads`, `cpu`, `search`, …) false-positive; trust distinctive camelCase API
      identifiers and a runtime `typeof chrome.X` check in an extension page.
      2026-11-17: done for this batch. Every namespace added here was checked to be absent at runtime first
      (the shim only fills in names WebKit leaves undefined).

---

## J. [WONTFIX] Fundamental WebKit limitations (document, don't fight)

- [x] **[WONTFIX → partly done]** `webRequestBlocking` — WebKit reports requests to extensions only after they are
      sent, and has no hook to hold one. Tuff now handles blocking `onBeforeRequest` / `onBeforeSendHeaders` /
      `onHeadersReceived` / `onAuthRequired` and Firefox's `filterResponseData` itself for navigations and in-page
      `fetch` / `XMLHttpRequest` (`ExtensionWebRequestBlocking`); other subresources are not held. Ads are covered
      by Tuff's built-in blocker (`Web/ContentBlocker.swift`). Open correctness gaps are in section L.
- [x] Private browsing: Incognito windows (⇧⌘N). Extensions don't run in them (`isPrivate` stays false for the main window).
- [ ] **[WONTFIX]** No Widevine (FairPlay only) — document.
- [ ] **[WONTFIX]** Single browser window — `windows.*` semantics are inherently limited; document what
      "window" means in Tuff (see A window-adapter items for the feasible subset).

---

## K. [FEATURE] Missing browser features (2026-11-16 audit)

Things Safari / Chrome / Arc users expect that Tuff doesn't have yet. The bugs and security
problems from the same audit are fixed (see BUGS.md).

### Calls, media and full screen
- [x] **[P1]** **"{site} is in full screen" banner.** When a page goes full screen (a YouTube or
      Netflix video), show a small card at the top: the site's name and "Press Esc to exit full
      screen", fading after a few seconds, as Chrome and Safari do. Drive it from KVO on
      `WKWebView.fullscreenState`; reuse the toast/card look (no `.shadow`, see AGENTS.md).
      Done (2026-11-17): `Window/FullScreenBanner.swift` — a click-through panel over WebKit's full-screen window (the
      browser window isn't visible then), 3.5 s. Runtime-verified via `fsbanner` (shown, then faded).
- [x] **[P1]** **Screen sharing (`getDisplayMedia`).** Nothing handles it, so "Present" in Meet,
      Zoom and Teams fails. Needs WebKit's display-capture permission delegate (private
      `_webView:requestDisplayCapturePermissionForOrigin:…` and the screen-capture preference)
      plus a `SitePermissionKind.screen` and a card.
      Done (2026-11-19): `Tab+Web` answers WebKit's display-capture question with the permission card
      (`SitePermissionKind.screen`, asked every time, never remembered); after Allow, macOS's own
      screen / window picker opens. Runtime-verified up to the picker.
- [x] **[P1]** **Camera / microphone in-use indicator** on the tab row (and horizontal tab), with a
      click to stop: observe `cameraCaptureState` / `microphoneCaptureState`, stop with
      `setCameraCaptureState(.none)` / `setMicrophoneCaptureState(.none)`.
      Done (2026-11-17): `CaptureIndicator` (sidebar rows, split halves, horizontal tabs); its menu pauses / resumes / stops;
      also in the tab's context menu. Not exercised with a real camera here.

### Sign-in and passwords
- [ ] **[P1]** **Passkeys / WebAuthn.** Third-party WKWebView browsers need Apple's
      `com.apple.developer.web-browser.public-key-credential` entitlement (Developer ID + a request
      to Apple). Without it passkeys and security keys fail on most sites. Test on webauthn.io.
      2026-11-19: until then `Web/Passkeys.swift` stops WebKit claiming passkey support
      (`getClientCapabilities`), which sent sign-in pages into a redirect loop. Passkey extensions
      (1Password) still work. Remove nothing when the entitlement arrives: the script turns itself off.
- [x] **[P1]** **Password saving and autofill.** Nothing built in (HTTP sign-in is `.forSession`
      only); today it's extensions (1Password, Bitwarden). Either a Keychain-backed store with a
      save card and fill-on-focus, or document the extension route in onboarding.
      Done (2026-11-19): `Passwords/`. Encrypted per-profile store (key in a file, not the keychain: ad hoc
      signing would make the keychain ask after every update), save / update card after a sign-in, suggestion
      list under the field (↓ ↑ ↩ Esc), strong passwords for sign-up forms, HTTP sign-in prefill, Settings →
      Passwords (Touch ID / Mac password to show, copy, edit or export; CSV import / export). Runtime-verified.

### Privacy and site controls
- [x] **[P1]** **"Pop-up blocked" indicator.** With Block pop-ups on, blocked `window.open`s vanish
      silently. Show an icon in the address pill with "Allow pop-ups from {site}" (per-site
      setting already exists in `SiteSettings`).
      Done (2026-11-17): `Web/PopupBlocker.swift` notices `window.open` returning null; the pill shows a button listing
      them (open one, "Always Allow Pop-ups from {site}", Dismiss). Cleared on navigation. Runtime-verified.
- [x] **[P2]** **Per-site website data.** Remove one site's cookies and storage (Settings → Websites
      and the page menu), and clear by time range (last hour / today / all). Today it's "Remove
      All" only.
      Done (2026-11-17): Settings → Privacy → Website data has "Remove recent data" (hour / today / 7 days / 4 weeks) and a
      searchable "Data by site" list; page menu → Site Settings has "Clear Website Data…". All behind Prompt cards.
- [x] **[P2]** **List "open in app" answers** ("Always allow {site} to open {App} links",
      `ExternalAppLinks`) in Settings → Websites, each removable. Today only "Forget All" clears them.
      Done (2026-11-17): "Links that open apps" group, with the app's name.
- [x] **[P2]** **HTTPS-first mode:** try https for every site, with a warning page before falling
      back to http. `upgradeKnownHostsToHTTPS` only covers sites WebKit knows support it.
      Done (2026-11-19): `Web/HTTPSUpgrade.swift`. "Upgrade to HTTPS" tries https for every site and falls
      back quietly; "Always use secure connections" shows a warning page with "Continue to Site" (until
      quit). Local / intranet names and IPs are left alone. Runtime-verified (`https` debug command).
- [ ] **[P3]** Web Push (notifications only arrive while Tuff is running).

### History, search and tabs
- [x] **[P2]** **History keeps one entry per page** (last visit only), so a page seen yesterday and
      today shows under today only. Keep a per-visit log.
      Done (2026-11-18): visit dates persist alongside each page; History shows one row per visit, date-range
      deletion preserves other visits, and `history.getVisits` returns them. Unit-tested and runtime-verified.
- [x] **[P2]** **History per profile.** School's command bar suggests Home's history today.
      Done (2026-11-18): entries, imports, suggestions, top sites and extension APIs are profile-scoped;
      existing history moves to the original profile. Runtime-verified with an empty School space.
- [x] **[P2]** History menu: **Recently Closed** and **recent pages** submenus.
      Done (2026-11-17): `App/HistoryMenu.swift` fills them as the menu opens (⌘-choose opens in a new tab). Runtime-verified.
- [x] **[P2]** Command bar **zero state** (⌘T on an empty field: top sites, recent tabs) and
      **Paste and Go** in the address pill's menu.
      Done: Paste and Go (2026-11-17) in the address bar's right-click menu and Edit menu; zero state
      (2026-11-18) shows recent tabs and this profile's top sites, with Return activating the selection.
- [x] **[P2]** **Translate page** (Apple's Translation framework).
      Done (2026-11-19): `Web/PageTranslation.swift`, page menu and View menu. On this Mac when the language is
      installed; otherwise a card asks to download it or use Google Translate (keyless endpoint; Settings →
      Privacy → Translation can remember the choice; Incognito always asks). Follows the tab to further pages in
      the same language. Google path runtime-verified; the on-device path stops at macOS's download sheet here.
- [x] **[P3]** Per-site user agent; text-only zoom. ⌥-click a link to download it done (2026-11-18).
      Done (2026-12-10): added per-site user agent (`SiteSettings.Entry.userAgent` / `customUserAgent`, applied in `Tab.wake` and `Tab+Web.swift`, configurable in `SiteSettingsPanel` and `SiteDetailPage`) and text-only zoom (`AppSettings.advanced.textOnlyZoom` via WebKit `_setTextZoomFactor:`, toggled in `View → Zoom Text Only` and Settings → Websites). Tested in `P3Tests`.
- [ ] **[P3]** A quick "save for later" / bookmarks manager (favourites and pinned tabs cover most of it).

### Quality
- [x] **[P2]** **Accessibility.** One `accessibilityLabel` in the whole UI; the 42 `IconButton`s
      only have tooltips, so VoiceOver reads symbol names. Label icon buttons, tab rows, tiles.
      Done (2026-11-17): `IconButton` / `PillButton` read their tooltip (minus the shortcut); tab rows, split halves,
      horizontal tabs and favourite tiles read title + state (playing, muted, camera, loading, unloaded) and are selectable.
- [x] **[P2]** **Unit tests.** No test target. Start with `BrowserState.resolve`, `Tab.samePage`,
      `Tab.zoomStep`, `AdvancedSettings.currentMajorVersion`, `SitePermissions.decision`.
      Done (2026-11-17): `TuffBrowserTests` target, `make test`. Expanded on 2026-11-18 to 54 tests covering
      the CDL handoff's permission, metadata, download, torrent, extension, cookie and browser regressions. The host app
      opens no window and loads no profile under XCTest. 2026-11-18: added `SitePermissions.decision`, per-visit /
      per-profile history and extension-download destination coverage.
- [ ] **[P3]** Localization (no strings are localizable yet).

---

### Suggested order of attack
1. **Section A** (P0 host-adapter methods) — small, self-contained, immediately fixes real APIs.
2. **Section F mute bug + Section H policy** — quick correctness/rule wins.
3. **Section B** (P1 namespaces) — biggest functionality payoff; history/downloads/notifications/identity/offscreen first.
4. **Section E** webNavigation SPA events, then **C**, then the rest.
5. Keep **I (verify)** ahead of any sidePanel/devtools work.

---

## L. Deep browser audit (2026-11-25)

Code-supported findings from the full-browser audit. `make test` passed 177 tests, but the cases
below were not covered; most still need an interactive regression check as well as a unit test where
practical. Priorities here are proposed, not release commitments.

### Security and privacy

- [x] **[BUG][P0]** **Password autofill crosses shared-hosting tenants.** `PasswordStore.logins(for:)`
      uses the display-oriented `URL.hostParts.domain`, so `alice.github.io` and `bob.github.io` both
      count as `github.io` (likewise Blogspot and other shared suffixes). Use a security-correct site
      definition, ideally the Public Suffix List including private suffixes, before offering or filling a
      sibling-domain login (`Passwords/PasswordStore.swift`, `Support/Utilities.swift`).
      Done (2026-11-26): `Support/PublicSuffix.swift` reads the bundled Public Suffix List (ICANN + private, `Resources/public_suffix_list.dat`, refresh with `scripts/update-public-suffixes.sh`); `logins(for:)` and `ExtensionCookies.registrableDomain` use it. IDN suffixes only match in their Unicode form (punycode hosts fall back to the one-label default). Tested in `PasswordStoreTests`.
- [x] **[BUG][P0]** **Extension cookie compatibility weakens SameSite globally and permanently.**
      `ExtensionCookieAccess` removes SameSite from persistent cookies in every profile, affecting normal
      pages too, and unloading an extension never restores the original cookies. Replace the global cookie
      rewrite with an extension-context-only network exception; at minimum track and restore originals and
      reject public-suffix-wide matches (`Extensions/ExtensionCookieAccess.swift`).
      Done (2026-12-04, the "at minimum" part): each loosened cookie's SameSite is kept in `extension-cookie-samesite.json` (backed up with extensions) and put back when no loaded extension pairs its site; public-suffix patterns (`*.github.io`) pair nothing. WebKit still has no extension-only exception, so while an extension is loaded the change applies in every tab. Not checked interactively.
- [x] **[BUG][P0]** **Iframe WebRequest redirects/header edits navigate the main tab.** The navigation
      delegate handles subframe decisions with `webView.load`, which targets the main frame. Add a real
      frame-scoped redirect/header path or leave such subframe requests unmodified rather than replacing the
      visible page (`Web/Tab+Web.swift`, `Extensions/ExtensionWebRequestBlocking.swift`).
      Done (2026-11-26): a frame's `redirectUrl` from `onBeforeRequest` sends that frame there (`location.replace` in the target frame, Tuff's content world); header edits and `onHeadersReceived` redirects / response filters on frames leave the frame's request unmodified instead of replacing the page. Not checked interactively.
- [x] **[BUG][P0]** **Downloads are not bound to their originating profile/window.** Add-by-URL uses the
      last Incognito window's store; restored retries use the current/shared profile when the weak original
      store is gone. Persist profile/window ownership and use the requesting window's store, never a normal
      store as an Incognito fallback (`Downloads/TurboDownloads.swift`, `Model/DownloadPersistence.swift`).
      Done (2026-12-04): add-by-URL and "Download again" use the asking window's store; items remember their profile (`DownloadItem.profileID`, saved). Retry / resume use `DownloadManager.store(for:)`: an Incognito item whose store is gone fails ("Its Incognito window has closed") instead of using a normal store; a deleted profile's gets an empty store.
- [x] **[BUG][P0]** **Response filtering refetches with unsafe cookie and request semantics.** Filtered
      documents are requested twice, POST becomes GET, host-only cookies can go to subdomains, cookie paths
      use raw prefix matching, and `URLSession.shared` adds an out-of-profile cookie jar. Reuse
      `FaviconStore.cookies`, disable ambient cookies, and avoid or strictly bound the duplicate fetch
      (`Extensions/ExtensionWebRequestBlocking.swift`).
      Done (2026-12-04): refetched only for a GET main-frame navigation (others are shown unfiltered), through an ephemeral session with no cookie jar / cache / credentials that never follows redirects, with cookies from `FaviconStore.cookies`, a 32 MB cap, and the response's `Set-Cookie` stored in the tab's store. The second request itself remains (WebKit gives no access to the body). Not checked interactively.
- [x] **[BUG][P1]** **Identity accounts leak between extensions.** `ExtensionIdentity.accounts` and its
      getters/events are global, while tokens are per extension. Scope accounts and sign-in events to their
      owning extension; enforce `identity.email` where Chrome requires it
      (`Extensions/ExtensionIdentity.swift`, `Extensions/ExtensionAPIs.swift`).
      Done (2026-11-26): accounts are kept per extension, `onSignInChanged` goes only to the owner, and `getProfileUserInfo` returns empty fields without `identity.email` in `permissions`.
- [x] **[BUG][P1]** **Native OAuth responses lack request binding and strict callback validation.** Add and
      verify a cryptographically random `state`; require the exact HTTPS `chromiumapp.org` callback origin
      and expected path rather than checking only `url.host` (`Extensions/ExtensionIdentity.swift`).
      Done (2026-11-26): `getAuthToken` sends a 256-bit random `state` and refuses a response without it; `AuthFlow` completes only on `https://<id>.chromiumapp.org` (default port, no user info; path `/` for `getAuthToken`) and fails on any other address at that host.
- [x] **[BUG][P1]** **Incognito-scoped content rules apply to normal windows and survive cleanup.** Images,
      cookies, clipboard and auto-verify merge Incognito entries into rule sets installed everywhere, and
      `forgetIncognito()` does not rebuild them. Maintain separate per-controller rule sets and synchronously
      remove Incognito overlays on last-window close (`Web/SiteSettings.swift`).
      Done (2026-12-04): `SiteSettings` keeps a rule list and scripts per kind of window (`Installed`); `WebEngine` attaches Incognito web views to their own set, and `forgetIncognito()` rebuilds it. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Notification close/tag routes are not frame/origin isolated.** Restrict close to the
      creating frame and permission origin; key tags by full origin rather than host so schemes/ports cannot
      overwrite each other's notification route (`Web/WebNotifications.swift`).
      Done (2026-11-26): page IDs are random per frame and `close` must come from the same web view and origin; tags are keyed by full origin. Not checked interactively.
- [x] **[BUG][P1]** **Turbo downloads can send a full cross-origin/downgrade Referer.** The fallback uses the
      page's complete URL, including path/query, without its referrer policy. Reuse the page request's policy
      and never invent an HTTPS-to-HTTP referrer (`Downloads/TurboDownloads.swift`).
      Done (2026-11-26): the Referer is what WebKit sent (none if it sent none); the page's address is only a stand-in without a request. Both go through `DownloadManager.referrer(from:to:)` (strict-origin-when-cross-origin against the final address). Tested in `TuffBrowserTests`.
- [x] **[BUG][P2]** **Incognito zoom is not cleared with the Incognito session.** Add `SiteZoom` cleanup to
      the last-Incognito-window path and apply existing levels to new windows without inheriting changes from
      a previous session (`Model/SiteZoom.swift`, `App/AppDelegate.swift`).
      Done (2026-11-26): `SiteZoom.forgetIncognito()` runs with the other Incognito cleanup when the last Incognito window closes; new Incognito windows already start from the saved levels.
- [x] **[BUG][P2]** **Pending permission prompts compare only host.** Cancel on scheme or port changes too;
      otherwise a stale card answers the old document's request after an origin transition
      (`Web/Tab+Web.swift`).
      Done (2026-11-26): `PermissionRequest.pageOrigin` records the page origin; the card goes away when scheme, host or port changes.
- [x] **[BUG][P2]** **Retry helper web views pin data stores forever.** Release helpers on Incognito close
      and profile deletion so in-memory data is dropped and persistent profile stores can actually be removed
      (`Model/DownloadPersistence.swift`, `Support/Utilities.swift`).
      Done (2026-12-04): `DownloadManager.releaseHelpers` drops non-persistent stores' helpers with the last Incognito window and a profile's helper in `DataStores.removeStore` (one still running a download is kept).

### Downloads, persistence and Sync

- [x] **[BUG][P0]** **Sync acknowledges omitted/rejected uploads as successful.** `SyncStorage.upload`
      silently filters oversized records, truncates the total, and only logs per-record failures; callers then
      advance mirrors and clear tombstones. Return per-record failures, retain unsynced state, and surface an
      error instead of reporting a clean sync (`Sync/SyncStorage.swift`, `Sync/SyncManager.swift`).
      Done (2026-11-26): `SyncStorage.upload` returns `UploadResult` with the records the server refused or that were too big; more than `maxTotalRecords` go in further batches instead of being cut off (`SyncStorage.plan`, tested in `SyncTests`). Each engine leaves failed records unsynced (mirror reset to the server's record, history GUIDs / tombstones kept, a spaces digest nothing matches) so the next sync sends them again, and the run ends with `SyncError.partialUpload`, shown in Settings → Sync. Not checked against a server that refuses records.
- [x] **[BUG][P0]** **Clearing a restored failed overwrite can delete the original file.** Persist enough
      partial-file/overwrite state to distinguish a pre-existing destination from an incomplete download;
      never remove the destination merely because restored `resumeData` exists (`Model/Stores.swift`,
      `Model/DownloadPersistence.swift`).
      Done (2026-11-26): the saved list keeps `partialFile` and `incompleteAtDestination`; the destination is deleted only when the unfinished download was writing to it, and never for entries from older lists. A resumed overwrite after a relaunch now also replaces the file when it finishes. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **Cancelled downloads can restart after asynchronous cookie lookup.** Add generation /
      cancellation checks before every delayed `start`, and coalesce repeated Resume calls so only one transfer
      can own an item (`Downloads/TurboDownloads.swift`, `Model/Stores.swift`).
      Done (2026-11-26): every engine start waits in `startWithCookies`, which only starts the latest request (`startGeneration`) if nothing paused, cancelled or removed the item meanwhile; Resume while one is pending does nothing more. Not checked interactively.
- [x] **[BUG][P1]** **Password writes are not drained before quit or backup.** Add a synchronous flush and
      use it in `applicationWillTerminate` and `BackupBuilder.create`; otherwise the latest login can be lost
      or omitted while the backup summary counts it (`Passwords/PasswordStore.swift`, `App/AppDelegate.swift`,
      `Backup/Backup.swift`).
      Done (2026-11-26): `PasswordStore.flush()` in `applicationWillTerminate` and `BackupBuilder.create`.
- [x] **[BUG][P1]** **Session-only cookie cleanup is inaccurate and unawaited.** Scheme/port-specific rules
      are tested against an HTTPS default-port probe, and asynchronous deletes start during termination
      without completion. Match cookie origins correctly and defer final quit until deletion finishes, with a
      bounded fallback (`Web/SiteSettings.swift`, `App/AppDelegate.swift`).
      Done (2026-12-04): a cookie's origin is `https` if Secure, else `http`, default port (as Chrome); the most specific site rule decides. Quitting waits for the deletes (`clearSessionCookiesThenQuit`, at most 3 s); logout / shutdown still only start them. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **`chrome.downloads.download` ignores `method`, `headers` and `body`.** Carry them into
      `DownloadInitiator` and its redirect/retry behavior, or reject unsupported options rather than silently
      issuing a GET (`Extensions/ExtensionDownloads.swift`).
      Done (2026-12-04): `ExtensionDownloads.request` builds the request (GET / POST, Chrome's forbidden headers refused, body only with POST). Such downloads aren't handed to the multi-connection engine and Retry is off for them (`DownloadItem.retryable`, saved). Tested.
- [x] **[BUG][P1]** **Date-range history deletion never reaches Sync.** Track deleted visits/pages and upload
      the corresponding record changes or tombstones; keep the documented special case that Clear All does
      not erase other devices (`Model/Stores.swift`, `Sync/SyncManager.swift`).
      Done (2026-12-04): `deleteRange` and `deleteVisit` post `pagesRemoved` for pages that went (tombstones) and `visitsRemoved` for ones that lost visits, which Sync uploads again with what is left. Clear All still doesn't touch other devices. Not checked against a server.
- [x] **[BUG][P1]** **Extension erasure bypasses incomplete-file cleanup.** Route single and bulk erase through
      the same cleanup as the downloads page so failed resumable downloads do not orphan `.tuffpart` / WebKit
      partial files (`Extensions/ExtensionDownloads.swift`, `Model/DownloadPersistence.swift`).
      Done (2026-12-04): `downloads.erase` goes through `DownloadManager.remove`, like the downloads page.
- [x] **[BUG][P2]** **Backup omits extension session values.** Add `extension-session-values.json` to the
      extension item, flush its debouncer before packing, and cover it with a backup round-trip test
      (`Backup/Backup.swift`, `Extensions/ExtensionSessionValues.swift`).
      Done (2026-11-26): in `BackupItem.extensions.paths`, flushed before packing. Only a paths test so far, not a full round trip.
- [x] **[BUG][P2]** **Restored tabs load before restored cookies.** Stage cookie application before waking
      restored web views, or reload affected tabs after installation, so the first request is not logged out or
      made with stale cookies (`App/AppDelegate.swift`, `Backup/Backup.swift`).
      Done (2026-12-04): once `applyPendingCookies` has put cookies back, awake web tabs are reloaded.
- [x] **[BUG][P2]** **Session save errors are suppressed and `didSave` is premature.** Propagate/log write
      failures, post the notification only after a successful asynchronous write, and keep a recoverable copy
      when saving fails (`Model/BrowserState.swift`).
      Done (2026-11-26): write errors are logged, `didSave` is posted after the write succeeds, and a failed save shows a toast once until a save works again. The atomic write leaves the last good `session.json` in place.
- [x] **[BUG][P3]** **History import reports candidates rather than actual additions.** Use the return value of
      `HistoryStore.merge` so repeat imports report zero new pages instead of the source page count
      (`Model/BrowserImport.swift`).
      Done (2026-11-26).

### Extensions and navigation correctness

- [x] **[BUG][P1]** **Most modified response headers have no effect.** The unfiltered navigation path only
      honors modified Content-Disposition. Apply supported headers to the actual response or explicitly report
      them as ignored instead of claiming full `responseHeaders` support
      (`Extensions/ExtensionWebRequestBlocking.swift`).
      Done (2026-12-04): on navigations, added `Set-Cookie` values are stored and a changed `Content-Type` refetches a GET document and shows it as that type, besides `Content-Disposition`; anything else is logged as ignored (`navigationHeaderEffects`, tested). In-page `fetch` / XHR already applied every header.
- [x] **[BUG][P1]** **External messaging retains closed web views and stale held events.** Add tab/navigation
      cleanup for page ports, use weak endpoints where appropriate, bound held queues, and remove held work
      when its request times out (`Extensions/ExtensionExternalMessaging.swift`,
      `Extensions/ExtensionEventPush.swift`, `Extensions/ExtensionManager.swift`).
      Done (2026-12-04): page ports hold their web view weakly and close (target gets `onDisconnect`) when the tab's web view is torn down or commits a new document; held events are capped at 100 per extension, and a held message / connect is dropped when its request ends or its port closes. Tested for the queue.
- [x] **[BUG][P1]** **Extension/web-view transitions replay requests incorrectly.** `moveToNewWebView` wakes
      into an automatic GET before starting a POST/body request, and custom GET headers are dropped. Build the
      replacement view without autoloading, then issue exactly one original request (`Model/Tab.swift`).
      Done (2026-12-04): `wake(loading:)` sends the original request (method, body, headers) as the new view's only load.
- [x] **[BUG][P1]** **Native menu calls bypass permission checks.** Require `menus` / `contextMenus` for
      registration and override bridge calls instead of exempting the whole namespace; verify by calling the
      bridge directly without the permission (`Extensions/ExtensionAPIs.swift`,
      `Extensions/ExtensionMenus.swift`).
      Done (2026-12-04): the `menus` bridge and `menus.*` events need `menus` or `contextMenus` (`ExtensionAPIPermissions.granted`). Tested on the policy, not by calling the bridge from a real extension.
- [x] **[BUG][P2]** **Bookmark identity lowercases the entire URL.** Preserve case in paths, queries and
      fragments; normalize only components whose semantics are case-insensitive, with migration/deduplication
      tests (`Model/Bookmarks.swift`).
      Done (2026-11-26): only scheme and host are lowercased. Keys are never stored, so nothing to migrate. Tested in `BookmarkTests`.
- [x] **[BUG][P2]** **Notification permission is cached indefinitely in a page.** Invalidate the JS cache when
      site settings change (or query current native state for each request) so Allow/Deny changes do not require
      a reload (`Web/WebNotifications.swift`).
      Done (2026-11-26): the page script reads it again once it is over a second old.
- [x] **[BUG][P2]** **An Incognito site override snapshots unrelated normal settings.** Store only fields
      actually overridden in Incognito rather than copying the complete normal entry, so later normal changes
      continue to inherit (`Web/SiteSettings.swift`).
      Done (2026-12-04): Incognito entries hold only the fields changed there and fill the rest from the normal entry (`Entry.filling`). In the page menu's Site Settings, Incognito's "Default" now means what normal windows use. Tested.
- [x] **[BUG][P3]** **Password Never Save is global across profiles.** Key the never list by profile as well as
      origin, with a migration policy for existing entries (`Passwords/PasswordStore.swift`).
      Done (2026-11-26): entries are `NeverSave` (origin + profile) and Settings lists the selected profile's. Migration: entries from older vaults have no profile and keep applying to every profile; they move with `moveAll` when a profile is deleted. Tested in `PasswordStoreTests`.

### Performance and verification

- [x] **[BUG][P2]** **Live favicon uses a document-wide MutationObserver before DOMContentLoaded.** Restrict
      observation to the head as the performance guidance requires, including early document construction, and
      measure a mutation-heavy page before/after (`Web/LiveFavicon.swift`).
      Done (2026-11-26): only `<head>` is ever watched; until it exists, the document and `<html>` are watched for direct children only. Not measured on a mutation-heavy page.
- [x] **[VERIFY]** **A main-frame download may still leave the file URL pinned to the tab.** Exercise a real
      download while logging `tab.url`, `webView.url` and the back/forward current item. The early return when
      the current item equals `tab.url` could preserve a re-downloading address on wake/relaunch
      (`Web/Tab+Web.swift`).
      Checked (2026-12-04) with a debug build and a local server (`taburl` in `TUFF_DEBUG_SCRIPT`): after clicking a file link, loading a file address in the tab, and opening one in a new tab, the tab, its web view and the history all keep the page's address, and the new tab closes. The early return only fires when the address is already right. Nothing to fix.

### Additional feature gaps

Already tracked above: native passkeys, Web Push while closed, per-site user agent, text-only zoom,
localization, the single-normal-window model, Widevine, and a bookmark manager.

- [x] **[P1]** **Import browser bookmarks into `BookmarkStore`.** The importer currently creates a new space
      of pinned tabs, so imported pages do not appear in the bookmarks bar, star, or bookmark search. Preserve
      folders and avoid duplicate pinned-tab imports (`Model/BrowserImport.swift`).
      Done (2026-12-04): `BrowserImporter.merge` puts the bar's bookmarks on the bar and each other collection in a folder at its end; pages already bookmarked are skipped and same-named folders merged, so importing again adds nothing. No more bookmarks space. Tested, and checked with a real Zen profile (183 bookmarks, then 0 on the second import).
- [x] **[P2]** **Offer password/cookie import from other browsers.** Automatic import currently covers only
      history, bookmarks and spaces; document platform restrictions and retain CSV password import as a
      fallback (`Model/BrowserImport.swift`).
      Done (2026-12-10): added automatic Firefox/Zen cookie import (`cookies.sqlite` via `SQLiteCopy`), Netscape `cookies.txt` file import, direct CSV password import on `ImportPage`, and documented macOS Keychain/container restrictions in `BrowserImport.swift` and `ImportPage.swift`. Tested in `P2Tests`.
- [x] **[P2]** **Allow explicitly approved extensions in Incognito.** Extensions currently have no Incognito
      opt-in path; add per-extension consent with isolated storage/events rather than exposing private windows
      implicitly (`Model/BrowserState.swift`, `Web/WebEngine.swift`).
      Done (2026-12-10): wired per-extension `allowIncognito` end-to-end with dedicated private `BrowserWindowAdapter` registration, gated `openWindowsFor` / `focusedWindowFor` / `actions` / `contextMenuItemsByExtension` / `ExtensionContentScripts.attach(incognito: true)` strictly to `hasAccessToPrivateData` contexts, and kept unapproved extensions isolated. Tested in `P2Tests`.

---

## M. Six-reviewer audit (2026-12-10)

Six reviewers read the code: core browser, torrent engine, the other data subsystems, extensions and
web-facing security, performance, and features. **Static review only: nothing was built or run, so
nothing here has been reproduced in the app.** Read the code again before fixing, and add a test or a
debug-script check with each fix.

- "Checked" at the end of an item means the code behind it was read a second time. **[VERIFY]** means
  the reviewer rated it likely or unsure: confirm it first.
- **[PERF]** items are estimates. None was measured; each says how to measure it.
- Line numbers are as of 2026-12-10 and will drift.
- Effort for bugs and performance: S under an hour, M a few hours, L a day or more. For features: S a
  day or less, M several days, L weeks.

**Do first:** the five P0 extension items, the µTP flood, restore-then-Sync, the shared `.tuffpart`,
and the stuck card.

### Extension security

- [x] **[BUG][P0]** **`contentScripts.register` needs no permission and ignores host access.**
      `ExtensionAPIPermissions.required` has no entry for `contentScripts`, and the `matches` go straight
      into a `WKUserScript` on every normal-window page configuration. They are never intersected with the
      extension's host permissions or its per-site access (`record.access` / `allowedSites`). An extension
      with no permissions at all can run script in the main world of every site. `userScripts.register` /
      `update` need `userScripts` but skip the host check too. The patterns may also accept `tuff://*/*`
      (WebCore's `UserContentURLPattern`; not confirmed), which would put script on `tuff://downloads`.
      Fix: require a permission; drop any pattern the context has no access to, at registration and again
      at injection; allow only http, https and file. Effort M. Checked (permission table and routing).
      (`Extensions/ExtensionAPIs.swift:60, 469`, `Extensions/ExtensionContentScripts.swift:528, 627`,
      `Web/WebEngine.swift:360`)
      Done (2026-12-10): added `contentScripts` to `ExtensionAPIPermissions` (`scripting` on MV3; MV2 requires granted host permissions), intersected `contentScripts` / `userScripts` `matches` against `context.currentPermissionMatchPatterns` and `record.access` / `allowedSites` / `fileAccess` (allowing only `http`, `https`, `file`, guarding injected scripts by protocol, and refreshing on `attach` and `WKWebExtensionContext` match-pattern notifications), scoped `contentScripts.unregister` to the owning extension, and blocked `tuff://` in `userScripts.execute`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **`devtools.*` bridge calls have no permission or caller check.** `devtools` isn't in
      the permission table and nothing checks who is calling. From any extension context,
      `getResourceContent` fetches with `credentials: 'include'` in the page world of any tab (or returns
      the page's `outerHTML`), `getResources` lists its URLs, `getHAR` gives its network log and
      `setResourceContent` injects CSS. Fix: accept these calls only from that extension's open devtools
      page for the inspected tab, and require host access to the tab's address. Effort S–M. Checked.
      (`Extensions/ExtensionAPIs.swift:872-920`, `Extensions/ExtensionDevTools.swift:383, 753`)
      Done (2026-12-10): `ExtensionDevTools.authorize` requires a `devtools_page` in the manifest, a visibly open Web Inspector on the tab, and host access (never `tuff://` or private tabs) for all `devtools.*` bridge routes and `devtools.*` event subscriptions; `getResourceContent` / `openResource` also restrict resource URLs to `http`/`https`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **Response filters attach to any request ID.** `attachResponseFilter(requestID:)`
      doesn't check that the extension was told about that request or has access to its address, and IDs
      are a counter (`tuff-wr-N`). A filter attached ahead of time is enough to trigger the cookie-carrying
      refetch of a main-frame GET: the body goes to the extension, and "replace" rewrites the page.
      Listener registration isn't host-checked either. Fix: record which extension was notified of each
      ID and accept an attach only from it, with `hasAccess(url)`; use random IDs. Effort S.
      (`Extensions/ExtensionAPIs.swift:856`, `Extensions/ExtensionWebRequestBlocking.swift:211, 405, 459, 517`)
      Done (2026-12-10): request IDs are now UUID-based (`tuff-wr-<uuid>`), `notifiedRequests` records which extensions were notified for each request (with URL and tab), and `attachResponseFilter` rejects unknown/cross-extension IDs or missing `hasAccess`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **`chrome.debugger` checks access only at attach.** After attaching to one allowed
      tab, `Page.navigate` goes to any site and `Runtime.evaluate` reads it (Chrome detaches). It can also
      navigate to `tuff://downloads` (allowed because Tuff started the load: `Tab.load(byExtension:)` sets
      `internalPageLoad`) and post `dl.setting {key:'folder'}` and `dl.add` there: any address saved into
      any folder with no prompt, a LaunchAgent for example (that last step wasn't traced). `tuff://history`
      is readable the same way. `debugger` is also missing from `permissionDescriptions`, so the install
      card never mentions it (checked). Fix: before every command, check `hasAccess` on the tab's current
      address and that it isn't `tuff://`; detach with `target_closed` when the tab navigates somewhere
      not allowed; refuse `Page.navigate` to non-web schemes; add "debugger" to the install summary.
      Effort S–M. (`Extensions/ExtensionDebugger.swift:130, 412, 458, 785`, `Model/Tab.swift:862`,
      `Web/Tab+Web.swift:232`, `Extensions/ExtensionManager.swift:1007`)
      Done (2026-12-10): `ExtensionDebugger.verifyAccess` checks `canAccess` on `webView.url`, `tab.url`, and `pendingURL` before every `sendCommand` and detaches with `target_closed` if disallowed; `pageCommitted` detaches on `tuff://` or disallowed commits; `Page.navigate` allows only `http`, `https`, and `about:blank` with host access; added `debugger` to `ExtensionManager.permissionDescriptions`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **Theme install uses the package's Gecko ID as a folder name.** `management.install`
      takes `geckoID(from:)` unvalidated into `extensionsDirectory.appendingPathComponent(id)`, then
      `removeItem`, then `moveItem`. An ID of `.` deletes every installed extension; `../../…` deletes a
      folder elsewhere and replaces it; an installed extension's ID overwrites that extension. All behind
      one click on a harmless-looking "Install theme" card. `http:` and `file:` addresses are accepted and
      the hash is optional. Fix: always use a `generatedID` for the folder and keep the Gecko ID as
      metadata; reject IDs that collide with installed extensions; https only. Effort S. Checked.
      (`Extensions/ExtensionManager.swift:906-929`, `Extensions/ExtensionAPIs.swift:239`,
      `Extensions/ExtensionManagedStorage.swift:219`)
      Done (2026-12-10): `ExtensionManager.themeRecordID` / `installTheme` now requires HTTPS, always hashes into a 32-char `generatedID` for storage, keeps Gecko ID only in `ExtensionRecord.geckoID`, rejects collisions with non-theme extensions, and verifies the destination stays inside `extensionsDirectory`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Any web page can ask what an extension would do with any address.** The
      `__tuffWebRequestBlocking` handler is in the page world, and the address, method and headers in its
      message are whatever the page claims. The reply includes the header values the extension adds, so
      with ModHeader or Requestly adding `Authorization` for `api.corp.com`, any other site can read the
      token back. The host check tests the claimed address, not the asking page's origin, and `frameId` is
      always 0. Only reachable while some extension has a blocking listener. Fix: move the hook and
      handler to an isolated world; take the frame from `message.frameInfo`; never return added header
      values to page script (apply them natively). Effort M.
      (`Extensions/ExtensionWebRequestBlocking.swift:561-634, 730, 888, 1218`)
      Done (2026-12-10): moved the `__tuffWebRequestBlocking` handler to `WebEngine.scriptWorld` behind an isolated relay script, took `frameId` / `parentFrameId` / `initiator` from `message.frameInfo` (checking host access on `frameOrigin` too), validated `requestId` against the asking webView+origin, and stopped returning extension-modified `requestHeaders` to page JS (applied natively via `executePageProxy` with CORS enforcement). Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **A self-declared Gecko ID is trusted.** Native-host `allowed_extensions`, PKCS#11
      `allowed_extensions` and managed-policy lookup all go by `browser_specific_settings.gecko.id` from
      the manifest, whatever the extension's source. A Chrome Web Store extension with `nativeMessaging`
      can declare Bitwarden's, 1Password's or KeePassXC's Firefox ID and talk to that app's helper. Fix:
      honour the Gecko ID only for records installed from AMO whose downloaded XPI carries that ID (or
      after checking the XPI's signature). Effort M. (`Extensions/NativeMessaging.swift:51`,
      `Extensions/ExtensionManagedStorage.swift:211`, `Extensions/ExtensionPKCS11.swift:162`)
      Done (2026-12-10): added `ExtensionManagedStorage.trustedGeckoID` (only honours Gecko IDs for `.firefox` records installed from AMO with a `storeID`), wired it into `NativeMessagingHost`, `ExtensionManagedStorage.candidateIdentifiers`, and `ExtensionPKCS11`, and stored `geckoID` on AMO installs. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Updates get every new permission without asking.** `isUpdate` skips the confirm
      card and everything in the new manifest is granted on load, so a store update that adds `debugger`,
      `nativeMessaging` or `<all_urls>` just gets them (Chrome turns the extension off and asks). Local
      files: the ID is a hash of the file name only, so an unrelated `extension.zip` silently replaces an
      earlier `extension.zip` and inherits its grants and site access. Fix: store the granted set and
      compare on update, asking (or holding the update) when it grows; base local IDs on the manifest
      `key` or the path. Effort M. (`Extensions/ExtensionManager.swift:434, 799, 833`,
      `Extensions/ExtensionUpdates.swift:112`)
      Done (2026-12-10): saved `grantedPermissions` and `grantedHosts` on `ExtensionRecord`, compared on update (`addedGrants`) and prompted with a `Prompt` card (`confirmPermissionUpdate`) whenever an update requests new permissions or host patterns (even on background updates); derived local archive IDs (`localArchiveID`) from manifest `key` or full standardized file path instead of filename alone. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **The shim patcher follows `background.service_worker` outside the package.**
      `root.appendingPathComponent(worker)` is never confined to the package, so a module worker named
      `../../../../.zshrc` gets the shim written onto the front of it, at install and again at launch
      whenever the shim level goes up. Fix: standardise the path, refuse anything outside `root/`, refuse
      symlinks. Effort S. Checked. (`Extensions/ExtensionCompat.swift:138-164, 271-299`)
      Done (2026-12-10): added `ExtensionCompat.confinedPackageFile(_:in:)` (rejects `..`, null bytes, paths outside `root`, and symlinks along the path) and used it in both `patch` and `refresh`, plus skipped symlinked HTML files during `patch`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P3][VERIFY]** **The WebAuthn proxy forwards the page's request unchecked.**
      `requestDetailsJson` comes from page script; `rpId` isn't checked against the frame's origin and the
      origin isn't passed along, so any site can ask a proxying extension for another site's assertion.
      What the remote side validates wasn't checked. Fix: build the request natively from
      `frameInfo.securityOrigin` and apply the rpId rules. Effort S.
      (`Extensions/ExtensionWebAuthn.swift:383-423`)
      Done (2026-12-10): `ExtensionWebAuthn.validateRequest` validates secure origin (`https` or `http://localhost`), rejects IP origins, enforces WebAuthn `rpId` effective-domain suffix + `PublicSuffix.registrableDomain` rules, defaults omitted `rpId` to the frame host, and injects trusted `origin` natively before emitting to the proxy. Tested in `P3Tests`.

### Torrent engine

- [x] **[BUG][P0]** **µTP holds out-of-order data with no byte limit.** An incoming SYN makes a socket
      that is already `.connected`, with no proof the sender's address is real (up to 1,000 per address
      family). Any DATA packet up to 1023 ahead is kept in `reorder` whatever its size: the 1 MiB window
      is advertised (`reorderBytes`) but never enforced, and datagrams can be about 64 KB, so one socket
      holds about 64 MB. Spoofed packets can fill memory whenever a torrent is in the list, even a paused
      one. Incoming µTP also skips the TCP path's `pending.count < 100` limit. Fix: cap `reorderBytes` at
      about 1 MiB, cap the payload per packet, and count an incoming socket as connected only once the
      peer has acknowledged our STATE. Effort S–M. Checked.
      (`Downloads/Engine/UTP.swift:47, 387`, `Downloads/Engine/Net.swift:284`)
      Done (2026-12-10): incoming µTP sockets start in `.synReceived` (capped at 100 half-open, 10 s timeout) and only promote to `.connected` / fire `onAccept` after the peer acknowledges our `STATE` sequence number; `TorrentSession` applies `pending.count < 100` to accepted µTP sockets; `UTPSocket` caps packet payload at 16 KB and enforces `reorderBytes + payload.count <= receiveWindow` (1 MiB). Tested in `TorrentTests`.
- [x] **[BUG][P1]** **One peer's wrong `metadata_size` stalls a magnet forever.** `metaSize` comes from
      the first peer to send one and never changes; a failed assembly resets the pieces but keeps the
      size, so real chunks keep failing the size check. Unasked `msg_type 1` chunks are accepted from
      anyone and nobody is banned. Fix: keep the size per peer and fetch only from peers that agree;
      after a failed assembly, reset `metaSize` and ignore the peer that set it. Effort S.
      (`Downloads/Engine/Torrent.swift:778, 833`)
      Done (2026-12-10): tracked `metadataSize`, `metaRequests`, and `badMetadata` per peer; pick consensus `metadataSize`, fetch only from agreeing peers, reject unsolicited `msg_type 1` chunks, and reset `metaSize` + ignore bad peers/sizes after failed assembly.
- [x] **[BUG][P1][VERIFY]** **One unaligned hash reply stalls a v2 magnet forever.** `gotHashes` stores
      any reply that checks out against the root under the `index` the peer chose, without matching it to
      a request or to the chunk size. The joined layer is then too long, `accept` fails, `layerParts[i]`
      is never cleared, and `requestLayers` only asks again for chunk starts that are still nil. Inner tree
      nodes pass the same check. Fix: accept only replies that match an entry in `hashRequests`, with
      `index % chunk == 0` and the expected proof length; clear `layerParts[i]` when `accept` fails.
      Effort S. (`Downloads/Engine/Torrent.swift:892, 902-925`)
      Done (2026-12-10): verified `gotHashes` requires matching `peer.hashRequests[reqKey]`, exact expected `chunk` length, `index % chunk == 0`, exact `expectedProof`, and clears `layerParts[i]` before calling `info.accept`.
- [x] **[BUG][P1]** **Blocks nobody asked for are accepted.** `gotBlock` takes a block for any piece in
      `downloading`, including one a web seed is fetching. `DiskIO.write` keeps the first copy, so the
      peer's bytes are the ones hashed; the hash fails, `progress.from` says `web:…`, no peer is banned,
      and the piece goes round again. Fix: drop blocks that aren't in `peer.requests`; when a web seed
      finishes a piece, replace the buffered blocks instead of skipping them. Effort S.
      (`Downloads/Engine/Torrent.swift:1055, 1241`, `Downloads/Engine/TorrentStorage.swift:317`)
      Done (2026-12-10): `Torrent.gotBlock` drops blocks not in `peer.requests`, and `DiskIO.write(..., overwrite: true)` replaces buffered blocks when a web seed completes a piece. Tested in `TorrentTests`.
- [x] **[BUG][P1]** **Downloads page handlers take file paths from the page.** `reveal` / `openFile` open
      `body["path"]`, `dl.create` builds and seeds a torrent from any path, and the `folder` setting takes
      any path. The page escapes every untrusted string today (`esc()`,
      `Downloads/DownloadsPageTemplate.swift:346`; all of its DOM writes were read on 2026-12-10), so this
      needs script on the page, which is exactly what the `debugger` item above provides. Fix: work the
      path out natively from the torrent id and file index and keep it under `storage.contentURL`; have
      `dl.create` use the path the open panel returned, kept natively. Effort S.
      (`Downloads/DownloadsPage.swift:116, 252, 319`)
      Done (2026-12-10): `reveal`/`openFile` resolve paths natively via `TorrentSession.contentURL(for:fileIndex:)` confined under `storage.contentURL` (ignoring page `path`); `dl.create`, `folder`, and `ipFilterPath` only accept paths recorded natively from `NSOpenPanel`. Tested in `TuffBrowserTests`.
- [x] **[BUG][P2]** **One peer can set Tuff's "external IP".** Each extension handshake's `yourip` counts
      as a vote and a peer can send the handshake as often as it likes, so ten from one peer set
      `externalIP` and make every DHT pick a new node id. `ipVotes` is never trimmed. Fix: one vote per
      peer address, cap and age out the table, and read these fields from the first handshake only.
      Effort S. (`Downloads/Engine/TorrentSession.swift:199`, `Downloads/Engine/Torrent.swift:776`)
      Done (2026-12-10): keyed `ipVotes` by voter address (`peer:<ip>`, `dht:<ip>`, `router`), capped at 512 entries with a 30-minute TTL, and read `yourip` / `v` / `metadata_size` / `p` only from the first extension handshake (`Peer.receivedExtHandshake`). Tested in `P2Tests`.
- [x] **[BUG][P2]** **Repeated extension handshakes add peer candidates without limit.** Each one with a
      new `p` port adds a candidate directly, past `addCandidates`' 3,000 cap and the IP filter; they also
      reach the saved peer list and PEX. Fix: go through `addCandidates` and set `listenAddr` once.
      Effort S. (`Downloads/Engine/Torrent.swift:772, 784`)
      Done (2026-12-10): `handleExtended` now sets `peer.listenAddr` once on the first handshake and routes incoming listen addresses through `addCandidates([addr], source: "Incoming")` (enforcing the 3,000 cap, ban list, and IP filter).
- [x] **[BUG][P3]** **An out-of-range file index from the downloads page crashes.** Negative indexes pass
      `i < count`; `stream` and `rename` don't check at all. Fix: `indices.contains(i)` everywhere.
      Effort S. (`Downloads/Engine/TorrentSession.swift:454`, `Downloads/Engine/Torrent.swift:415`,
      `Downloads/Engine/TorrentStorage.swift:213`)
      Done (2026-12-10): guarded with `indices.contains(...)` across `TorrentSession.setFilePriorities`, `Torrent.stream`, `Torrent.rename`, and `TorrentStorage.rename`/`unskip`/`finish`. Tested in `P3Tests`.
- [x] **[BUG][P3][VERIFY]** **Tracker, web-seed and `.torrent` responses have no size limit.** A hostile
      tracker or `xs` address can return gigabytes, all held in memory and copied by `BDecoder`. Fix: stop
      past about 8 MB and cap the peers parsed from one reply. Effort S.
      (`Downloads/Engine/Trackers.swift:83, 119`, `Downloads/Engine/TorrentSession.swift:376, 386`)
      Done (2026-12-10): added streaming `TrackerClient.fetchBounded` enforcing an 8 MiB hard cap on tracker scrape/announce, `fetchTorrent`, and `xs` exact-source downloads, piece-bounded cap on `WebSeed`, and a 1,000-peer cap per tracker reply (HTTP & UDP). Tested in `P3Tests`.
- [x] **[BUG][P3]** **Serving a v2 hash request rehashes the whole layer.** No cache and no limit per
      peer, so the engine queue stalls while seeding v2 torrents. Fix: cache the tree levels per root and
      limit outstanding hash requests per peer. Effort S. (`Downloads/Engine/Torrent.swift:928`)
      Done (2026-12-10): cached Merkle tree levels per v2 file root (`v2TreeCache` / `buildV2TreeLevels`) and added a per-peer rate limit (16 requests / 10 s) in `Torrent.serveHashes`. Tested in `P3Tests`.

### Downloads, Sync, backup and passwords

- [x] **[BUG][P0]** **Restoring an older backup makes Sync delete newer data on every device.** Restore
      swaps in `passwords.sealed`, `bookmarks.json` and `session.json` but leaves `Sync/state.sealed` (the
      mirrors, `loginIDs`, `bookmarkIDs`, the sidebar's `lastLocal`). At the next sync, anything made and
      synced after the backup is in the base and on the server but not in the restored store, so it looks
      deleted and a tombstone goes up. Firefox, Zen and other Tuffs then delete it. Fix: when a restore
      replaces bookmarks, passwords or spaces, reset those Sync engines (clear the mirrors and
      `lastLocal`, keep the GUID maps) so the next sync is a first-sync merge. Effort S.
      (`Backup/Backup.swift:485-521`, `Sync/SyncManager.swift:968, 1276`, `Sync/SyncBookmarks.swift:147`,
      `Sync/SyncSpaces.swift:369`)
      Done (2026-12-10): `BackupRestore.applyPendingFiles` calls `SyncManager.resetForRestore(Set(plan.items))`, clearing mirrors / `lastLocal` and resetting `lastSync = 0` for restored engines (bookmarks, passwords, spaces, history, extension storage) while keeping GUID maps so the next sync performs a first-sync merge. Tested in `SyncTests`.
- [x] **[BUG][P0]** **Two downloads with the same name share one `.tuffpart`.** `uniqueDestination` only
      counts `.running` items as holding a name; paused and queued ones are `.failed(...)`, and a
      multi-connection download has only `X.tuffpart` on disk. Pause `X`, download it again, and both
      write `X.tuffpart`. When the second finishes and the first is resumed, the first makes an empty part
      file whose "done" ranges stay zeros and then replaces the good `X` with it. "Remove" on the paused
      one also deletes the other's part file. Fix: count every item with a `transferState` or
      `destination` as holding its name, and check whether `X.tuffpart` exists. Effort S.
      (`Model/Stores.swift:1412`, `Downloads/TurboDownloads.swift:149`,
      `Downloads/Engine/HTTPTransfer.swift:217, 410`)
      Done (2026-12-10): `DownloadManager.uniqueDestination` now reserves destinations and `.tuffpart` paths for all running, paused, queued and resumable items and checks whether `.tuffpart` exists on disk; `uniquePartPath` (and `HTTPTransfer`) also avoids colliding `.tuffpart` files on explicit overwrites. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **Resume trusts the part file and the server.** `start()` reopens the part file with
      `O_CREAT`: if it is missing or shorter than the saved positions, the finished ranges become holes of
      zeros, and `complete()` only checks the length. On a `206` the `ETag` / `Last-Modified` is never
      compared with the stored one, so a server that ignores `If-Range` (or a file with no validator) can
      splice two versions of the same size. The second half is rated likely. Fix: on `start()`, reset
      segments past the real file length (or start over); on a `206` with a different validator, call
      `restartFromScratch()`. Effort S. (`Downloads/Engine/HTTPTransfer.swift:122, 214, 245, 289`)
      Done (2026-12-10): `HTTPTransfer.reconcileSegments` clamps/resets segments past the real `.tuffpart` file size on `start()`, and `HTTPTransfer.validatorsMatch` restarts from scratch on `206` if `ETag` or `Last-Modified` changed. Tested in `TorrentTests`.
- [x] **[BUG][P1]** **Resuming from a server without range support hangs as "Downloading".** After a
      `200`, the one segment is `0..<total`; resuming at `pos > 0` makes `spawn` skip it, `fillConnections`
      returns, and `complete()` is never reached: running, no workers, no error. Hits add-by-address
      downloads and servers that advertised ranges then answered `200`. Fix: reset to `pos = 0`, truncate
      and start over (or fail with "can't resume"). Effort S. (`Downloads/Engine/HTTPTransfer.swift:124`)
      Done (2026-12-10): when `!state.acceptsRanges` and an unfinished segment has `pos > 0`, `start()` resets to `[0..<.max]`, truncates the part file, and restarts cleanly.
- [x] **[BUG][P2]** **An interrupted restore loses the originals.** `plan.json` is deleted only at the
      end. If Tuff dies part way, the next launch runs the plan again: it first removes `Before Restore`
      (the user's original files), then moves already-restored files into it with nothing staged to put
      back. Every `try?` also hides a failed move, which can leave `passwords.sealed` without
      `passwords.key`. Fix: make it safe to run twice: skip paths whose staged copy is gone, never delete
      an existing `Before Restore` during a run, and record progress. Effort S.
      (`Backup/Backup.swift:493-507`)
      Done (2026-12-10): `BackupRestore.Plan` now persists `present`, `started`, and `completed` atomically on every step; `applyPendingFiles` clears `Before Restore` only when `!plan.started`, skips completed paths and paths whose staged copy was already moved, and logs move failures instead of swallowing them.
- [x] **[BUG][P2][VERIFY]** **The password suggestion list can be clickjacked by a same-site page.** A
      page can `focus()` a nearly invisible password field; the list appears where the page chose, takes
      the first click at once, and fills fields the page can read. It also offers other same-site origins'
      logins. Needs script on a same-site origin. The overlay's hit-testing wasn't checked. Fix: ignore
      clicks and Return for 300–500 ms after the list appears or moves; show it only for focus that
      followed a real user action; offer only exact-origin logins until one is picked. Effort S–M.
      (`Passwords/PasswordAutofill.swift:101, 201, 267`)
      Done (2026-12-10): tracked real user mouse/key timestamps natively on `TuffWebView` (`lastUserInteractionAt`), tightened JS visibility checks (`opacity >= 0.5`, min 20×12 in viewport), added a 400 ms `interactiveAt` guard after appear/move for both clicks and Return, and hid related same-site origins behind an explicit reveal click.
- [x] **[BUG][P2][VERIFY]** **The backup symlink check runs after `ditto` has extracted.** A crafted
      `.tuffbackup` with a symlink entry and then an entry written through it (or a `../` entry) could put
      files outside the temp folder first. Depends on how `ditto -x -k` behaves: test it. Fix: list the
      entries first and refuse symlinks, absolute paths and `..`. Effort S.
      (`Backup/Backup.swift:231, 401`)
      Done (2026-12-10): added `Zip.validateArchive(_:)` parsing the ZIP (and ZIP64) Central Directory before calling `ditto -x -k`, rejecting symlinks/special files, null bytes, absolute paths, and `..` traversal entries while keeping the post-extract symlink check. Tested in `P2Tests`.
- [x] **[BUG][P3]** **Any tab can cancel a Sync sign-in in progress.** `signIn = nil` and the tab is
      closed before `state` is checked, for any tab's main frame, so a site that navigates to the OAuth
      success address uses up the pending sign-in. Denial of service only: a forged code still fails the
      `state` check. Fix: accept the redirect only from the tab `beginSignIn` opened, and clear `signIn`
      after `state` matches. Effort S. (`Sync/SyncManager.swift:365`, `Web/Tab+Web.swift:39`)
      Done (2026-12-10): tracked `signInTabID` in `beginSignIn()` and required both matching tab ID and matching OAuth `state` before consuming `signIn` or closing the tab. Tested in `P3Tests`.
- [x] **[BUG][P3]** **`Torrents/` is in no backup item.** The torrent list and resume state aren't backed
      up, though "Downloads list" suggests they are. Add them to `BackupItem.paths` or say so on the page.
      (`Backup/Backup.swift`)
      Done (2026-12-10): added `"Torrents"` to `BackupItem.downloads.paths`, updated its description, and called `TorrentSession.shared.flushSync()` before packing a backup. Tested in `P3Tests`.

### Core browser

- [x] **[BUG][P0]** **A card left up in a closed Incognito window blocks every later card.**
      `PromptPresenter` shows one card at a time for the whole app, and closing an Incognito window
      neither answers nor withdraws the one it is showing. `current` stays set, so `showNext()` returns
      early for good. After that: Delete Space, the bookmark editor and page dialogs never appear in the
      main window; a tab with "Leave this page?" can never close; and with a download running (or
      "confirm before quitting" on) ⌘Q never quits and extensions stay suspended. Trigger: a page in
      Incognito calls `alert()`, then the window is closed with the card up. Fix: add
      `PromptPresenter.withdrawAll(for: BrowserState)`, answering Cancel for the current and queued cards
      of that state, and call it from the Incognito `onClose` or `tearDownAll`. Effort S. Checked.
      (`Window/Prompt.swift:86-167`, `App/AppDelegate.swift:64`, `Model/BrowserState.swift:188`)
      Done (2026-12-10): added `PromptPresenter.withdrawAll(for:)` (cancels current + queued cards for the closing state, resets `currentState` to `.shared`, and immediately advances `showNext()`) and called it from `BrowserState.tearDownAll()`. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **Choosing another profile's favourite shows an empty page.** `allTabs` includes
      every profile's favourites and the command bar's "Recent Tab" / "Switch to Tab" rows come from it.
      Favourites are in no space, so `select()` doesn't switch space and sets `selectedTabID` to a tab the
      current space can't find: blank content, the title reads "Tuff". `tabs.update({active:true})` takes
      the same path. Fix: in `select()`, switch to the first space of the favourite's profile first (or
      leave other profiles' favourites out of the command bar). Effort S.
      (`Model/BrowserState.swift:243, 259, 403`, `CommandBar/CommandBar.swift:361, 400, 476`)
      Done (2026-12-10): `BrowserState.select(_:)` now switches to the first space of `profile(containing: tab)` when selecting a favourite from another profile. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **With the main window closed, tab shortcuts act on the hidden window.** With no key
      window `BrowserState.active` falls back to `shared`, and the menu items stay enabled. Each ⌘W closes
      a tab nobody can see; ⇧⌘T reopens one unseen; ⌘D, ⌘R and ⌘[ act unseen too. Fix: in
      `validateMenuItem`, turn tab and page commands off when `state.window?.isVisible != true`, or have
      them call `ensureBrowserWindow()` first. Effort S.
      (`App/AppDelegate.swift:141-153`, `Model/BrowserState.swift:164`, `App/BookmarksMenu.swift:122`)
      Done (2026-12-10): `validateMenuItem`, `validateMoreMenuItems`, and `validateBookmarkMenuItem` disable tab/page/space commands (and `closeTab` unless an auxiliary window is key) when `state.window?.isVisible != true`; `reopenClosedTab` calls `ensureBrowserWindow()` first. Tested in `TuffBrowserTests`.
- [x] **[BUG][P2]** **"Remove from Favourites" leaves other spaces selecting a tab they don't have.** When
      a tab leaves favourites, `space(containing:)` is nil, so no space's selection is updated; another
      space of the same profile that had it selected shows an empty page. Fix: in `move`, give every space
      whose `selectedTabID` is the tab (and no longer holds it) a neighbour, as `closeNow` does. Effort S.
      (`Model/BrowserState.swift:719-762`, `Sidebar/SidebarView.swift:1505`)
      Done (2026-12-10): `BrowserState.move` now computes neighbours before moving and updates every space whose `selectedTabID` no longer belongs to that space. Tested in `P2Tests`.
- [x] **[BUG][P2]** **"Move to Space" on a space's only regular tab leaves the page area blank.** The old
      space's new selection comes from `origin.tabs.first` only, ignoring its pinned tabs, and the
      fallback skips `didBecomeVisible`, `ext.didActivate` and `focusWebView`. Fix: use
      `neighbour(of:in:)` and the usual activation (`activateSelection`). Effort S.
      (`Model/BrowserState.swift:756`)
      Done (2026-12-10): `BrowserState.move` falls back across neighbour, regular, pinned, and favourite tabs and activates via `activateSelection(previous:)`. Tested in `P2Tests`.
- [x] **[BUG][P2]** **Deleting a profile leaves its history on disk, out of reach.** `delete(_ profile:)`
      moves bookmarks and passwords and deletes the cookie store, but leaves `HistoryStore` alone. The
      entries keep the dead `profileID`: no History page or per-profile clear can reach them, and they
      count towards the 20,000 limit. Fix: `HistoryStore.moveAll(from:to:)` like bookmarks, or delete the
      profile's entries. Effort S. Checked. (`Model/BrowserState.swift:1354`, `Model/Stores.swift`)
      Done (2026-12-10): added `HistoryStore.moveAll(from:to:)` (merging duplicates and updating `hostVisits` incrementally) and called it in `BrowserState.delete(_ profile:)`. Tested in `P2Tests`.
- [x] **[BUG][P2]** **Esc with the find bar open closes it instead of cancelling a card.** The key monitor
      takes Esc whenever `findVisible`, without looking at `state.prompt`. Fix: add `state.prompt == nil`
      (and no `pageContextMenu`) to that guard. Effort S. (`Window/BrowserWindowController.swift:381`)
      Done (2026-12-10): `BrowserWindowController.handleKeyDown` now guards Esc with `state.prompt == nil, state.pageContextMenu == nil` so dialog cards and right-click menus take Esc first.
- [x] **[BUG][P2]** **Selecting a tab in another space sends extensions the wrong `tabs.onActivated`.**
      `select()` calls `switchSpace` (which calls `spaceDidChange`) and then fires `didActivate` itself:
      twice when the space's old selection is asleep, or the old tab first and then the target with the
      wrong `previousTabId`. Seen with Reopen Closed Tab into another space, "Switch to Tab" across
      spaces, and extensions activating a tab. Fix: let `select` switch space without `spaceDidChange`
      activating anything, and send one `didActivate`. Effort S–M.
      (`Model/BrowserState.swift:403-424, 1097-1130`)
      Done (2026-12-10): added `switchSpace(to:activate:)` and called it with `activate: false` from `select(_:)` (cancelling any pending space activation timer) so only a single `ext?.didActivate(tab, previous:)` fires with the true previous tab.
- [x] **[BUG][P3][VERIFY]** **Switching tabs while finding leaves the highlights on the old page.**
      `select` and `spaceDidChange` only set `findVisible = false`; `clearFind()` runs only in
      `closeFind`. Not checked at run time. Fix: call `previous?.clearFind()` when the selection changes
      with the find bar open. Effort S. (`Model/BrowserState.swift:422, 1113`, `Web/FindInPage.swift`)
      Done (2026-12-10): `BrowserState.select`, `spaceDidChange`, and `closeNow` now call `clearFind()` on the outgoing tab whenever `findVisible` is true.

### Performance

- [x] **[PERF][P1][VERIFY]** **History and Bookmarks menus may rebuild on ordinary shortcuts.** Both fill
      themselves in `menuNeedsUpdate` and neither delegate implements `menuHasKeyEquivalent`, so AppKit
      fills them to look for key equivalents: on ⌃Tab (which calls `mainMenu.performKeyEquivalent`),
      ⌘1–9 and any ⌘ / ⌃ shortcut a page uses. The Bookmarks fill makes one `NSMenuItem` and image per
      bookmark. The delegates were checked; the AppKit behaviour wasn't: put a counter in
      `menuNeedsUpdate` first. Fix: fill in `menuWillOpen(_:)`, or implement `menuHasKeyEquivalent` for
      the fixed items; give each bookmark folder's submenu its own delegate. Effort S. Measure: big
      `history.json` and `bookmarks.json`, `hitch start`, `press ctrl+tab` ×20, `hitch stop`.
      (`App/HistoryMenu.swift:17, 78`, `App/BookmarksMenu.swift:12`, `App/MainMenu.swift:165`,
      `Window/BrowserWindowController.swift:396`)
      Done (2026-12-10): moved both `HistoryMenuFiller` and `BookmarksMenuFiller` from `menuNeedsUpdate(_:)` to `menuWillOpen(_:)`, and made bookmark folder submenus populate lazily on open.
- [x] **[PERF][P1]** **History lookups copy and sort every visit to return a few rows.** `browse` appends
      a full `HistoryEntry` copy per visit (up to 20,000 pages × 100 visits), sorts the lot, and returns
      15–200. It runs for the History menu, and for every search keystroke, scroll and filter change on
      `tuff://history`; the "delete host" count runs it too. Fix: keep a flat (date, key) index sorted by
      date (M), or as a quick fix copy only the top rows (S). Measure: `historymenu` or a history search
      inside `hitch start` / `hitch stop`. (`Model/Stores.swift:295-336`, `Web/InternalPages.swift:245, 310`)
      Done (2026-12-10): `HistoryStore.browse` now uses a bounded min-heap of `(TimeInterval, key)` tuples (skipping heap work entirely when `limit == 0`) and materializes `HistoryEntry` copies only for the returned slice. Tested in `TuffBrowserTests`.
- [x] **[PERF][P1]** **At the 20,000-page cap, each history save sorts and re-indexes everything on the
      main thread.** `saveNow` sorts all entries, rebuilds the dictionary and calls `rebuildIndexes()` to
      drop one entry, on every new page. `absorb` recomputes search fields at launch that `init(from:)`
      already computed off the main thread; `delete`, `deleteVisit` and `deleteRange` rebuild the whole
      index; `record` clears `topSitesCache`, so the next ⌘T sorts all entries again. Fix: trim to about
      90% of the limit, off the main thread; keep `hostVisits` up to date as entries change; in `absorb`
      only add to the host index; pick top sites without sorting everything. Effort S–M. Measure: 20,000+
      entries, open new pages inside `hitch`; `launchclock` for `absorb`.
      (`Model/Stores.swift:109, 144, 212, 354, 475, 496`)
      Done (2026-12-10): `saveNow` trims to ~90% of `limit` and updates `hostVisits` incrementally; `absorb`, `delete`, `deleteUrl`, `deleteVisit`, and `deleteRange` maintain `hostVisits` incrementally without `rebuildIndexes()`; `topSites` selects the top entries in a linear pass without sorting all entries. Tested in `TuffBrowserTests`.
- [x] **[PERF][P1]** **The torrent client stays online while any torrent is in the list.** A finished
      torrent pauses itself, but the session never stops: a 10 Hz timer, DHT answering the internet, LSD
      multicast, port-mapping renewals, a `session.json` write every 60 s and a summary rebuild every
      second. `stopNetwork` runs only when torrents are turned off or the socket restarts (checked). Fix:
      after `manageQueue`, stop the network when no torrent `isRunning` (keep the DHT nodes) and start it
      on resume or add; at least tick at 1 Hz and skip `saveState` when nothing changed. Effort S–M.
      Measure: one finished torrent listed, `powermetrics --samplers tasks` wakeups; a `wakeups` debug
      command reading `proc_pid_rusage` would be cheap to add.
      (`Downloads/Engine/TorrentSession.swift:66, 142, 277, 299, 577`)
      Done (2026-12-10): added `TorrentSession.syncNetworkState()` (called on `configure`, `setEnabled`, `add`, `perform`, and `fastTick`) to stop the network stack, timers, and sockets whenever no torrent needs network activity (saving DHT nodes) and start them on demand when a torrent starts or resumes. Tested in `TorrentTests`.
- [x] **[PERF][P2][VERIFY]** **Reading `Notification.permission` is a synchronous call to the app, in
      every frame.** The script is in all frames, and each frame's first read (then one a second) blocks
      the page's JS thread on Tuff's main thread. Ad and push scripts read it on load. Fix: build the
      script with a small table of origins that have an answer, rebuilt when `SitePermissions` changes;
      everything else is `'default'` with no call. Effort S–M. Measure: `loadstat` on a many-frame news
      page, with a counter of `permissionQuery` per load.
      (`Web/WebNotifications.swift:32, 268, 326`, `Web/Tab+Web.swift:815`)
      Done (2026-12-10): `WebNotifications` now injects a per-origin permission table (and a static `'denied'` script for Incognito), rebuilding and pushing updates when `SitePermissions` changes so `Notification.permission` never triggers synchronous `prompt()` calls unless wildcard content settings are active. Tested in `P2Tests`.
- [x] **[PERF][P2][VERIFY]** **Every extension's background page starts at launch.**
      `loadBackgroundContent()` runs for each extension from `start()`, during the first page load: a web
      process and a bundle parse each. It is probably eager so event push finds the worker's listeners.
      Fix: wait until after the first `pageFinish`, and keep each extension's event subscriptions across
      launches so a pushed event can wake the worker. Effort M. Measure: `launchclock` and `timeload` with
      3–5 extensions, turn about (`launchab.py`). (`Extensions/ExtensionManager.swift:415`)
      Done (2026-12-10): `ExtensionManager` defers `loadBackgroundContent()` until `firstPageDidFinish()` (with a 5 s fallback) and `ExtensionEventPush` persists event subscriptions in `extension-event-subscriptions.json` (included in backups) so incoming events wake deferred workers on demand via `ensureBackgroundLoaded`.
- [x] **[PERF][P2]** **Bookmark lookups parse every bookmark again on each address-bar redraw.**
      `bookmark(for:)` runs `Bookmark.matchKey` (a `URLComponents` parse) per bookmark, called from the
      address bar's body in the horizontal layout (hover, address change, secure state) and from menu
      validation. Command-bar search lowercases every title and address per keystroke, and again inside
      the sort. Fix: a per-profile `Set` of match keys and lowercase search strings, rebuilt when `lists`
      changes; `ByteNeedle` and top rows only, as `HistoryStore.search` does. Effort S. Measure: a few
      thousand bookmarks, `cmdbar` and `type` inside `hitch`.
      (`Model/Bookmarks.swift:86, 97, 289`, `Sidebar/SidebarView.swift:142`)
      Done (2026-12-10): added a per-profile `ProfileIndex` (`byMatchKey`, `byID`, and pre-lowercased `pages`) rebuilt on mutation, O(1) `bookmark(for:)` / `bookmark(withID:)`, and `ByteNeedle` bounded top-K `search(_:limit:profile:)`. Tested in `P2Tests`.
- [x] **[PERF][P2]** **A pinned tab whose title keeps changing rewrites the session every 10 s.** Title
      changes on any tab with a `homeURL` schedule a save (3 s debounce, 10 s maximum), and each save also
      sweeps the session-history folder. Unread counts and players do this all day. Fix: don't save for a
      title alone, or give title-only saves a maximum wait of about a minute. Effort S. Measure: pin a
      page that sets `document.title` every second and count `session.json` writes (`fs_usage`).
      (`Model/Tab.swift:717`, `Model/BrowserState.swift:108, 1515`)
      Done (2026-12-10): routed pinned-tab title-only changes through a separate `titleSaver` (`delay: 15`, `maximumWait: 60`) cancelled whenever a regular save or quit save runs.
- [x] **[PERF][P3]** **No timer sets a tolerance, and Send Tab polls in the background.** Fix: 10–20%
      tolerance on each, and pause the two-minute poll while `!NSApp.isActive` (`didBecomeActive` already
      catches up). Effort S. Checked. (`Model/BrowserState.swift:1591`, `Sync/SyncManager.swift:232`,
      `Web/ContentBlocker.swift:243`, `Extensions/ExtensionSystem.swift:341`)
      Done (2026-12-10): set 15–20% `tolerance` on all periodic timers (`BrowserState.sleepTimer`, `SyncManager`, `ContentBlocker`, `ExtensionSystem.idleTimer`, `ExtensionUpdates`, `ExtensionDevTools`), and paused Sync's 2-minute `commandTimer` on `didResignActiveNotification` (restarting on `didBecomeActiveNotification`).
- [x] **[PERF][P3][VERIFY]** **At launch every restored tab loads its favicon separately.** One file read
      and one main-queue hop per tab, each updating the sidebar. Small unless the session has hundreds of
      tabs. Fix: visible rows first, or one batch applied in one go. Effort S. Measure: `launchclock` with
      a 200-tab session. (`Model/Tab.swift:206`, `Model/Stores.swift:692`)
      Done (2026-12-10): added `FaviconStore.cachedIconsBatch(for:completion:)` and `Tab.init(deferFaviconHydration: true)`; `BrowserState.restore()` hydrates the current space's visible tabs in one batch first, then background spaces in a second single batch.
- [x] **[PERF][P3]** **Small synchronous waits on the main thread.** `SessionHistory.read(id)` from disk
      when switching to a sleeping tab; `queue.sync` into the transfer queue (which does `pwrite`) four
      times a second per download, and once a second with a detail view open. Fix: read the history file
      ahead on hover or selection; send connection count and segments with the progress callback.
      Effort S. (`Model/Tab.swift:390`, `Downloads/Engine/HTTPTransfer.swift:109`,
      `Downloads/TurboDownloads.swift:246`, `Downloads/DownloadsPage.swift:186`)
      Done (2026-12-10): added off-main `Tab.preloadSessionStateIfNeeded()` (triggered on restore for current-space sleeping tabs and on hover in `SidebarView`/`TabStrip`), and pushed `HTTPTransfer.ProgressUpdate` (connections, segments, range/validator metadata) on `onProgressUpdate` so `TurboDownloads` and `DownloadsPage` never call `queue.sync` on the main thread.

### Features

Each was looked for in the code first (grep and reading), so none exists under another name.

- [ ] **[P1]** **Actions in the command bar.** Type "reader", "split", "new space", "clear history" or
      "settings: passwords" in ⌘T / ⌘L and run it (Arc, Zen, Vivaldi, Dia). Add a `Suggestion.Kind.action`
      built by walking `NSApp.mainMenu`, as `ShortcutsPage` already does (`Settings/SettingsView.swift:1412`),
      plus spaces, profiles and settings pages; show each shortcut as a `KeyHint`. Effort S–M.
- [ ] **[P1]** **Peek: open a link in a card over the page.** Shift-click (or the right-click menu) opens
      the link in a floating card; Esc closes it, buttons send it to a new tab or to split view (Arc
      Peek, Zen Glance). A temporary `Tab` drawn over `RootView` with `CardShadow`. Shift-click without ⌘
      is unused (`Web/Tab+Web.swift:86-98`). Effort M.
- [ ] **[P1]** **A real archive for tabs closed automatically.** A searchable "Archived" list, kept 30
      days and found by the command bar (Arc, Zen). The setting already promises "an automatic archive"
      (`Settings/SettingsView.swift:862`), but `closeIdleTabs` puts them in the 30-entry `closedTabs`
      shared with tabs closed by hand (`Model/BrowserState.swift:107, 1665`). Show it as a section of
      `tuff://history`. Effort S–M.
- [ ] **[P1]** **AppleScript support.** Raycast, Alfred, Hookmark and time trackers read the current
      tab's address and title, list tabs and open pages (Safari, Chrome, Arc). An `.sdef`,
      `NSAppleScriptEnabled`, and small `NSScriptCommand` classes over `BrowserState`; no entitlement
      needed. Effort M.
- [x] **[P2]** **Strip tracking parameters, and "Copy Clean Link".** `utm_*`, `fbclid`, `gclid` and the
      like removed from main-frame link navigations and copied links (Brave, Firefox, Safari). Once per
      navigation in `decidePolicyFor`, from a list shipped with Tuff. Effort S.
      Done (2026-12-10): added `TrackingParameters` (`Web/TrackingParameters.swift`), hooked once-per-navigation stripping into `Tab+Web.swift` (`decidePolicyFor`), added `Edit → Copy Clean Link` + right-click `Copy Clean Link`, and added the Strip Tracking Parameters mod toggle in Settings → Mods. Tested in `P2Tests`.
- [x] **[P2]** **Select several tabs at once.** ⌘-click / ⇧-click in the sidebar or tab strip, then
      close, pin, move or drag them together (every other browser). A selection set on `BrowserState`,
      passed to rows the way `selected` is; `TabContextMenu` acts on the set. Effort M.
      Done (2026-12-10): added `BrowserState.multiSelectedTabIDs`, `handleTabClick`, bulk `closeTabs`/`moveTabs`, Esc-to-clear, sidebar `TabRow` & horizontal `StripTab` highlights, bulk `TabContextMenu`, and multi-tab `TabDropDelegate` dragging. Tested in `P2Tests`.
- [x] **[P2]** **Link routing.** Rules such as "links from Slack open in Work" or "`*.figma.com` opens in
      Design" (Arc's Air Traffic Control). `AppDelegate.application(_:open:)` opens everything in the
      current space today; the sending app is in the current Apple event. Effort M.
      Done (2026-12-10): added `LinkRouter` (`Model/LinkRouter.swift`, backed up in `link-routes.json`) reading the sending app from `NSAppleEventManager.shared().currentAppleEvent`, wired into `AppDelegate.application(_:open:)`, with rule management in Settings → Mods. Tested in `P2Tests`.
- [x] **[P2]** **Per-site CSS / JS and "zap this element", in Mods.** Hide or restyle parts of a site and
      have it stick (Arc Boosts, Zen mods, uBO's picker). Inject by URL pattern in `WebEngine.scriptWorld`
      so other pages pay nothing; a zapped element becomes a per-site cosmetic rule. Effort M.
      Done (2026-12-10): added `SiteMods` (`Web/SiteMods.swift`, backed up in `site-mods.json`) with URL-pattern-scoped `WKUserScript` injection in `WebEngine.scriptWorld`, interactive element zapper from `PageMenu`, and editor UI in Settings → Mods. Tested in `P2Tests`.
- [x] **[P2]** **Optional cookie-banner hiding.** uBO's cookie / annoyances list behind a switch that is
      off by default (Brave, Vivaldi, Firefox). It must go through generic hiding, and be measured as
      AGENTS.md describes: more selectors cost every page. Effort S–M.
      Done (2026-12-10): added opt-in `ModSettings.hideCookieBanners` (default `false`) in Settings → Mods, appending uBO/EasyList cookie notice lists into `ContentBlocker`'s existing `FilterListParser` + `GenericHiding` pipeline only when enabled.
- [x] **[P2]** **Media mini player.** A small card in the sidebar for what's playing in another tab:
      play / pause, mute, go to the tab (Arc, Zen, Chrome). `Tab.isPlayingAudio` is already watched; media
      keys and Now Playing may need private WebKit preferences, check first. Effort M.
      Done (2026-12-10): added `MediaMiniPlayer` (`Sidebar/MediaMiniPlayer.swift`) in `SidebarView` for background tabs playing audio (and recently paused tabs), with jump-to-tab, play/pause, mute/unmute, and dismiss controls.
- [x] **[P2]** **Tab hover previews.** A thumbnail, title, address and sleep state when hovering a tab in
      the horizontal strip (Chrome, Firefox, Zen). Snapshot a tab as it leaves the screen; `StripTab`
      already tracks hover. Effort S–M.
      Done (2026-12-10): added `Tab.capturePreviewSnapshot()` (captured on horizontal tab/space switch) and delayed `TabHoverPreviewCard` popover on `StripTab` showing thumbnail, title, host, and sleeping/audio state.
- [x] **[P2]** **On-device page summary and "ask about this page".** Apple's FoundationModels (macOS 26)
      over the text Reader already extracts, with nothing sent anywhere (Safari, Dia, Comet). Effort M.
      Done (2026-12-10): added `PageAssistant` & `PageAssistantCard` (`Reader/PageAssistant.swift`) using `FoundationModels` (`SystemLanguageModel` / `LanguageModelSession`, gated `@available(macOS 26.0, *)`) over extracted Reader/page text, accessible from `ReaderToolbar` and `PageMenu`.
- [x] **[P2]** **Listen to Page.** Reader mode reads the article aloud with play / pause and speed
      (Safari, Edge). `AVSpeechSynthesizer`, which `ExtensionTTS` already uses; a button in
      `ReaderToolbar`. Effort S.
      Done (2026-12-10): added `ReaderSpeech` (`Reader/ReaderSpeech.swift`) using `AVSpeechSynthesizer` with play/pause, speed cycling (0.75×–2×), stop, and controls in `ReaderToolbar`. Tested in `P2Tests`.
- [x] **[P2]** **Password health and one-time codes.** Local warnings for reused and weak passwords, and
      TOTP codes kept with a login and filled into `one-time-code` fields. A breach check would contact a
      third party, so off by default. Effort M.
      Done (2026-12-10): added RFC 6238 `TOTP` and local `PasswordHealth` (`Passwords/PasswordHealthAndTOTP.swift`), optional `totpSecret` on `SavedLogin`, `one-time-code` autofill in `PasswordAutofill`, and Password Health summary/badges + 2FA copy/edit in `PasswordsPage`. Tested in `P2Tests`.
- [x] **[P2]** **Your own bangs.** Define `!jira` or a site keyword, layered over `BangStore` and edited
      on the Bangs page (which can't add any today). Effort S.
      Done (2026-12-10): added persistent `customBangs` (`custom-bangs.json`, included in backups) layered ahead of DuckDuckGo's list in `BangStore` (supporting `%s` and `{{{s}}}`), with add/edit/remove UI in `ModsPage`. Tested in `P2Tests`.
- [x] **[P3]** **Handoff.** An `NSUserActivity` with the selected tab's address. Probably needs a
      Developer ID build. Effort S.
      Done (2026-12-10): `BrowserState.updateHandoff()` publishes `NSUserActivityTypeBrowsingWeb` for the selected non-Incognito `http`/`https` tab and `AppDelegate.application(_:continue:restorationHandler:)` opens incoming Handoff URLs. Tested in `P3Tests`.
- [x] **[P3]** **Contact autofill.** Name, email, phone and address from the Me card (Contacts asks
      first), reusing `PasswordAutofill`'s field detection and list. Cards later. Effort M.
      Done (2026-12-10): added `Passwords/ContactAutofill.swift` reading the macOS Contacts Me card on opt-in (Settings → Passwords → Contact autofill), sharing `WebEngine.scriptWorld` with lazy arming and the 400 ms clickjacking guard, and offering full-form or single-field fill in `ContactSuggestionList`. Tested in `P3Tests`.
- [x] **[P3]** **Calculator and unit conversion in the command bar.** `12*7.5` or `5 km in mi` answered
      in a row. Effort S.
      Done (2026-12-10): added `CommandBar/CommandBarCalculator.swift` supporting math expressions, percentages, functions (`sqrt`, `sin`, `cos`, `log`, …) and 8 unit dimensions (length, mass, temperature, data, volume, time, speed, area), shown as a copy-to-clipboard row in `CommandBar`. Tested in `P3Tests`.
- [x] **[P3]** **Sidebar on the right.** A layout option in `RootView`, with the edge peek mirrored.
      Effort M.
      Done (2026-12-10): added `SidebarSide` (`.left` / `.right`) in `AppSettings.tabs` and Settings → Layout, mirroring `RootView` layout, resize handle, toast alignment, traffic light placement, and `BrowserWindowController` edge peek & swipe hit testing. Tested in `P3Tests`.
- [x] **[P3]** **Split view with three or four panes.** `SplitPair` has exactly two, and Sync and
      extensions rely on that shape. Effort L; do it last.
      Done (2026-12-10): generalized `SplitPair` to 2–4 `tabs` + normalized `weights` while preserving backwards-compatible `leading`/`trailing`/`fraction` properties and Codable decoding, updated `BrowserState`, `RootView` (`SplitPages` with per-boundary dividers), `SidebarView` (`SplitTabRow`), and `MainMenu` (`Add Pane to Split View…`). Tested in `P3Tests`.

Already tracked, but worth more priority: **more than one normal window** (section J). Arc and Zen users
keep a second window on another display.

### Quick wins (under a day each)

- [x] **[P2]** **Usage statistics are on by default and onboarding never says so** (`shareUsageStats`,
      `Model/AppSettings.swift:248`; nothing in `Window/Onboarding.swift`). Put the switch on the
      onboarding Finish step. Checked.
      Done (2026-12-10): added the "Share anonymous usage statistics" switch with a clear privacy note to `FinishChoice` in `Window/Onboarding.swift`.
- [x] **[P2]** **Screenshot is only in the page menu.** Add View → Take Screenshot… with a shortcut (Arc
      uses ⇧⌘2). (`Sidebar/PageMenu.swift:143`)
      Done (2026-12-10): added `View → Take Screenshot…` (`⇧⌘2`) in `MainMenu.swift`, handled & validated in `AppDelegate.swift`, and listed in Keyboard Shortcuts.
- [x] **[P2]** **No Share menu, no "Copy as Markdown Link".** Add File → Share (`NSSharingServicePicker`)
      and a Markdown copy next to Copy Link (⇧⌘C).
      Done (2026-12-10): added `File → Share…` (`NSSharingServicePicker`) and `Edit → Copy as Markdown Link` (`⌥⇧⌘C`) + `Copy Clean Link` in `MainMenu.swift`, `AppDelegate.swift`, and `BrowserState.swift`.
- [x] **[P2]** **The right-click menu has fewer link actions than the tab menu.** Add "Open Link in Split
      View", "Open Link in Incognito Window" and "Open Link in Space ›" to `addTuffItems`
      (`Web/WebEngine.swift:90`).
      Done (2026-12-10): added "Open Link in Split View", "Open Link in Incognito Window", "Open Link in Space ›", and "Copy Clean Link" to `TuffWebView.addTuffItems` (serving both Tuff's card and native menus) with icons in `PageContextMenu`.
- [x] **[P3]** **Keep auto-closed tabs out of Reopen Closed Tab** until the archive exists, so ⇧⌘T still
      finds the ones closed by hand.
      Done (2026-12-10): `BrowserState.closeIdleTabs()` passes `recordClosed: false` to `close(_:force:recordClosed:)`. Tested in `P3Tests`.
- [x] **[P3]** **Translate Page, Duplicate Tab and Swap Split Sides have no shortcut.**
      (`App/MainMenu.swift:157`)
      Done (2026-12-10): assigned `⌥⌘T` (Translate Page), `⌥⌘D` (Duplicate Tab), and `⇧⌘\` (Swap Split Sides) in `MainMenu.swift`.
- [x] **[P3]** **The Shortcuts page doesn't say shortcuts can be changed** in System Settings → Keyboard →
      App Shortcuts, or which keys (those handled in `BrowserWindowController.handleKeyDown`) won't follow.
      Done (2026-12-10): added a "Customizing shortcuts" group on `ShortcutsPage` with a button to open macOS Keyboard Settings and a footer listing the fixed keys handled before the menu bar.
- [x] **[P3]** **Mods is hard to find and holds one mod**; the website doesn't mention it. List it on
      `features.html` and move link cleaning, cookie banners and per-site styles there as they land.
      Done (2026-12-10): added a dedicated Mods section to `website/features.html` covering Custom Bangs, Strip Tracking Parameters, Cookie Banner Hiding, Link Routing, and Per-Site CSS/JS & Zapper (all now in Settings → Mods).

### Half-built

- [x] **[P3]** **`Folder.color` is saved and set by `chrome.tabGroups`, but never drawn.** `FolderIcon`
      takes no colour and users can't choose one. Tint the icon and add a colour choice to the folder's
      menu. (`Model/Folder.swift:12`, `Extensions/ExtensionGroups.swift:57, 90`,
      `Sidebar/SidebarView.swift:948`, `Window/TabStrip.swift:317`)
      Done (2026-12-10): mapped Chrome `tabGroups` colour names in `Folder.colorOptions`, tinted `FolderIcon` when set, added `BrowserState.setColor(_:for:)`, and added color pickers to both `FolderRow` and `FolderStripMenu`. Tested in `P3Tests`.
- [x] **[P3]** **`limitUTPOverhead` is saved but nothing reads it** and it has no row on the downloads
      settings page. Wire it up or remove it. (`Downloads/Engine/TorrentSettings.swift:29, 71`)
      Done (2026-12-10): wired `UTPManager.onOverhead` into `TorrentSession`'s upload/download rate limiters when `limitUTPOverhead` is on and added its toggle row in `DownloadsPageTemplate.swift`.
- [x] **[P3]** **"Link previews" only switches WebKit's force-click preview**, so it does nothing with a
      mouse. Peek would give it a purpose. (`Settings/SettingsView.swift:1439`, `Web/WebEngine.swift:398`)
      Done (2026-12-10): clarified the setting label and description to "Force-click link previews" / Force Touch trackpad (`SettingsView.swift`, `SettingsSearch.swift`).
- [x] **[P3]** **The note at the top of this file is out of date.** It says there is no updater; Flint is
      wired in (`App/MainMenu.swift:59`, Settings → About).
      Done (2026-12-10): updated the top callout to document Flint.

### Not reviewed in this audit

The content blocker (`FilterListParser`, `GenericHiding`, `AdvancedContentBlocker`), DNR, the side-panel
bridge's permissions, `ExtensionEventPush` internals, how `SitePermissions` stores answers,
`PageTranslation`, most of the spaces sync (`SyncSpaces`' `plan` / `project` / `match`,
`SyncSpaces+Browser.swift`, `ExtensionSyncStorage.merge`), and Reader, PDF, Screenshot and
`ImageConversion`.
