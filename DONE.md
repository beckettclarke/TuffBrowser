# Tuff — Completed Work

Archive of all completed features, extension APIs, performance optimizations, audits, and bug fixes consolidated from `TODOS.md`, `TODO_EXTENSIONS.md`, `PERFORMANCE_PLAN.md`, and `BUGS.md`. Open work lives in [TODO.md](TODO.md).

> **App updates:** Flint (`desktop/Vendor/Flint`) checks GitHub Releases of `beckettclarke/TuffBrowser` on the stable and nightly channels (`Tuff → Check for Updates…` and Settings → About). Active in Release builds only; Debug builds use a separate bundle ID.

---

## 0. Arc / Zen Parity Features (2026-12-13)

- [x] **[P1]** **Actions in the command bar** (`CommandBar/CommandActions.swift`) — menu commands (walked from
      `NSApp.mainMenu` and validated, so disabled ones are left out and toggles carry their current name),
      spaces by name and Settings pages show as rows with their shortcut as a `KeyHint`; "settings: …" searches
      single settings (`SettingsSearch`) and opens Settings scrolled to them. An exact match goes above the search row.
- [x] **[P1]** **Peek** (`Window/Peek.swift`) — shift-click (or right-click → Open Link in Peek) opens the link in a
      card over the page; Esc closes it, ⌘↩ keeps it as a tab, ⇧⌘↩ puts it in split view. The peeked `Tab` is in
      no space until kept. Its web view is taken out of the card's host before moving, or WebKit kept the card's size.
- [x] **[P1]** **Archive for tabs closed automatically** (`Model/TabArchive.swift`) — `closeIdleTabs` archives
      instead of dropping; kept 30 days (max 2,000) in `session.json`, shown as History › Archived Tabs
      (`tuff://history#archived`, click to reopen in its space), found by the command bar, cleared with history.
      Debug: `idleclose`, `archive`.
- [x] **[P1]** **AppleScript** (`App/Scripting.swift`, `Resources/Tuff.sdef`) — Chrome-style dictionary over the
      Standard Suite: `tabs` of a window (`id`, `title`, `URL` r/w, `loading`), `active tab`, `active tab index`,
      `mode`, `make new tab`, `close`, `reload`, `go back` / `go forward`, `select`. Debug: `osa <file>` runs a
      script inside the app (no Automation permission needed).
- [x] **[WONTFIX → documented]** No Widevine and the single-window `windows.*` semantics — README › Known
      limitations and the website's Extensions page.

---

## 1. Performance, Memory & Bundle-Size Plan (17/19 Completed)

Synthesized from a multi-model audit of `desktop/` (Claude Opus 5.5, Gemini 4 Neon, K3.1 Pro, GLM 5.4), preserving all measured invariants in `AGENTS.md`. Two conditional/optional items remain in [TODO.md](TODO.md).

### Phase 1 — Immediate High-ROI Wins
1. **Split `ExtensionCompat.shim` (~208–230 KB) into tiny content-script shim vs. privileged shim** (`Extensions/ExtensionCompat.swift`) — extracted content-script-only fixes into `__tuff_compat_cs.js` for `manifest["content_scripts"]`, keeping full `__tuff_compat.js` for background/HTML pages, bumped shim level.
2. **Merge `AdvancedContentBlocker`'s 2nd `WKContentWorld` into `WebEngine.scriptWorld`, scope to `http(s)`, and load cached JS off-main** (`Web/AdvancedContentBlocker.swift`, `Web/ContentBlocker.swift`) — ran `isolated` and `cosmetic` in `WebEngine.scriptWorld`, moved cached JS reads/writes and SHA-256 fingerprinting off-main, restricted injection to `http://*/*` and `https://*/*`.
3. **Fix launch-blocking synchronous `HistoryStore` decode** (`Model/BrowserState.swift`, `Model/Stores.swift`) — deferred `adoptLegacyEntries(profileID:)` into `absorb(_:)` instead of calling `ensureLoaded()` synchronously at launch.
4. **Strip multi-MB `data:` URLs from `downloads.json` & `tuff://downloads` polling, and move download persistence off-main** (`Model/DownloadPersistence.swift`, `Downloads/DownloadsPage.swift`) — dropped `data:`/`blob:` URLs > 64 KB on save, omitted/truncated in polling, moved encode/write/load off-main.
5. **Add memory-pressure tab sleeping, awake-tab cap (20 background awake tabs), and Incognito sleep timer** (`Model/BrowserState.swift`) — added `DispatchSource.makeMemoryPressureSource` (`.warning` / `.critical`) honoring `isBusy` & `checkUnsavedInput`, started sleep timer in Incognito and invalidated in `tearDownAll()`.
6. **Isolate `RootView` tint/`pagerPosition` from `.environment(\.accent)` and tighten `BrowserWindowController.observeModel()`** (`Window/RootView.swift`, `Window/BrowserWindowController.swift`) — moved `currentTint` reads into background views, drove `.environment(\.accent, ...)` from settled space tint, tracked `headerColor` only in `.seamless` mode.
7. **Stop unconditional `ExtensionCookieAccess` `getAllCookies` XPC storms & diff `AppSettings.privacy`** (`Extensions/ExtensionCookieAccess.swift`, `Model/AppSettings.swift`, `Web/ContentBlocker.swift`, `Web/WebEngine.swift`, `Model/Tab.swift`) — observed cookie stores only when paired domains exist and only inspected changed store, diffed `AppSettings.privacy` field-by-field, cached `WKUserScript` / handler singletons, injected `PageTranslator` on demand, removed unused `Tab.progress` KVO, cached `SiteSettings` patterns.

### Phase 2 — Major Webpage Speed & UI Responsiveness Wins
8. **Make session saves fast & incremental, and gate `SyncManager.sidebarSaved()`** (`Model/BrowserState.swift`, `Sync/SyncManager.swift`) — deduplicated pinned tab snapshots, cached per-tab `sessionState`, raised debounce to 3 s (10 s max wait), moved `session.backup.json` copy off-main, gated `sidebarSaved()` behind `sidebarDirty`.
9. **Index `HistoryStore` & bound `visitDates` (newest 100 per page), plus make `FaviconStore` fully async off-main** (`Model/Stores.swift`, `Support/Utilities.swift`) — precomputed lowercase fields, incremental `hostVisits`, cached `topSites`, top-K search, moved `FaviconStore` decode/disk/CGContext resize+PNG encode off-main, avoided `getAllCookies` XPC when unnecessary.
10. **Optimize Sidebar/TabStrip rendering & replace `LoadingSpinner`'s 120 Hz `TimelineView`** (`Sidebar/SidebarView.swift`, `Window/RootView.swift`, `Model/Stores.swift`) — Core Animation spinner, `LazyVStack` for regular tabs, removed `isLoading` from per-row accessibility observation, cached `Tab.isAwayFromHome`, applied shadow only when selected, gated `TabDropTarget`, kept `SplitDivider` drag state local until drag end, throttled download progress updates to 15 Hz.
11. **Deduplicate `FilterListParser` rules & raise `rulesPerList` toward 150k + pre-index `AdvancedContentBlocker` scriptlet hostnames** (`Web/FilterListParser.swift`, `Web/AdvancedContentBlocker.swift`) — deduplicated identical network rules, bumped `rulesPerList` and parser version, pre-guarded uBO Lite scriptlets with hostname index, swept orphaned `ContentRuleLists/` and stale compiled files.
12. **Fix page-scoped lifecycle leaks, `ExtensionBridge` observer violation, & `ExtensionManager.start()` main-actor I/O** (`Extensions/ExtensionBridge.swift`, `ExtensionContentScripts.swift`, `ExtensionMenus.swift`, `Web/WebNotifications.swift`, `ExtensionEventPush.swift`, `ExtensionManager.swift`, `Support/FaviconColors.swift`) — removed document-wide `MutationObserver` + 1 s `setInterval`, wired `pageGone(_:)` teardown, bounded `EventRelay.pending` and tore down idle relays, bounded favicon caches, moved startup refresh/DNR off `@MainActor`.

