# Extension API gaps

What Chrome and Firefox extensions can call that Tuff doesn't support, or only supports in part,
one method or event per line. Tuff's extension APIs come from WebKit (`WKWebExtensionController`)
plus the compatibility shim and native bridge in `TuffBrowser/Extensions/` (`ExtensionCompat.swift`,
`ExtensionAPIs.swift`). Anything WebKit or Tuff already fully supports isn't listed.

- `[x]` done · `[~]` partly done (the note says what's missing) · `[ ]` not supported
- "Inert" means the method or event exists so extensions don't crash at startup, but it does nothing.
  Every namespace below that has no `[x]` items is inert unless it says otherwise.

## For agents working on this

When you finish a session of extension API work, update the checkboxes below, then add one line to
the end of **Progress** at the bottom of this file (never edit earlier lines):

    APIs done: <percent>%, <done>/<total> (<new> new)

- One checkbox is one method or event (or one property, where that's the API). Keep it that way:
  don't bundle several methods into one item.
- `done` is the number of `[x]` items, and `total` is every checkbox item (`[x]`, `[~]` and `[ ]`):
  `grep -cE '^- \[x\]' TODO_EXTENSIONS.md` and `grep -cE '^- \[(x|~| )\]' TODO_EXTENSIONS.md`
- `percent` is done / total, rounded to a whole number.
- `new` is how many items you turned into `[x]` this session (this includes new items you added already done).
- Gaps you find go in as `[ ]` items, so `total` can grow. What can't or shouldn't be done goes under
  **Won't do**, without a checkbox, so it isn't counted.

## bookmarks (`ExtensionBookmarks`)

- [x] `bookmarks.get`
- [x] `bookmarks.getChildren`
- [x] `bookmarks.getRecent`: sorted by `dateAdded` (falling back to position for older bookmarks without a date)
- [x] `bookmarks.getTree`
- [x] `bookmarks.getSubTree`
- [x] `bookmarks.search`
- [x] `bookmarks.create` (including Firefox `type: "separator"`)
- [x] `bookmarks.update`
- [x] `bookmarks.move`
- [x] `bookmarks.remove`
- [x] `bookmarks.removeTree`
- [x] `bookmarks.onCreated`
- [x] `bookmarks.onRemoved`
- [x] `bookmarks.onChanged`
- [x] `bookmarks.onMoved`
- [x] `bookmarks.onChildrenReordered` (when bulk updates such as Sync reorder a folder's children)
- [x] `bookmarks.onImportBegan` (around Sync bringing in several bookmarks at once)
- [x] `bookmarks.onImportEnded`
- [x] `BookmarkTreeNode.dateAdded` / `dateGroupModified`

## declarativeContent (`ExtensionDeclarativeContent`)

- [x] `declarativeContent.onPageChanged.addRules` (rules are saved across launches)
- [x] `declarativeContent.onPageChanged.removeRules`
- [x] `declarativeContent.onPageChanged.getRules`
- [x] `declarativeContent.PageStateMatcher` (`pageUrl`, `isBookmarked` and `css` selectors)
- [x] `declarativeContent.ShowAction`
- [x] `declarativeContent.ShowPageAction`
- [x] `declarativeContent.SetIcon`
- [x] `declarativeContent.RequestContentScript` (once per page, after it loads)

## system.display

- [x] `system.display.getInfo`
- [x] `system.display.getDisplayLayout`
- [x] `system.display.onDisplayChanged` (only when what `getInfo` reports changes)

## debugger

- [x] `debugger.attach` (tabs)
- [x] `debugger.detach`
- [x] `debugger.sendCommand`: `Input` (mouse, keys, text and drags as trusted events), `Runtime`
  (`evaluate`, `callFunctionOn`, `getProperties`, `releaseObject`), `Page` (dialogs, navigation,
  history, load events, screenshots, `printToPDF`, `getFrameTree` with child iframes,
  `setDocumentContent`), `Network` (events, cookies, UA override), `DOM` (tree, selectors,
  attributes, outerHTML, box model, focus, location, node resolution), `CSS` (computed/inline/matched
  styles, live stylesheets), `Target` (open tab discovery and control), `Fetch` (in-page request
  pausing/fulfilling), `Emulation` (focus, device metrics, media, UA), and `Debugger` (breakpoints,
  stepping, pause/resume, `getScriptSource`, `searchInContent`, `evaluateOnCallFrame`,
  `setPauseOnExceptions`, and `scriptParsed`/`paused`/`resumed` events via WebKit's headless
  `_WKInspector` + `WI.mainTarget.DebuggerAgent`)
- [x] `debugger.getTargets` (tabs)
- [x] `debugger.onEvent`
- [x] `debugger.onDetach`

## pageCapture

- [x] `pageCapture.saveAsMHTML` (repacked from WebKit's Web Archive; `ExtensionPageCapture`)

## readingList (`ExtensionReadingList`)

- [x] `readingList.addEntry` (saved per profile in `reading-list.json`)
- [x] `readingList.removeEntry`
- [x] `readingList.updateEntry`
- [x] `readingList.query`
- [x] `readingList.onEntryAdded`
- [x] `readingList.onEntryRemoved`
- [x] `readingList.onEntryUpdated`

## gcm / instanceID (push messaging, `ExtensionGCM`)

- [x] `gcm.register` (Chromium device check-in, `c2dm/register3`, and persistent MCS TLS channel on `mtalk.google.com:5228`)
- [x] `gcm.unregister`
- [x] `gcm.send` (validates keys, TTL and 4096-byte limit; sends `DataMessageStanza` over MCS)
- [x] `gcm.onMessage`
- [x] `gcm.onMessagesDeleted`
- [x] `gcm.onSendError`
- [x] `instanceID.getID` (11-char base64url Instance ID, persisted across launches)
- [x] `instanceID.getCreationTime`
- [x] `instanceID.getToken` (`c2dm/register3` with token caching)
- [x] `instanceID.deleteToken`
- [x] `instanceID.deleteID`
- [x] `instanceID.onTokenRefresh`

## tabCapture / desktopCapture (`ExtensionCapture`)

- [x] `tabCapture.capture` (live canvas-backed `MediaStream` from the active tab's `WKWebView` snapshots)
- [x] `tabCapture.getCapturedTabs`
- [x] `tabCapture.getMediaStreamId` (consumed via `navigator.mediaDevices.getUserMedia` with `chromeMediaSource: 'tab'`)
- [x] `tabCapture.onStatusChanged`
- [x] `desktopCapture.chooseDesktopMedia` (custom `Prompt` picker over screens, windows and tabs; streams via `ScreenCaptureKit` / tab snapshots)
- [x] `desktopCapture.cancelChooseDesktopMedia`

## ttsEngine (`ExtensionTTS`)

- [x] `ttsEngine.updateVoices` (and static manifest `tts_engine.voices`)
- [x] `ttsEngine.sendTtsEvent`
- [x] `ttsEngine.onSpeak`
- [x] `ttsEngine.onStop`
- [x] `ttsEngine.onPause`
- [x] `ttsEngine.onResume`

## webAuthenticationProxy (`ExtensionWebAuthn`)

- [x] `webAuthenticationProxy.attach`
- [x] `webAuthenticationProxy.detach`
- [x] `webAuthenticationProxy.completeCreateRequest`
- [x] `webAuthenticationProxy.completeGetRequest`
- [x] `webAuthenticationProxy.completeIsUvpaaRequest`
- [x] `webAuthenticationProxy.onCreateRequest`
- [x] `webAuthenticationProxy.onGetRequest`
- [x] `webAuthenticationProxy.onIsUvpaaRequest`
- [x] `webAuthenticationProxy.onRemoteSessionStateChange`
- [x] `webAuthenticationProxy.onRequestCanceled`

## dns / captivePortal / pkcs11 (Firefox)

- [x] `dns.resolve` (`canonical_name`, `disable_ipv4` / `disable_ipv6`; never `isTRR`)
- [x] `captivePortal.getState` (`ExtensionCaptivePortal`, `NWPathMonitor` + Apple captive probe)
- [x] `captivePortal.getLastChecked`
- [x] `captivePortal.onStateChanged`
- [x] `captivePortal.onConnectivityAvailable`
- [x] `pkcs11.installModule` (Firefox; `ExtensionPKCS11` native manifest discovery and PKCS#11 C ABI)
- [x] `pkcs11.uninstallModule`
- [x] `pkcs11.isModuleInstalled`
- [x] `pkcs11.getModuleSlots`

## webRequest

WebKit's built-in `webRequest` listeners are observer-only (`blocking`, `asyncBlocking` and
`extraHeaders` are dropped). Tuff handles blocking `onBeforeRequest`, `onBeforeSendHeaders`,
`onHeadersReceived`, `onAuthRequired`, and Firefox's `filterResponseData` (`StreamFilter`) natively
in `ExtensionWebRequestBlocking` (navigations via `WKNavigationDelegate` and in-page `fetch` /
`XMLHttpRequest` via an on-demand page hook installed only while blocking listeners are active), and
Tuff's own blocker covers ads.

- [x] `webRequest.onBeforeRequest` blocking (`cancel`, `redirectUrl`; `ExtensionWebRequestBlocking`)
- [x] `webRequest.onBeforeSendHeaders` blocking (`cancel`, `requestHeaders`; `ExtensionWebRequestBlocking`)
- [x] `webRequest.onHeadersReceived` blocking (`cancel`, `redirectUrl`, `responseHeaders`; `ExtensionWebRequestBlocking`)
- [x] `webRequest.onAuthRequired` blocking (`authCredentials`, `cancel`; `ExtensionWebRequestBlocking` in `Tab+Web`)
- [x] `webRequest.onActionIgnored` (reports redirects, header changes and credentials ignored by WebKit)
- [x] `webRequest.filterResponseData` (Firefox `StreamFilter`: `onstart`, `ondata`, `onstop`, `onerror`, `write`, `close`, `disconnect`, `suspend`, `resume`; `ExtensionWebRequestBlocking`)
- [x] `webRequest.getSecurityInfo` (Firefox; `ExtensionSecurityInfo`, `SecTrust` / X.509 certificate details, `certificateChain` and `rawDER`)

## declarativeNetRequest

- [x] `declarativeNetRequest.updateStaticRules` (persists disabled static rule IDs and filters staged rulesets; `ExtensionDNR`)
- [x] `declarativeNetRequest.getDisabledRuleIds`
- [x] `declarativeNetRequest.getAvailableStaticRuleCount` (counts enabled static rulesets on disk against the static budget)
- [x] `declarativeNetRequest.testMatchOutcome` (evaluates enabled static, dynamic and session rules; `ExtensionDNR`)
- [x] `declarativeNetRequest.onRuleMatchedDebug` (observes resource loads via `TabResourceLoadHub` when listening with `declarativeNetRequestFeedback`; `ExtensionDNR`)
- [x] `declarativeNetRequest.MAX_*` limits (WebKit's actual figures from `WebExtensionConstants.h`: 30,000 dynamic/session/regex rules, 100 static rulesets, 50 enabled rulesets, 5,000 disabled static rules)

## tabs

- [x] `tabs.discard` (sleeps the tab)
- [x] `tabs.highlight` (selects the first tab given)
- [x] `tabs.getZoomSettings`
- [x] `tabs.setZoomSettings` (`automatic`, `manual`, `disabled` modes; `per-origin` and `per-tab` scopes)
- [x] `tabs.print` (Firefox)
- [x] `tabs.warmup` (Firefox; nothing to do)
- [x] `tabs.captureTab` (Firefox; any loaded tab, `rect` and `scale` honoured)
- [x] `tabs.hide` (Firefox; `tabHide` permission, hides non-active/non-pinned tabs and restores them on unload)
- [x] `tabs.show` (Firefox)
- [x] `tabs.moveInSuccession` (Firefox; `append` and `insert` supported, honoured when closing tabs)
- [x] `tabs.printPreview` (Firefox; the Mac's print panel, which previews)
- [x] `tabs.saveAsPDF` (Firefox; asks where with a save panel)
- [x] `tabs.getAllInWindow` (deprecated)
- [x] `tabs.sendRequest` (deprecated)

## action / browserAction / pageAction

- [x] `action.setBadgeBackgroundColor` is drawn (the badge was always red)
- [x] `action.setBadgeTextColor` (without one, black or white is picked for contrast)
- [x] `action.getBadgeTextColor`
- [x] `action.getUserSettings` (reports whether the button is pinned on the toolbar)
- [x] `action.isEnabled` takes Chrome's plain tab id (WebKit wanted `{ tabId }`)
- [x] `action.onUserSettingsChanged` (fires when the button is pinned or unpinned)
- [x] `pageAction.show` (Firefox; mapped onto enable)
- [x] `pageAction.hide` (Firefox; mapped onto disable)
- [x] `pageAction.isShown` (Firefox)

## runtime

- [x] `runtime.requestUpdateCheck` (installs the update straight away)
- [x] `runtime.getBrowserInfo` (Firefox extensions only; Chrome ones take it to mean Firefox)
- [x] `runtime.getContexts`: background, tabs, side panel, action popup and offscreen document
- [x] `runtime.getPackageDirectoryEntry` (read-only `DirectoryEntry` / `FileEntry` tree over the extension's bundle)
- [x] `runtime.onSuspend` (fires before unloading an extension on space switch, disable, reload or quit)
- [x] `runtime.onSuspendCanceled` (fires when a pending space-switch or quit suspend is cancelled)
- [x] `runtime.onUpdateAvailable` (the update waits for `runtime.reload()` or Tuff's next launch)
- [x] `runtime.onBrowserUpdateAvailable` (when a Tuff update is downloaded and ready)
- [x] `runtime.onUserScriptMessage` (when the user script world has `messaging: true`)
- [x] `runtime.onUserScriptConnect`
- [x] `runtime.onInstalled` (WebKit never fires it for a newly added extension; Tuff sends it)
- [x] `runtime.onMessageExternal` (from websites in `externally_connectable.matches` and other extensions allowed by `externally_connectable.ids`; `ExtensionExternalMessaging`)
- [x] `runtime.onConnectExternal` (bidirectional ports from connectable websites and other extensions; `ExtensionExternalMessaging`)

## extension

- [x] `extension.setUpdateUrlData` (Tuff updates from the stores, so nothing to do)
- [x] `extension.getExtensionTabs` (delegates to `extension.getViews({ type: "tab", windowId })`)
- [x] `extension.sendRequest` (deprecated; routes to own `onRequest` or another extension's `onRequestExternal`)
- [x] `extension.onRequest` (deprecated)
- [x] `extension.onRequestExternal` (deprecated; wired through `runtime.onMessageExternal` / `ExtensionExternalMessaging`)

## menus / contextMenus

- [x] `menus.refresh` (WebKit builds the menu as it opens, so nothing to do)
- [x] `menus.getTargetElement` (Firefox)
- [x] `menus.overrideContext` (Firefox; `bookmark` and `tab` contexts with custom and default items)
- [x] `menus.onShown` (Firefox; `ExtensionMenus`)
- [x] `menus.onHidden` (Firefox)

## commands

- [x] `commands.openShortcutSettings` (Firefox; opens Settings → Extensions)
- [x] `commands.update` (Firefox; shortcut and description, kept across launches)
- [x] `commands.reset` (Firefox)

## i18n / cookies / webNavigation / storage

- [x] `i18n.detectLanguage` (Apple's NaturalLanguage; not in content scripts)
- [x] `cookies.getPartitionKey` (`topLevelSite` and `hasCrossSiteAncestor` from the tab's URL)
- [x] `webNavigation.onTabReplaced` (fires when a tab swaps its backing `WKWebView`)
- [x] `storage.sync` (`ExtensionSyncStorage`, synced across devices via Firefox Sync's `extension-storage` collection with three-way per-key merge, Chrome quotas, and one-time migration from WebKit's local store)
- [x] `storage.managed` (reads Mozilla / Tuff `ManagedStorage` manifests and macOS managed preferences, with `onChanged`; `ExtensionManagedStorage`)

## identity (`ExtensionIdentity`)

- [x] `identity.getAuthToken` (Google OAuth2 via `manifest.oauth2` + `chromiumapp.org` redirect with expiry/scope token caching; Chrome-App-only Google client IDs still require `chromiumapp.org` redirect support)
- [x] `identity.removeCachedAuthToken`
- [x] `identity.clearAllCachedAuthTokens`
- [x] `identity.getProfileUserInfo` (from cached Google OAuth `userinfo`)
- [x] `identity.getAccounts`
- [x] `identity.onSignInChanged`

## downloads

- [x] `downloads.removeFile` (moves the file to the Trash; `onChanged` reports `exists`)
- [x] `downloads.getFileIcon`
- [x] `downloads.showDefaultFolder`
- [x] `downloads.acceptDanger` (Tuff doesn't hold back dangerous files)
- [x] `downloads.setShelfEnabled` (no download shelf)
- [x] `downloads.setUiOptions` (no download shelf)
- [x] `downloads.drag` (starts a native macOS file drag session for the downloaded file)
- [x] `downloads.onDeterminingFilename` (sync and async `suggest({ filename, conflictAction })`, with a 5 s timeout)

## sessions

- [x] `sessions.getDevices`: open tabs on the Firefox account's other devices; `restore` opens them
- [x] `sessions.getTabValue` (Firefox; values outlive a relaunch and follow a reopened tab, `ExtensionSessionValues`)
- [x] `sessions.setTabValue` (Firefox)
- [x] `sessions.removeTabValue` (Firefox)
- [x] `sessions.getWindowValue` (Firefox; Tuff has the one window)
- [x] `sessions.setWindowValue` (Firefox)
- [x] `sessions.removeWindowValue` (Firefox)
- [x] `sessions.forgetClosedTab` (Firefox)
- [x] `sessions.forgetClosedWindow` (Firefox; there are never closed windows, so it always says so)

## browsingData

- [x] `browsingData.removeAppcache`
- [x] `browsingData.removeCacheStorage`
- [x] `browsingData.removeDownloads`
- [x] `browsingData.removeFileSystems`
- [x] `browsingData.removeFormData` (clears WebKit's `WKWebsiteDataTypeSearchFieldRecentSearches`, honouring `since` / `origins` / `excludeOrigins`)
- [x] `browsingData.removeIndexedDB`
- [x] `browsingData.removePasswords` (removes saved logins in `PasswordStore`, honouring `since` / `origins` / `excludeOrigins`)
- [x] `browsingData.removePluginData` (no plug-ins, so nothing to remove)
- [x] `browsingData.removeServiceWorkers`
- [x] `browsingData.removeWebSQL`

## management

- [x] `management.uninstall` (always asks)
- [x] `management.getPermissionWarningsByManifest`
- [x] `management.getPermissionWarningsById` (returned `[]` before)
- [x] `management.install` (Firefox static theme `.xpi` with optional hash check and confirmation)

## notifications / tts / search

- [x] `notifications.onShowSettings` (Chrome no longer shows the settings button either)
- [x] `notifications.onPermissionLevelChanged`
- [x] `tts.onVoicesChanged`
- [x] `search.search` (Firefox). `search.query` also now uses the current tab by default, as in Chrome.

## system.storage

- [x] `system.storage.ejectDevice` (drives and disk images; never the startup disk)
- [x] `system.storage.getAvailableCapacity`
- [x] `system.storage.onAttached`
- [x] `system.storage.onDetached`
- [x] `system.storage.getInfo` lists every volume the Finder shows, by volume UUID (it was only the startup disk)

## proxy

- [x] `proxy.settings.set` (`direct`, `pac_script`, `auto_detect`, `fixed_servers` including SOCKS4, and Firefox equivalents via local loopback relay; `ExtensionProxy`)
- [x] `proxy.onRequest` (Firefox; dynamic per-request routing with `ProxyInfo` failover)
- [x] `proxy.onProxyError`
- [x] `proxy.onError` (Firefox)

## userScripts

- [x] `userScripts.execute`
- [x] `userScripts.configureWorld` (`worldId` and `messaging`; WebKit has no per-world CSP)
- [x] `userScripts.resetWorldConfiguration`
- [x] `userScripts.getWorldConfigurations`
- [x] `userScripts.onBeforeScript` (Firefox; runs manifest `user_scripts.api_script` with `metadata` and `defineGlobals`)

## contentSettings

- [x] `contentSettings.cookies.set` (per-site and global `allow` / `block` via `WKContentRuleList` + `session_only` cleared on quit)
- [x] `contentSettings.images.set` (per-site and global `allow` / `block` via `WKContentRuleList`)
- [x] `contentSettings.automaticDownloads.set` (per-site and global `allow` / `block` / `ask` via `SiteSettings`)
- [x] `contentSettings.autoVerify.set` (per-site and global `allow` / `block` via `SiteSettings`)
- [x] `contentSettings.clipboard.set` (per-site and global `allow` / `block` / `ask` via `SiteSettings`)
- [x] `contentSettings.sound.set` (per-site and global muting via `SiteSettings`)
- [x] `contentSettings.*.getResourceIdentifiers` (`[]` for `plugins` since Tuff has no plug-ins, `undefined` for all other content types, matching Chrome)

## contextualIdentities / theme / tabGroups

- [x] `contextualIdentities.move`
- [x] `theme.update` (colours, `theme_frame` / `additional_backgrounds` images, and alignment / tiling / `color_scheme` properties)
- [x] `tabGroups.update` (folder colours persist across launches)

## devtools (WebKit's, inside Web Inspector + `ExtensionDevTools`)

- [x] `devtools.inspectedWindow.getResources` (live DOM + `PerformanceResourceTiming` + resource load tracking, with `getContent` / `setContent`)
- [x] `devtools.inspectedWindow.onResourceAdded`
- [x] `devtools.inspectedWindow.onResourceContentCommitted`
- [x] `devtools.network.getHAR` (HAR 1.2 log from `TabResourceLoadHub` + `PerformanceResourceTiming`)
- [x] `devtools.network.onRequestFinished` (HAR 1.2 entry with `getContent`)
- [x] `devtools.panels.elements.createSidebarPane` (`setPage`, `setObject`, `setExpression`, `setHeight`, `onShown`, `onHidden`)
- [x] `devtools.panels.elements.onSelectionChanged` (tracks Web Inspector `$0` selection changes)
- [x] `devtools.panels.sources.createSidebarPane`
- [x] `devtools.panels.sources.onSelectionChanged` (tracks `openResource` and live cursor/text selection in Web Inspector's Sources editor via `_WKInspector.extensionHostWebView`)
- [x] `devtools.panels.setOpenResourceHandler`
- [x] `devtools.panels.openResource`
- [x] `devtools.performance.onProfilingStarted` (observes Web Inspector's `_WKInspector.isProfilingPage`; `ExtensionDevTools`)
- [x] `devtools.performance.onProfilingStopped`
- [x] `devtools.recorder.createView` (opens a DevTools view with `show()`, `onShown`, `onHidden`; `ExtensionDevTools`)
- [x] `devtools.recorder.registerRecorderExtensionPlugin` (registers `stringify` / `stringifyStep` / `replay` plugins; `ExtensionDevTools`)

## Won't do (not counted)

These exist only on ChromeOS, only for Chrome Apps, only for Mozilla-signed add-ons, or never
shipped. They're inert where extensions might touch them at startup.

- ChromeOS only: `audio`, `certificateProvider`, `documentScan`, `enterprise.*`, `fileBrowserHandler`,
  `fileSystemProvider`, `input.ime`, `loginState`, `platformKeys`, `printerProvider`, `printing`,
  `printingMetrics`, `systemLog`, `vpnProvider`, `wallpaper`, most of `accessibilityFeatures`,
  `idle.getAutoLockDelay`, `power.reportActivity`, the `system.display` setters and calibration,
  `ttsEngine`'s language-pack events and `sendTtsAudio`
- Chrome Apps: `app.*`, `sockets`, `serial`, `usb`, `bluetooth`, `fileSystem`, `management.launchApp`,
  `createAppShortcut`, `setLaunchType`, `generateAppForLink`
- Dev channel only or never shipped: `processes`, `declarativeWebRequest`
- Firefox privileged: `trial.ml`, `geckoProfiler`, `telemetry`, `normandyAddonStudy`, `urlbar`,
  `activityLog`, `networkStatus`
- Removed from Firefox: `proxy.register` / `unregister`
- ChromeOS kiosk apps only: `runtime.restart`, `runtime.restartAfterDelay`, `runtime.onRestartRequired`

## Known bugs (not counted)

(None currently.)

## Bugs found while doing this (fixed)

- Removing the Fetch cache (`browsingData.removeCache`, `removeCacheStorage`) stopped the calling
  extension's own service worker because `WKWebsiteDataStore.removeData` cleared extension origins
  too. `removeBrowsingData` now filters out installed extension records (and honours `origins` /
  `excludeOrigins`).

- The shim treated every background service worker as an extension frame embedded in a website
  (a worker has no `top`), so MV3 workers got none of Tuff's native APIs: `history`, `notifications`,
  `sidePanel`, `downloads`, `tabGroups` and the rest were missing or inert. This was in the
  uncommitted 1Password change.
- The event relay (`ExtensionEventPush`) delivered only the first event to each extension:
  `evaluateJavaScript` saw `sendMessage`'s promise as the script's result, called that an error,
  and kept reloading and resending the first event.
- WebKit never fires `runtime.onInstalled` for a newly added extension (only `onStartup`, and
  `onInstalled` after a `runtime.reload()`), so extensions that set themselves up there (adding
  declarativeContent rules, opening a welcome page) did nothing on install. Tuff now sends it.
- Tuff's events reach every open page of an extension, not just its background, so the shim's own
  handling of them (declarativeContent's show / hide) ran once per open page. It now runs only in
  the background.
- `tabs.captureVisibleTab` always gave an empty image (`data:,`): WebKit asks Tuff for the snapshot
  with a zero rect, which snapshots nothing. A zero rect now means the whole page.
- The shim ran too late in module service workers that import other modules (Vite / CRXJS loaders such
  as Claude's `service-worker-loader.js`, which is only `import './assets/worker.js'`): it was pasted
  inline above the import, and imports run first, so the extension loaded before any stand-in existed.
  Such workers now start with `import "/__tuff_compat.js"` (workers patched by older builds are
  migrated on launch). Claude's worker died at startup, so "Claude in Chrome" did nothing.
- `storage.local` / `sync` / `session` had no `onChanged` of their own (WebKit only has the combined
  `storage.onChanged`), which threw in Claude's tab-group manager during startup. The shim adds them.
- `alarms.create` returned nothing in WebKit; Chrome returns a promise, and Claude calls `.catch` on it.
- Claude's extension asks `Page.getFrameTree` after every screenshot and `Network.setBypassServiceWorker`
  around clicks; both failed as unknown CDP methods (`debugger.sendCommand`).
- Claude in Chrome could not sign in ("Authorization failed" on claude.ai): the authorization page hands
  the extension its result with `chrome.runtime.sendMessage(extensionId, …)`, which pages need
  `externally_connectable` for, and WebKit has none (no `chrome.runtime` in web pages, and
  `runtime.onMessageExternal` never fires). Tuff now provides both halves (`ExtensionExternalMessaging`).
- `tabs.getCurrent` answered `null` outside a tab (side panel, popup, background); Chrome answers
  `undefined`. Claude's side panel only treats `undefined` as "I am the side panel", so it showed
  "Claude isn't available on this page" on every site. The shim now answers `undefined`.
- Claude's side panel said "Sign in to Claude" to someone signed in. WebKit treats an extension page as a
  third party to every website: its `fetch(…, { credentials: 'include' })` and the frames it embeds got
  no `SameSite=Lax` cookies (claude.ai's session) and, with cross-site tracking prevention on, no
  third-party cookies either. Chrome exempts the sites an extension works with. Now (`ExtensionCookieAccess`):
  extension pages are exempt from third-party cookie blocking, and sites named in an extension's
  `externally_connectable.matches` keep their `Lax`/`Strict` cookies as `SameSite=None` (Secure ones only),
  so the extension's pages can send them. The side panel uses the store of the profile its tab belongs to
  (see below); the extension's other pages still use the shared store.
- After the cookie fix, Claude's side panel still showed nothing: WebKit's MV3 mode enforces the extension's
  `script-src 'self'` baseline on every document in an extension's web view, so claude.ai's embedded frame
  refused all its own scripts. Extension pages now use WebKit's "no extension CSP mode" (the extension's own
  pages keep their manifest / default CSP, checked by hand), in `ExtensionCookieAccess.prepareExtensionPages`.
- Claude's side panel then said "Can't reach Claude in Chrome": claude.ai runs in an iframe in the panel and
  asks the extension through `externally_connectable`, but the page-side API was only injected into main
  frames and only into Tuff's own web views, not those built from an extension's configuration (its pages,
  its side panel). Frames of extension pages now get it too, and the panel's frames may message their own
  extension (no `sender.tab`, as in Chrome).
- "Can't reach Claude in Chrome" again after every relaunch, for three reasons:
  - Claude keeps its sign-in in `storage.session` and gets it back at startup with a silent
    `identity.launchWebAuthFlow({ interactive: false })`. Tuff showed a window for it and never gave up, so a
    page that didn't redirect left it hanging, and every later flow failed as "already in progress". Silent
    flows now run hidden and fail like Chrome's ("User interaction required.", on load or at
    `timeoutMsForNonInteractive` when `abortOnLoadForNonInteractive` is false). Several flows can run at once,
    and an interactive one shows its window only if the page doesn't redirect by itself.
  - WebKit defines almost none of Chrome's API enums. Claude builds its request-header rule from
    `declarativeNetRequest.RuleActionType.MODIFY_HEADERS`, so its answer to claude.ai threw and carried no
    account. The shim now defines the enums for `declarativeNetRequest`, `runtime`, `tabs`, `windows`,
    `notifications`, `downloads` and `storage`.
  - The side panel used the shared store, so claude.ai in it didn't see a session made in a profile with its
    own store. The panel now uses its tab's profile store (`SidePanelManager.refresh`). WebKit ties extension
    pages to the background page's process, which must share its store, so such a panel gets a process of
    its own (`_setRelatedWebView: nil`).

## Progress

APIs done: 25%, 58/234 (58 new)
APIs done: 33%, 77/235 (19 new)
APIs done: 39%, 90/232 (13 new)
APIs done: 41%, 95/232 (5 new)
APIs done: 55%, 128/232 (33 new)
APIs done: 67%, 155/232 (27 new)
APIs done: 75%, 174/232 (19 new)
APIs done: 75%, 175/232 (1 new)
APIs done: 76%, 176/234 (1 new)
APIs done: 81%, 189/234 (13 new)
APIs done: 88%, 206/234 (17 new)
APIs done: 96%, 225/234 (19 new)
APIs done: 100%, 234/234 (9 new)