### Phase 3 — Deeper Architectural Optimizations
13. **Offload `ExtensionCapture` JPEG + Base64 encoding to a serial background queue** (`Extensions/ExtensionCapture.swift`).
14. **Move `SyncManager` projection/digesting/crypto off `MainActor`** (`Sync/SyncManager.swift`).
15. **Store per-tab `interactionState` blobs as separate files (`SessionHistory/<id>.bin`)** — kept sleeping/closed blobs out of RAM, shrank `session.json`, registered folder in `BackupItem.paths`.

### Phase 4 — App Bundle Size
17. **Optimize `AppIcon.icon` artwork** — 256-color 1024 px artwork cut source from 655,994 to 329,853 bytes and compiled `Assets.car` from 1,762,872 to 1,726,968 bytes.
18. **Enable `STRIP_STYLE: all` + `STRIP_SWIFT_SYMBOLS: YES` (keep dSYMs)** (`desktop/project.yml`) — dropped Release symbol table from 31,088 to 2,942 entries with matching executable/dSYM UUIDs.

---

## 2. Six-Reviewer Audit Fixes & Features (2026-12-10)

### Extension security
- [x] **[BUG][P0]** **`contentScripts.register` permission & host-access enforcement** — added `contentScripts` to `ExtensionAPIPermissions` (`scripting` on MV3; MV2 requires granted host permissions), intersected `contentScripts` / `userScripts` `matches` against `context.currentPermissionMatchPatterns` and `record.access` / `allowedSites` / `fileAccess` (only `http`/`https`/`file`), scoped `contentScripts.unregister` to owner, blocked `tuff://` in `userScripts.execute`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **`devtools.*` bridge permission & caller checks** — `ExtensionDevTools.authorize` requires `devtools_page` in manifest, visibly open Web Inspector on the tab, and host access (never `tuff://` or private tabs) for all routes/events; restricted resource URLs to `http`/`https`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **Response filters scoped to notified request IDs** — switched request IDs to UUID (`tuff-wr-<uuid>`), recorded notified extensions per request (`notifiedRequests`), rejected unknown/cross-extension attaches or missing `hasAccess`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **`chrome.debugger` continuous access checks** — `ExtensionDebugger.verifyAccess` checks `canAccess` on `webView.url`, `tab.url`, and `pendingURL` before every `sendCommand`, detaches with `target_closed` on `tuff://` or disallowed commits, restricts `Page.navigate` to `http`/`https`/`about:blank`, added `debugger` to `ExtensionManager.permissionDescriptions`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P0]** **Theme install folder confinement** — `ExtensionManager.themeRecordID` / `installTheme` requires HTTPS, hashes into 32-char `generatedID` for storage, keeps Gecko ID only in `ExtensionRecord.geckoID`, rejects collisions with non-theme extensions, verifies destination stays inside `extensionsDirectory`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Isolated `__tuffWebRequestBlocking` page hook** — moved handler to `WebEngine.scriptWorld` behind an isolated relay script, took frame info from `message.frameInfo`, validated `requestId` against webView+origin, stopped returning extension-modified `requestHeaders` to page JS (applied natively via `executePageProxy` with CORS enforcement). Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Trusted Gecko ID validation** — added `ExtensionManagedStorage.trustedGeckoID` (only honours Gecko IDs for `.firefox` records installed from AMO with a `storeID`), wired into `NativeMessagingHost`, `ExtensionManagedStorage.candidateIdentifiers`, and `ExtensionPKCS11`. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Extension update permission escalation prompts & local archive IDs** — saved `grantedPermissions`/`grantedHosts` on `ExtensionRecord`, prompted with `Prompt` (`confirmPermissionUpdate`) whenever an update adds permissions/hosts, derived local archive IDs from manifest `key` or full standardized path. Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Shim patcher package confinement** — added `ExtensionCompat.confinedPackageFile(_:in:)` rejecting `..`, null bytes, out-of-root paths, and symlinks across `patch`/`refresh`; skipped symlinked HTML files. Tested in `ExtensionAPITests`.
- [x] **[BUG][P3]** **WebAuthn proxy request validation** — `ExtensionWebAuthn.validateRequest` validates secure origin (`https` or `http://localhost`), rejects IP origins, enforces `rpId` suffix + `PublicSuffix.registrableDomain`, defaults omitted `rpId`, injects trusted `origin` natively. Tested in `P3Tests`.

### Torrent engine
- [x] **[BUG][P0]** **µTP reorder buffer limits & handshake promotion** — incoming µTP sockets start in `.synReceived` (cap 100 half-open, 10 s timeout) and promote to `.connected` only after `STATE` ACK; applied `pending.count < 100`; capped packet payload at 16 KB and enforced `reorderBytes + payload.count <= receiveWindow` (1 MiB). Tested in `TorrentTests`.
- [x] **[BUG][P1]** **Per-peer magnet `metadata_size` consensus** — tracked `metadataSize`, `metaRequests`, and `badMetadata` per peer; rejected unsolicited `msg_type 1` chunks; reset and ignored bad peers/sizes after failed assembly.
- [x] **[BUG][P1]** **v2 magnet hash reply validation** — `gotHashes` requires matching `peer.hashRequests[reqKey]`, exact expected `chunk` length, `index % chunk == 0`, exact `expectedProof`, and clears `layerParts[i]` before `info.accept`.
- [x] **[BUG][P1]** **Drop unsolicited blocks & web-seed overwrite** — `Torrent.gotBlock` drops blocks not in `peer.requests`; `DiskIO.write(..., overwrite: true)` replaces buffered blocks on web-seed completion. Tested in `TorrentTests`.
- [x] **[BUG][P1]** **Downloads page native path resolution** — `reveal`/`openFile` resolve paths natively via `TorrentSession.contentURL(for:fileIndex:)` confined under `storage.contentURL`; `dl.create`, `folder`, and `ipFilterPath` only accept paths recorded natively from `NSOpenPanel`. Tested in `TuffBrowserTests`.
- [x] **[BUG][P2]** **External IP voting caps & first-handshake parsing** — keyed `ipVotes` by voter address (`peer:<ip>`, `dht:<ip>`, `router`), capped at 512 entries with 30-min TTL, read `yourip`/`v`/`metadata_size`/`p` only on first extension handshake. Tested in `P2Tests`.
- [x] **[BUG][P2]** **Extension handshake peer candidate capping** — set `peer.listenAddr` once on first handshake and routed listen addresses through `addCandidates` (enforcing 3,000 cap, ban list, IP filter).
- [x] **[BUG][P3]** **Bounds-checked torrent file indices** — guarded with `indices.contains(...)` across `TorrentSession.setFilePriorities`, `Torrent.stream`, `Torrent.rename`, `TorrentStorage`. Tested in `P3Tests`.
- [x] **[BUG][P3]** **Bounded tracker, web-seed & `.torrent` responses** — streaming `TrackerClient.fetchBounded` with 8 MiB hard cap, piece-bounded `WebSeed` cap, 1,000-peer cap per reply. Tested in `P3Tests`.
- [x] **[BUG][P3]** **v2 Merkle tree cache & rate limit** — cached Merkle tree levels per v2 file root (`v2TreeCache`) and rate-limited `Torrent.serveHashes` (16 req / 10 s per peer). Tested in `P3Tests`.

### Downloads, Sync, backup and passwords
- [x] **[BUG][P0]** **Sync engine reset on backup restore** — `BackupRestore.applyPendingFiles` calls `SyncManager.resetForRestore(Set(plan.items))`, clearing mirrors / `lastLocal` and resetting `lastSync = 0` while preserving GUID maps for a first-sync merge. Tested in `SyncTests`.
- [x] **[BUG][P0]** **Unique `.tuffpart` reservation** — `DownloadManager.uniqueDestination` reserves destinations and `.tuffpart` paths for all running, paused, queued, and resumable items and checks `.tuffpart` on disk; `uniquePartPath` avoids collisions on explicit overwrites. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **Resume part-file & validator checks** — `HTTPTransfer.reconcileSegments` clamps/resets segments past actual `.tuffpart` size; `validatorsMatch` restarts from scratch on `206` if `ETag`/`Last-Modified` changed. Tested in `TorrentTests`.
- [x] **[BUG][P1]** **Non-range server resume recovery** — when `!state.acceptsRanges` and an unfinished segment has `pos > 0`, `start()` resets to `[0..<.max]`, truncates part file, and restarts cleanly.
- [x] **[BUG][P2]** **Idempotent backup restore** — `BackupRestore.Plan` persists `present`, `started`, and `completed` atomically on every step; clears `Before Restore` only when `!plan.started`; logs move failures.
- [x] **[BUG][P2]** **Password suggestion clickjacking guard** — tracked real user mouse/key timestamps (`lastUserInteractionAt`), tightened JS visibility checks (`opacity >= 0.5`, min 20×12 in viewport), added 400 ms `interactiveAt` guard after appear/move, hid related same-site origins behind an explicit reveal click.
- [x] **[BUG][P2]** **Pre-extraction ZIP symlink/traversal check** — added `Zip.validateArchive(_:)` parsing ZIP/ZIP64 Central Directory before `ditto -x -k`, rejecting symlinks/special files, null bytes, absolute paths, and `..` entries. Tested in `P2Tests`.
- [x] **[BUG][P3]** **Tab-bound Sync sign-in redirect** — tracked `signInTabID` and required both matching tab ID and matching OAuth `state` before consuming `signIn`. Tested in `P3Tests`.
- [x] **[BUG][P3]** **Back up `Torrents/`** — added `"Torrents"` to `BackupItem.downloads.paths` and called `TorrentSession.shared.flushSync()` before packing. Tested in `P3Tests`.

### Core browser
- [x] **[BUG][P0]** **Withdraw prompts when an Incognito window closes** — added `PromptPresenter.withdrawAll(for:)` called from `BrowserState.tearDownAll()`. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **Switch profile space when selecting another profile's favourite** — `BrowserState.select(_:)` switches to the first space of `profile(containing: tab)`. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **Guard tab shortcuts when main window is closed** — disabled tab/page/space commands when `state.window?.isVisible != true`; `reopenClosedTab` calls `ensureBrowserWindow()` first. Tested in `TuffBrowserTests`.
- [x] **[BUG][P2]** **Update other spaces' selection on "Remove from Favourites"** — `BrowserState.move` computes neighbours and updates every space whose `selectedTabID` no longer belongs to it. Tested in `P2Tests`.
- [x] **[BUG][P2]** **Fallback across pinned/favourite tabs on "Move to Space"** — `BrowserState.move` uses neighbour/regular/pinned/favourite fallback and activates via `activateSelection(previous:)`. Tested in `P2Tests`.
- [x] **[BUG][P2]** **Migrate history when deleting a profile** — added `HistoryStore.moveAll(from:to:)` and called it in `BrowserState.delete(_ profile:)`. Tested in `P2Tests`.
- [x] **[BUG][P2]** **Dialog cards & context menus take Esc before find bar** — guarded Esc in `BrowserWindowController.handleKeyDown` with `state.prompt == nil, state.pageContextMenu == nil`.
- [x] **[BUG][P2]** **Single `tabs.onActivated` across space switch** — added `switchSpace(to:activate:)` called with `activate: false` from `select(_:)` so one `ext?.didActivate` fires with the true previous tab.
- [x] **[BUG][P3]** **Clear find highlights on tab/space switch** — `select`, `spaceDidChange`, and `closeNow` call `clearFind()` on the outgoing tab whenever `findVisible` is true.

### Performance
- [x] **[PERF][P1]** **Lazy History and Bookmarks menus** — moved `HistoryMenuFiller` and `BookmarksMenuFiller` from `menuNeedsUpdate(_:)` to `menuWillOpen(_:)`, with lazy bookmark folder submenus.
- [x] **[PERF][P1]** **Bounded min-heap in `HistoryStore.browse`** — returns top slice without copying/sorting every visit. Tested in `TuffBrowserTests`.
- [x] **[PERF][P1]** **Incremental history trimming & index updates** — `saveNow` trims to ~90% of `limit`; `absorb`/deletes maintain `hostVisits` incrementally; `topSites` uses linear top-K selection. Tested in `TuffBrowserTests`.
- [x] **[PERF][P1]** **Idle torrent network shutdown** — `TorrentSession.syncNetworkState()` stops network/timers/sockets whenever no torrent needs activity (saving DHT nodes) and restarts on demand. Tested in `TorrentTests`.
- [x] **[PERF][P2]** **Eliminated synchronous `Notification.permission` calls** — `WebNotifications` injects a per-origin permission table (and static `'denied'` for Incognito), rebuilding on `SitePermissions` changes. Tested in `P2Tests`.
- [x] **[PERF][P2]** **Deferred extension background loading** — deferred `loadBackgroundContent()` until `firstPageDidFinish()` (5 s fallback) and persisted event subscriptions in `extension-event-subscriptions.json` (backed up) so incoming events wake deferred workers on demand.
- [x] **[PERF][P2]** **Indexed `BookmarkStore` lookups & search** — per-profile `ProfileIndex` (`byMatchKey`, `byID`, pre-lowercased `pages`) with O(1) lookup and `ByteNeedle` bounded top-K search. Tested in `P2Tests`.
- [x] **[PERF][P2]** **Throttled pinned-tab title-only session saves** — routed pinned-tab title changes through `titleSaver` (`delay: 15`, `maximumWait: 60`).
- [x] **[PERF][P3]** **Timer tolerances & background Send Tab pause** — set 15–20% `tolerance` on all periodic timers and paused Sync's 2-minute `commandTimer` while app is inactive.
- [x] **[PERF][P3]** **Batched launch favicon hydration** — `FaviconStore.cachedIconsBatch(for:completion:)` hydrates current-space visible tabs first, then background spaces in a second batch.
- [x] **[PERF][P3]** **Removed small main-thread sync waits** — off-main `Tab.preloadSessionStateIfNeeded()` on restore/hover and pushed `HTTPTransfer.ProgressUpdate` so `TurboDownloads`/`DownloadsPage` never call `queue.sync` on main.

### Features & Quick Wins
- [x] **[P2]** **Strip tracking parameters & "Copy Clean Link"** (`Web/TrackingParameters.swift`, Settings → Mods, Edit & right-click menus). Tested in `P2Tests`.
- [x] **[P2]** **Multi-tab selection** (`BrowserState.multiSelectedTabIDs`, `⌘`-click / `⇧`-click, bulk close/pin/move/drag). Tested in `P2Tests`.
- [x] **[P2]** **Link routing** (`Model/LinkRouter.swift`, backed up in `link-routes.json`, Settings → Mods). Tested in `P2Tests`.
- [x] **[P2]** **Per-site CSS / JS and "zap this element" in Mods** (`Web/SiteMods.swift`, `site-mods.json`, PageMenu zapper, Settings → Mods). Tested in `P2Tests`.
- [x] **[P2]** **Optional cookie-banner hiding** (`ModSettings.hideCookieBanners`, off by default, Settings → Mods).
- [x] **[P2]** **Media mini player** (`Sidebar/MediaMiniPlayer.swift` in `SidebarView`).
- [x] **[P2]** **Tab hover previews** (`Tab.capturePreviewSnapshot()`, delayed `TabHoverPreviewCard` in `StripTab`).
- [x] **[P2]** **On-device page summary & "ask about this page"** (`Reader/PageAssistant.swift` via `FoundationModels` on macOS 26+).
- [x] **[P2]** **Listen to Page** (`Reader/ReaderSpeech.swift` via `AVSpeechSynthesizer` in `ReaderToolbar`). Tested in `P2Tests`.
- [x] **[P2]** **Password health & TOTP one-time codes** (`Passwords/PasswordHealthAndTOTP.swift`, `one-time-code` autofill, `PasswordsPage`). Tested in `P2Tests`.
- [x] **[P2]** **Custom bangs** (`custom-bangs.json`, backed up, Settings → Mods). Tested in `P2Tests`.
- [x] **[P3]** **Handoff** (`NSUserActivityTypeBrowsingWeb` publish & continue). Tested in `P3Tests`.
- [x] **[P3]** **Contact autofill** (`Passwords/ContactAutofill.swift`, opt-in Me card autofill in `WebEngine.scriptWorld` with 400 ms clickjacking guard). Tested in `P3Tests`.
- [x] **[P3]** **Calculator & unit conversion in command bar** (`CommandBar/CommandBarCalculator.swift`). Tested in `P3Tests`.
- [x] **[P3]** **Sidebar on the right** (`SidebarSide` in `AppSettings.tabs`, mirrored layout/peek/swipe/traffic lights). Tested in `P3Tests`.
- [x] **[P3]** **Split view with 3 or 4 panes** (generalized `SplitPair` to 2–4 tabs + normalized weights, backwards-compatible Codable). Tested in `P3Tests`.
- [x] **[P2]** **Usage statistics switch on onboarding Finish step** (`Window/Onboarding.swift`).
- [x] **[P2]** **View → Take Screenshot… (`⇧⌘2`)** (`MainMenu.swift`, `AppDelegate.swift`).
- [x] **[P2]** **File → Share… & Copy as Markdown Link (`⌥⇧⌘C`)** (`MainMenu.swift`, `AppDelegate.swift`, `BrowserState.swift`).
- [x] **[P2]** **Right-click menu link actions** — Open Link in Split View, Open Link in Incognito Window, Open Link in Space ›, Copy Clean Link.
- [x] **[P3]** **Keep auto-closed tabs out of Reopen Closed Tab** (`recordClosed: false` in `closeIdleTabs()`). Tested in `P3Tests`.
- [x] **[P3]** **Shortcuts for Translate Page (`⌥⌘T`), Duplicate Tab (`⌥⌘D`), Swap Split Sides (`⇧⌘\`)**.
- [x] **[P3]** **"Customizing shortcuts" group on ShortcutsPage** with link to System Settings and list of fixed keys.
- [x] **[P3]** **Mods section on `website/features.html`**.
- [x] **[P3]** **Folder colours drawn & editable** (`Folder.colorOptions`, tinted `FolderIcon`, color pickers in `FolderRow` / `FolderStripMenu`). Tested in `P3Tests`.
- [x] **[P3]** **Wired `limitUTPOverhead`** into `TorrentSession` rate limiters + toggle row in `DownloadsPageTemplate.swift`.
- [x] **[P3]** **Clarified "Force-click link previews"** label & description in Settings.
- [x] **[P3]** **Updated Flint updater note** (previously outdated in `TODOS.md`).

---

## 3. Deep Browser Audit (2026-11-25)

### Security and privacy
- [x] **[BUG][P0]** **Password autofill Public Suffix List isolation** (`Support/PublicSuffix.swift`, `Resources/public_suffix_list.dat`, `scripts/update-public-suffixes.sh`) — `logins(for:)` and `ExtensionCookies.registrableDomain` use PSL (ICANN + private). Tested in `PasswordStoreTests`.
- [x] **[BUG][P0]** **Restore loosened extension cookies & reject public-suffix matches** (`Extensions/ExtensionCookieAccess.swift`) — tracked original SameSite in `extension-cookie-samesite.json` (backed up), restored when no loaded extension pairs the site, rejected public-suffix patterns (`*.github.io`).
- [x] **[BUG][P0]** **Iframe WebRequest redirects/header edits stay in-frame** (`Web/Tab+Web.swift`, `Extensions/ExtensionWebRequestBlocking.swift`) — `onBeforeRequest` frame redirects use `location.replace` in target frame; header edits/filters on frames no longer replace main page.
- [x] **[BUG][P0]** **Bind downloads to originating profile/window** (`Downloads/TurboDownloads.swift`, `Model/DownloadPersistence.swift`) — saved `DownloadItem.profileID`; Incognito items whose window closed fail rather than falling back to normal store.
- [x] **[BUG][P0]** **Safe cookie & request semantics for response filtering** (`Extensions/ExtensionWebRequestBlocking.swift`) — refetched only on GET main-frame navigations via ephemeral no-jar/no-redirect session, `FaviconStore.cookies`, 32 MB cap, `Set-Cookie` applied to tab store.
- [x] **[BUG][P1]** **Per-extension `ExtensionIdentity` accounts & `identity.email` check** (`Extensions/ExtensionIdentity.swift`, `ExtensionAPIs.swift`).
- [x] **[BUG][P1]** **OAuth random 256-bit `state` & strict `https://<id>.chromiumapp.org` callback validation** (`Extensions/ExtensionIdentity.swift`).
- [x] **[BUG][P1]** **Separate Incognito `SiteSettings` rule sets & synchronous cleanup on close** (`Web/SiteSettings.swift`). Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Frame/origin-isolated notification close & tag routes** (`Web/WebNotifications.swift`).
- [x] **[BUG][P1]** **Safe `DownloadManager.referrer(from:to:)`** (strict-origin-when-cross-origin, never invents HTTPS→HTTP referrer). Tested in `TuffBrowserTests`.
- [x] **[BUG][P2]** **Clear Incognito zoom on last-Incognito close** (`Model/SiteZoom.swift`, `App/AppDelegate.swift`).
- [x] **[BUG][P2]** **Cancel pending permission prompts on full origin change** (scheme/host/port via `PermissionRequest.pageOrigin`).
- [x] **[BUG][P2]** **Release download retry helper web views** on Incognito close and profile deletion (`DownloadManager.releaseHelpers`).

### Downloads, persistence and Sync
- [x] **[BUG][P0]** **Propagate partial Sync upload failures & batch past `maxTotalRecords`** (`Sync/SyncStorage.swift`, `SyncManager.swift`). Tested in `SyncTests`.
- [x] **[BUG][P0]** **Preserve pre-existing file on cleared failed overwrite** — persisted `partialFile` and `incompleteAtDestination`. Tested in `TuffBrowserTests`.
- [x] **[BUG][P1]** **Cancel/coalesce delayed download starts (`startGeneration`)** (`Downloads/TurboDownloads.swift`, `Model/Stores.swift`).
- [x] **[BUG][P1]** **Flush `PasswordStore` synchronously before quit and backup** (`PasswordStore.flush()`).
- [x] **[BUG][P1]** **Accurate origin matching & awaited session-only cookie cleanup on quit** (`clearSessionCookiesThenQuit`, 3 s bound). Tested in `ExtensionAPITests`.
- [x] **[BUG][P1]** **Honour `method`, `headers`, `body` in `chrome.downloads.download`** (`ExtensionDownloads.request`, forbidden headers refused, `retryable` flag).
- [x] **[BUG][P1]** **Sync date-range & single-visit history deletions** (`pagesRemoved` tombstones and `visitsRemoved` re-uploads; Clear All still local-only).
- [x] **[BUG][P1]** **Route `downloads.erase` through `DownloadManager.remove`** so partial files clean up cleanly.
- [x] **[BUG][P2]** **Back up `extension-session-values.json`** and flush before packing (`Backup/Backup.swift`).
- [x] **[BUG][P2]** **Reload awake web tabs after `applyPendingCookies`** on restore (`App/AppDelegate.swift`).
- [x] **[BUG][P2]** **Log session save errors, show toast once, and post `didSave` only after write succeeds** (`Model/BrowserState.swift`).
- [x] **[BUG][P3]** **Report actual new history count on import** using `HistoryStore.merge` return value (`Model/BrowserImport.swift`).

### Extensions and navigation correctness
- [x] **[BUG][P1]** **Apply `Set-Cookie`, `Content-Type`, `Content-Disposition` on navigation `responseHeaders`** and log ignored headers (`navigationHeaderEffects`).
- [x] **[BUG][P1]** **Clean up closed web views & cap held events in `ExtensionExternalMessaging`** (weak webView, `onDisconnect` on teardown/commit, cap 100 held events).
- [x] **[BUG][P1]** **`Tab.wake(loading:)` sends original request once** (method, body, headers) on extension/web-view transitions.
- [x] **[BUG][P1]** **Require `menus`/`contextMenus` permission for native menu bridge & events** (`ExtensionAPIPermissions.granted`).
- [x] **[BUG][P2]** **Preserve path/query/fragment case in `Bookmark` identity** (only scheme and host lowercased). Tested in `BookmarkTests`.
- [x] **[BUG][P2]** **Expire cached JS `Notification.permission` after 1 s** (subsequently replaced by pushed origin table).
- [x] **[BUG][P2]** **Sparse Incognito `SiteSettings` overrides** (`Entry.filling` inherits normal changes).
- [x] **[BUG][P3]** **Per-profile Password Never Save** (`NeverSave` origin + profile, migration for older vaults). Tested in `PasswordStoreTests`.

### Performance, verification & additional feature gaps
- [x] **[BUG][P2]** **Restrict `LiveFavicon` `MutationObserver` to `<head>`** (and direct children of document/`<html>` until `<head>` exists).
- [x] **[VERIFY]** **Confirmed main-frame downloads don't pin file URL to tab** (checked 2026-12-04 via `taburl` debug script).
- [x] **[P1]** **Import browser bookmarks into `BookmarkStore`** (`BrowserImporter.merge` preserves bar + folders, deduplicates).
- [x] **[P2]** **Offer password/cookie import from other browsers** — Firefox/Zen `cookies.sqlite`, Netscape `cookies.txt`, direct CSV password import on `ImportPage`, documented macOS restrictions. Tested in `P2Tests`.
- [x] **[P2]** **Allow explicitly approved extensions in Incognito** — per-extension `allowIncognito` with dedicated private `BrowserWindowAdapter` and strict `hasAccessToPrivateData` gating. Tested in `P2Tests`.

---

## 4. App Features & Quality (2026-11-16 Audit)

### Calls, media and full screen
- [x] **[P1]** **"{site} is in full screen" banner** (`Window/FullScreenBanner.swift`, 3.5 s click-through panel).
- [x] **[P1]** **Screen sharing (`getDisplayMedia`)** (`Tab+Web`, `SitePermissionKind.screen`, asked every time, opens macOS screen/window picker).
- [x] **[P1]** **Camera / microphone in-use indicator** (`CaptureIndicator` on sidebar rows, split halves, horizontal tabs, context menu; pause/resume/stop).

### Sign-in and passwords
- [x] **[P1]** **Built-in password saving and autofill** (`Passwords/`) — encrypted per-profile AES-GCM store, save/update card, suggestion list, strong password generator, HTTP auth prefill, Settings → Passwords (Touch ID / password unlock, CSV import/export).

### Privacy and site controls
- [x] **[P1]** **"Pop-up blocked" indicator** (`Web/PopupBlocker.swift` in address pill with open / Always Allow / Dismiss).
- [x] **[P2]** **Per-site website data & time-range clearing** (Settings → Privacy → Website data: Remove recent data + searchable Data by site; Page menu → Site Settings → Clear Website Data…).
- [x] **[P2]** **Manage "open in app" answers** (Settings → Websites → Links that open apps).
- [x] **[P2]** **HTTPS-first mode** (`Web/HTTPSUpgrade.swift`: Upgrade to HTTPS + Always use secure connections with warning page).

### History, search and tabs
- [x] **[P2]** **Per-visit history log** (visit dates persisted, per-visit rows, range deletion, `history.getVisits`).
- [x] **[P2]** **History per profile** (entries, imports, suggestions, top sites, extension APIs).
- [x] **[P2]** **History menu: Recently Closed & recent pages submenus** (`App/HistoryMenu.swift`).
- [x] **[P2]** **Command bar zero state & Paste and Go**.
- [x] **[P2]** **Translate page** (`Web/PageTranslation.swift`, Apple Translation on-device or opt-in Google Translate; Incognito always asks).
- [x] **[P3]** **Per-site user agent, text-only zoom, and ⌥-click link download** (`SiteSettings.Entry.userAgent`, `AppSettings.advanced.textOnlyZoom` via `_setTextZoomFactor:`). Tested in `P3Tests`.

### Quality
- [x] **[P2]** **Accessibility labels** (`IconButton`, `PillButton`, tab rows, split halves, horizontal tabs, favourite tiles).
- [x] **[P2]** **Unit test target (`TuffBrowserTests`, `make test`)** — comprehensive coverage across browser, sync, downloads, torrents, passwords, bookmarks, backups, and extensions.

---

## 5. Extension Host, Correctness, Policy & Verification

### Host adapter (`Extensions/ExtensionBridge.swift`)
- [x] **[P0]** `takeSnapshot(using:for:completionHandler:)` (`tabs.captureVisibleTab`)
- [x] **[P0]** `detectWebpageLocale(for:completionHandler:)` (`tabs.detectLanguage` via `NLLanguageRecognizer`)
- [x] **[P0]** `pendingURL(for:)` (`Tab.pendingURL`)
- [x] **[P0]** `parentTab(for:)` + `setParentTab(_:for:completionHandler:)` (`openerTabId`)
- [x] **[P0]** `setSelected(_:for:completionHandler:)` (`tabs.update({active})` / `tabs.highlight`)
- [x] **[P3]** Reader-mode trio: `isReaderModeAvailable` / `isReaderModeActive` / `setReaderModeActive`
- [x] **[P0]** `setWindowState(_:for:completionHandler:)` (minimized / maximized / fullscreen / normal)
- [x] **[P0]** `setFrame(_:for:completionHandler:)`
- [x] **[P0]** `close(for:completionHandler:)` (`performClose`, session kept)
- [x] **[P2]** `openNewWindowUsing` (handles `incognito: true`, moving tabs, `focused`)

### Native extension bridge & namespaces (`ExtensionAPIs.swift`, `ExtensionEventPush.swift`, etc.)
- [x] **[P1]** `chrome.history`, `chrome.downloads`, `chrome.notifications`, `chrome.identity`, `chrome.offscreen`, `chrome.management`, `chrome.sessions`, `chrome.topSites`, `chrome.browsingData`, `chrome.tabGroups` + `tabs.group`/`ungroup`, Firefox `browser.contextualIdentities`, Event-push relay (`ExtensionEventPush.swift`).
- [x] **[P2]** `chrome.idle`, `chrome.clipboard` (`setImageData`), `chrome.privacy`, `chrome.contentSettings`, Firefox `browser.browserSettings`, Firefox `browser.theme`, Firefox `browser.find`, `chrome.search`, `chrome.omnibox`, `chrome.tts`, `chrome.system.cpu` / `memory` / `storage`, `chrome.power`, `chrome.userScripts`, Firefox `browser.contentScripts`, `chrome.proxy`, `chrome.fontSettings`.
- [x] **[P3]** `gcm` / `instanceID`, `debugger`, `pageCapture`, `readingList`, `webAuthenticationProxy`, Firefox `dns` / `captivePortal` / `pkcs11`, `ttsEngine`.
- [x] **[P2/P3]** Missing methods/constants & events: `declarativeNetRequest.testMatchOutcome`, `extension.getExtensionTabs`, `declarativeNetRequest.MAX_*` constants, `webNavigation.onHistoryStateUpdated` / `onReferenceFragmentUpdated` / `onCreatedNavigationTarget` / `onTabReplaced`, `tabs.onZoomChange`, `windows.onBoundsChanged`, `runtime.onSuspendCanceled` / `onUpdateAvailable` / `onBrowserUpdateAvailable` / `onUserScriptMessage` / `onUserScriptConnect`, `commands.onChanged`, `webRequest.onActionIgnored`, `action.onUserSettingsChanged`, `declarativeNetRequest.onRuleMatchedDebug`, `extension.onRequest` / `onRequestExternal`.
- [x] **[Partly done]** `webRequestBlocking` (handled natively for navigations and in-page `fetch`/`XMLHttpRequest` via `ExtensionWebRequestBlocking`; ads covered by `ContentBlocker`), Incognito windows (`⇧⌘N`, opt-in extensions via `allowIncognito`).

### Extension & general correctness, policy & verification
- [x] **[BUG]** Mute preserved across sleep/wake and navigation (`Tab.wake`, `Tab.setMuted`).
- [x] **[BUG]** Extension auto-updates (`Extensions/ExtensionUpdates.swift` — Chrome updatecheck / AMO API version comparison, 5 h interval).
- [x] **[BUG]** Dynamic `chromeProdVersion` & real host arch (`arm64` / `x86-64`) in `chromeDownloadURL`.
- [x] **[BUG]** Sniff `browser_specific_settings.gecko` / `applications.gecko` for `.zip` Firefox add-ons (`isGeckoManifest`).
- [x] **[BUG]** Shim injection fallback (`shimInsertionPoint`) for HTML pages with no `<script>` tag.
- [x] **[BUG]** `SidePanelManager.open` checks that a resolvable panel URL actually exists.
- [x] **[BUG]** Native messaging errors, stderr diagnostics, and `/Library/Application Support/Chromium/NativeMessagingHosts`.
- [x] **[BUG]** `_execute_page_action` shortcut handling + deterministic first-installed precedence.
- [x] **[BUG]** `BrowserState.close` notifies extensions when pinned/favourite tabs reset to `homeURL`.
- [x] **[BUG]** `ExtensionManager.hiddenPageConfiguration` isolates `WKPreferences` for relay/offscreen views.
- [x] **[BUG]** Explicit `// __tuff_compat_start__` / `// __tuff_compat_end__` markers for module workers.
- [x] **[BUG]** Empty-array guards in `BrowserState.currentSpace` / `profile(for:)` / `restore`.
- [x] **[BUG]** `closeIdleTabs` checks `tab.isLoading`.
- [x] **[BUG]** Atomic destination reservation & empty-name handling in `DownloadManager.uniqueDestination`.
- [x] **[BUG]** Profile-cookie-carrying favicon fetches (`FaviconStore.request(for:context:)`).
- [x] **[BUG]** `responds` guard around KVC `developerExtrasEnabled` in `WebEngine`.
- [x] **[BUG]** `BrowserState.newTab` before restore returns owned tab and queues insertion (`pendingTabs`).
- [x] **[BUG]** `Tab.handleLoadFailure` skips simulated error pages in extension web views.
- [x] **[POLICY]** Replaced native `NSAlert` in `UpdateController.checkForUpdates` and removed `PromptPresenter.fallbackAlert`.
- [x] **[VERIFY]** Verified `sidePanel` has no WebKit bypass, `devtools_page` loads natively + `ExtensionDevTools` fills gaps, and inert namespaces confirmed absent before shim installation.

---

## 6. Extension API Gaps (234/234 — 100% Complete)

### bookmarks (`ExtensionBookmarks`)
- [x] `bookmarks.get`, `getChildren`, `getRecent`, `getTree`, `getSubTree`, `search`, `create` (incl. Firefox separator), `update`, `move`, `remove`, `removeTree`
- [x] `bookmarks.onCreated`, `onRemoved`, `onChanged`, `onMoved`, `onChildrenReordered`, `onImportBegan`, `onImportEnded`
- [x] `BookmarkTreeNode.dateAdded` / `dateGroupModified`

### declarativeContent (`ExtensionDeclarativeContent`)
- [x] `declarativeContent.onPageChanged.addRules`, `removeRules`, `getRules`
- [x] `PageStateMatcher` (`pageUrl`, `isBookmarked`, `css`), `ShowAction`, `ShowPageAction`, `SetIcon`, `RequestContentScript`

### system.display & system.storage
- [x] `system.display.getInfo`, `getDisplayLayout`, `onDisplayChanged`
- [x] `system.storage.ejectDevice`, `getAvailableCapacity`, `onAttached`, `onDetached`, `getInfo` (all Finder volumes by UUID)

### debugger
- [x] `debugger.attach`, `detach`, `getTargets`, `onEvent`, `onDetach`
- [x] `debugger.sendCommand` (`Input`, `Runtime`, `Page`, `Network`, `DOM`, `CSS`, `Target`, `Fetch`, `Emulation`, `Debugger` via headless `_WKInspector`)

### pageCapture & readingList
- [x] `pageCapture.saveAsMHTML` (`ExtensionPageCapture`, repacked from Web Archive)
- [x] `readingList.addEntry`, `removeEntry`, `updateEntry`, `query`, `onEntryAdded`, `onEntryRemoved`, `onEntryUpdated` (`ExtensionReadingList`, `reading-list.json`)

### gcm / instanceID (`ExtensionGCM`)
- [x] `gcm.register` (Chromium check-in, `c2dm/register3`, persistent MCS TLS on `mtalk.google.com:5228`), `unregister`, `send`, `onMessage`, `onMessagesDeleted`, `onSendError`
- [x] `instanceID.getID`, `getCreationTime`, `getToken`, `deleteToken`, `deleteID`, `onTokenRefresh`

### tabCapture / desktopCapture (`ExtensionCapture`)
- [x] `tabCapture.capture`, `getCapturedTabs`, `getMediaStreamId`, `onStatusChanged`
- [x] `desktopCapture.chooseDesktopMedia` (custom `Prompt` picker + `ScreenCaptureKit`/tab snapshots), `cancelChooseDesktopMedia`

### ttsEngine (`ExtensionTTS`) & webAuthenticationProxy (`ExtensionWebAuthn`)
- [x] `ttsEngine.updateVoices`, `sendTtsEvent`, `onSpeak`, `onStop`, `onPause`, `onResume`
- [x] `webAuthenticationProxy.attach`, `detach`, `completeCreateRequest`, `completeGetRequest`, `completeIsUvpaaRequest`, `onCreateRequest`, `onGetRequest`, `onIsUvpaaRequest`, `onRemoteSessionStateChange`, `onRequestCanceled`

### dns / captivePortal / pkcs11 (Firefox)
- [x] `dns.resolve`
- [x] `captivePortal.getState`, `getLastChecked`, `onStateChanged`, `onConnectivityAvailable` (`ExtensionCaptivePortal`)
- [x] `pkcs11.installModule`, `uninstallModule`, `isModuleInstalled`, `getModuleSlots` (`ExtensionPKCS11`)

### webRequest & declarativeNetRequest
- [x] `webRequest.onBeforeRequest`, `onBeforeSendHeaders`, `onHeadersReceived`, `onAuthRequired` blocking (`ExtensionWebRequestBlocking`), `onActionIgnored`, `filterResponseData` (Firefox `StreamFilter`), `getSecurityInfo` (`ExtensionSecurityInfo`)
- [x] `declarativeNetRequest.updateStaticRules`, `getDisabledRuleIds`, `getAvailableStaticRuleCount`, `testMatchOutcome`, `onRuleMatchedDebug`, `MAX_*` limits (`ExtensionDNR`)

### tabs & action / browserAction / pageAction
- [x] `tabs.discard`, `highlight`, `getZoomSettings`, `setZoomSettings`, `print`, `warmup`, `captureTab`, `hide`, `show`, `moveInSuccession`, `printPreview`, `saveAsPDF`, `getAllInWindow`, `sendRequest`
- [x] `action.setBadgeBackgroundColor`, `setBadgeTextColor`, `getBadgeTextColor`, `getUserSettings`, `isEnabled` (plain tab id), `onUserSettingsChanged`
- [x] `pageAction.show`, `hide`, `isShown`

### runtime & extension
- [x] `runtime.requestUpdateCheck`, `getBrowserInfo`, `getContexts`, `getPackageDirectoryEntry`, `onSuspend`, `onSuspendCanceled`, `onUpdateAvailable`, `onBrowserUpdateAvailable`, `onUserScriptMessage`, `onUserScriptConnect`, `onInstalled`, `onMessageExternal`, `onConnectExternal` (`ExtensionExternalMessaging`)
- [x] `extension.setUpdateUrlData`, `getExtensionTabs`, `sendRequest`, `onRequest`, `onRequestExternal`

### menus / contextMenus & commands
- [x] `menus.refresh`, `getTargetElement`, `overrideContext`, `onShown`, `onHidden` (`ExtensionMenus`)
- [x] `commands.openShortcutSettings`, `update`, `reset`

### i18n / cookies / webNavigation / storage
- [x] `i18n.detectLanguage`, `cookies.getPartitionKey`, `webNavigation.onTabReplaced`
- [x] `storage.sync` (`ExtensionSyncStorage` via Firefox Sync `extension-storage`), `storage.managed` (`ExtensionManagedStorage`)

### identity, downloads, sessions, browsingData, management, notifications / tts / search
- [x] `identity.getAuthToken`, `removeCachedAuthToken`, `clearAllCachedAuthTokens`, `getProfileUserInfo`, `getAccounts`, `onSignInChanged`
- [x] `downloads.removeFile`, `getFileIcon`, `showDefaultFolder`, `acceptDanger`, `setShelfEnabled`, `setUiOptions`, `drag`, `onDeterminingFilename`
- [x] `sessions.getDevices`, `getTabValue`, `setTabValue`, `removeTabValue`, `getWindowValue`, `setWindowValue`, `removeWindowValue`, `forgetClosedTab`, `forgetClosedWindow`
- [x] `browsingData.removeAppcache`, `removeCacheStorage`, `removeDownloads`, `removeFileSystems`, `removeFormData`, `removeIndexedDB`, `removePasswords`, `removePluginData`, `removeServiceWorkers`, `removeWebSQL`
- [x] `management.uninstall`, `getPermissionWarningsByManifest`, `getPermissionWarningsById`, `install` (Firefox static theme `.xpi`)
- [x] `notifications.onShowSettings`, `onPermissionLevelChanged`, `tts.onVoicesChanged`, `search.search`

### proxy, userScripts, contentSettings, contextualIdentities / theme / tabGroups, devtools
- [x] `proxy.settings.set` (`direct`, `pac_script`, `auto_detect`, `fixed_servers` incl. SOCKS4, loopback relay via `ExtensionProxy`), `proxy.onRequest`, `onProxyError`, `onError`
- [x] `userScripts.execute`, `configureWorld`, `resetWorldConfiguration`, `getWorldConfigurations`, `onBeforeScript`
- [x] `contentSettings.cookies`, `images`, `automaticDownloads`, `autoVerify`, `clipboard`, `sound` (`set`), `*.getResourceIdentifiers`
- [x] `contextualIdentities.move`, `theme.update`, `tabGroups.update` (persistent folder colours)
- [x] `devtools.inspectedWindow.getResources`, `onResourceAdded`, `onResourceContentCommitted`, `devtools.network.getHAR`, `onRequestFinished`, `devtools.panels.elements.createSidebarPane`, `onSelectionChanged`, `devtools.panels.sources.createSidebarPane`, `onSelectionChanged`, `setOpenResourceHandler`, `openResource`, `devtools.performance.onProfilingStarted`, `onProfilingStopped`, `devtools.recorder.createView`, `registerRecorderExtensionPlugin`

### Notable extension bugs fixed along the way
- Filtered extension origins out of `browsingData.removeCache` / `removeCacheStorage` so service workers aren't stopped.
- Fixed shim treating MV3 service workers (no `top`) as embedded frames.
- Fixed `ExtensionEventPush` hanging after first event because `evaluateJavaScript` treated `sendMessage`'s promise as an error.
- Synthesized `runtime.onInstalled` for newly added extensions (WebKit never fires it on initial install).
- Scoped shim's own event handling (`declarativeContent`) to background only.
- Treated zero rect in `tabs.captureVisibleTab` as full page.
- Imported `/__tuff_compat.js` at top of module service workers (fixes Vite/CRXJS loaders like Claude in Chrome).
- Added per-area `storage.local` / `sync` / `session` `onChanged` and promise return on `alarms.create`.
- Added `Page.getFrameTree` and `Network.setBypassServiceWorker` in `debugger.sendCommand`.
- Fixed `tabs.getCurrent` returning `undefined` outside a tab; fixed extension page cookies, CSP mode, embedded-frame external messaging, silent `identity.launchWebAuthFlow({ interactive: false })`, Chrome API enums, and per-profile side panel stores.

### Extension API Progress History
- `25%` (58/234) → `33%` (77/235) → `39%` (90/232) → `41%` (95/232) → `55%` (128/232) → `67%` (155/232) → `75%` (175/232) → `76%` (176/234) → `81%` (189/234) → `88%` (206/234) → `96%` (225/234) → **`100%` (234/234)**.

---

## 7. Earlier Bug Sweeps & Audits (through 2026-11-19)

| What was wrong | Where it's fixed |
|---|---|
| Ad blocking extensions blocked nothing via `webRequest`; built-in native filter-list blocker added (91/130 on adblock.turtlecute.org). | `Web/ContentBlocker.swift`, `Web/FilterListParser.swift` |
| uBO YouTube ads / `browser.contentScripts.register` inert stub → implemented natively (`contentScripts` + `userScripts`). | `Extensions/ExtensionContentScripts.swift` |
| Built-in blocker skipped YouTube scriptlets/procedural cosmetic rules, widened `kat.*` rules, kept stale caches → runs cached uBO Lite advanced rulesets, preserves exclusions, rebuilds stale caches. | `Web/AdvancedContentBlocker.swift`, `Web/ContentBlocker.swift`, `Web/FilterListParser.swift` |
| Blocked ad iframe sent whole tab to uBO block page (`main_frame` misreporting), wrong `parentFrameId`, missing `initiator`/`documentUrl`/`originUrl`, missing `webRequestBlocking` grant. | `Extensions/ExtensionCompat.swift`, `ExtensionManager` |
| Moving into/out of extension page lost Back history. | `Model/Tab.swift` (`moveToNewWebView`, `goBack`) |
| Browser shortcuts went to page first; key/scroll monitors never swallowed events (`?? $0`). | `BrowserWindowController.handleKeyDown`, `installMonitors` |
| Switching command bar between `⌘T`/`⌘L` kept old text; `focusWebView` stole focus from find bar/dialogs; `⌘F` didn't refocus; command bar field sometimes missed focus. | `CommandBar.swift`, `BrowserState.swift`, `AppDelegate.swift`, `KeyTextField` |
| Turning off "Restore session" wiped spaces, pinned tabs, favourites, profiles. | `BrowserState.restore` |
| No pop-up blocker (`javaScriptCanOpenWindowsAutomatically`). | `WebEngine` |
| Background tabs' `alert`/`confirm`/`prompt` and HTTP sign-in dropped silently. | `Tab+Web` (`askForPage`), `Tab.didBecomeVisible` |
| Mute lost on sleep/wake; crashed background tab stayed blank or reloaded forever. | `Tab.wake`, `Tab.setMuted`, `Tab+Web` |
| Incognito site permissions saved to disk / normal grants applied in Incognito / shared across http & https. | `SitePermissions` |
| SPA `pushState` navigation missed history. | `Tab+Web` (`didSameDocumentNavigation`), `HistoryStore.updateTitle` |
| Context menu Download Image / Linked File did nothing; replacing file deleted it before download finished. | `Tab+Web`, `TuffWebView.willOpenMenu`, `DownloadManager` |
| Favicons re-downloaded every load & cached per host instead of icon URL; fetched without profile cookies. | `FaviconStore` |
| Menu items never disabled; cards used `.shadow` over blur; filenames like `index.html` opened as URLs and IPv6 searched. | `AppDelegate.validateMenuItem`, `CardShadow(hollow:)`, `BrowserState.resolve` |
| Closing unloaded pinned tab kept old history & didn't notify extensions. | `Tab.sleep(resetToHome:)` |
| Pages could launch external apps without asking; websites could reach `tuff://` pages. | `Web/ExternalAppLinks.swift`, `Tab+Web`, `InternalPageHandler` |
| Incognito leaked to extensions and normal downloads list; search suggestions used `URLSession.shared`. | `Tab.observe`, `DownloadManager`, `BrowserState`, `CommandBarView.suggestionSession` |
| Unreadable `session.json` overwrote backup; session saves encoded on main thread; error pages recorded in history. | `BrowserState.readSession`, `saveNow`, `Tab.showErrorPage` |
| Quitting dropped active downloads; download links stayed pinned to tab; idle sleep/close ignored calls, dialogs, unsaved forms, contenteditable edits. | `AppDelegate`, `DownloadManager`, `Tab.mainFrameBecameDownload`, `Tab.isBusy`, `Tab.checkUnsavedInput` |
| Middle-click close missed moving rows; stale UA versions; odd zoom steps & `⌘+`; Duplicate Tab lost history; missing Gatekeeper quarantine fallback. | `MiddleClickRouter`, `AdvancedSettings`, `Tab.zoomStep`, `BrowserState.duplicate`, `DownloadManager.markQuarantined` |
| Empty-array crashes in `currentSpace`/`profile(for:)`, orphaned pre-restore tabs, extension error pages, shared `WKPreferences` on relays, hardcoded Chrome store URL, `.zip` Firefox detection, no extension auto-updates, silent native-messaging drops, `_execute_page_action`, empty side panel, shim `<script>` fallback & markers, `NSAlert` fallback. | `BrowserState`, `Tab`, `ExtensionManager`, `ExtensionUpdates`, `NativeMessaging`, `SidePanelManager`, `ExtensionCompat`, `PromptPresenter` |
| Proxy bypass list dropped (`ProxyConfiguration.excludedDomains`), native API permission checks, update state preservation, `tabs.create` options/moves, extension downloads, notification isolation, dynamic script globs/event drops, power assertion leaks, `browsingData` `since`/content settings/direct proxy. | `ExtensionSettings`, `ExtensionAPIs`, `ExtensionEventPush`, `ExtensionManager`, `ExtensionBridge`, `ExtensionDownloads`, `ExtensionNotifications`, `ExtensionContentScripts`, `ExtensionSystem`, `SiteSettings` |
| Malformed torrent overflow & Incognito entry, `.torrent` completing magnet, buffered resume snapshots, MSE payload & web-seed multi-file cancel, cookie path/expiry/redirect handling, WebCrypto keychain prompts, passkey redirect loop, early ad-block allowlist, out-of-order history writes. | `Downloads/Engine/*`, `TorrentBridge`, `FaviconStore`, `TurboDownloads`, `HTTPTransfer`, `Web/WebCryptoKey.swift`, `Web/Passkeys.swift`, `ContentBlocker`, `HistoryWriter` |

### Debug-script commands reference
Debug builds (`TUFF_DEBUG_SCRIPT`) include: `press [cmd+][shift+][opt+][ctrl+]<key|tab>`, `responder`, `move x y`, `middleclick x y`, `popups`, `historymenu`, `pasteandgo <text>`, `capture`, `fsbanner`, `inspect`, `blocker on|off|allow` (`TUFF_BLOCKER_DISABLE=main,isolated,cosmetic`), and `https only|upgrade|off|status|proceed`.
